import Foundation

/// One whole disk and what the app decided about it.
public struct Drive: Identifiable, Equatable, Sendable {
    public var info: DiskInfo
    public var verdict: Verdict
    public var id: String { info.bsdName }
    public init(info: DiskInfo, verdict: Verdict) { self.info = info; self.verdict = verdict }
}

/// Result of one scan: the drives to show (smallest first) and what was left out, so an empty list can be explained.
public struct DriveScan: Equatable, Sendable {
    public var drives: [Drive]                 // offered and visible, smallest first (a big backup drive is never first)
    public var hidden: [Drive]                 // offered but hidden (hard drives, large drives, hidden by the user)
    public var refused: [Drive]                // external disks that can never be used, with the reason
    public var problems: [String]              // disks macOS couldn't describe
    public var notice: String? = nil           // managed Mac: a profile blocks or write-protects external drives
    public init(drives: [Drive] = [], hidden: [Drive] = [], refused: [Drive] = [], problems: [String] = []) {
        self.drives = drives; self.hidden = hidden; self.refused = refused; self.problems = problems
    }
}

/// Lists drives and decides about each one, from facts read fresh at every scan.
public final class DriveScanner {
    public let system: DiskSystem
    /// Set in test mode: only images in this guard's folder may be offered.
    public let testGuard: VirtualDiskGuard?

    public init(system: DiskSystem, testGuard: VirtualDiskGuard? = nil) {
        self.system = system
        self.testGuard = testGuard
    }

    /// What must never be written, by the path that proves it.
    public static func protectedPaths(home: String = NSHomeDirectory(), appBundle: String = Bundle.main.bundlePath) -> [(String, String)] {
        [("/", L("the startup disk")), ("/System/Volumes/Data", L("the startup disk")),
         (home, L("your home folder")), (appBundle, String(format: L("%@ itself"), AppInfo.name))]
    }

    /// Whole disks behind a volume device ("disk3s1s1" → disk3 and, through APFS, its physical store's disk0).
    public func wholeDisks(forDevice device: String) -> Set<String> {
        var out = Set<String>()
        var queue = [device], seen = Set<String>()
        while let dev = queue.popLast() {
            guard seen.insert(dev).inserted, let info = try? system.info(dev) else { continue }
            if let parent = info["ParentWholeDisk"] as? String { out.insert(parent) }
            if let whole = VirtualDiskGuard.wholeDiskName(dev) { out.insert(whole) }
            for store in info["APFSPhysicalStores"] as? [[String: Any]] ?? [] {
                if let s = store["APFSPhysicalStore"] as? String { queue.append(s) }
            }
        }
        return out
    }

    /// Whole disks holding the startup volume, the home folder or this app.
    public func systemDisks(paths: [(String, String)] = DriveScanner.protectedPaths()) -> [String: String] {
        var out: [String: String] = [:]
        for (path, what) in paths {
            guard let dev = system.volumeDevice(forPath: path) else { continue }
            for disk in wholeDisks(forDevice: dev) where out[disk] == nil { out[disk] = what }
        }
        return out
    }

    public func scan(imagePath: String? = nil, requiredBytes: UInt64? = nil, settings: AppSettings = AppSettings(),
                     protectedPaths: [(String, String)] = DriveScanner.protectedPaths()) -> DriveScan {
        var result = DriveScan()
        result.notice = system.storagePolicyNotice()
        let all = (try? system.list([])) ?? [:]
        var entries: [String: [String: Any]] = [:]
        for e in all["AllDisksAndPartitions"] as? [[String: Any]] ?? [] {
            if let id = e["DeviceIdentifier"] as? String { entries[id] = e }
        }

        var candidates: [String]
        var testImages: Set<String>? = nil
        if let guardian = testGuard {
            // Test mode: candidates are attached images that pass the guard, nothing else.
            let images = (try? system.attachedImages()) ?? [:]
            var passed = Set<String>()
            for disk in images.keys.sorted() {
                if (try? guardian.check(disk, system: system)) != nil { passed.insert(disk) }
            }
            testImages = passed
            candidates = passed.sorted()
        } else {
            let external = (try? system.list(["external"]))?["WholeDisks"] as? [String] ?? []
            candidates = external
        }
        let externalPhysical = Set((try? system.list(["external", "physical"]))?["WholeDisks"] as? [String] ?? [])

        // Time Machine disks are refused like the startup disk: erasing one destroys the Mac's backups.
        let backups = system.backupMountPoints().map { ($0, L("a Time Machine backup")) }
        var context = TargetContext(systemDisks: systemDisks(paths: protectedPaths + backups), externalPhysical: externalPhysical,
                                    requiredBytes: requiredBytes, showExternalHardDrives: settings.showExternalHardDrives,
                                    hiddenDriveKeys: Set(settings.hiddenDriveKeys), testImages: testImages)
        if let imagePath, let dev = system.volumeDevice(forPath: imagePath) {
            context.imageDisks = wholeDisks(forDevice: dev)
        }

        for disk in candidates {
            guard let raw = try? system.info(disk), var info = DiskInfo(info: raw, listEntry: entries[disk]) else {
                result.problems.append(disk)
                continue
            }
            info.appearance = system.appearanceTime(disk)
            info.details = system.details(disk)
            let drive = Drive(info: info, verdict: TargetPolicy.verdict(for: info, in: context))
            switch drive.verdict {
            case .refused: result.refused.append(drive)
            case let .offered(_, hidden): if hidden { result.hidden.append(drive) } else { result.drives.append(drive) }
            }
        }
        let bySize: (Drive, Drive) -> Bool = { ($0.info.size, $0.id) < ($1.info.size, $1.id) }
        result.drives.sort(by: bySize)
        result.hidden.sort(by: bySize)
        return result
    }
}
