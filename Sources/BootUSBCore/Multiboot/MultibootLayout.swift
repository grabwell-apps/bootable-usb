import Foundation

/// Multi-boot drives (M8, D5 = 2): the stick is laid out the way the Ventoy release expects, and Ventoy's own
/// released files (downloaded at run time, never part of this app) are written into it. Our own code.
public enum MultibootStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case mbr, gpt
    public var id: String { rawValue }
    public var label: String { self == .mbr ? L("MBR (most compatible)") : L("GPT (needed over 2 TB)") }
}

public enum MultibootFileSystem: String, Codable, Sendable, CaseIterable, Identifiable {
    case exfat, fat32, udf
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .exfat: return L("exFAT (recommended: files over 4 GB)")
        case .fat32: return L("FAT32 (files up to 4 GB)")
        case .udf: return L("UDF")
        }
    }
    public var shortName: String { self == .exfat ? "exFAT" : (self == .fat32 ? "FAT32" : "UDF") }
    /// The MBR type of the data partition.
    var mbrType: UInt8 { self == .fat32 ? 0x0C : 0x07 }
}

/// Where everything goes on the drive, in 512-byte sectors.
public struct MultibootLayout: Equatable, Codable, Sendable {
    public static let sector: UInt64 = 512
    public static let dataStart: UInt64 = 2048
    public static let bootSectors: UInt64 = 65536          // the 32 MiB boot partition
    public static let minimumDataBytes: UInt64 = 16 << 20

    public var totalSectors: UInt64
    public var style: MultibootStyle
    public var bootStart: UInt64
    public var reservedSectors: UInt64
    public var dataSectors: UInt64 { bootStart - Self.dataStart }

    public enum Problem: Error, Equatable, LocalizedError {
        case fourKNative, tooLargeForMBR, tooSmall(UInt64)
        public var errorDescription: String? {
            switch self {
            case .fourKNative: return L("This drive uses 4 KB sectors, which multi-boot drives don't support.")
            case .tooLargeForMBR: return L("This drive is larger than 2 TB: choose GPT.")
            case let .tooSmall(n): return String(format: L("The drive is too small for a multi-boot drive (at least %@ needed)."), formatBytes(n))
            }
        }
    }

    /// The layout for a drive of `bytes`: data partition from sector 2,048, the boot partition right after it (on a
    /// 4 KB boundary when `align4K`), then the reserved space (and the backup GPT).
    public static func make(driveBytes bytes: UInt64, sectorSize: Int = 512, style: MultibootStyle, reserveBytes: UInt64 = 0,
                            align4K: Bool = true) throws -> MultibootLayout {
        guard sectorSize == 512 else { throw Problem.fourKNative }
        let n = bytes / sector
        if style == .mbr && n > 0xFFFF_FFFF { throw Problem.tooLargeForMBR }
        let reserved = reserveBytes / (1 << 20) * (1 << 20) / sector
        let tail = reserved + (style == .gpt ? 33 : 0)
        guard n > dataStart + bootSectors + tail else { throw Problem.tooSmall(minimumBytes(style: style, reserveBytes: reserveBytes)) }
        var bootStart = n - tail - bootSectors
        if align4K { bootStart &= ~UInt64(7) }
        guard bootStart >= dataStart + minimumDataBytes / sector else { throw Problem.tooSmall(minimumBytes(style: style, reserveBytes: reserveBytes)) }
        return MultibootLayout(totalSectors: n, style: style, bootStart: bootStart, reservedSectors: reserved)
    }

    public static func minimumBytes(style: MultibootStyle, reserveBytes: UInt64) -> UInt64 {
        (dataStart + bootSectors + 33 + 8) * sector + minimumDataBytes + reserveBytes
    }

    /// "Ventoy 28.6 GB · VTOYEFI 32 MB · reserved 2 GB".
    public func preview(label: String, fileSystem: MultibootFileSystem, size: (UInt64) -> String = { formatBytes($0) }) -> String {
        var parts = [String(format: L("%@ %@ (%@)"), label, size(dataSectors * Self.sector), fileSystem.shortName),
                     String(format: L("VTOYEFI %@ (boot files)"), size(Self.bootSectors * Self.sector))]
        if reservedSectors > 0 { parts.append(String(format: L("reserved %@"), size(reservedSectors * Self.sector))) }
        return parts.joined(separator: " · ")
    }

