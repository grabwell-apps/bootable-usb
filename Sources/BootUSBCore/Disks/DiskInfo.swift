import Foundation

/// A volume (partition) on a drive, as shown under the drive's name.
public struct VolumeInfo: Equatable, Sendable {
    public var bsdName: String
    public var name: String?
    public var mountPoint: String?
    public var size: UInt64
    public var content: String?
    public init(bsdName: String, name: String? = nil, mountPoint: String? = nil, size: UInt64 = 0, content: String? = nil) {
        self.bsdName = bsdName; self.name = name; self.mountPoint = mountPoint; self.size = size; self.content = content
    }
}

/// Everything the app knows about one whole disk: read from `diskutil info -plist` plus the partitions from
/// `diskutil list -plist`. Field names follow what macOS reports (seen on macOS 27.2, `flows/PROBES.md`).
public struct DiskInfo: Equatable, Sendable {
    public var bsdName: String               // "disk4"
    public var size: UInt64
    public var blockSize: Int
    public var isWhole: Bool
    public var isInternal: Bool
    public var isRemovableMedia: Bool        // card readers, most sticks
    public var isEjectable: Bool
    public var isWritable: Bool              // false = write-protected (lock switch, read-only media)
    public var isVirtual: Bool               // disk images, APFS containers, RAID sets
    public var busProtocol: String           // "USB", "Disk Image", "Apple Fabric", "PCI-Express", "SATA", "Thunderbolt"…
    public var mediaName: String             // usually vendor and model, e.g. "SanDisk Ultra"
    public var solidState: Bool?
    public var partitionScheme: String?      // "GUID_partition_scheme", "FDisk_partition_scheme", nil when none
    public var isOSInternal: Bool
    public var volumes: [VolumeInfo]
    /// When macOS saw the disk appear (set by the scanner); with the number, name and size it identifies the drive.
    public var appearance: Double?
    /// Hardware facts (USB ids, serial, link speed), set by the scanner when macOS gives them.
    public var details: DriveDetails?

    public init(bsdName: String, size: UInt64, blockSize: Int = 512, isWhole: Bool = true, isInternal: Bool = false,
                isRemovableMedia: Bool = true, isEjectable: Bool = true, isWritable: Bool = true, isVirtual: Bool = false,
                busProtocol: String = "USB", mediaName: String = "", solidState: Bool? = nil,
                partitionScheme: String? = nil, isOSInternal: Bool = false, volumes: [VolumeInfo] = []) {
        self.bsdName = bsdName; self.size = size; self.blockSize = blockSize; self.isWhole = isWhole
        self.isInternal = isInternal; self.isRemovableMedia = isRemovableMedia; self.isEjectable = isEjectable
        self.isWritable = isWritable; self.isVirtual = isVirtual; self.busProtocol = busProtocol
        self.mediaName = mediaName; self.solidState = solidState; self.partitionScheme = partitionScheme
        self.isOSInternal = isOSInternal; self.volumes = volumes
    }

    /// Reads `diskutil info -plist` (and optionally the disk's entry from `diskutil list -plist`).
    /// Missing safety facts take the cautious value (internal, not writable, virtual), so a disk macOS describes
    /// incompletely is refused rather than offered.
    public init?(info d: [String: Any], listEntry: [String: Any]? = nil) {
        guard let id = d["DeviceIdentifier"] as? String else { return nil }
        bsdName = id
        size = (d["TotalSize"] as? NSNumber)?.uint64Value ?? (d["Size"] as? NSNumber)?.uint64Value ?? 0
        blockSize = (d["DeviceBlockSize"] as? NSNumber)?.intValue ?? 512
        isWhole = d["WholeDisk"] as? Bool ?? false
        isInternal = d["Internal"] as? Bool ?? true
        isRemovableMedia = d["RemovableMedia"] as? Bool ?? d["Removable"] as? Bool ?? false
        isEjectable = d["Ejectable"] as? Bool ?? false
        isWritable = d["WritableMedia"] as? Bool ?? d["Writable"] as? Bool ?? false
        let vop = d["VirtualOrPhysical"] as? String
        busProtocol = d["BusProtocol"] as? String ?? ""
        isVirtual = vop == "Virtual" || busProtocol == "Disk Image" || vop == nil && busProtocol.isEmpty
        mediaName = (d["MediaName"] as? String ?? d["IORegistryEntryName"] as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        solidState = d["SolidState"] as? Bool
        let content = d["Content"] as? String
        partitionScheme = (content?.hasSuffix("_partition_scheme") ?? false) ? content : nil
        isOSInternal = d["OSInternalMedia"] as? Bool ?? false
        volumes = []
        for p in listEntry?["Partitions"] as? [[String: Any]] ?? [] {
            guard let pid = p["DeviceIdentifier"] as? String else { continue }
            volumes.append(VolumeInfo(bsdName: pid, name: p["VolumeName"] as? String, mountPoint: p["MountPoint"] as? String,
                                      size: (p["Size"] as? NSNumber)?.uint64Value ?? 0, content: p["Content"] as? String))
        }
        if volumes.isEmpty, let mp = listEntry?["MountPoint"] as? String {   // a volume with no partition map
            volumes.append(VolumeInfo(bsdName: id, name: listEntry?["VolumeName"] as? String, mountPoint: mp, size: size))
        }
    }

    /// Volume names to show under the drive ("UNTITLED, EFI"), or nil when there are none.
    public var volumeSummary: String? {
        let names = volumes.compactMap { $0.name?.isEmpty == false ? $0.name : nil }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    /// Drive name to show: the media name, or a plain description when macOS gives none.
    public var displayName: String {
        mediaName.isEmpty || mediaName == "Disk Image" && !isVirtual ? L("USB drive") : mediaName
    }

    /// Stable key for "never list this drive": media name and size, plus the serial number when the hardware gives one
    /// (so hiding one stick doesn't hide every stick of the same model).
    public var identityKey: String {
        if let serial = details?.serial, !serial.isEmpty { return "\(mediaName)|\(size)|\(serial)" }
        return "\(mediaName)|\(size)"
    }

    /// Identity of this particular drive while it stays plugged in: used to keep a selection and for the same-drive
    /// check right before writing. A re-plugged or different stick gets a new identity even with the same number.
    public var selectionKey: String { "\(bsdName)|\(mediaName)|\(size)|\(appearance.map { String(format: "%.3f", $0) } ?? "-")" }

    /// An external hard drive or SSD rather than a stick or card: fixed media that can be ejected.
    public var looksLikeExternalHardDrive: Bool { !isRemovableMedia && !isInternal }
    /// A card in the Mac's built-in SD slot: internal by location, but removable, ejectable media on the SD bus.
    public var isBuiltInCardSlot: Bool {
        let bus = busProtocol.lowercased()
        return isInternal && isRemovableMedia && isEjectable && !isOSInternal && !isVirtual
            && (bus.contains("secure digital") || bus == "sd" || bus == "sdxc")
    }
}
