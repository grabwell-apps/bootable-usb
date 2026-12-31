import CryptoKit
import Foundation

/// Image file types for "Save to Image" (D10, B-P10.1, B-P10.2).
public enum SaveFormat: String, Codable, Sendable, CaseIterable {
    case img, iso, dmg, vhd, vhdx
    public var label: String {
        switch self {
        case .img: return L("Raw image (.img)")
        case .iso: return L("ISO image (.iso, every sector)")
        case .dmg: return L("Compressed Apple disk image (.dmg)")
        case .vhd: return L("Windows virtual disk (.vhd)")
        case .vhdx: return L("Windows virtual disk (.vhdx)")
        }
    }
    /// Bytes the file needs on the destination, before compression (a .dmg is made from a raw copy first).
    public func neededBytes(for size: UInt64) -> UInt64 {
        switch self {
        case .img, .iso: return size
        case .dmg: return size * 2
        case .vhd: return size + 512
        case .vhdx: return VirtualDiskFormat.vhdxLayout(size: size).dataOffset + size + VirtualDiskFormat.vhdxPadding(size: size)
        }
    }
}

/// The drive tools' engines (M7). Each works on an open file descriptor (a raw drive, or a file in tests), reports
/// progress at most every half second, and stops at once when cancelled.
public enum DriveToolEngine {
    public static let chunk = 4 << 20

    public struct Progress {
        public var done: UInt64, total: UInt64, bytesPerSecond: Double
    }

    static func buffer() -> UnsafeMutableRawPointer {
        let b = RawWriteEngine.alignedBuffer(chunk)
        return b
    }

    static func pwriteAll(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int, _ offset: UInt64) -> Int32? {
        var w = 0
        while w < n {
            let r = pwrite(fd, p + w, n - w, off_t(offset) + off_t(w))
            if r < 0 { if errno == EINTR { continue }; return errno }
            if r == 0 { return EIO }
            w += r
        }
        return nil
    }

    static func preadAll(_ fd: Int32, _ p: UnsafeMutableRawPointer, _ n: Int, _ offset: UInt64) -> Int? {
        var got = 0
        while got < n {
            let r = pread(fd, p + got, n - got, off_t(offset) + off_t(got))
            if r < 0 { if errno == EINTR { continue }; return nil }
            if r == 0 { break }
            got += r
        }
        return got
    }

    // MARK: Zero the drive (B-P11.3)

    public enum ZeroResult: Equatable { case done(skipped: UInt64), cancelled, failed(String) }

    /// Writes zeros over `size` bytes. `skipEmpty`: read each piece first and leave it if it is already zero (faster
    /// on mostly empty drives, B-P11.3's fast variant).
    public static func zero(fd: Int32, size: UInt64, skipEmpty: Bool, random: Bool = false, control: WriteControl,
                            progress: (Progress) -> Void) -> ZeroResult {
        let buf = buffer(); defer { free(buf) }
        let zeros = buffer(); defer { free(zeros) }
        memset(zeros, 0, chunk)
        var offset: UInt64 = 0, skipped: UInt64 = 0
        var meter = SpeedMeter(); let start = Date(); var last = Date.distantPast
        while offset < size {
            control.poll?()
            if control.cancelled { return .cancelled }
            let n = Int(min(UInt64(chunk), size - offset))
            if random {
                // Overwriting pass: unique pseudo-random data (the zeros buffer is reused for it).
                for b in 0 ..< chunk / CapacityCheck.block {
                    CapacityCheck.fill(zeros + b * CapacityCheck.block, index: Int(offset / UInt64(CapacityCheck.block)) + b,
                                       seed: UInt64(start.timeIntervalSince1970 * 1000), pass: 0)
                }
            }
            var write = true
            if skipEmpty, !random, let got = preadAll(fd, buf, n, offset), got == n, memcmp(buf, zeros, n) == 0 { write = false; skipped += UInt64(n) }
            if write, let e = pwriteAll(fd, zeros, n, offset) { return .failed(RawWriteEngine.errorText(e)) }
            offset += UInt64(n)
            if Date().timeIntervalSince(last) >= 0.5 {
                last = Date()
                progress(Progress(done: offset, total: size, bytesPerSecond: meter.add(offset, at: Date().timeIntervalSince(start))))
            }
        }
        _ = fsync(fd); _ = fcntl(fd, F_FULLFSYNC)
        progress(Progress(done: size, total: size, bytesPerSecond: 0))
        return .done(skipped: skipped)
    }