    /// The data partition's cluster size: 32 KB up to 32 GiB, 128 KB above.
    public func defaultClusterBytes(_ fs: MultibootFileSystem) -> Int? {
        fs == .exfat ? (dataSectors * Self.sector <= 32 << 30 ? 32 << 10 : 128 << 10) : nil
    }
}

/// The boot code and partition tables, assembled in memory and written in pieces: the core region and
/// the boot partition first, the tables last.
public struct MultibootBootArea {
    /// Sector 0 with boot code, disk id, signature and table.
    public var sector0: Data
    /// Sectors 1–33 for GPT (primary header and entries); empty for MBR.
    public var primaryGPT: Data
    /// The last 33 sectors for GPT (entries and backup header); empty for MBR.
    public var backupGPT: Data
    /// The legacy boot core: sectors 1–2,047 (MBR) or 34–2,047 (GPT).
    public var core: Data
    public var coreStartSector: UInt64

    public static let coreSectors = 2047

    public static func make(layout: MultibootLayout, fileSystem: MultibootFileSystem, bootImg: Data, coreImg: Data,
                            diskID: Data = randomBytes(16), signature: Data = randomBytes(4), diskGUID: UUID = UUID()) -> MultibootBootArea {
        var s0 = Data(bootImg.prefix(440)) + Data(count: max(0, 440 - bootImg.count))
        s0.replaceSubrange(384 ..< 400, with: diskID.prefix(16))
        s0 += signature.prefix(4) + Data(count: 2)
        let dataEnd = layout.bootStart - 1
        switch layout.style {
        case .mbr:
            s0 += MBRTable.bytes([
                MBRTable.Entry(active: true, type: fileSystem.mbrType, start: UInt32(MultibootLayout.dataStart), count: UInt32(layout.dataSectors)),
                MBRTable.Entry(active: false, type: 0xEF, start: UInt32(layout.bootStart), count: UInt32(MultibootLayout.bootSectors)),
            ])
            s0 += Data([0x55, 0xAA])
            return MultibootBootArea(sector0: s0, primaryGPT: Data(), backupGPT: Data(), core: coreImg.prefix(coreSectors * 512), coreStartSector: 1)
        case .gpt:
            s0[92] = 34   // where the boot code finds the core when a GPT occupies sectors 1–33
            s0 += MBRTable.bytes([GPTTable.protectiveEntry(totalSectors: layout.totalSectors)])
            s0 += Data([0x55, 0xAA])
            let parts = [
                GPTTable.Partition(type: GPTTable.basicData, first: MultibootLayout.dataStart, last: dataEnd, name: "Ventoy"),
                GPTTable.Partition(type: GPTTable.basicData, first: layout.bootStart, last: layout.bootStart + MultibootLayout.bootSectors - 1,
                                   attributes: 1 << 63, name: "VTOYEFI"),
            ]
            let tables = GPTTable.build(totalSectors: layout.totalSectors, partitions: parts, disk: diskGUID)
            var core = Data(coreImg.prefix((2048 - 34) * 512))
            if core.count > 500 { core[500] = 35 }
            return MultibootBootArea(sector0: s0, primaryGPT: tables.primary, backupGPT: tables.backup, core: core, coreStartSector: 34)
        }
    }

    public static func randomBytes(_ n: Int) -> Data { Data((0 ..< n).map { _ in UInt8.random(in: 0 ... 255) }) }
}

/// What is on a drive, read from its first 34 sectors and its boot partition.
public struct MultibootDrive: Equatable, Sendable {
    public var style: MultibootStyle
    public var dataStart: UInt64
    public var dataSectors: UInt64
    public var bootStart: UInt64
    /// From grub/grub.cfg on the boot partition; nil when it can't be read (offer a repair by updating).
    public var version: String?
    public var secureBoot: Bool?
    public var gptBootAttributeMissing = false
    public var bootPartitionActive = false

    public init(style: MultibootStyle, dataStart: UInt64, dataSectors: UInt64, bootStart: UInt64, version: String? = nil, secureBoot: Bool? = nil) {
        self.style = style; self.dataStart = dataStart; self.dataSectors = dataSectors; self.bootStart = bootStart
        self.version = version; self.secureBoot = secureBoot
    }

