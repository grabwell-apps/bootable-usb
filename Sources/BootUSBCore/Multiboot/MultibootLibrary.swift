import CryptoKit
import Foundation

/// Recognising a multi-boot drive from what macOS reports (no administrator rights).
public enum MultibootInspect {
    /// The layout from `diskutil info` of the drive's first two partitions, or nil.
    public static func layout(_ bsdName: String, system: DiskSystem) -> MultibootDrive? {
        guard let whole = try? system.info(bsdName), let p1 = try? system.info(bsdName + "s1"), let p2 = try? system.info(bsdName + "s2") else { return nil }
        func num(_ d: [String: Any], _ k: String) -> UInt64 { (d[k] as? NSNumber)?.uint64Value ?? 0 }
        let o1 = num(p1, "PartitionMapPartitionOffset"), s1 = num(p1, "Size"), o2 = num(p2, "PartitionMapPartitionOffset"), s2 = num(p2, "Size")
        guard o1 == MultibootLayout.dataStart * 512, o2 == o1 + s1, s2 == MultibootLayout.bootSectors * 512 else { return nil }
        let gpt = (whole["Content"] as? String) == "GUID_partition_scheme"
        if gpt && (p2["MediaName"] as? String) != "VTOYEFI" && (p2["IORegistryEntryName"] as? String) != "VTOYEFI" { return nil }
        return MultibootDrive(style: gpt ? .gpt : .mbr, dataStart: o1 / 512, dataSectors: s1 / 512, bootStart: o2 / 512)
    }

    /// Version and Secure Boot from the boot partition, mounted read-only at `mountPoint`.
    public static func readBootFiles(_ mountPoint: String) -> (version: String?, secureBoot: Bool) {
        let cfg = (try? String(contentsOfFile: mountPoint + "/grub/grub.cfg", encoding: .utf8)).flatMap(MultibootFiles.version(inGrubConfig:))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: mountPoint + "/EFI/BOOT")) ?? []
        return (cfg, names.contains { $0.lowercased() == "grubx64_real.efi" })
    }
}

/// The images on a multi-boot drive's data partition, and copying more onto it (B-P7.2, B-P7.7, B-P7.34).
public enum MultibootLibrary {
    /// File types the boot menu lists.
    public static let imageTypes: Set<String> = ["iso", "wim", "img", "vhd", "vhdx", "efi", "vtoy"]

    public struct Item: Identifiable, Equatable, Sendable {
        public var id: String { path }
        /// Relative to the data partition.
        public var path: String
        public var size: UInt64
        public var hasChecksumFile: Bool
        /// Marked to boot without patches (ventoy.dat inside, or "VENTOY COMPATIBLE" in the volume descriptor).
        public var compatible: Bool
    }

    public static func items(on root: String) -> [Item] {
        let fm = FileManager.default
        // The enumerator reports resolved paths (/private/var for /var), so compare against the resolved root.
        let root = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        guard let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                    options: [.skipsHiddenFiles]) else { return [] }
        var out: [Item] = []
        let all = Set((e.allObjects as? [URL] ?? []).map { $0.resolvingSymlinksInPath().path })
        for path in all.sorted() {
            let url = URL(fileURLWithPath: path)
            guard imageTypes.contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let rel = String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            let sums = ["md5", "sha1", "sha256", "sha512"].contains { all.contains(path + "." + $0) }
            out.append(Item(path: rel, size: size, hasChecksumFile: sums, compatible: url.pathExtension.lowercased() == "iso" && isCompatible(url)))
        }
        return out
    }

    static func isCompatible(_ iso: URL) -> Bool {
        if ISODirectory.find("ventoy.dat", in: iso) != nil { return true }
        guard let fh = try? FileHandle(forReadingFrom: iso) else { return false }
        defer { try? fh.close() }
        try? fh.seek(toOffset: 0x8000)
        let pvd = (try? fh.read(upToCount: 2048)) ?? Data()
        return String(decoding: pvd, as: UTF8.self).contains("VENTOY COMPATIBLE")
    }

    public enum Problem: Error, LocalizedError, Equatable {
        case tooBigForFAT32(String), noSpace(UInt64), exists(String)
        public var errorDescription: String? {
            switch self {
            case let .tooBigForFAT32(n): return String(format: L("%@ is 4 GB or larger and the drive's data partition is FAT32. Reformat it as exFAT to copy it."), n)
            case let .noSpace(n): return String(format: L("Not enough free space on the drive (%@ needed)."), formatBytes(n))
            case let .exists(n): return String(format: L("%@ is already on the drive."), n)
            }
        }
    }

    /// Checks before copying anything.
    public static func check(_ files: [URL], into folder: String) throws {
        var st = statfs()
        guard statfs(folder, &st) == 0 else { return }
        let fsName = withUnsafePointer(to: &st.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) } }
        var need: UInt64 = 0
        for f in files {
            let size = UInt64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            if fsName == "msdos", size >= 4 << 30 { throw Problem.tooBigForFAT32(f.lastPathComponent) }
            if FileManager.default.fileExists(atPath: folder + "/" + f.lastPathComponent) { throw Problem.exists(f.lastPathComponent) }
            need += size + (1 << 20)
        }
        if UInt64(st.f_bavail) * UInt64(st.f_bsize) < need { throw Problem.noSpace(need) }
    }

    /// Copies one image with plain reads and writes (no extended attributes, so macOS adds no `._` file), computing
    /// its SHA-256 on the way; writes `NAME.sha256` next to it when asked (the boot menu checks against it).
    public static func copy(_ src: URL, into folder: String, checksumFile: Bool, cancelled: () -> Bool,
                            progress: (UInt64) -> Void) throws -> String? {
        let dest = folder + "/" + src.lastPathComponent
        let partial = folder + "/." + src.lastPathComponent + ".partial"
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: partial, contents: nil), let output = FileHandle(forWritingAtPath: partial) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var ok = false
        defer { try? output.close(); if !ok { unlink(partial) } }
        var h = SHA256(), done: UInt64 = 0
        while let d = try input.read(upToCount: 8 << 20), !d.isEmpty {
            if cancelled() { return nil }
            try output.write(contentsOf: d)
            h.update(data: d)
            done += UInt64(d.count)
            progress(done)
        }
        try output.synchronize()
        guard rename(partial, dest) == 0 else { throw CocoaError(.fileWriteUnknown) }
        ok = true
        unlink(folder + "/._" + src.lastPathComponent)
        let hex = h.finalize().map { String(format: "%02x", $0) }.joined()
        if checksumFile {
            try "\(hex)  \(src.lastPathComponent)\n".write(toFile: dest + ".sha256", atomically: false, encoding: .utf8)
            unlink(folder + "/._" + src.lastPathComponent + ".sha256")
        }
        return hex
    }
}
