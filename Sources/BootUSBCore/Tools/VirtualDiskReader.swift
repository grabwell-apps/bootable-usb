import Foundation

/// Reads Windows virtual hard disks as images (B-P1.7, B-P10.5: a drive saved as VHD or VHDX can be written back).
/// Written from Microsoft's published specifications (VHD Image Format Specification; MS-VHDX). Fixed and dynamic
/// disks are read; differencing disks (which need their parent) and VHDX files with an unreplayed log are refused.
public enum VirtualDiskReader {
    public enum Kind: String, Codable, Sendable { case vhdFixed, vhdDynamic, vhdx }

    public struct Layout: Sendable {
        public var kind: Kind
        public var virtualSize: UInt64
        /// Payload block size, and where each block lives in the file (nil = reads as zeros).
        var blockSize: UInt64
        var blocks: [UInt64?]
    }

    public enum Problem: Error, LocalizedError, Equatable {
        case differencing, needsLogReplay, damaged(String)
        public var errorDescription: String? {
            switch self {
            case .differencing: return L("This is a differencing virtual disk: it holds only changes to another disk, so it can't be written on its own.")
            case .needsLogReplay: return L("This virtual disk wasn't closed properly (it has unfinished changes). Open it once in Windows or Hyper-V, then try again.")
            case let .damaged(what): return String(format: L("This virtual disk is damaged (%@)."), what)
            }
        }
    }

    static func be(_ d: Data, _ at: Int, _ n: Int) -> UInt64 { (0 ..< n).reduce(0) { $0 << 8 | UInt64(d[d.startIndex + at + $1]) } }
    static func le(_ d: Data, _ at: Int, _ n: Int) -> UInt64 { (0 ..< n).reversed().reduce(0) { $0 << 8 | UInt64(d[d.startIndex + at + $1]) } }

    static func read(_ fd: Int32, _ offset: UInt64, _ count: Int) -> Data? {
        var d = Data(count: count)
        let n = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        return n == count ? d : nil
    }

