import Foundation

/// Apple disk images (.dmg) are converted to a raw image before writing (B-P1.8), with `hdiutil convert`. It reads
/// the image file only; no disk is attached.
public final class ImageConverter: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    public init() {}

    /// Leftover conversions older than an hour are removed at the next write.
    public static func cleanUp(_ folder: URL, olderThan age: TimeInterval = 3600, now: Date = Date()) {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            if now.timeIntervalSince(date) > age { try? fm.removeItem(at: url) }
        }
    }

    /// Reads hdiutil's machine-readable progress ("PERCENT:12.5"); -1 means "working, no figure yet".
    public static func percent(fromLine line: String) -> Double? {
        guard line.hasPrefix("PERCENT:"), let v = Double(line.dropFirst(8).trimmingCharacters(in: .whitespaces)) else { return nil }
        return v < 0 ? nil : v / 100
    }

    /// Converts `dmg` to a raw image in `folder` and returns its path.
    public func convert(_ dmg: URL, into folder: URL, progress: @escaping (Double) -> Void) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let out = folder.appendingPathComponent(UUID().uuidString + ".cdr")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["convert", dmg.path, "-format", "UDTO", "-puppetstrings", "-o", out.path]
        let pipe = Pipe(), err = Pipe()
        p.standardOutput = pipe
        p.standardError = err
        var buffer = ""
        pipe.fileHandleForReading.readabilityHandler = { h in
            buffer += String(decoding: h.availableData, as: UTF8.self)
            while let nl = buffer.firstIndex(of: "\n") {
                let line = String(buffer[..<nl]); buffer.removeSubrange(...nl)
                if let v = Self.percent(fromLine: line) { progress(v) }
            }
        }
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        process = p
        lock.unlock()
        try p.run()
        p.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        let wasCancelled: Bool = { lock.lock(); defer { lock.unlock() }; return cancelled }()
        if wasCancelled { try? FileManager.default.removeItem(at: out); throw CancellationError() }
        guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: out.path) else {
            try? FileManager.default.removeItem(at: out)
            let why = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ImageError.unreadable(why.isEmpty ? "hdiutil convert" : why)
        }
        return out
    }

    public func cancel() {
        lock.lock(); cancelled = true; let p = process; lock.unlock()
        p?.terminate()
    }
}
