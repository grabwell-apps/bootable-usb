import CryptoKit
import Foundation

/// One drive (or, in tests, a file) to write. `capacity` comes from the drive description the writer re-read.
public struct WriteTarget: Codable, Equatable, Sendable {
    public var id: String          // bsd name ("disk6"), or a file name in tests
    public var path: String        // "/dev/rdisk6"
    public var capacity: UInt64
    public var name: String
    public init(id: String, path: String, capacity: UInt64, name: String) {
        self.id = id; self.path = path; self.capacity = capacity; self.name = name
    }
}

public enum WritePhase: String, Codable, Sendable {
    case preparing, converting, unmounting, erasing, writing, copying, flushing, verifying, ejecting, finished
    public var label: String {
        switch self {
        case .preparing: return L("Preparing…")
        case .converting: return L("Converting the image…")
        case .unmounting: return L("Unmounting…")
        case .erasing: return L("Erasing…")
        case .copying: return L("Copying files…")
        case .writing: return L("Writing…")
        case .flushing: return L("Finishing writing…")
        case .verifying: return L("Verifying…")
        case .ejecting: return L("Ejecting…")
        case .finished: return L("Finished")
        }
    }
}

public enum TargetState: String, Codable, Sendable { case waiting, writing, verifying, succeeded, failed, cancelled }

/// What happened to one drive.
public struct TargetOutcome: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var state: TargetState
    /// true verified, false mismatch, nil not verified (skipped, cancelled or failed earlier).
    public var verified: Bool?
    public var message: String?
    public init(id: String, name: String, state: TargetState = .waiting, verified: Bool? = nil, message: String? = nil) {
        self.id = id; self.name = name; self.state = state; self.verified = verified; self.message = message
    }
}

public struct WriteProgress: Codable, Equatable, Sendable {
    public var phase: WritePhase
    public var bytesDone: UInt64
    /// Image size when known; otherwise progress follows how far through the (compressed) file the reader is.
    public var bytesTotal: UInt64?
    public var fraction: Double
    public var bytesPerSecond: Double
    public var secondsLeft: Double?
    /// File-copy mode: the file being copied.
    public var currentFile: String?
    public init(phase: WritePhase, bytesDone: UInt64 = 0, bytesTotal: UInt64? = nil, fraction: Double = 0,
                bytesPerSecond: Double = 0, secondsLeft: Double? = nil, currentFile: String? = nil) {
        self.phase = phase; self.bytesDone = bytesDone; self.bytesTotal = bytesTotal; self.fraction = fraction
        self.bytesPerSecond = bytesPerSecond; self.secondsLeft = secondsLeft; self.currentFile = currentFile
    }
}

public struct WriteResult: Codable, Equatable, Sendable {
    public var cancelled: Bool
    public var verifySkipped: Bool
    public var imageBytes: UInt64
    public var outcomes: [TargetOutcome]
    /// A problem with the image itself (every drive failed because of it).
    public var sourceError: String?
    public init(cancelled: Bool, verifySkipped: Bool, imageBytes: UInt64, outcomes: [TargetOutcome], sourceError: String?) {
        self.cancelled = cancelled; self.verifySkipped = verifySkipped; self.imageBytes = imageBytes
        self.outcomes = outcomes; self.sourceError = sourceError
    }
    public var succeeded: [TargetOutcome] { outcomes.filter { $0.state == .succeeded } }
    public var failed: [TargetOutcome] { outcomes.filter { $0.state == .failed } }
}

/// Cancel and skip-verify switches, set from another thread (the app's cancel file, or a test).
public final class WriteControl: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false, _skipVerify = false
    public init() {}
    public var cancelled: Bool { get { lock.lock(); defer { lock.unlock() }; return _cancelled } set { lock.lock(); _cancelled = newValue; lock.unlock() } }
    public var skipVerify: Bool { get { lock.lock(); defer { lock.unlock() }; return _skipVerify } set { lock.lock(); _skipVerify = newValue; lock.unlock() } }
    /// Polled between blocks: lets the writer look at its cancel file.
    public var poll: (() -> Void)?
}

