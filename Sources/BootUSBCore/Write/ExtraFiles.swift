import Foundation

/// Extra files for file-copy and Windows drives (B-P1.16): a zip whose content is copied on top of the ISO's files
/// (drivers, an answer file, tools). Unpacked into the job folder and checked before any drive is erased.
public enum ExtraFiles {
    public enum Problem: Error, LocalizedError, Equatable {
        case unreadable(String), unsafeName(String), empty, tooBig(String, UInt64), noSpace(UInt64), unpackFailed(String)
        public var errorDescription: String? {
            switch self {
            case let .unreadable(why): return String(format: L("The extra-files zip can't be read: %@"), why)
            case let .unsafeName(n): return String(format: L("The extra-files zip holds a path that leaves its folder (%@)."), n)
            case .empty: return L("The extra-files zip holds no files.")
            case let .tooBig(n, s): return String(format: L("%@ in the extra-files zip is %@, too big for FAT32 (4 GB at most)."), n, formatBytes(s))
            case let .noSpace(n): return String(format: L("Not enough free space on this Mac to unpack the extra files (%@ needed)."), formatBytes(n))
            case let .unpackFailed(why): return String(format: L("The extra-files zip couldn't be unpacked: %@"), why)
            }
        }
    }

    /// Names that would land outside the drive's root, or are absolute.
    public static func unsafe(_ name: String) -> Bool {
        name.hasPrefix("/") || name.hasPrefix("\\") || name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains("..")
    }

    /// Checks the zip's directory, unpacks it with the system's ditto into `folder`, and scans the result.
    public static func prepare(zip: URL, into folder: URL) throws -> ISOTree {
        let entries: [ZipReader.Entry]
        do { entries = try ZipReader.entries(in: zip) } catch { throw Problem.unreadable(error.localizedDescription) }
        if let bad = entries.first(where: { unsafe($0.name) }) { throw Problem.unsafeName(bad.name) }
        let files = entries.filter { !$0.name.hasSuffix("/") && !$0.name.hasPrefix("__MACOSX/") }
        guard !files.isEmpty else { throw Problem.empty }
        if let big = files.first(where: { $0.uncompressedSize > ISOTree.fat32Limit }) { throw Problem.tooBig(big.name, big.uncompressedSize) }
        let total = files.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
        let parent = folder.deletingLastPathComponent()
        if let free = (try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
           free < Int64(total + (64 << 20)) { throw Problem.noSpace(total) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", "--norsrc", "--noextattr", "--noqtn", zip.path, folder.path]
        let err = Pipe(); p.standardError = err; p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { throw Problem.unpackFailed(error.localizedDescription) }
        let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Problem.unpackFailed(msg.trimmingCharacters(in: .whitespacesAndNewlines)) }
        // Mac leftovers that don't belong on a PC drive.
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("__MACOSX"))
        let tree = try ISOTree.scan(root: folder.path)
        var cleaned = tree
        cleaned.files = tree.files.filter { ($0.path as NSString).lastPathComponent != ".DS_Store" }
        cleaned.totalBytes = cleaned.files.reduce(0) { $0 + $1.size }
        if let big = cleaned.tooBigForFAT32.first { throw Problem.tooBig(big.path, big.size) }
        guard !cleaned.files.isEmpty else { throw Problem.empty }
        return cleaned
    }
}
