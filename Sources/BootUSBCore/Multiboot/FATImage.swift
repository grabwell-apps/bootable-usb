import Foundation

/// A FAT16 file system held in memory (M8): reads files and folders, deletes and renames files. Used on the
/// multi-boot boot partition image before it is written (the Secure Boot switch) and to read the version from
/// a drive's boot partition, so that partition is never mounted read-write on the Mac. Written from the public
/// FAT specification (Microsoft FAT: General Overview of On-Disk Format).
public struct FATImage {
    public private(set) var data: Data
    let bytesPerSector: Int, sectorsPerCluster: Int, reservedSectors: Int, fatCount: Int, rootEntries: Int, sectorsPerFAT: Int
    let fatOffset: Int, rootOffset: Int, dataOffset: Int, clusterCount: Int

    public enum Problem: Error, Equatable { case notFAT16, damaged }

    public struct Entry: Equatable {
        public var name: String
        public var isDirectory: Bool
        public var firstCluster: Int
        public var size: Int
        /// Byte offset of the short entry, and of the long-name entries before it.
        var offset: Int
        var longNameOffsets: [Int]
    }

    public init(_ data: Data) throws {
        guard data.count >= 512, data[510] == 0x55, data[511] == 0xAA else { throw Problem.notFAT16 }
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        bytesPerSector = u16(11); sectorsPerCluster = Int(data[13]); reservedSectors = u16(14); fatCount = Int(data[16])
        rootEntries = u16(17); sectorsPerFAT = u16(22)
        let total = u16(19) != 0 ? u16(19) : u32(32)
        guard [512, 1024, 2048, 4096].contains(bytesPerSector), sectorsPerCluster > 0, fatCount > 0, sectorsPerFAT > 0, rootEntries > 0 else {
            throw Problem.notFAT16
        }
        fatOffset = reservedSectors * bytesPerSector
        rootOffset = fatOffset + fatCount * sectorsPerFAT * bytesPerSector
        dataOffset = rootOffset + (rootEntries * 32 + bytesPerSector - 1) / bytesPerSector * bytesPerSector
        clusterCount = (total * bytesPerSector - dataOffset) / (sectorsPerCluster * bytesPerSector)
        guard (4085 ..< 65525).contains(clusterCount), dataOffset < data.count else { throw Problem.notFAT16 }
        self.data = data
    }

    var clusterSize: Int { sectorsPerCluster * bytesPerSector }
    func clusterOffset(_ c: Int) -> Int { dataOffset + (c - 2) * clusterSize }
    func next(_ c: Int) -> Int { Int(data[fatOffset + c * 2]) | Int(data[fatOffset + c * 2 + 1]) << 8 }

    func chain(_ first: Int) -> [Int] {
        var out: [Int] = [], c = first
        while c >= 2, c < clusterCount + 2, out.count <= clusterCount {
            out.append(c)
            let n = next(c)
            if n >= 0xFFF8 || n < 2 { break }
            c = n
        }
        return out
    }

    /// The byte ranges holding a folder's entries (nil = the root folder).
    func regions(_ dir: Entry?) -> [Range<Int>] {
        guard let dir else { return [rootOffset ..< rootOffset + rootEntries * 32] }
        return chain(dir.firstCluster).map { clusterOffset($0) ..< clusterOffset($0) + clusterSize }
    }

