import Foundation

/// The drive tools (M7): everything the app does to a drive besides making it bootable.
public enum DriveTool: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Plain (non-bootable) format: file system, partition map, name (B-P11.1); slow format zeros first (B-P5.7).
    case format
    /// Back to normal use: boot leftovers wiped, then one plain volume over the whole drive (B-P11.2).
    case restore
    /// Zeros over the whole drive, or only where it isn't zero yet; optional overwriting passes (B-P11.3).
    case zero
    /// Destructive write/read passes that find bad blocks and sticks reporting more space than they have (D13, B-P9.6).
    case capacityCheck
    /// The whole drive into an image file (D10, B-P10.1, B-P10.2).
    case saveImage
    /// One drive copied byte for byte onto one or more drives (B-P1.6).
    case clone

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .format: return L("Format")
        case .restore: return L("Restore to Normal Use")
        case .zero: return L("Zero the Drive")
        case .capacityCheck: return L("Check Real Capacity")
        case .saveImage: return L("Save to Image")
        case .clone: return L("Clone a Drive")
        }
    }

    public var explanation: String {
        switch self {
        case .format: return L("Erases the drive and makes one empty volume, for files rather than starting a computer.")
        case .restore: return L("Removes what start drives leave behind (several partitions, Linux and multi-boot layouts) so the drive shows its full size again, then makes one empty volume.")
        case .zero: return L("Writes zeros over every byte, so nothing on the drive can be read back. The drive gets one empty volume afterwards.")
        case .capacityCheck: return L("Fills the whole drive with test data and reads it back, to find bad blocks and fake drives that claim more space than they hold. Everything on the drive is erased.")
        case .saveImage: return L("Copies every byte of the drive into an image file. The drive isn't changed.")
        case .clone: return L("Copies every byte of one drive onto other drives, which are erased.")
        }
    }

    /// The drive is only read (saving); every other tool erases the drives it is given.
    public var onlyReads: Bool { self == .saveImage }
    /// A source drive is read and the targets are written (cloning).
    public var hasSource: Bool { self == .clone }
}

/// File systems for a plain format (B-P11.1).
public enum PlainFileSystem: String, Codable, Sendable, CaseIterable, Identifiable {
    case exfat, fat32, fat16, hfs, apfs, udf
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .exfat: return L("exFAT (Mac, Windows, Linux; files over 4 GB)")
        case .fat32: return L("FAT32 (everything; files up to 4 GB)")
        case .fat16: return L("FAT (old devices; drives up to 4 GB)")
        case .hfs: return L("Mac OS Extended (Journaled)")
        case .apfs: return L("APFS (Macs with macOS 10.13 or later)")
        case .udf: return L("UDF (DVD-style, read by most systems)")
        }
    }
    /// The name `diskutil` uses (UDF is made with `newfs_udf` instead).
    var diskutilName: String {
        switch self {
        case .exfat: return "ExFAT"
        case .fat32: return "MS-DOS FAT32"
        case .fat16: return "MS-DOS FAT16"
        case .hfs: return "JHFS+"
        case .apfs: return "APFS"
        case .udf: return "UDF"
        }
    }
    public var maxLabelLength: Int {
        switch self {
        case .fat32, .fat16: return 11
        case .exfat: return 15
        case .udf: return 30
        case .hfs, .apfs: return 63
        }
    }
    /// The largest drive this file system can fill (FAT16: 4 GB with 64 KB clusters).
    public var maxDriveBytes: UInt64? { self == .fat16 ? 4 << 30 : nil }
    /// APFS lives in a GUID map; UDF goes on the whole drive with no map.
    public var fixedScheme: PartitionScheme? { self == .apfs ? .gpt : nil }
    public var usesScheme: Bool { self != .udf }

    /// The usual choice for a drive of this size (B-P11.2: FAT32 up to 32 GB, exFAT above).
    public static func suggested(for size: UInt64) -> PlainFileSystem { size <= 32_000_000_000 ? .fat32 : .exfat }
}

public enum PartitionScheme: String, Codable, Sendable, CaseIterable, Identifiable {
    case mbr, gpt
    public var id: String { rawValue }
    public var label: String { self == .mbr ? L("Master Boot Record (MBR)") : L("GUID Partition Map (GPT)") }
    var diskutilName: String { self == .mbr ? "MBR" : "GPT" }
}