    /// Reads the drive back after zeroing: true when every byte is zero, nil when cancelled, skipped or unreadable.
    public static func allZero(fd: Int32, size: UInt64, control: WriteControl, progress: (Progress) -> Void) -> Bool? {
        let buf = buffer(); defer { free(buf) }
        let zeros = buffer(); defer { free(zeros) }
        memset(zeros, 0, chunk)
        var offset: UInt64 = 0; var last = Date.distantPast
        var meter = SpeedMeter(); let start = Date()
        while offset < size {
            control.poll?(); if control.cancelled || control.skipVerify { return nil }
            let n = Int(min(UInt64(chunk), size - offset))
            guard let got = preadAll(fd, buf, n, offset), got == n else { return nil }
            if memcmp(buf, zeros, n) != 0 { return false }
            offset += UInt64(n)
            if Date().timeIntervalSince(last) >= 0.5 {
                last = Date()
                progress(Progress(done: offset, total: size, bytesPerSecond: meter.add(offset, at: Date().timeIntervalSince(start))))
            }
        }
        return true
    }

    // MARK: Fake-capacity and bad-block check (D13, B-P9.6)

    public struct CapacityReport: Equatable, Sendable, Codable {
        public var claimed: UInt64
        /// Bytes that came back as written from the start of the drive, up to the first lasting failure.
        public var real: UInt64
        public var badBlocks: Int
        public var blocksChecked: Int
        /// Data written beyond `real` came back as data written elsewhere (the classic fake stick).
        public var wrapsAround: Bool
        public var isFake: Bool { real + UInt64(CapacityCheck.block) * 2 < claimed && (wrapsAround || badBlocks > blocksChecked / 20) }
    }

    public enum CapacityResult: Equatable { case done(CapacityReport), cancelled, failed(String) }

    /// Fills the drive with numbered blocks (each names its own position, the rest filled from a seed), then reads
    /// every block back. Blocks that come back with another block's number reveal a stick that maps several
    /// addresses to the same memory; unreadable or changed blocks are bad blocks. `passes` repeats it with new seeds.
    public static func capacityCheck(fd: Int32, size: UInt64, passes: Int, control: WriteControl,
                                     progress: (Progress, String) -> Void) -> CapacityResult {
        capacityCheck(size: size, passes: passes, control: control, progress: progress,
                      write: { p, n, o in pwriteAll(fd, p, n, o) }, read: { p, n, o in preadAll(fd, p, n, o) },
                      flush: { _ = fsync(fd); _ = fcntl(fd, F_FULLFSYNC) })
    }

