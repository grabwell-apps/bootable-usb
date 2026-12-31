import Foundation

/// Windows virtual disk files for "Save to Image" (D10): fixed-size VHD and VHDX, written from Microsoft's published
/// specifications (Virtual Hard Disk Image Format Specification; MS-VHDX). The drive's bytes go in unchanged; these
/// add the headers and tables around them.
public enum VirtualDiskFormat {
    // MARK: VHD (fixed): the raw bytes followed by a 512-byte footer.

    public static func vhdFooter(size: UInt64, uuid: UUID = UUID(), date: Date = Date()) -> Data {
        var f = Data(count: 512)
        func put(_ v: UInt64, _ at: Int, _ n: Int) { for i in 0 ..< n { f[at + i] = UInt8(v >> (8 * UInt64(n - 1 - i)) & 0xFF) } }
        f.replaceSubrange(0 ..< 8, with: Data("conectix".utf8))
        put(2, 8, 4)                        // features: reserved bit always set
        put(0x0001_0000, 12, 4)             // format version 1.0
        put(UInt64.max, 16, 8)              // data offset: none for fixed disks
        let since2000 = date.timeIntervalSince1970 - 946_684_800
        put(UInt64(max(0, since2000)), 24, 4)
        f.replaceSubrange(28 ..< 32, with: Data("gbu ".utf8))
        put(0x0001_0000, 32, 4)             // creator version
        f.replaceSubrange(36 ..< 40, with: Data("Mac ".utf8))
        put(size, 40, 8); put(size, 48, 8)  // original and current size
        let g = geometry(size)
        put(UInt64(g.cylinders), 56, 2); f[58] = UInt8(g.heads); f[59] = UInt8(g.sectorsPerTrack)
        put(2, 60, 4)                       // disk type: fixed
        f.replaceSubrange(68 ..< 84, with: withUnsafeBytes(of: uuid.uuid) { Data($0) })
        let sum = f.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        put(UInt64(~sum), 64, 4)
        return f
    }

    /// CHS geometry as the VHD specification computes it.
    static func geometry(_ size: UInt64) -> (cylinders: Int, heads: Int, sectorsPerTrack: Int) {
        let total = Int(min(size / 512, 65535 * 16 * 255))
        var spt: Int, heads: Int, cth: Int
        if total >= 65535 * 16 * 63 {
            spt = 255; heads = 16; cth = total / spt
        } else {
            spt = 17; cth = total / spt
            heads = max(4, (cth + 1023) / 1024)
            if cth >= heads * 1024 || heads > 16 { spt = 31; heads = 16; cth = total / spt }
            if cth >= heads * 1024 { spt = 63; heads = 16; cth = total / spt }
        }
        return (cth / heads, heads, spt)
    }

    // MARK: VHDX (fixed)

    public static let vhdxBlockSize: UInt64 = 32 << 20
    static let mb: UInt64 = 1 << 20
    static var chunkRatio: UInt64 { (UInt64(1) << 23) * 512 / vhdxBlockSize }

    /// Layout: identifier, headers and region tables in the first MiB; log at 1 MiB (1 MiB); metadata at 2 MiB
    /// (1 MiB); block table at 3 MiB; data blocks from the next whole MiB after it.
    public static func vhdxLayout(size: UInt64) -> (batOffset: UInt64, batLength: UInt64, dataOffset: UInt64, blocks: UInt64, entries: UInt64) {
        let blocks = (size + vhdxBlockSize - 1) / vhdxBlockSize
        let entries = blocks + (blocks == 0 ? 0 : (blocks - 1) / chunkRatio)
        let batLength = max(mb, (entries * 8 + mb - 1) / mb * mb)
        return (3 * mb, batLength, 3 * mb + batLength, blocks, entries)
    }

