import Foundation

/// The only calls that change a drive's state besides writing it: used by the writer, after its re-check.
public protocol DiskActions: AnyObject {
    /// `diskutil unmountDisk`: every volume of the drive, so nothing writes to it during the job.
    func unmountDisk(_ bsdName: String) throws
    /// `diskutil eject`: after a successful job, so the drive can be unplugged at once (B-P4.6).
    func eject(_ bsdName: String) throws
    /// `diskutil eraseDisk FAT32 <label> MBRFormat`: one FAT32 partition over the whole drive. Returns where the
    /// new volume is mounted.
    func eraseFAT32(_ bsdName: String, label: String) throws -> String
    /// `diskutil eraseDisk JHFS+ <label> GPT`: for macOS installers. Returns the new volume's device and mount point.
    func eraseMacExtended(_ bsdName: String, label: String) throws -> (device: String, mountPoint: String)
    /// A plain (non-bootable) format (M7, B-P11.1): `diskutil eraseDisk`, or `partitionDisk` for several equal
    /// partitions or a volume limited to `limit` bytes (a fake drive's real size), or `newfs_udf` on the whole drive.
    /// Returns the first new volume's mount point when macOS mounted it.
    func erasePlain(_ bsdName: String, fileSystem: PlainFileSystem, label: String, scheme: PartitionScheme,
                    partitions: Int, limit: UInt64?) throws -> String?
    /// `diskutil mountDisk`: puts a drive's volumes back after it was read (saving to an image).
    func mountDisk(_ bsdName: String)
    /// Formats one partition (M8 data partition): `newfs_exfat -R`, `newfs_msdos -F 32` or `newfs_udf`.
    func formatPartition(_ part: String, fileSystem: MultibootFileSystem, label: String, clusterBytes: Int?) throws
    /// `diskutil mount` / `diskutil unmount` of one volume (best effort).
    func mountVolume(_ part: String)
    func unmountVolume(_ part: String)
    /// `diskutil mount readOnly`: reads a multi-boot drive's boot partition without changing it. Returns the mount point.
    func mountReadOnly(_ part: String) -> String?
    /// Mounts an ISO read-only, hidden from Finder (`hdiutil attach`). Returns (mount point, device to detach).
    func mountImage(_ path: String) throws -> (mountPoint: String, device: String)
    func detachImage(_ device: String)
}