/// Writes one image stream to one or more targets at once (one read feeds every drive), then reads each back and
/// compares. A drive that fails or is unplugged drops out; the others carry on (B-P2.13).
public final class RawWriteEngine {
    let source: ByteSource
    let imageSize: UInt64?
    let fileSize: UInt64
    let targets: [WriteTarget]
    let verify: Bool
    let chunk: Int
    /// Progress is reported at most this often (seconds).
    public var progressInterval: Double = 0.5
    /// Zero the drive's last MiB when the image ends well before it, so an old backup partition table there can't
    /// survive and confuse a computer or macOS.
    public var clearTail = true
    static let tailBytes: UInt64 = 1 << 20

    public init(source: ByteSource, imageSize: UInt64?, fileSize: UInt64, targets: [WriteTarget], verify: Bool,
                chunk: Int = 4 << 20) {
        self.source = source; self.imageSize = imageSize; self.fileSize = fileSize; self.targets = targets
        self.verify = verify; self.chunk = chunk
    }

    final class Open {
        let target: WriteTarget
        var fd: Int32 = -1
        var blockSize = 1
        var outcome: TargetOutcome
        init(_ t: WriteTarget) { target = t; outcome = TargetOutcome(id: t.id, name: t.name) }
        var live: Bool { outcome.state == .writing || outcome.state == .verifying }
        func fail(_ message: String) { outcome.state = .failed; outcome.message = message }
    }

    static func errorText(_ code: Int32) -> String {
        switch code {
        case ENXIO, ENODEV, ENOENT: return L("The drive was removed or stopped responding.")
        case EROFS, EACCES, EPERM: return L("The drive is write-protected or access was refused.")
        case ENOSPC: return L("The drive is full: the image is larger than the drive.")
        default: return String(cString: strerror(code))
        }
    }

    static func alignedBuffer(_ size: Int) -> UnsafeMutableRawPointer {
        var p: UnsafeMutableRawPointer?
        posix_memalign(&p, 4096, size)
        return p!
    }

