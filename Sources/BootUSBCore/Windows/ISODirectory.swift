import Foundation

/// Finds a file in an ISO's ISO 9660 directory tree (ECMA-119) without mounting it: used to recognise Windows
/// installers (sources/install.wim or install.esd) and their size as soon as an image is chosen.
public enum ISODirectory {
    public struct Found: Equatable, Sendable {
        public var name: String; public var size: UInt64
        /// Where the file starts in the ISO (its first extent).
        public var offset: UInt64 = 0
    }

    /// The entry at `path` (case-insensitive, "/"-separated); sizes of multi-extent files are added up.
    public static func find(_ path: String, in url: URL) -> Found? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        func read(_ lba: UInt64, _ count: Int) -> Data? {
            try? fh.seek(toOffset: lba * 2048)
            return try? fh.read(upToCount: count)
        }
        guard let pvd = read(16, 2048), pvd.count == 2048, pvd[0] == 1, pvd.subdata(in: 1 ..< 6) == Data("CD001".utf8) else { return nil }
        // Root directory record at 156: extent at +2, length at +10.
        var lba = UInt64(pvd.le32(156 + 2)), length = UInt64(pvd.le32(156 + 10))
        let parts = path.split(separator: "/").map { $0.uppercased() }
        for (i, part) in parts.enumerated() {
            guard length > 0, length < 16 << 20, let dir = read(lba, Int(length)) else { return nil }
            var p = 0
            var hit: (lba: UInt64, size: UInt64, isDir: Bool, name: String)?
            while p < dir.count {
                let len = Int(dir[p])
                if len == 0 { p = (p / 2048 + 1) * 2048; continue }   // records never cross a sector
                guard p + 33 <= dir.count, p + len <= dir.count else { break }
                let flags = dir[p + 25], nameLen = Int(dir[p + 32])
                guard p + 33 + nameLen <= dir.count else { break }
                var name = String(decoding: dir.subdata(in: p + 33 ..< p + 33 + nameLen), as: UTF8.self).uppercased()
                if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
                if name.hasSuffix(".") { name.removeLast() }
                if name == part {
                    let size = UInt64(dir.le32(p + 10))
                    if let h = hit { hit = (h.lba, h.size + size, h.isDir, h.name) }   // next extent of the same file
                    else { hit = (UInt64(dir.le32(p + 2)), size, flags & 0x02 != 0, name) }
                } else if hit != nil { break }
                p += len
            }
            guard let h = hit else { return nil }
            if i == parts.count - 1 { return Found(name: h.name, size: h.size, offset: h.lba * 2048) }
            guard h.isDir else { return nil }
            lba = h.lba; length = h.size
        }
        return nil
    }

    /// For ISOs whose files are only in UDF (Microsoft's): mount read-only, hidden from Finder, look, detach.
    public static func windowsImageByMounting(_ url: URL, actions: DiskActions) -> ISOTree.File? {
        windowsImageAndEditionsByMounting(url, actions: actions)?.file
    }

    /// The same, also reading the editions while the ISO is mounted.
    public static func windowsImageAndEditionsByMounting(_ url: URL, actions: DiskActions)
        -> (file: ISOTree.File, editions: [WindowsEdition], ownAnswerFile: Bool)? {
        guard let m = try? actions.mountImage(url.path) else { return nil }
        defer { actions.detachImage(m.device) }
        guard let tree = try? ISOTree.scan(root: m.mountPoint), let file = tree.windowsImage else { return nil }
        let editions = (try? WimInfo.editions(URL(fileURLWithPath: m.mountPoint + "/" + file.path))) ?? []
        return (file, editions, WindowsSetup.existingAnswerFile(in: tree) != nil)
    }

    /// The names in the directory at `path` (upper case, without ";1"), or nil when it isn't there.
    public static func names(inDirectory path: String, in url: URL) -> [String]? {
        guard let dir = find(path, in: url), dir.size > 0, dir.size < 16 << 20,
              let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        try? fh.seek(toOffset: dir.offset)
        guard let data = try? fh.read(upToCount: Int(dir.size)) else { return nil }
        var names: [String] = [], p = 0
        while p < data.count {
            let len = Int(data[p])
            if len == 0 { p = (p / 2048 + 1) * 2048; continue }
            guard p + 33 <= data.count, p + len <= data.count else { break }
            let nameLen = Int(data[p + 32])
            guard p + 33 + nameLen <= data.count else { break }
            let raw = data.subdata(in: p + 33 ..< p + 33 + nameLen)
            if !(nameLen == 1 && (raw[raw.startIndex] == 0 || raw[raw.startIndex] == 1)) {   // skip "." and ".."
                var name = String(decoding: raw, as: UTF8.self).uppercased()
                if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
                if name.hasSuffix(".") { name.removeLast() }
                names.append(name)
            }
            p += len
        }
        return names
    }

    /// Whether the ISO's own (ISO 9660) file tree has UEFI start files: EFI/BOOT/BOOT*.EFI.
    public static func hasEFIBoot(in url: URL) -> Bool {
        (names(inDirectory: "EFI/BOOT", in: url) ?? []).contains { $0.hasPrefix("BOOT") && $0.hasSuffix(".EFI") }
    }

    /// The Windows installer image inside an ISO, if any.
    public static func windowsImage(in url: URL) -> Found? {
        find("sources/install.wim", in: url) ?? find("sources/install.esd", in: url)
    }
}