    /// The same, over any block storage (tests use a simulated fake stick).
    static func capacityCheck(size: UInt64, passes: Int, control: WriteControl, progress: (Progress, String) -> Void,
                              write: (UnsafeRawPointer, Int, UInt64) -> Int32?,
                              read: (UnsafeMutableRawPointer, Int, UInt64) -> Int?, flush: () -> Void) -> CapacityResult {
        let blk = CapacityCheck.block
        let count = Int(size / UInt64(blk))
        guard count > 0 else { return .failed(L("The drive is too small to check.")) }
        let buf = RawWriteEngine.alignedBuffer(blk); defer { free(buf) }
        let expect = RawWriteEngine.alignedBuffer(blk); defer { free(expect) }
        var report = CapacityReport(claimed: size, real: size, badBlocks: 0, blocksChecked: count, wrapsAround: false)
        var firstBad: Int?
        var wrapPeriod: Int?
        let total = UInt64(count) * UInt64(blk) * 2 * UInt64(passes)
        var done: UInt64 = 0
        var meter = SpeedMeter(); let start = Date(); var last = Date.distantPast
        func tick(_ what: String) {
            if Date().timeIntervalSince(last) >= 0.5 {
                last = Date()
                progress(Progress(done: done, total: total, bytesPerSecond: meter.add(done, at: Date().timeIntervalSince(start))), what)
            }
        }
        for pass in 0 ..< passes {
            let seed = UInt64.random(in: 1 ... .max)
            for i in 0 ..< count {
                control.poll?(); if control.cancelled { return .cancelled }
                CapacityCheck.fill(expect, index: i, seed: seed, pass: pass)
                if let e = write(expect, blk, UInt64(i) * UInt64(blk)) {
                    if e == ENXIO || e == ENODEV { return .failed(L("The drive was disconnected.")) }
                    // A block that can't be written counts as bad; carry on.
                    report.badBlocks += 1; firstBad = min(firstBad ?? i, i)
                }
                done += UInt64(blk)
                tick(String(format: L("Pass %d of %d: writing test data"), pass + 1, passes))
            }
            flush()
            for i in 0 ..< count {
                control.poll?(); if control.cancelled { return .cancelled }
                let got = read(buf, blk, UInt64(i) * UInt64(blk))
                CapacityCheck.fill(expect, index: i, seed: seed, pass: pass)
                if got != blk || memcmp(buf, expect, blk) != 0 {
                    report.badBlocks += 1
                    firstBad = min(firstBad ?? i, i)
                    if got == blk, let other = CapacityCheck.indexIn(buf, seed: seed), other != i {
                        report.wrapsAround = true
                        // Block `other` landed at address `i`: the memory repeats every (other − i) blocks.
                        if other > i { wrapPeriod = min(wrapPeriod ?? (other - i), other - i) }
                    }
                }
                done += UInt64(blk)
                tick(String(format: L("Pass %d of %d: reading it back"), pass + 1, passes))
            }
        }
        if let firstBad { report.real = UInt64(firstBad) * UInt64(blk) }
        // A wrap-around stick overwrites its own start with later blocks, so the first bad block says nothing; the
        // repeat distance is its real size.
        if let wrapPeriod, report.real < UInt64(wrapPeriod) * UInt64(blk) / 2 { report.real = UInt64(wrapPeriod) * UInt64(blk) }
        return .done(report)
    }

    // MARK: Save a drive to an image file (D10, B-P10.1, B-P10.2)

    public enum SaveResult: Equatable { case done(SHA256.Digest), cancelled, failed(String) }