    public func list(_ dir: Entry?) -> [Entry] {
        var out: [Entry] = []
        var longParts: [(Int, String)] = [], longOffsets: [Int] = []
        for r in regions(dir) {
            var o = r.lowerBound
            while o + 32 <= r.upperBound, o + 32 <= data.count {
                let first = data[o]
                if first == 0 { return out }
                let attr = data[o + 11]
                if first == 0xE5 { longParts = []; longOffsets = []; o += 32; continue }
                if attr == 0x0F {
                    // Long name piece: 5 + 6 + 2 UTF-16 characters, ordinal in the low bits of the first byte.
                    var units: [UInt16] = []
                    for (s, n) in [(1, 5), (14, 6), (28, 2)] {
                        for k in 0 ..< n { units.append(UInt16(data[o + s + 2 * k]) | UInt16(data[o + s + 2 * k + 1]) << 8) }
                    }
                    let text = String(decoding: units.prefix { $0 != 0 && $0 != 0xFFFF }, as: UTF16.self)
                    longParts.append((Int(first & 0x1F), text)); longOffsets.append(o)
                    o += 32; continue
                }
                if attr & 0x08 == 0 {   // not the volume label
                    let base = String(decoding: data[o ..< o + 8], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    let ext = String(decoding: data[o + 8 ..< o + 11], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    let short = ext.isEmpty ? base : base + "." + ext
                    let long = longParts.sorted { $0.0 < $1.0 }.map(\.1).joined()
                    let cluster = Int(data[o + 26]) | Int(data[o + 27]) << 8
                    let size = Int(data[o + 28]) | Int(data[o + 29]) << 8 | Int(data[o + 30]) << 16 | Int(data[o + 31]) << 24
                    if short != "." && short != ".." {
                        out.append(Entry(name: long.isEmpty ? short : long, isDirectory: attr & 0x10 != 0, firstCluster: cluster,
                                         size: size, offset: o, longNameOffsets: longOffsets))
                    }
                }
                longParts = []; longOffsets = []
                o += 32
            }
        }
        return out
    }

    /// Finds a file or folder by path ("EFI/BOOT/BOOTX64.EFI"), ignoring case like FAT does.
    public func find(_ path: String) -> Entry? {
        var dir: Entry?
        let parts = path.split(separator: "/").map(String.init)
        for (i, p) in parts.enumerated() {
            guard let e = list(dir).first(where: { $0.name.caseInsensitiveCompare(p) == .orderedSame }) else { return nil }
            if i == parts.count - 1 { return e }
            guard e.isDirectory else { return nil }
            dir = e
        }
        return nil
    }

    public func read(_ e: Entry) -> Data {
        var out = Data()
        for c in chain(e.firstCluster) {
            let o = clusterOffset(c)
            out.append(data[o ..< min(o + clusterSize, data.count)])
            if out.count >= e.size { break }
        }
        return out.prefix(e.size)
    }

    public func readFile(_ path: String) -> Data? { find(path).map(read) }

    /// Deletes a file: its entries marked free, its clusters freed in every FAT copy.
    @discardableResult
    public mutating func delete(_ path: String) -> Bool {
        guard let e = find(path), !e.isDirectory else { return false }
        for c in chain(e.firstCluster) {
            for f in 0 ..< fatCount {
                let at = fatOffset + f * sectorsPerFAT * bytesPerSector + c * 2
                data[at] = 0; data[at + 1] = 0
            }
        }
        for o in e.longNameOffsets + [e.offset] { data[o] = 0xE5 }
        return true
    }

    /// Gives a file a new short (8.3) name in the same folder; its long name is dropped. `newName` must fit 8.3.
    @discardableResult
    public mutating func rename(_ path: String, to newName: String) -> Bool {
        guard let e = find(path) else { return false }
        let parts = newName.uppercased().split(separator: ".", maxSplits: 1).map(String.init)
        guard let base = parts.first, base.count <= 8, (parts.count < 2 || parts[1].count <= 3) else { return false }
        let ext = parts.count > 1 ? parts[1] : ""
        let field = Array((base.padding(toLength: 8, withPad: " ", startingAt: 0) + ext.padding(toLength: 3, withPad: " ", startingAt: 0)).utf8)
        guard field.count == 11 else { return false }
        for (i, b) in field.enumerated() { data[e.offset + i] = b }
        data[e.offset + 12] = 0   // no lower-case flags
        for o in e.longNameOffsets { data[o] = 0xE5 }
        return true
    }
}