    /// The disk's layout, or nil when the file isn't a virtual hard disk.
    public static func layout(_ url: URL) throws -> Layout? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 512 else { return nil }
        let fileSize = UInt64(st.st_size)
        if let sig = read(fd, 0, 8), sig == Data("vhdxfile".utf8) { return try vhdx(fd, fileSize) }
        guard let footer = read(fd, fileSize - 512, 512), footer.prefix(8) == Data("conectix".utf8) else { return nil }
        let current = be(footer, 48, 8)
        switch be(footer, 60, 4) {
        case 2:
            guard current <= fileSize - 512 else { throw Problem.damaged(L("shorter than its size")) }
            return Layout(kind: .vhdFixed, virtualSize: current, blockSize: max(1, current), blocks: [0])
        case 3:
            let headerAt = be(footer, 16, 8)
            guard let h = read(fd, headerAt, 1024), h.prefix(8) == Data("cxsparse".utf8) else { throw Problem.damaged(L("no dynamic header")) }
            let table = be(h, 16, 8), entries = Int(be(h, 28, 4)), blockSize = be(h, 32, 4)
            guard blockSize >= 512, blockSize % 512 == 0, entries > 0, UInt64(entries) * blockSize >= current,
                  let bat = read(fd, table, entries * 4) else { throw Problem.damaged(L("block table")) }
            let bitmap = ((blockSize / 512 + 7) / 8 + 511) / 512 * 512
            let blocks: [UInt64?] = (0 ..< entries).map { i in
                let sector = be(bat, i * 4, 4)
                return sector == 0xFFFF_FFFF ? nil : sector * 512 + bitmap
            }
            return Layout(kind: .vhdDynamic, virtualSize: current, blockSize: blockSize, blocks: blocks)
        case 4: throw Problem.differencing
        default: throw Problem.damaged(L("unknown disk type"))
        }
    }

    static func vhdx(_ fd: Int32, _ fileSize: UInt64) throws -> Layout {
        // The current header is the valid one with the higher sequence number; a log to replay means unsaved changes.
        var best: (seq: UInt64, data: Data)?
        for at: UInt64 in [64 * 1024, 128 * 1024] {
            guard var h = read(fd, at, 4096), h.prefix(4) == Data("head".utf8) else { continue }
            let sum = UInt32(le(h, 4, 4))
            h.replaceSubrange(4 ..< 8, with: Data(count: 4))
            guard VirtualDiskFormat.crc32c(h) == sum else { continue }
            let seq = le(h, 8, 8)
            if best == nil || seq > best!.seq { best = (seq, h) }
        }
        guard let header = best?.data else { throw Problem.damaged(L("no valid header")) }
        if header.subdata(in: 48 ..< 64) != Data(count: 16) { throw Problem.needsLogReplay }

        var region: Data?
        for at: UInt64 in [192 * 1024, 256 * 1024] {
            guard var r = read(fd, at, 65536), r.prefix(4) == Data("regi".utf8) else { continue }
            let sum = UInt32(le(r, 4, 4))
            r.replaceSubrange(4 ..< 8, with: Data(count: 4))
            if VirtualDiskFormat.crc32c(r) == sum { region = r; break }
        }
        guard let region else { throw Problem.damaged(L("no valid region table")) }
        let batID = VirtualDiskFormat.guid("2DC27766-F623-4200-9D64-115E9BFD4A08")
        let metaID = VirtualDiskFormat.guid("8B7CA206-4790-4B9A-B8FE-575F050F886E")
        var bat: (UInt64, UInt64)?, meta: (UInt64, UInt64)?
        for i in 0 ..< min(2047, Int(le(region, 8, 4))) {
            let e = 16 + i * 32
            let id = region.subdata(in: e ..< e + 16)
            let place = (le(region, e + 16, 8), le(region, e + 24, 4))
            if id == batID { bat = place } else if id == metaID { meta = place }
        }
        guard let bat, let meta, let m = read(fd, meta.0, Int(meta.1)), m.prefix(8) == Data("metadata".utf8) else {
            throw Problem.damaged(L("metadata"))
        }
        func item(_ guid: String) -> Data? {
            let id = VirtualDiskFormat.guid(guid)
            for i in 0 ..< min(2047, Int(le(m, 10, 2))) {
                let e = 32 + i * 32
                guard m.subdata(in: e ..< e + 16) == id else { continue }
                let off = Int(le(m, e + 16, 4)), len = Int(le(m, e + 20, 4))
                guard off + len <= m.count else { return nil }
                return m.subdata(in: off ..< off + len)
            }
            return nil
        }
        guard let params = item("CAA16737-FA36-4D43-B3B6-33F0AA44E76B"), params.count >= 8,
              let sizeItem = item("2FA54224-CD1B-4876-B211-5DBED83BF4B8"), sizeItem.count >= 8,
              let sectorItem = item("8141BF1D-A96F-4709-BA47-F233A8FAAB5F"), sectorItem.count >= 4 else {
            throw Problem.damaged(L("metadata"))
        }
        let blockSize = le(params, 0, 4), flags = le(params, 4, 4)
        if flags & 2 != 0 { throw Problem.differencing }
        let size = le(sizeItem, 0, 8), sector = le(sectorItem, 0, 4)
        guard blockSize >= 1 << 20, blockSize % (1 << 20) == 0, sector == 512 || sector == 4096 else { throw Problem.damaged(L("block size")) }
        let chunkRatio = (UInt64(1) << 23) * sector / blockSize
        let count = Int((size + blockSize - 1) / blockSize)
        let entries = count + (count == 0 ? 0 : (count - 1) / Int(chunkRatio))
        guard UInt64(entries) * 8 <= bat.1, let table = read(fd, bat.0, entries * 8) else { throw Problem.damaged(L("block table")) }
        var blocks: [UInt64?] = []
        for i in 0 ..< count {
            let e = le(table, (i + i / Int(chunkRatio)) * 8, 8)
            switch e & 7 {
            case 6:
                let at = (e >> 20) << 20
                guard at + blockSize <= fileSize + blockSize else { throw Problem.damaged(L("block outside the file")) }
                blocks.append(at)
            case 7: throw Problem.differencing
            default: blocks.append(nil)   // not present, undefined, zero or unmapped: reads as zeros
            }
        }
        return Layout(kind: .vhdx, virtualSize: size, blockSize: blockSize, blocks: blocks)
    }
}

/// Reads a virtual disk's contents in order, filling missing blocks with zeros.
final class VirtualDiskSource: ByteSource {
    let fd: Int32
    let layout: VirtualDiskReader.Layout
    var position: UInt64 = 0
    private(set) var fileBytesRead: UInt64 = 0

    init(_ url: URL, layout: VirtualDiskReader.Layout) throws {
        fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ImageError.cannotOpen(String(cString: strerror(errno))) }
        self.layout = layout
    }
    deinit { Darwin.close(fd) }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard position < layout.virtualSize, let base = buffer.baseAddress else { return 0 }
        let block = Int(position / layout.blockSize), inBlock = position % layout.blockSize
        let n = Int(min(UInt64(buffer.count), layout.blockSize - inBlock, layout.virtualSize - position))
        if block < layout.blocks.count, let at = layout.blocks[block] {
            var got = 0
            while got < n {
                let r = pread(fd, base + got, n - got, off_t(at + inBlock) + off_t(got))
                if r < 0 { if errno == EINTR { continue }; throw ImageError.unreadable(String(cString: strerror(errno))) }
                if r == 0 { memset(base + got, 0, n - got); break }   // a fixed VHDX may end before its last block's padding
                got += r
            }
        } else {
            memset(base, 0, n)
        }
        position += UInt64(n)
        fileBytesRead = position
        return n
    }
}
