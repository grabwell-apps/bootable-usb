import Foundation

/// Makes and attaches small blank disk images to stand in for USB sticks in tests (the user's rule: tests never write
/// a real disk). Images live in one folder, which is also the `VirtualDiskGuard` folder, and are detached and deleted
/// by `cleanUp()`.
public final class TestDiskImages {
    public let folder: URL
    public private(set) var attached: [String: URL] = [:]   // whole disk → image file

    public init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    public var guardian: VirtualDiskGuard { VirtualDiskGuard(folder: folder) }

    /// Creates a blank image of `megabytes` (no partition map) and attaches it without mounting. Returns "diskN".
    @discardableResult
    public func attachBlank(name: String, megabytes: Int) throws -> String {
        let url = folder.appendingPathComponent(name + ".dmg")
        try? FileManager.default.removeItem(at: url)
        let made = try SystemDiskSystem.run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-layout", "NONE",
                                                                  "-type", "UDIF", url.path])
        guard made.status == 0 else { throw DiskSystemError.toolFailed("hdiutil create", made.status, made.stderr) }
        return try attach(url)
    }

    /// Attaches an existing image file (inside the folder) without mounting or showing it in Finder.
    public func attach(_ url: URL) throws -> String {
        let r = try SystemDiskSystem.run("/usr/bin/hdiutil", ["attach", "-nomount", "-nobrowse", "-plist", url.path])
        let d = try SystemDiskSystem.plist(r, "hdiutil attach")
        let devs = (d["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["dev-entry"] as? String }
        guard let whole = devs.compactMap(VirtualDiskGuard.wholeDiskName).first else {
            throw DiskSystemError.unreadable("hdiutil attach output")
        }
        attached[whole] = url
        return whole
    }

    public func detach(_ disk: String) {
        _ = try? SystemDiskSystem.run("/usr/bin/hdiutil", ["detach", "-force", "/dev/\(disk)"])
        attached[disk] = nil
    }

    /// Detaches every image this object attached and deletes the folder.
    public func cleanUp() {
        for d in attached.keys { detach(d) }
        try? FileManager.default.removeItem(at: folder)
    }
}
