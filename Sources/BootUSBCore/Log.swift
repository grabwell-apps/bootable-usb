import Foundation

/// One line in the log window: time, kind and text (B-P12.8).
public struct LogEntry: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable { case info, start, success, warning, failure, skipped }
    public let id: Int
    public let time: Date
    public let kind: Kind
    public let text: String
}

/// The session log: kept in memory for the log window and appended to a plain-text file in the app's logs folder
/// (so a bug report can include it). Never holds passwords or file contents.
public final class SessionLog {
    public private(set) var entries: [LogEntry] = []
    public var onAppend: ((LogEntry) -> Void)?
    let file: URL?
    private var next = 0
    private let lock = NSLock()

    /// `file` nil keeps the log in memory only (self-tests).
    public init(file: URL?) {
        self.file = file
        if let file { try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
    }

    public static var defaultFile: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/\(AppInfo.bundleID)/session.log")
    }

    public func add(_ kind: LogEntry.Kind, _ text: String) {
        lock.lock()
        let e = LogEntry(id: next, time: Date(), kind: kind, text: text)
        next += 1
        entries.append(e)
        lock.unlock()
        if let file, let data = (Self.line(e) + "\n").data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: file) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: file)
            }
        }
        onAppend?(e)
    }

    public static func line(_ e: LogEntry) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return "\(f.string(from: e.time)) [\(e.kind.rawValue)] \(e.text)"
    }

    public var text: String { entries.map(Self.line).joined(separator: "\n") }

    public func clear() { lock.lock(); entries.removeAll(); lock.unlock() }
}