    /// The structural rules: 0x55AA; GPT with entry 2 named VTOYEFI, or MBR; partition 1 at 2,048; partition 2 right
    /// after it and exactly 65,536 sectors. Types and the active flag aren't required.
    public static func recognise(firstSectors d: Data) -> MultibootDrive? {
        guard d.count >= 512, d[d.startIndex + 510] == 0x55, d[d.startIndex + 511] == 0xAA else { return nil }
        let mbr = MBRTable.parse(d.prefix(512))
        if mbr.first?.type == 0xEE, d.count >= 34 * 512, let gpt = GPTTable.parse(d.subdata(in: d.startIndex + 512 ..< d.startIndex + 34 * 512)) {
            guard gpt.count >= 2, gpt[1].name == "VTOYEFI", gpt[0].first == MultibootLayout.dataStart,
                  gpt[1].first == gpt[0].last + 1, gpt[1].last - gpt[1].first + 1 == MultibootLayout.bootSectors else { return nil }
            var m = MultibootDrive(style: .gpt, dataStart: gpt[0].first, dataSectors: gpt[0].last - gpt[0].first + 1, bootStart: gpt[1].first)
            m.gptBootAttributeMissing = gpt[1].attributes & (1 << 63) == 0
            return m
        }
        guard mbr.count >= 2, UInt64(mbr[0].start) == MultibootLayout.dataStart,
              UInt64(mbr[1].start) == UInt64(mbr[0].start) + UInt64(mbr[0].count), UInt64(mbr[1].count) == MultibootLayout.bootSectors else { return nil }
        var m = MultibootDrive(style: .mbr, dataStart: UInt64(mbr[0].start), dataSectors: UInt64(mbr[0].count), bootStart: UInt64(mbr[1].start))
        m.bootPartitionActive = mbr[1].active && !mbr[0].active
        return m
    }

    /// Version and Secure Boot from the boot partition's files.
    public mutating func read(bootPartition: Data) {
        guard let fat = try? FATImage(bootPartition) else { version = nil; secureBoot = nil; return }
        version = fat.readFile("grub/grub.cfg").flatMap { MultibootFiles.version(inGrubConfig: String(decoding: $0, as: UTF8.self)) }
        secureBoot = fat.find("EFI/BOOT/grubx64_real.efi") != nil
    }
}

/// Facts about the released files.
public enum MultibootFiles {
    /// `VENTOY_VERSION="1.1.19"` in grub.cfg.
    public static func version(inGrubConfig text: String) -> String? {
        guard let r = text.range(of: #"VENTOY_VERSION="([^"]+)""#, options: .regularExpression) else { return nil }
        return String(text[r]).components(separatedBy: "\"").dropFirst().first
    }

    /// Secure Boot support off: the shim, the key manager and the key file go; the plain loaders take the default
    /// names. Returns false if the image doesn't have the expected files.
    @discardableResult
    public static func disableSecureBoot(_ fat: inout FATImage) -> Bool {
        guard fat.find("EFI/BOOT/grubx64_real.efi") != nil else { return false }
        for f in ["EFI/BOOT/BOOTX64.EFI", "EFI/BOOT/mmx64.efi", "ENROLL_THIS_KEY_IN_MOKMANAGER.cer",
                  "EFI/BOOT/grubx64.efi", "EFI/BOOT/MokManager.efi", "EFI/BOOT/grub.efi"] { fat.delete(f) }
        fat.rename("EFI/BOOT/grubx64_real.efi", to: "BOOTX64.EFI")
        if fat.find("EFI/BOOT/grubia32_real.efi") != nil {
            for f in ["EFI/BOOT/BOOTIA32.EFI", "EFI/BOOT/grubia32.efi", "EFI/BOOT/mmia32.efi"] { fat.delete(f) }
            fat.rename("EFI/BOOT/grubia32_real.efi", to: "BOOTIA32.EFI")
        }
        return true
    }

    /// Compares dotted versions ("1.1.19" vs "1.1.2"): -1, 0, 1.
    public static func compare(_ a: String, _ b: String) -> Int {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0 ..< max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p < q ? -1 : 1 }
        }
        return 0
    }
}
