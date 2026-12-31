import CSysCompression
import Foundation

/// MBR partition entries (public IBM PC partition table layout).
public enum MBRTable {
    public struct Entry: Equatable, Sendable {
        public var active: Bool, type: UInt8, start: UInt32, count: UInt32
        public init(active: Bool, type: UInt8, start: UInt32, count: UInt32) {
            self.active = active; self.type = type; self.start = start; self.count = count
        }
    }

    /// The 64 bytes at offset 446 of sector 0 (CHS fields set to "beyond CHS", as for every modern drive).
    public static func bytes(_ entries: [Entry]) -> Data {
        var d = Data(count: 64)
        for (i, e) in entries.prefix(4).enumerated() {
            let o = i * 16
            d[o] = e.active ? 0x80 : 0
            d[o + 1] = 0xFE; d[o + 2] = 0xFF; d[o + 3] = 0xFF
            d[o + 4] = e.type
            d[o + 5] = 0xFE; d[o + 6] = 0xFF; d[o + 7] = 0xFF
            for k in 0 ..< 4 { d[o + 8 + k] = UInt8(e.start >> (8 * UInt32(k)) & 0xFF); d[o + 12 + k] = UInt8(e.count >> (8 * UInt32(k)) & 0xFF) }
        }
        return d
    }

    public static func parse(_ sector0: Data) -> [Entry] {
        guard sector0.count >= 512, sector0[510] == 0x55, sector0[511] == 0xAA else { return [] }
        return (0 ..< 4).compactMap { i in
            let o = sector0.startIndex + 446 + i * 16
            let start = (0 ..< 4).reduce(UInt32(0)) { $0 | UInt32(sector0[o + 8 + $1]) << (8 * UInt32($1)) }
            let count = (0 ..< 4).reduce(UInt32(0)) { $0 | UInt32(sector0[o + 12 + $1]) << (8 * UInt32($1)) }
            let type = sector0[o + 4]
            return type == 0 ? nil : Entry(active: sector0[o] == 0x80, type: type, start: start, count: count)
        }
    }
}

