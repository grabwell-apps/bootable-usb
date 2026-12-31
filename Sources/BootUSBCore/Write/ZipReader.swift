import Foundation

/// Finds the one disk image inside a zip archive and reads it (stored or deflated; ZIP64 for entries over 4 GB).
/// Written from the public zip file format note (PKWARE APPNOTE): end record, central directory, local header.
public enum ZipReader {
    public struct Entry: Equatable, Sendable {
        public var name: String
        public var method: Int
        public var compressedSize: UInt64
        public var uncompressedSize: UInt64
        public var localHeaderOffset: UInt64
    }

    static func u16(_ d: Data, _ o: Int) -> UInt64 { UInt64(d[d.startIndex + o]) | UInt64(d[d.startIndex + o + 1]) << 8 }
    static func u32(_ d: Data, _ o: Int) -> UInt64 { u16(d, o) | u16(d, o + 2) << 16 }
    static func u64(_ d: Data, _ o: Int) -> UInt64 { u32(d, o) | u32(d, o + 4) << 32 }

    static func readAt(_ fh: FileHandle, _ offset: UInt64, _ count: Int) throws -> Data {
        try fh.seek(toOffset: offset)
        let d = try fh.read(upToCount: count) ?? Data()
        guard d.count == count else { throw ImageError.corrupt(L("the zip archive is cut short")) }
        return d
    }

    /// Every file entry in the archive.
    public static func entries(in url: URL) throws -> [Entry] {
        let fh: FileHandle
        do { fh = try FileHandle(forReadingFrom: url) } catch { throw ImageError.cannotOpen(error.localizedDescription) }
        defer { try? fh.close() }
        let size = try fh.seekToEnd()
        let tailLen = Int(min(size, 65_557))
        let tail = try readAt(fh, size - UInt64(tailLen), tailLen)
        guard let eocd = stride(from: tailLen - 22, through: 0, by: -1).first(where: { u32(tail, $0) == 0x0605_4b50 }) else {
            throw ImageError.corrupt(L("the zip archive has no directory"))
        }
        var count = u16(tail, eocd + 10)
        var cdSize = u32(tail, eocd + 12)
        var cdOffset = u32(tail, eocd + 16)
        // ZIP64: a locator sits just before the end record.
        if eocd >= 20, u32(tail, eocd - 20) == 0x0706_4b50 {
            let z64 = try readAt(fh, u64(tail, eocd - 20 + 8), 56)
            guard u32(z64, 0) == 0x0606_4b50 else { throw ImageError.corrupt("zip64") }
            count = u64(z64, 32); cdSize = u64(z64, 40); cdOffset = u64(z64, 48)
        }
        guard cdSize < 64 << 20, cdOffset + cdSize <= size else { throw ImageError.corrupt(L("the zip directory is damaged")) }
        let cd = try readAt(fh, cdOffset, Int(cdSize))
        var out: [Entry] = []
        var p = 0
        for _ in 0 ..< count {
            guard p + 46 <= cd.count, u32(cd, p) == 0x0201_4b50 else { throw ImageError.corrupt(L("the zip directory is damaged")) }
            let method = Int(u16(cd, p + 10))
            var comp = u32(cd, p + 20), uncomp = u32(cd, p + 24)
            let nameLen = Int(u16(cd, p + 28)), extraLen = Int(u16(cd, p + 30)), commentLen = Int(u16(cd, p + 32))
            var offset = u32(cd, p + 42)
            guard p + 46 + nameLen + extraLen <= cd.count else { throw ImageError.corrupt(L("the zip directory is damaged")) }
            let name = String(decoding: cd.subdata(in: cd.startIndex + p + 46 ..< cd.startIndex + p + 46 + nameLen), as: UTF8.self)
            // ZIP64 extra field: the values that read 0xFFFFFFFF above, in this order.
            var e = p + 46 + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd {
                let id = u16(cd, e), len = Int(u16(cd, e + 2))
                if id == 1 {
                    var q = e + 4
                    if uncomp == 0xFFFF_FFFF, q + 8 <= e + 4 + len { uncomp = u64(cd, q); q += 8 }
                    if comp == 0xFFFF_FFFF, q + 8 <= e + 4 + len { comp = u64(cd, q); q += 8 }
                    if offset == 0xFFFF_FFFF, q + 8 <= e + 4 + len { offset = u64(cd, q); q += 8 }
                }
                e += 4 + len
            }
            if !name.hasSuffix("/") {
                out.append(Entry(name: name, method: method, compressedSize: comp, uncompressedSize: uncomp, localHeaderOffset: offset))
            }
            p += 46 + nameLen + extraLen + commentLen
        }
        return out
    }

    /// The single disk image in the archive (by extension; macOS resource-fork folders ignored).
    public static func findImage(in url: URL) throws -> Entry {
        let images = try entries(in: url).filter { e in
            !e.name.hasPrefix("__MACOSX/") && !(e.name as NSString).lastPathComponent.hasPrefix("._")
                && ImageSource.imageExtensions.contains((e.name as NSString).pathExtension.lowercased())
        }
        if images.isEmpty { throw ImageError.zipHasNoImage }
        if images.count > 1 { throw ImageError.zipHasSeveralImages(images.map(\.name)) }
        return images[0]
    }

    /// A reader for one entry's uncompressed bytes.
    public static func open(_ url: URL, entry: Entry) throws -> ByteSource {
        let fh: FileHandle
        do { fh = try FileHandle(forReadingFrom: url) } catch { throw ImageError.cannotOpen(error.localizedDescription) }
        let local = try readAt(fh, entry.localHeaderOffset, 30)
        try? fh.close()
        guard u32(local, 0) == 0x0403_4b50 else { throw ImageError.corrupt(L("the zip archive is damaged")) }
        let dataStart = entry.localHeaderOffset + 30 + u16(local, 26) + u16(local, 28)
        let file = try FileSource(url, offset: dataStart, length: entry.compressedSize)
        switch entry.method {
        case 0: return file
        case 8: return try ZlibSource(file, gzip: false)
        default: throw ImageError.zipMethod(entry.method)
        }
    }
}
