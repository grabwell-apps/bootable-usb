import Foundation

/// Why a disk can never be a target. These are refusals, not warnings: nothing in the app overrides them (the user's
/// rule of 30 Dec 2026: internal and system disks are always refused).
public enum Refusal: Equatable, Sendable {
    case internalDisk
    case systemDisk(String)        // what it holds: "the startup disk", "your home folder", "this app"
    case holdsImage                // the chosen image is stored on it
    case virtualDisk               // a disk image or other virtual disk (allowed only as a checked test image)
    case notWholeDisk
    case notExternalPhysical       // macOS doesn't list it as an external physical disk
    case unknownSize
    case notTestImage              // test mode: anything that isn't one of our checked test images

    public var message: String {
        switch self {
        case .internalDisk: return L("Internal disks can't be used.")
        case let .systemDisk(what): return String(format: L("This disk holds %@, so it can't be used."), what)
        case .holdsImage: return L("The chosen image is stored on this drive. Copy the image somewhere else first.")
        case .virtualDisk: return L("Disk images attached as disks can't be used.")
        case .notWholeDisk: return L("Only whole drives can be used, not single partitions.")
        case .notExternalPhysical: return L("macOS doesn't report this as an external drive.")
        case .unknownSize: return L("macOS reports no size for this drive.")
        case .notTestImage: return L("Test mode: only the app's own test images can be used.")
        }
    }
}

/// Facts shown next to a drive. Some make the row unselectable, others ask for an extra confirmation.
public enum DriveBadge: Equatable, Hashable, Sendable {
    case locked            // write-protected: unselectable
    case tooSmall          // smaller than the image: unselectable
    case large             // bigger than the large-drive limit: extra confirmation
    case externalHardDrive // fixed (non-removable) external disk: extra confirmation
    case testImage         // a checked test image (test mode only)
    case builtInCardSlot   // a card in the Mac's own SD slot (D17)

    public var blocksSelection: Bool { self == .locked || self == .tooSmall }
    public var needsExtraConfirmation: Bool { self == .large || self == .externalHardDrive }

    public var label: String {
        switch self {
        case .locked: return L("Locked")
        case .tooSmall: return L("Too small")
        case .large: return L("Large drive")
        case .externalHardDrive: return L("Hard drive")
        case .testImage: return L("Test image")
        case .builtInCardSlot: return L("SD slot")
        }
    }

    public var explanation: String {
        switch self {
        case .locked: return L("This drive is write-protected. Check for a lock switch on the stick or card.")
        case .tooSmall: return L("This drive is smaller than the image.")
        case .large: return L("This drive is unusually large for a bootable drive. Make sure it isn't a backup drive.")
        case .externalHardDrive: return L("This looks like an external hard drive or SSD, not a USB stick. Make sure it holds nothing you need.")
        case .builtInCardSlot: return L("A card in this Mac's built-in SD slot. macOS calls the slot internal, but the card is removable.")
        case .testImage: return L("A disk image attached for testing. Nothing real is written.")
        }
    }
}

/// What the app decides about one disk.
public enum Verdict: Equatable, Sendable {
    case refused(Refusal)
    /// Listed (unless `hidden`) with these badges.
    case offered(badges: [DriveBadge], hidden: Bool)

    public var isOffered: Bool { if case .offered = self { return true }; return false }
    public var isRefused: Bool { if case .refused = self { return true }; return false }
    public var isVisible: Bool { if case let .offered(_, hidden) = self { return !hidden }; return false }
    public var isSelectable: Bool {
        if case let .offered(badges, hidden) = self { return !hidden && !badges.contains { $0.blocksSelection } }
        return false
    }
}

/// The facts a verdict depends on, gathered fresh right before each check (never once at launch).
public struct TargetContext: Sendable {
    /// Whole disks that hold something the Mac needs → what they hold ("the startup disk"…).
    public var systemDisks: [String: String]
    /// Whole disks macOS lists as external and physical (`diskutil list external physical`).
    public var externalPhysical: Set<String>
    /// Whole disks holding the chosen image (an APFS volume maps to its container and its physical disk).
    public var imageDisks: Set<String>
    /// Bytes the chosen image needs; nil when no image is chosen.
    public var requiredBytes: UInt64?
    public var showExternalHardDrives: Bool
    public var hiddenDriveKeys: Set<String>
    /// Test mode: whole disks that passed the virtual-disk guard (our own test images). nil = real mode.
    public var testImages: Set<String>?

    public init(systemDisks: [String: String] = [:], externalPhysical: Set<String> = [], imageDisks: Set<String> = [],
                requiredBytes: UInt64? = nil, showExternalHardDrives: Bool = false, hiddenDriveKeys: Set<String> = [],
                testImages: Set<String>? = nil) {
        self.systemDisks = systemDisks; self.externalPhysical = externalPhysical; self.imageDisks = imageDisks
        self.requiredBytes = requiredBytes; self.showExternalHardDrives = showExternalHardDrives
        self.hiddenDriveKeys = hiddenDriveKeys; self.testImages = testImages
    }
}

/// The rules that decide which disks may be written. Pure: same facts in, same verdict out (unit-tested).
public enum TargetPolicy {
    /// Drives above this size get the "Large drive" badge and are hidden until the user shows hard drives (D14).
    public static let largeDriveBytes: UInt64 = 128_000_000_000

    public static func verdict(for d: DiskInfo, in c: TargetContext) -> Verdict {
        // Refusals first, most serious first. The order matters only for the message shown.
        if let what = c.systemDisks[d.bsdName] { return .refused(.systemDisk(what)) }
        // D17 (user's answer, 30 Dec 2026): a card in the Mac's own SD slot is reported as internal; it is allowed
        // only when macOS also calls it removable and ejectable and it isn't system, home or backup media (above).
        let cardInSlot = d.isBuiltInCardSlot
        if (d.isInternal && !cardInSlot) || d.isOSInternal { return .refused(.internalDisk) }
        if c.imageDisks.contains(d.bsdName) { return .refused(.holdsImage) }
        if !d.isWhole { return .refused(.notWholeDisk) }
        if d.size == 0 { return .refused(.unknownSize) }

        var badges: [DriveBadge] = []
        if let tests = c.testImages {
            // Test mode: only our own checked test images, never a real drive.
            guard tests.contains(d.bsdName), d.isVirtual, d.busProtocol == "Disk Image" else { return .refused(.notTestImage) }
            badges.append(.testImage)
        } else {
            if d.isVirtual || d.busProtocol == "Disk Image" { return .refused(.virtualDisk) }
            guard c.externalPhysical.contains(d.bsdName) || cardInSlot else { return .refused(.notExternalPhysical) }
            if cardInSlot { badges.append(.builtInCardSlot) }
        }

        if !d.isWritable { badges.append(.locked) }
        if let need = c.requiredBytes, d.size < need { badges.append(.tooSmall) }
        if d.size > largeDriveBytes { badges.append(.large) }
        if c.testImages == nil && d.looksLikeExternalHardDrive { badges.append(.externalHardDrive) }

        let hiddenBySetting = !c.showExternalHardDrives && badges.contains { $0.needsExtraConfirmation }
        let hiddenByUser = c.hiddenDriveKeys.contains(d.identityKey)
        return .offered(badges: badges, hidden: hiddenBySetting || hiddenByUser)
    }
}
