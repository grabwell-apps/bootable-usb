import DiskArbitration
import Foundation

/// Output of one command-line tool run.
public struct ToolResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: String
    public init(status: Int32, stdout: Data, stderr: String) { self.status = status; self.stdout = stdout; self.stderr = stderr }
}

public enum DiskSystemError: Error, Equatable, CustomStringConvertible {
    case toolFailed(String, Int32, String)
    case unreadable(String)
    case refused(String)

    public var description: String {
        switch self {
        case let .toolFailed(tool, status, err): return "\(tool) failed (\(status)): \(err)"
        case let .unreadable(what): return "could not read \(what)"
        case let .refused(why): return why
        }
    }
}

/// The one way the app talks to macOS about disks. Everything that reads disk properties or (from M2 on) changes a
/// disk goes through here, so the self-test can replace it with `RecordingDiskSystem`, which never runs a tool.
public protocol DiskSystem: AnyObject {
    /// `diskutil info -plist <id or mount point>` as a dictionary.
    func info(_ target: String) throws -> [String: Any]
    /// `diskutil list -plist [args]` as a dictionary.
    func list(_ args: [String]) throws -> [String: Any]
    /// Attached disk images: whole-disk BSD name → image file path (`hdiutil info -plist`).
    func attachedImages() throws -> [String: String]
    /// The BSD name of the volume holding a path ("disk3s5"), from statfs; nil when it isn't on a local disk.
    func volumeDevice(forPath path: String) -> String?
    /// When macOS saw this disk appear (DiskArbitration). Disk numbers are reused, so a drive is identified by its
    /// number *and* this time: a different stick that later gets the same number is a different drive.
    func appearanceTime(_ bsdName: String) -> Double?
    /// USB ids, serial number and link speed from the IORegistry (read-only).
    func details(_ bsdName: String) -> DriveDetails?
    /// Mount points of Time Machine backup disks that are connected now (`tmutil destinationinfo -X`).
    func backupMountPoints() -> [String]
    /// A sentence for the user when this Mac's management profile blocks or write-protects external drives, else nil.
    func storagePolicyNotice() -> String?
}

/// Runs the system tools. Read-only queries only in M1; destructive calls arrive with M2 behind `DiskGate`.
public final class SystemDiskSystem: DiskSystem {
    public init() {}