public final class SystemDiskActions: DiskActions {
    public init() {}
    func diskutil(_ args: [String]) throws {
        let r = try SystemDiskSystem.run("/usr/sbin/diskutil", args)
        guard r.status == 0 else {
            throw DiskSystemError.toolFailed("diskutil " + args.joined(separator: " "), r.status,
                                             r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
    public func unmountDisk(_ bsdName: String) throws { try diskutil(["unmountDisk", "/dev/" + bsdName]) }
    public func eject(_ bsdName: String) throws { try diskutil(["eject", "/dev/" + bsdName]) }

    public func eraseFAT32(_ bsdName: String, label: String) throws -> String {
        try diskutil(["eraseDisk", "FAT32", label, "MBRFormat", "/dev/" + bsdName])
        // The new volume is the drive's first partition; give macOS a moment to mount it.
        for _ in 0 ..< 40 {
            if let d = try? SystemDiskSystem().info(bsdName + "s1"), let mp = d["MountPoint"] as? String, !mp.isEmpty { return mp }
            usleep(250_000)
        }
        throw DiskSystemError.refused(L("The erased drive wasn't mounted by macOS."))
    }

    public func eraseMacExtended(_ bsdName: String, label: String) throws -> (device: String, mountPoint: String) {
        try diskutil(["eraseDisk", "JHFS+", label, "GPT", "/dev/" + bsdName])
        // GPT usually puts a small EFI partition first (the volume is then the second); small drives get none.
        for _ in 0 ..< 40 {
            for part in [bsdName + "s2", bsdName + "s1"] {
                if let d = try? SystemDiskSystem().info(part), d["FilesystemType"] as? String == "hfs",
                   let mp = d["MountPoint"] as? String, !mp.isEmpty { return (part, mp) }
            }
            usleep(250_000)
        }
        throw DiskSystemError.refused(L("The erased drive wasn't mounted by macOS."))
    }

    public func erasePlain(_ bsdName: String, fileSystem: PlainFileSystem, label: String, scheme: PartitionScheme,
                           partitions: Int, limit: UInt64?) throws -> String? {
        let system = SystemDiskSystem()
        if fileSystem == .udf {
            // UDF goes on the whole drive with no partition map; the old map is wiped first so macOS sees only UDF.
            try diskutil(["eraseDisk", "free", "none", "MBRFormat", "/dev/" + bsdName])
            try? diskutil(["unmountDisk", "/dev/" + bsdName])
            let r = try SystemDiskSystem.run("/sbin/newfs_udf", ["-v", label, "/dev/r" + bsdName])
            guard r.status == 0 else {
                throw DiskSystemError.toolFailed("newfs_udf", r.status, (r.stderr + String(decoding: r.stdout, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            mountDisk(bsdName)
            return (try? system.info(bsdName))?["MountPoint"] as? String
        }
        let count = max(1, min(4, partitions))
        if count == 1 && limit == nil {
            try diskutil(["eraseDisk", fileSystem.diskutilName, label, scheme.diskutilName + "Format", "/dev/" + bsdName])
        } else {
            var args = ["partitionDisk", "/dev/" + bsdName, String(count + (limit == nil ? 0 : 1)), scheme.diskutilName + "Format"]
            for i in 0 ..< count {
                let name = i == 0 ? label : String((label.prefix(fileSystem.maxLabelLength - 1))) + String(i + 1)
                let size: String
                if let limit { size = String((limit / UInt64(count)) >> 20) + "M" }
                else { size = i == count - 1 ? "R" : String(format: "%.4f%%", 100.0 / Double(count)) }
                args += [fileSystem.diskutilName, name, size]
            }
            if limit != nil { args += ["Free Space", "none", "R"] }
            try diskutil(args)
        }
        // The new volume: a partition (s1, or s2 after a GPT's EFI partition), or for APFS a volume in a new container.
        for _ in 0 ..< 40 {
            for part in [bsdName + "s1", bsdName + "s2"] {
                guard let d = try? system.info(part) else { continue }
                if let mp = d["MountPoint"] as? String, !mp.isEmpty { return mp }
                if let container = d["APFSContainerReference"] as? String,
                   let v = try? system.info(container + "s1"), let mp = v["MountPoint"] as? String, !mp.isEmpty { return mp }
            }
            usleep(250_000)
        }
        return nil
    }

    public func mountDisk(_ bsdName: String) { try? diskutil(["mountDisk", "/dev/" + bsdName]) }

    public func formatPartition(_ part: String, fileSystem: MultibootFileSystem, label: String, clusterBytes: Int?) throws {
        let (tool, args): (String, [String])
        switch fileSystem {
        case .exfat: (tool, args) = ("/sbin/newfs_exfat", ["-R"] + (clusterBytes.map { ["-b", String($0)] } ?? []) + ["-v", label, "/dev/r" + part])
        case .fat32: (tool, args) = ("/sbin/newfs_msdos", ["-F", "32", "-v", label.uppercased(), "/dev/r" + part])
        case .udf: (tool, args) = ("/sbin/newfs_udf", ["-v", label, "/dev/r" + part])
        }
        let r = try SystemDiskSystem.run(tool, args)
        guard r.status == 0 else {
            throw DiskSystemError.toolFailed((tool as NSString).lastPathComponent, r.status,
                                             (r.stderr + String(decoding: r.stdout, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    public func mountVolume(_ part: String) { try? diskutil(["mount", "/dev/" + part]) }
    public func unmountVolume(_ part: String) { try? diskutil(["unmount", "/dev/" + part]) }
    public func mountReadOnly(_ part: String) -> String? {
        try? diskutil(["mount", "readOnly", "/dev/" + part])
        let mp = (try? SystemDiskSystem().info(part))?["MountPoint"] as? String
        return mp?.isEmpty == false ? mp : nil
    }

    public func mountImage(_ path: String) throws -> (mountPoint: String, device: String) {
        let r = try SystemDiskSystem.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noverify", "-noautoopen",
                                                                "-plist", path])
        guard r.status == 0,
              let plist = try? PropertyListSerialization.propertyList(from: r.stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw DiskSystemError.toolFailed("hdiutil attach", r.status, r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let devices = entities.compactMap { $0["dev-entry"] as? String }
        guard let mount = entities.compactMap({ $0["mount-point"] as? String }).first,
              let whole = devices.min(by: { $0.count < $1.count }) else {
            if let whole = devices.min(by: { $0.count < $1.count }) { detachImage(whole) }
            throw DiskSystemError.refused(L("macOS couldn't open the files inside this image."))
        }
        return (mount, whole)
    }

    public func detachImage(_ device: String) {
        _ = try? SystemDiskSystem.run("/usr/bin/hdiutil", ["detach", "-force", device])
    }
}

public final class RecordingDiskActions: DiskActions, @unchecked Sendable {
    private var _calls: [String] = []
    private let lock = NSLock()
    public var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
    func record(_ c: String) { lock.lock(); _calls.append(c); lock.unlock() }
    public var failUnmount: Set<String> = []
    public init() {}
    public func unmountDisk(_ bsdName: String) throws {
        record("unmount \(bsdName)")
        if failUnmount.contains(bsdName) { throw DiskSystemError.toolFailed("diskutil unmountDisk", 1, "Resource busy") }
    }
    public func eject(_ bsdName: String) throws { record("eject \(bsdName)") }
    public func eraseFAT32(_ bsdName: String, label: String) throws -> String {
        record("erase \(bsdName) \(label)"); return "/Volumes/" + label
    }
    public func eraseMacExtended(_ bsdName: String, label: String) throws -> (device: String, mountPoint: String) {
        record("erase-hfs \(bsdName) \(label)"); return (bsdName + "s2", "/Volumes/" + label)
    }
    public func erasePlain(_ bsdName: String, fileSystem: PlainFileSystem, label: String, scheme: PartitionScheme,
                           partitions: Int, limit: UInt64?) throws -> String? {
        record("erase-plain \(bsdName) \(fileSystem.rawValue) \(label) \(scheme.rawValue) \(partitions)" + (limit.map { " limit \($0)" } ?? ""))
        return "/Volumes/" + label
    }
    public func mountDisk(_ bsdName: String) { record("mount-disk \(bsdName)") }
    public func formatPartition(_ part: String, fileSystem: MultibootFileSystem, label: String, clusterBytes: Int?) throws {
        record("format \(part) \(fileSystem.rawValue) \(label)")
    }
    public func mountVolume(_ part: String) { record("mount-volume \(part)") }
    public func unmountVolume(_ part: String) { record("unmount-volume \(part)") }
    public var readOnlyMounts: [String: String] = [:]
    public func mountReadOnly(_ part: String) -> String? { record("mount-readonly \(part)"); return readOnlyMounts[part] }
    public func mountImage(_ path: String) throws -> (mountPoint: String, device: String) {
        record("mount \(path)"); return ("/Volumes/ISO", "/dev/disk99")
    }
    public func detachImage(_ device: String) { record("detach \(device)") }
}
