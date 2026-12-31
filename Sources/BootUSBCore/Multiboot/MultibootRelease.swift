import CryptoKit
import Foundation

/// The multi-boot release (D5 = 2): Ventoy's official Windows zip, downloaded at run time from its GitHub release,
/// checked against the release's own sha256.txt, then only four files are taken out of it. The app
/// contains none of it; the files live in the user's cache folder.
public enum MultibootRelease {
    public static let project = "Ventoy"
    public static let homePage = URL(string: "https://www.ventoy.net")!
    public static let releasesPage = URL(string: "https://github.com/ventoy/Ventoy/releases")!
    public static let latestAPI = URL(string: "https://api.github.com/repos/ventoy/Ventoy/releases/latest")!
    public static let licence = "GPL-3.0-or-later"

    public static func zipName(_ version: String) -> String { "ventoy-\(version)-windows.zip" }
    public static func downloadURL(_ version: String, file: String) -> URL {
        URL(string: "https://github.com/ventoy/Ventoy/releases/download/v\(version)/\(file)")!
    }

    /// The four files a stick needs, by the name they get in the prepared folder.
    public static let files = ["boot.img", "core.img", "ventoy.disk.img", "version"]

    public enum Problem: Error, Equatable, LocalizedError {
        case checksumMissing(String), checksumMismatch(expected: String, got: String), fileMissing(String), badFile(String), changed(String)
        public var errorDescription: String? {
            switch self {
            case let .checksumMissing(f): return String(format: L("The release's checksum list has no line for %@."), f)
            case let .checksumMismatch(e, g):
                return String(format: L("The download doesn't match the release's checksum (expected %@…, got %@…). It was not used."), String(e.prefix(12)), String(g.prefix(12)))
            case let .fileMissing(f): return String(format: L("The release zip has no %@."), f)
            case let .badFile(f): return String(format: L("%@ in the release isn't what a multi-boot drive needs."), f)
            case let .changed(f): return String(format: L("The prepared file %@ changed after it was checked. Download the release again."), f)
            }
        }
    }

    /// `<64 hex>  <file name>` lines.
    public static func checksums(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[0].count == 64, parts[0].allSatisfy(\.isHexDigit) else { continue }
            out[String(parts.last!).trimmingCharacters(in: CharacterSet(charactersIn: "*"))] = parts[0].lowercased()
        }
        return out
    }

    public static func sha256(_ url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var h = SHA256()
        while let d = try fh.read(upToCount: 4 << 20), !d.isEmpty { h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    /// Checks the zip against the checksum list (and the GitHub digest when known).
    public static func verify(zip: URL, checksumList: String, githubDigest: String? = nil) throws -> String {
        let name = zip.lastPathComponent
        guard let expected = checksums(checksumList)[name] else { throw Problem.checksumMissing(name) }
        let got = try sha256(zip)
        guard got == expected else { throw Problem.checksumMismatch(expected: expected, got: got) }
        if let g = githubDigest?.lowercased().replacingOccurrences(of: "sha256:", with: ""), !g.isEmpty, g != got {
            throw Problem.checksumMismatch(expected: g, got: got)
        }
        return got
    }

    /// A prepared release: the four files unpacked into `folder`, with their SHA-256 for the writer to re-check.
    public struct Prepared: Codable, Equatable, Sendable {
        public var folder: String
        public var version: String
        public var zipSHA256: String
        public var hashes: [String: String]
        public init(folder: String, version: String, zipSHA256: String, hashes: [String: String]) {
            self.folder = folder; self.version = version; self.zipSHA256 = zipSHA256; self.hashes = hashes
        }
    }

    /// Takes the four files out of the verified zip, unpacks the xz ones and checks their sizes.
    public static func prepare(zip: URL, zipSHA256: String, into folder: URL) throws -> Prepared {
        let entries = try ZipReader.entries(in: zip)
        func entry(_ suffix: String) throws -> Data {
            guard let e = entries.first(where: { $0.name.hasSuffix(suffix) && !$0.name.hasSuffix("/") }) else { throw Problem.fileMissing(suffix) }
            return try readAll(try ZipReader.open(zip, entry: e))
        }
        let boot = try entry("/boot/boot.img")
        let core = try readAll(XzSource(DataSource(try entry("/boot/core.img.xz"))))
        let disk = try readAll(XzSource(DataSource(try entry("/ventoy/ventoy.disk.img.xz"))))
        let version = String(decoding: try entry("/ventoy/version"), as: UTF8.self)
            .split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        guard boot.count == 512, boot[510] == 0x55, boot[511] == 0xAA else { throw Problem.badFile("boot.img") }
        guard core.count >= MultibootBootArea.coreSectors * 512 - 512, core.count <= MultibootBootArea.coreSectors * 512 else { throw Problem.badFile("core.img") }
        guard disk.count == Int(MultibootLayout.bootSectors * 512), (try? FATImage(disk)) != nil else { throw Problem.badFile("ventoy.disk.img") }
        guard !version.isEmpty, version.allSatisfy({ $0.isNumber || $0 == "." }) else { throw Problem.badFile("version") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var hashes: [String: String] = [:]
        for (name, data) in [("boot.img", boot), ("core.img", core), ("ventoy.disk.img", disk), ("version", Data(version.utf8))] {
            try data.write(to: folder.appendingPathComponent(name), options: .atomic)
            hashes[name] = hex(data)
        }
        let p = Prepared(folder: folder.path, version: version, zipSHA256: zipSHA256, hashes: hashes)
        try JSONEncoder().encode(p).write(to: folder.appendingPathComponent("prepared.json"), options: .atomic)
        return p
    }

    /// A prepared release in a folder, if there is one.
    public static func load(_ folder: URL) -> Prepared? {
        (try? Data(contentsOf: folder.appendingPathComponent("prepared.json"))).flatMap { try? JSONDecoder().decode(Prepared.self, from: $0) }
    }

    /// The writer's check before using a prepared folder: every file still has the hash the app recorded.
    public static func load(_ p: Prepared) throws -> (boot: Data, core: Data, disk: Data, version: String) {
        var d: [String: Data] = [:]
        for name in files {
            let data = try Data(contentsOf: URL(fileURLWithPath: p.folder).appendingPathComponent(name))
            guard hex(data) == p.hashes[name] else { throw Problem.changed(name) }
            d[name] = data
        }
        return (d["boot.img"]!, d["core.img"]!, d["ventoy.disk.img"]!, p.version)
    }

    static func readAll(_ src: ByteSource) throws -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = try buf.withUnsafeMutableBytes { try src.read(into: $0) }
            if n == 0 { break }
            out.append(contentsOf: buf[0 ..< n])
            if out.count > 256 << 20 { throw Problem.badFile("size") }
        }
        return out
    }
}

/// Bytes in memory as a source (for xz inside a zip).
final class DataSource: ByteSource {
    let data: Data
    var position = 0
    init(_ data: Data) { self.data = data }
    var fileBytesRead: UInt64 { UInt64(position) }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = min(buffer.count, data.count - position)
        guard n > 0 else { return 0 }
        data.withUnsafeBytes { src in _ = memcpy(buffer.baseAddress!, src.baseAddress! + position, n) }
        position += n
        return n
    }
}