/// What the user chose for one drive tool. Travels inside the write job.
public struct DriveToolJob: Codable, Equatable, Sendable {
    public var tool: DriveTool
    /// Format, restore, zero and capacity check end with a plain volume (macOS would otherwise call the drive unreadable).
    public var fileSystem: PlainFileSystem = .exfat
    public var scheme: PartitionScheme = .mbr
    public var label: String = "USB DRIVE"
    /// Format: 1 to 4 equal partitions (B-P11.7).
    public var partitions = 1
    /// Format: zero the drive first (B-P5.7).
    public var slowFormat = false
    /// Zero: leave pieces that are already zero (B-P11.3 fast variant).
    public var skipEmpty = false
    /// Zero: overwriting passes before the final zeros (1 = zeros only).
    public var zeroPasses = 1
    /// Capacity check: 1, 2 or 4 passes.
    public var capacityPasses = 1
    /// Save to image.
    public var saveFormat: SaveFormat = .img
    public var savePath: String? = nil
    /// Clone: the drive read.
    public var source: JobTarget? = nil

    public init(tool: DriveTool) { self.tool = tool }

    /// Quick format runs as the user (diskutil); everything that reads or writes raw bytes needs root.
    public var needsAdmin: Bool {
        switch tool {
        case .format: return slowFormat || fileSystem == .udf
        case .restore, .zero, .capacityCheck, .saveImage, .clone: return true
        }
    }

    /// The partition map actually used.
    public func effectiveScheme(driveSize: UInt64) -> PartitionScheme {
        if let fixed = fileSystem.fixedScheme { return fixed }
        return driveSize > 2 << 40 ? .gpt : scheme   // an MBR map can't address more than 2 TiB
    }

    /// The volume name as it will be written: cut to the file system's limit; FAT names in capitals, no forbidden characters.
    public var cleanLabel: String {
        var l = label.trimmingCharacters(in: .whitespaces)
        switch fileSystem {
        case .fat32, .fat16: l = FATLabel.make(from: l).label
        default:
            l = String(l.filter { $0 != ":" && $0 != "/" && !$0.isNewline }.prefix(fileSystem.maxLabelLength))
        }
        return l.isEmpty ? "UNTITLED" : l
    }

    /// A problem that stops this tool on a drive of `size`, before anything is touched.
    public func problem(driveSize size: UInt64) -> String? {
        if let max = fileSystem.maxDriveBytes, size > max, tool != .saveImage, tool != .clone {
            return String(format: L("%@ can't fill a drive larger than %@. Choose exFAT or FAT32."), fileSystem.label, formatBytes(max))
        }
        if tool == .saveImage, savePath?.isEmpty ?? true { return L("Choose where to save the image.") }
        if tool == .clone, source == nil { return L("Choose the drive to copy from.") }
        if fileSystem == .udf && partitions > 1 { return L("UDF fills the whole drive, so it can't be split into partitions.") }
        if !(1 ... 4).contains(partitions) { return L("A drive can be split into 1 to 4 partitions here.") }
        if ![1, 2, 4].contains(capacityPasses) || ![1, 3].contains(zeroPasses) { return L("Unsupported number of passes.") }
        return nil
    }

    /// Rough time a slow job takes at a typical stick speed, for the long-job notice (B-P11.5).
    public func estimatedSeconds(driveSize size: UInt64, bytesPerSecond: Double = 20_000_000) -> Double {
        let s = Double(size)
        switch tool {
        case .format: return slowFormat ? s / bytesPerSecond : (fileSystem == .udf ? s / 2e9 : 5)
        case .restore: return 10
        case .zero: return s / bytesPerSecond * Double(zeroPasses)
        case .capacityCheck: return s / bytesPerSecond * 2.5 * Double(capacityPasses)   // writing is slower than reading
        case .saveImage, .clone: return s / bytesPerSecond
        }
    }

    public var summaryLines: [String] {
        var out = [tool.title]
        if tool != .saveImage && tool != .clone {
            out.append(String(format: L("Ends with: %@, named %@"), fileSystem.label, cleanLabel))
        }
        if tool == .format && partitions > 1 { out.append(String(format: L("%d equal partitions"), partitions)) }
        if tool == .format && slowFormat { out.append(L("Slow format: every byte is overwritten with zeros first")) }
        if tool == .zero && skipEmpty { out.append(L("Pieces already zero are left alone")) }
        if tool == .zero && zeroPasses > 1 { out.append(String(format: L("%d overwriting passes, the last one zeros"), zeroPasses)) }
        if tool == .capacityCheck { out.append(String(format: L("%d write-and-read passes"), capacityPasses)) }
        if tool == .saveImage, let p = savePath { out.append(String(format: L("Saved as %@ (%@)"), (p as NSString).lastPathComponent, saveFormat.label)) }
        if tool == .clone, let s = source { out.append(String(format: L("Copied from %@"), s.name)) }
        return out
    }
}

/// "about 2 hours, 10 minutes": for the long-job notice.
public func formatDuration(_ seconds: Double) -> String {
    let f = DateComponentsFormatter()
    f.unitsStyle = .full
    f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
    f.maximumUnitCount = 2
    return f.string(from: max(60, seconds)) ?? "\(Int(seconds / 60)) min"
}
