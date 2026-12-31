import CryptoKit
import Foundation

/// Checksums of the image file as it is on disk (what download pages publish), in one read (B-P9.4).
public struct ImageChecksums: Equatable, Sendable {
    public var md5: String
    public var sha1: String
    public var sha256: String
    public var sha512: String

    public var all: [(name: String, value: String)] {
        [("MD5", md5), ("SHA-1", sha1), ("SHA-256", sha256), ("SHA-512", sha512)]
    }

    static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }

    /// Reads the file once. `progress` gets 0…1; `cancelled` is polled between blocks.
    public static func compute(_ url: URL, progress: (Double) -> Void = { _ in },
                               cancelled: () -> Bool = { false }) throws -> ImageChecksums {
        let fh: FileHandle
        do { fh = try FileHandle(forReadingFrom: url) } catch { throw ImageError.cannotOpen(error.localizedDescription) }
        defer { try? fh.close() }
        let size = Double((try? fh.seekToEnd()) ?? 0)
        try fh.seek(toOffset: 0)
        var m = Insecure.MD5(), s1 = Insecure.SHA1(), s256 = SHA256(), s512 = SHA512()
        var done = 0.0
        while true {
            if cancelled() { throw CancellationError() }
            guard let data = try fh.read(upToCount: 4 << 20), !data.isEmpty else { break }
            m.update(data: data); s1.update(data: data); s256.update(data: data); s512.update(data: data)
            done += Double(data.count)
            progress(size > 0 ? done / size : 1)
        }
        return ImageChecksums(md5: hex(m.finalize()), sha1: hex(s1.finalize()), sha256: hex(s256.finalize()), sha512: hex(s512.finalize()))
    }

    /// Compares a pasted checksum (any case, spaces allowed, or a "hash  file name" line from a checksum file).
    /// Returns the matching algorithm's name, or nil.
    public func match(_ pasted: String) -> String? {
        let candidates = pasted.lowercased().split(whereSeparator: { " \t\n*():=".contains($0) })
            .map(String.init).filter { $0.count >= 32 && $0.allSatisfy(\.isHexDigit) }
        for c in candidates { if let hit = all.first(where: { $0.value == c }) { return hit.name } }
        return nil
    }

    /// True when the pasted text holds something that looks like a checksum at all.
    public static func looksLikeChecksum(_ pasted: String) -> Bool {
        pasted.lowercased().split(whereSeparator: { " \t\n*():=".contains($0) })
            .contains { $0.count >= 32 && $0.allSatisfy(\.isHexDigit) }
    }
}

/// Splits a message that ends with a long hexadecimal checksum, so the window can show the checksum on its own line.
public enum HashText {
    /// The message without the checksum (trailing spaces trimmed), and the checksum (32 to 128 hex digits) if any.
    public static func split(_ message: String) -> (text: String, hash: String?) {
        guard let r = message.range(of: "[0-9A-Fa-f]{32,128}", options: .regularExpression, range: nil, locale: nil),
              message[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))).isEmpty
        else { return (message, nil) }
        return (String(message[..<r.lowerBound]).trimmingCharacters(in: .whitespaces), String(message[r]))
    }
}