    /// Copies `size` bytes from the drive into `out` (already created), wrapped as the format asks. Returns the
    /// SHA-256 of the drive's bytes, so the file can be checked afterwards.
    public static func save(from fd: Int32, size: UInt64, to out: Int32, format: SaveFormat, control: WriteControl,
                            progress: (Progress) -> Void) -> SaveResult {
        var offset: UInt64 = 0
        if format == .vhdx {
            let head = VirtualDiskFormat.vhdxHead(size: size)
            let e = head.withUnsafeBytes { pwriteAll(out, $0.baseAddress!, head.count, 0) }
            if let e { return .failed(RawWriteEngine.errorText(e)) }
            offset = UInt64(head.count)
        }
        let buf = buffer(); defer { free(buf) }
        var hasher = SHA256()
        var read: UInt64 = 0
        var meter = SpeedMeter(); let start = Date(); var last = Date.distantPast
        while read < size {
            control.poll?(); if control.cancelled { return .cancelled }
            let n = Int(min(UInt64(chunk), size - read))
            guard let got = preadAll(fd, buf, n, read), got == n else {
                return .failed(String(format: L("The drive couldn't be read at %@."), formatBytes(read)))
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
            if let e = pwriteAll(out, buf, n, offset + read) { return .failed(RawWriteEngine.errorText(e)) }
            read += UInt64(n)
            if Date().timeIntervalSince(last) >= 0.5 {
                last = Date()
                progress(Progress(done: read, total: size, bytesPerSecond: meter.add(read, at: Date().timeIntervalSince(start))))
            }
        }
        switch format {
        case .vhd:
            let footer = VirtualDiskFormat.vhdFooter(size: size)
            if let e = footer.withUnsafeBytes({ pwriteAll(out, $0.baseAddress!, 512, size) }) { return .failed(RawWriteEngine.errorText(e)) }
        case .vhdx:
            if ftruncate(out, off_t(offset + size + VirtualDiskFormat.vhdxPadding(size: size))) != 0 {
                return .failed(RawWriteEngine.errorText(errno))
            }
        default: break
        }
        if fsync(out) != 0 { return .failed(RawWriteEngine.errorText(errno)) }
        progress(Progress(done: size, total: size, bytesPerSecond: 0))
        return .done(hasher.finalize())
    }

    /// SHA-256 of `size` bytes of a file from `offset`: verification of a saved raw, VHD or VHDX file.
    public static func digest(fd: Int32, offset: UInt64, size: UInt64, control: WriteControl,
                              progress: (Progress) -> Void) -> SHA256.Digest? {
        _ = fcntl(fd, F_NOCACHE, 1)
        let buf = buffer(); defer { free(buf) }
        var h = SHA256(); var read: UInt64 = 0; var last = Date.distantPast
        while read < size {
            control.poll?(); if control.cancelled || control.skipVerify { return nil }
            let n = Int(min(UInt64(chunk), size - read))
            guard let got = preadAll(fd, buf, n, offset + read), got == n else { return nil }
            h.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
            read += UInt64(n)
            if Date().timeIntervalSince(last) >= 0.5 { last = Date(); progress(Progress(done: read, total: size, bytesPerSecond: 0)) }
        }
        return h.finalize()
    }
}

/// The test pattern of the capacity check: each 1 MiB block starts with a tag (magic, its own number, the seed, the
/// pass) and is filled from a generator seeded with all three, so every block's content is unique.
public enum CapacityCheck {
    public static let block = 1 << 20
    static let magic: UInt64 = 0x4742_5543_484B_3031   // "GBUCHK01"

    static func fill(_ p: UnsafeMutableRawPointer, index: Int, seed: UInt64, pass: Int) {
        let words = p.bindMemory(to: UInt64.self, capacity: block / 8)
        words[0] = magic; words[1] = UInt64(index); words[2] = seed; words[3] = UInt64(pass)
        var x = seed ^ (UInt64(index) &* 0x9E37_79B9_7F4A_7C15) ^ UInt64(pass) &+ 1
        if x == 0 { x = 1 }
        for i in 4 ..< block / 8 {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17   // xorshift64
            words[i] = x
        }
    }

    /// The block number a block read back claims to be, if it carries this run's tag.
    static func indexIn(_ p: UnsafeMutableRawPointer, seed: UInt64) -> Int? {
        let w = p.bindMemory(to: UInt64.self, capacity: 4)
        guard w[0] == magic, w[2] == seed else { return nil }
        return Int(w[1])
    }

    /// The result in plain words.
    public static func describe(_ r: DriveToolEngine.CapacityReport) -> String {
        if r.badBlocks == 0 {
            return String(format: L("All %@ were written and read back correctly. The drive's capacity is real."), formatBytes(r.claimed))
        }
        if r.isFake {
            return String(format: L("This drive is fake: it claims %@, but holds only about %@%@. Data saved beyond that is lost. The drive was given one volume of its real size; better not to use it for anything important."),
                          formatBytes(r.claimed), formatBytes(r.real),
                          r.wrapsAround ? L(" (data written further on came back as data from elsewhere on the drive)") : "")
        }
        return String(format: L("%d bad blocks found (of %d checked). The drive is failing: don't trust it with data."), r.badBlocks, r.blocksChecked)
    }
}