    public static func run(_ path: String, _ args: [String], stdin: Data? = nil) throws -> ToolResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        if let stdin {
            let inp = Pipe()
            p.standardInput = inp
            try p.run()
            inp.fileHandleForWriting.write(stdin)
            try? inp.fileHandleForWriting.close()
        } else {
            p.standardInput = FileHandle.nullDevice
            try p.run()
        }
        // Read both pipes before waiting, so a large plist can't fill the pipe and stall the tool.
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        errData = err.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        return ToolResult(status: p.terminationStatus, stdout: outData, stderr: String(decoding: errData, as: UTF8.self))
    }

    static func plist(_ r: ToolResult, _ what: String) throws -> [String: Any] {
        guard r.status == 0 else { throw DiskSystemError.toolFailed(what, r.status, r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard let d = try? PropertyListSerialization.propertyList(from: r.stdout, format: nil) as? [String: Any] else {
            throw DiskSystemError.unreadable(what)
        }
        return d
    }

    public func info(_ target: String) throws -> [String: Any] {
        try Self.plist(Self.run("/usr/sbin/diskutil", ["info", "-plist", target]), "diskutil info \(target)")
    }

    public func list(_ args: [String]) throws -> [String: Any] {
        try Self.plist(Self.run("/usr/sbin/diskutil", ["list", "-plist"] + args), "diskutil list")
    }

    public func attachedImages() throws -> [String: String] {
        let d = try Self.plist(Self.run("/usr/bin/hdiutil", ["info", "-plist"]), "hdiutil info")
        return Self.images(fromHdiutilInfo: d)
    }

    /// whole-disk name → image path, from `hdiutil info -plist`.
    public static func images(fromHdiutilInfo d: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for image in d["images"] as? [[String: Any]] ?? [] {
            guard let path = image["image-path"] as? String else { continue }
            for e in image["system-entities"] as? [[String: Any]] ?? [] {
                guard let dev = e["dev-entry"] as? String else { continue }
                let name = String(dev.dropFirst("/dev/".count))
                if name.range(of: #"^disk\d+$"#, options: .regularExpression) != nil { out[name] = path }
            }
        }
        return out
    }

    public func volumeDevice(forPath path: String) -> String? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        let from = withUnsafePointer(to: &s.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard from.hasPrefix("/dev/disk") else { return nil }
        return String(from.dropFirst("/dev/".count))
    }

    public func appearanceTime(_ bsdName: String) -> Double? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
              let desc = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        return (desc["DAAppearanceTime"] as? NSNumber)?.doubleValue
    }

    public func details(_ bsdName: String) -> DriveDetails? { DriveDetails.read(bsdName) }

    public func backupMountPoints() -> [String] {
        guard let d = try? Self.plist(Self.run("/usr/bin/tmutil", ["destinationinfo", "-X"]), "tmutil destinationinfo") else { return [] }
        return Self.mountPoints(fromDestinationInfo: d)
    }

    public func storagePolicyNotice() -> String? {
        let url = URL(fileURLWithPath: "/Library/Managed Preferences/com.apple.systemuiserver.plist")
        guard let data = try? Data(contentsOf: url),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return Self.storagePolicyNotice(fromManagedPreferences: d)
    }

    /// Reads the removable-storage part of a managed SystemUIServer profile ("mount-controls"). Hypothesis (B-P3.26):
    /// newer declarative disk-management settings may not show up here; then the per-drive "Locked" badge still applies.
    public static func storagePolicyNotice(fromManagedPreferences d: [String: Any]) -> String? {
        guard let controls = d["mount-controls"] as? [String: Any] else { return nil }
        let actions = ["harddisk-external", "removable"].flatMap { controls[$0] as? [String] ?? [] }.map { $0.lowercased() }
        if actions.contains("deny") || actions.contains("eject") {
            return L("This Mac is managed, and its profile blocks external drives. Ask your administrator before making a bootable drive.")
        }
        if actions.contains("read-only") {
            return L("This Mac is managed, and its profile makes external drives read-only, so drives can't be written. Ask your administrator.")
        }
        return nil
    }

    /// Mount points listed in `tmutil destinationinfo -X` (destinations that aren't connected have none).
    public static func mountPoints(fromDestinationInfo d: [String: Any]) -> [String] {
        (d["Destinations"] as? [[String: Any]] ?? []).compactMap { $0["MountPoint"] as? String }.filter { !$0.isEmpty }
    }
}

/// Self-test stand-in: answers from canned property lists and records every call. Runs no tool, touches no disk.
public final class RecordingDiskSystem: DiskSystem {
    public var infos: [String: [String: Any]] = [:]
    public var lists: [String: [String: Any]] = [:]
    public var images: [String: String] = [:]
    public var volumes: [String: String] = [:]
    public var appearances: [String: Double] = [:]
    private var _calls: [String] = []
    private let lock = NSLock()
    public var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
    func record(_ c: String) { lock.lock(); _calls.append(c); lock.unlock() }

    public init() {}

    public func info(_ target: String) throws -> [String: Any] {
        record("info \(target)")
        guard let d = infos[target] else { throw DiskSystemError.toolFailed("diskutil info \(target)", 1, "not found") }
        return d
    }

    public func list(_ args: [String]) throws -> [String: Any] {
        record("list \(args.joined(separator: " "))")
        return lists[args.joined(separator: " ")] ?? [:]
    }

    public func attachedImages() throws -> [String: String] { record("images"); return images }

    public func volumeDevice(forPath path: String) -> String? {
        record("volume \(path)")
        // Longest matching folder wins, like a real mount table.
        return volumes.filter { path == $0.key || path.hasPrefix($0.key.hasSuffix("/") ? $0.key : $0.key + "/") }
            .max { $0.key.count < $1.key.count }?.value
    }

    public func appearanceTime(_ bsdName: String) -> Double? { appearances[bsdName] ?? 1 }
    public var driveDetails: [String: DriveDetails] = [:]
    public func details(_ bsdName: String) -> DriveDetails? { driveDetails[bsdName] }
    public var backups: [String] = []
    public func backupMountPoints() -> [String] { record("backups"); return backups }
    public var policyNotice: String?
    public func storagePolicyNotice() -> String? { record("policy"); return policyNotice }
}