    public func run(control: WriteControl = WriteControl(),
                    progress: @escaping (WriteProgress, [TargetOutcome]) -> Void = { _, _ in }) -> WriteResult {
        let opens = targets.map(Open.init)
        var sourceError: String?
        var digests: [SHA256.Digest] = []
        var written: UInt64 = 0

        // Open every drive. A drive that can't be opened fails alone.
        for o in opens {
            o.fd = Darwin.open(o.target.path, O_RDWR)
            if o.fd < 0 { o.fail(Self.errorText(errno)); continue }
            _ = fcntl(o.fd, F_NOCACHE, 1)   // read back from the drive, not from memory
            var bs: UInt32 = 0
            if ioctl(o.fd, 0x4004_6418 /* DKIOCGETBLOCKSIZE */, &bs) == 0, bs > 0 { o.blockSize = Int(bs) }
            if let size = imageSize, size > o.target.capacity {
                o.fail(String(format: L("The image (%@) is larger than this drive (%@)."), formatBytes(size), formatBytes(o.target.capacity)))
                continue
            }
            o.outcome.state = .writing
        }
        defer { for o in opens where o.fd >= 0 { Darwin.close(o.fd) } }

        let started = Date()
        var lastReport = Date.distantPast
        var meter = SpeedMeter()
        func report(_ phase: WritePhase, _ done: UInt64, force: Bool = false) {
            let now = Date()
            guard force || now.timeIntervalSince(lastReport) >= progressInterval else { return }
            lastReport = now
            let speed = meter.add(done, at: now.timeIntervalSince(started))
            var fraction: Double
            var left: Double?
            if let total = imageSize, total > 0 {
                fraction = Double(done) / Double(total)
                if speed > 0 { left = Double(total - min(done, total)) / speed }
            } else {
                fraction = fileSize > 0 ? Double(source.fileBytesRead) / Double(fileSize) : 0
            }
            progress(WriteProgress(phase: phase, bytesDone: done, bytesTotal: imageSize, fraction: min(1, fraction),
                                   bytesPerSecond: speed, secondsLeft: left), opens.map(\.outcome))
        }

        // Two buffers: the next block is read while the last one is being written.
        let bufA = Self.alignedBuffer(chunk), bufB = Self.alignedBuffer(chunk)
        defer { free(bufA); free(bufB) }
        var current = bufA, next = bufB
        let writers = DispatchQueue(label: "writers", attributes: .concurrent)
        let group = DispatchGroup()
        let maxBlock = opens.map(\.blockSize).max() ?? 1

        func fill(_ buf: UnsafeMutableRawPointer) throws -> Int {
            var got = 0
            while got < chunk {
                let n = try source.read(into: UnsafeMutableRawBufferPointer(start: buf + got, count: chunk - got))
                if n == 0 { break }
                got += n
            }
            return got
        }

        report(.writing, 0, force: true)
        var length: Int
        do { length = try fill(current) } catch { sourceError = error.localizedDescription; length = 0 }
        while length > 0, sourceError == nil, opens.contains(where: \.live) {
            control.poll?()
            if control.cancelled { break }
            // Drives need whole sectors: the last block is padded with zeros (only the image bytes are compared).
            var padded = length
            if length % maxBlock != 0 {
                padded = (length + maxBlock - 1) / maxBlock * maxBlock
                memset(current + length, 0, padded - length)
            }
            digests.append(SHA256.hash(data: UnsafeRawBufferPointer(start: current, count: length)))
            let offset = written
            let buf = current
            for o in opens where o.live {
                if offset + UInt64(length) > o.target.capacity {
                    o.fail(String(format: L("The image is larger than this drive (%@)."), formatBytes(o.target.capacity)))
                    continue
                }
                group.enter()
                writers.async {
                    defer { group.leave() }
                    var done = 0
                    while done < padded {
                        let n = pwrite(o.fd, buf + done, padded - done, off_t(offset) + off_t(done))
                        if n < 0 {
                            if errno == EINTR { continue }
                            o.fail(Self.errorText(errno)); return
                        }
                        if n == 0 { o.fail(Self.errorText(ENOSPC)); return }
                        done += n
                    }
                }
            }
            // Read ahead while the drives write.
            var nextLength = 0
            do { nextLength = try fill(next) } catch { sourceError = error.localizedDescription }
            group.wait()
            written += UInt64(length)
            report(.writing, written)
            swap(&current, &next)
            length = nextLength
        }

        if let sourceError {
            for o in opens where o.live { o.fail(sourceError) }
        }
        if control.cancelled {
            for o in opens where o.live {
                o.outcome.state = .cancelled
                o.outcome.message = L("Cancelled. The drive is incomplete and won't start a computer: write it again or erase it.")
            }
            report(.writing, written, force: true)
            return WriteResult(cancelled: true, verifySkipped: false, imageBytes: written, outcomes: opens.map(\.outcome),
                               sourceError: sourceError)
        }
        if let size = imageSize, sourceError == nil, written != size {
            let msg = String(format: L("The image ended after %@ instead of %@: it is incomplete."), formatBytes(written), formatBytes(size))
            for o in opens where o.live { o.fail(msg) }
        }

        if clearTail, written > 0 {
            for o in opens where o.live && o.target.capacity >= written + 2 * Self.tailBytes {
                let blk = UInt64(max(o.blockSize, 512))
                let start = (o.target.capacity - Self.tailBytes) / blk * blk
                let len = Int(o.target.capacity - start)
                let zeros = Self.alignedBuffer(len)
                memset(zeros, 0, len)
                if pwrite(o.fd, zeros, len, off_t(start)) != len { o.fail(Self.errorText(errno)) }
                free(zeros)
            }
        }

        // Make sure everything has reached the drive before reading it back.
        report(.flushing, written, force: true)
        for o in opens where o.live {
            if fsync(o.fd) != 0, errno != ENOTSUP, errno != ENOTTY { o.fail(Self.errorText(errno)) }
            _ = fcntl(o.fd, F_FULLFSYNC)
        }

        var skipped = false
        if verify, written > 0, opens.contains(where: \.live) {
            for o in opens where o.live { o.outcome.state = .verifying }
            meter = SpeedMeter()
            let verifyStart = Date()
            let lock = NSLock()
            var verifiedBytes = [String: UInt64]()
            let liveOnes = opens.filter(\.live)
            let reporter = DispatchQueue(label: "verify-report")
            var lastVerifyReport = Date.distantPast
            DispatchQueue.concurrentPerform(iterations: liveOnes.count) { i in
                let o = liveOnes[i]
                let buf = Self.alignedBuffer(chunk)
                defer { free(buf) }
                var offset: UInt64 = 0
                for (k, digest) in digests.enumerated() {
                    control.poll?()
                    if control.skipVerify || control.cancelled { return }
                    let length = Int(min(UInt64(chunk), written - offset))
                    let padded = (length + o.blockSize - 1) / o.blockSize * o.blockSize
                    var got = 0
                    while got < padded {
                        let n = pread(o.fd, buf + got, padded - got, off_t(offset) + off_t(got))
                        if n < 0 { if errno == EINTR { continue }; lock.lock(); o.fail(Self.errorText(errno)); lock.unlock(); return }
                        if n == 0 { break }
                        got += n
                    }
                    if got < length || SHA256.hash(data: UnsafeRawBufferPointer(start: buf, count: length)) != digest {
                        lock.lock()
                        o.fail(String(format: L("Verification failed: the drive gave back different data near %@. The drive may be faulty or fake."),
                                      formatBytes(offset)))
                        o.outcome.verified = false
                        lock.unlock()
                        return
                    }
                    offset += UInt64(length)
                    _ = k
                    lock.lock(); verifiedBytes[o.target.id] = offset; lock.unlock()
                    reporter.sync {
                        let now = Date()
                        guard now.timeIntervalSince(lastVerifyReport) >= progressInterval else { return }
                        lastVerifyReport = now
                        lock.lock()
                        let done = verifiedBytes.values.min() ?? 0
                        let outcomes = opens.map(\.outcome)
                        lock.unlock()
                        let speed = meter.add(done, at: now.timeIntervalSince(verifyStart))
                        progress(WriteProgress(phase: .verifying, bytesDone: done, bytesTotal: written,
                                               fraction: Double(done) / Double(written), bytesPerSecond: speed,
                                               secondsLeft: speed > 0 ? Double(written - done) / speed : nil), outcomes)
                    }
                }
                lock.lock(); o.outcome.verified = true; lock.unlock()
            }
            if control.cancelled {
                for o in opens where o.live {
                    o.outcome.state = .cancelled
                    o.outcome.message = L("Verification was cancelled; the drive was fully written but not checked.")
                }
                return WriteResult(cancelled: true, verifySkipped: false, imageBytes: written, outcomes: opens.map(\.outcome),
                                   sourceError: sourceError)
            }
            if control.skipVerify {
                skipped = true
                for o in opens where o.live && o.outcome.verified != true { o.outcome.verified = nil }
            }
        } else if !verify {
            skipped = true
        }
        for o in opens where o.live { o.outcome.state = .succeeded }
        report(.finished, written, force: true)
        return WriteResult(cancelled: false, verifySkipped: skipped, imageBytes: written, outcomes: opens.map(\.outcome),
                           sourceError: sourceError)
    }
}

/// Speed over the last few seconds, so a slow start or a cache burst doesn't distort the estimate.
struct SpeedMeter {
    var samples: [(t: Double, bytes: UInt64)] = []
    mutating func add(_ bytes: UInt64, at t: Double) -> Double {
        samples.append((t, bytes))
        while samples.count > 2, t - samples[0].t > 5 { samples.removeFirst() }
        guard let first = samples.first, t - first.t > 0.05 else { return 0 }
        return Double(bytes - min(bytes, first.bytes)) / (t - first.t)
    }
}