/// GUID partition tables (UEFI specification, chapter 5), 512-byte sectors.
public enum GPTTable {
    public static let basicData = UUID(uuidString: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7")!
    public static let entryCount = 128

    public struct Partition: Equatable, Sendable {
        public var type: UUID, unique: UUID, first: UInt64, last: UInt64, attributes: UInt64, name: String
        public init(type: UUID, unique: UUID = UUID(), first: UInt64, last: UInt64, attributes: UInt64 = 0, name: String) {
            self.type = type; self.unique = unique; self.first = first; self.last = last; self.attributes = attributes; self.name = name
        }
    }

    public static func crc32(_ d: Data) -> UInt32 {
        d.withUnsafeBytes { UInt32(CSysCompression.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))) }
    }

    static func le(_ v: UInt64, _ n: Int) -> Data { Data((0 ..< n).map { UInt8(v >> (8 * UInt64($0)) & 0xFF) }) }

    public static func entriesData(_ parts: [Partition]) -> Data {
        var d = Data(count: entryCount * 128)
        for (i, p) in parts.enumerated() {
            let o = i * 128
            d.replaceSubrange(o ..< o + 16, with: VirtualDiskFormat.guidBytes(p.type))
            d.replaceSubrange(o + 16 ..< o + 32, with: VirtualDiskFormat.guidBytes(p.unique))
            d.replaceSubrange(o + 32 ..< o + 40, with: le(p.first, 8))
            d.replaceSubrange(o + 40 ..< o + 48, with: le(p.last, 8))
            d.replaceSubrange(o + 48 ..< o + 56, with: le(p.attributes, 8))
            let name = Array(p.name.utf16.prefix(36))
            for (k, u) in name.enumerated() { d[o + 56 + 2 * k] = UInt8(u & 0xFF); d[o + 57 + 2 * k] = UInt8(u >> 8) }
        }
        return d
    }

    static func header(current: UInt64, backup: UInt64, totalSectors: UInt64, disk: UUID, entriesLBA: UInt64, entriesCRC: UInt32) -> Data {
        var h = Data(count: 512)
        h.replaceSubrange(0 ..< 8, with: Data("EFI PART".utf8))
        h.replaceSubrange(8 ..< 12, with: le(0x0001_0000, 4))
        h.replaceSubrange(12 ..< 16, with: le(92, 4))
        h.replaceSubrange(24 ..< 32, with: le(current, 8))
        h.replaceSubrange(32 ..< 40, with: le(backup, 8))
        h.replaceSubrange(40 ..< 48, with: le(34, 8))
        h.replaceSubrange(48 ..< 56, with: le(totalSectors - 34, 8))
        h.replaceSubrange(56 ..< 72, with: VirtualDiskFormat.guidBytes(disk))
        h.replaceSubrange(72 ..< 80, with: le(entriesLBA, 8))
        h.replaceSubrange(80 ..< 84, with: le(UInt64(entryCount), 4))
        h.replaceSubrange(84 ..< 88, with: le(128, 4))
        h.replaceSubrange(88 ..< 92, with: le(UInt64(entriesCRC), 4))
        h.replaceSubrange(16 ..< 20, with: le(UInt64(crc32(h.prefix(92))), 4))
        return h
    }

    /// Sectors 1–33 (header + entries) and the last 33 sectors (entries + backup header).
    public static func build(totalSectors n: UInt64, partitions: [Partition], disk: UUID = UUID()) -> (primary: Data, backup: Data) {
        let entries = entriesData(partitions)
        let crc = crc32(entries)
        let primary = header(current: 1, backup: n - 1, totalSectors: n, disk: disk, entriesLBA: 2, entriesCRC: crc) + entries
        let backup = entries + header(current: n - 1, backup: 1, totalSectors: n, disk: disk, entriesLBA: n - 33, entriesCRC: crc)
        return (primary, backup)
    }

    /// The protective MBR entry: one 0xEE partition from sector 1 over the disk (capped at 32 bits).
    public static func protectiveEntry(totalSectors n: UInt64) -> MBRTable.Entry {
        MBRTable.Entry(active: false, type: 0xEE, start: 1, count: UInt32(min(n - 1, 0xFFFF_FFFF)))
    }

    /// Reads partitions from sectors 1… (header at the start of `data`, entries right after it). Nil if not a valid GPT.
    public static func parse(_ data: Data) -> [Partition]? {
        guard data.count >= 512 + entryCount * 128, data.prefix(8) == Data("EFI PART".utf8) else { return nil }
        var h = data.prefix(92)
        let sum = UInt32(h[16]) | UInt32(h[17]) << 8 | UInt32(h[18]) << 16 | UInt32(h[19]) << 24
        h.replaceSubrange(16 ..< 20, with: Data(count: 4))
        guard crc32(h) == sum else { return nil }
        func u64(_ d: Data, _ o: Int) -> UInt64 { (0 ..< 8).reduce(0) { $0 | UInt64(d[d.startIndex + o + $1]) << (8 * UInt64($1)) } }
        let entries = data.subdata(in: data.startIndex + 512 ..< data.startIndex + 512 + entryCount * 128)
        var out: [Partition] = []
        for i in 0 ..< entryCount {
            let o = i * 128
            let type = entries.subdata(in: o ..< o + 16)
            if type == Data(count: 16) { continue }
            var units: [UInt16] = []
            for k in 0 ..< 36 { units.append(UInt16(entries[o + 56 + 2 * k]) | UInt16(entries[o + 57 + 2 * k]) << 8) }
            out.append(Partition(type: VirtualDiskFormat.uuid(type), unique: VirtualDiskFormat.uuid(entries.subdata(in: o + 16 ..< o + 32)),
                                 first: u64(entries, o + 32), last: u64(entries, o + 40), attributes: u64(entries, o + 48),
                                 name: String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)))
        }
        return out
    }
}