    /// Everything before the data: write this, then the drive's bytes, then `vhdxPadding` zero bytes.
    public static func vhdxHead(size: UInt64, diskID: UUID = UUID()) -> Data {
        let lay = vhdxLayout(size: size)
        var d = Data(count: Int(lay.dataOffset))
        func le(_ v: UInt64, _ at: Int, _ n: Int) { for i in 0 ..< n { d[at + i] = UInt8(v >> (8 * UInt64(i)) & 0xFF) } }
        func bytes(_ b: Data, _ at: Int) { d.replaceSubrange(at ..< at + b.count, with: b) }
        // File type identifier.
        bytes(Data("vhdxfile".utf8), 0)
        bytes("Grabwell".data(using: .utf16LittleEndian)!, 8)
        // Two headers (64 KiB and 128 KiB), 4 KiB each, CRC-32C over the 4 KiB with the checksum field zero.
        let fileWrite = guidBytes(UUID()), dataWrite = guidBytes(UUID())
        for (n, at) in [(UInt64(1), 64 * 1024), (UInt64(2), 128 * 1024)] {
            bytes(Data("head".utf8), at)
            le(n, at + 8, 8)                       // sequence number
            bytes(fileWrite, at + 16); bytes(dataWrite, at + 32)
            // the log GUID (at +48) stays zero: there is no log to replay
            le(0, at + 64, 2); le(1, at + 66, 2)   // log version 0, version 1
            le(mb, at + 68, 4); le(mb, at + 72, 8) // log length and offset
            le(UInt64(crc32c(d.subdata(in: at ..< at + 4096))), at + 4, 4)
        }
        // Two region tables (192 KiB and 256 KiB), 64 KiB each.
        for at in [192 * 1024, 256 * 1024] {
            bytes(Data("regi".utf8), at)
            le(2, at + 8, 4)
            bytes(guid("2DC27766-F623-4200-9D64-115E9BFD4A08"), at + 16)        // block table
            le(lay.batOffset, at + 32, 8); le(lay.batLength, at + 40, 4); le(1, at + 44, 4)
            bytes(guid("8B7CA206-4790-4B9A-B8FE-575F050F886E"), at + 48)        // metadata
            le(2 * mb, at + 64, 8); le(mb, at + 72, 4); le(1, at + 76, 4)
            le(UInt64(crc32c(d.subdata(in: at ..< at + 65536))), at + 4, 4)
        }
        // Metadata region at 2 MiB: the table, then the items from 64 KiB into the region.
        let m = Int(2 * mb)
        bytes(Data("metadata".utf8), m)
        let items: [(String, Data, UInt32)] = [
            ("CAA16737-FA36-4D43-B3B6-33F0AA44E76B", le32(UInt32(vhdxBlockSize)) + le32(1), 0b100),   // block size; blocks stay allocated
            ("2FA54224-CD1B-4876-B211-5DBED83BF4B8", le64(size), 0b110),                              // virtual disk size
            ("BECA12AB-B2E6-4523-93EF-C309E000C746", guidBytes(diskID), 0b110),                        // disk id
            ("8141BF1D-A96F-4709-BA47-F233A8FAAB5F", le32(512), 0b110),                               // logical sector size
            ("CDA348C7-445D-4471-9CC9-E9885251C556", le32(512), 0b110),                               // physical sector size
        ]
        le(UInt64(items.count), m + 10, 2)
        var itemOffset = 64 * 1024
        for (i, item) in items.enumerated() {
            let e = m + 32 + i * 32
            bytes(guid(item.0), e)
            le(UInt64(itemOffset), e + 16, 4); le(UInt64(item.1.count), e + 20, 4); le(UInt64(item.2), e + 24, 4)
            bytes(item.1, m + itemOffset)
            itemOffset += max(8, item.1.count)
        }
        // Block table: every payload block present, in order; after each `chunkRatio` payload entries comes one
        // sector-bitmap entry, unused here (left zero).
        var block: UInt64 = 0, index: UInt64 = 0
        while block < lay.blocks {
            if (index + 1) % (chunkRatio + 1) == 0 { index += 1; continue }
            let offsetMB = (lay.dataOffset + block * vhdxBlockSize) / mb
            le(6 | offsetMB << 20, Int(lay.batOffset + index * 8), 8)   // state 6: fully present
            block += 1; index += 1
        }
        return d
    }

    /// Zero bytes after the data so the last block is whole (fixed VHDX files hold every block in full).
    public static func vhdxPadding(size: UInt64) -> UInt64 {
        vhdxLayout(size: size).blocks * vhdxBlockSize - size
    }

    static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func le64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    /// A GUID in Microsoft's on-disk order (first three fields little-endian).
    static func guid(_ s: String) -> Data { guidBytes(UUID(uuidString: s)!) }
    static func guidBytes(_ u: UUID) -> Data {
        var b = withUnsafeBytes(of: u.uuid) { Array($0) }
        b[0 ..< 4].reverse(); b[4 ..< 6].reverse(); b[6 ..< 8].reverse()
        return Data(b)
    }

    /// The reverse of `guidBytes`.
    static func uuid(_ d: Data) -> UUID {
        var b = Array(d.prefix(16))
        b[0 ..< 4].reverse(); b[4 ..< 6].reverse(); b[6 ..< 8].reverse()
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    static let crcTable: [UInt32] = (0 ..< 256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0 ..< 8 { c = c & 1 != 0 ? 0x82F6_3B78 ^ (c >> 1) : c >> 1 }
        return c
    }
    /// CRC-32C (Castagnoli), as VHDX uses for its headers and tables.
    public static func crc32c(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return ~c
    }
}
