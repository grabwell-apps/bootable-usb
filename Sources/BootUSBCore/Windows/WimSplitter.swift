import Foundation

/// Splits a Windows image (install.wim) into parts small enough for FAT32 (decision D2: our own splitter).
/// Written from Microsoft's published WIM format paper: every part starts with its own header (same set identifier,
/// its part number, the total number of parts, the "spanned" flag); part 1 carries all metadata resources; the
/// compressed file resources are moved into the parts unchanged; each part ends with a lookup table of the
/// resources it holds, and the XML description. Nothing is decompressed or recompressed.
public enum WimSplitter {
    public static let headerSize = 208
    public static let entrySize = 50
    /// Microsoft's documented part size for USB installers (3,800 MB).
    public static let defaultPartSize: UInt64 = 3800 * 1024 * 1024

    static let flagSpanned: UInt32 = 0x08
    static let resMetadata: UInt8 = 0x02

    public enum WimError: Error, Equatable, LocalizedError {
        case notWim, unsupported(String), damaged(String), resourceTooBig(UInt64)
        public var errorDescription: String? {
            switch self {
            case .notWim: return L("This file isn't a Windows image (WIM).")
            case let .unsupported(why): return String(format: L("This Windows image can't be split: %@"), why)
            case let .damaged(why): return String(format: L("The Windows image is damaged: %@"), why)
            case let .resourceTooBig(n):
                return String(format: L("The Windows image holds a single piece of %@, too big for any FAT32 part."), formatBytes(n))
            }
        }
    }

    /// A resource header: where a resource is, how big it is stored and unpacked, and its flags.
    public struct Resource: Equatable, Sendable {
        public var storedSize: UInt64
        public var flags: UInt8
        public var offset: UInt64
        public var originalSize: UInt64

        init(_ d: Data, _ o: Int) {
            let packed = d.le64(o)
            storedSize = packed & 0x00FF_FFFF_FFFF_FFFF
            flags = UInt8(packed >> 56)
            offset = d.le64(o + 8)
            originalSize = d.le64(o + 16)
        }
        init(storedSize: UInt64, flags: UInt8, offset: UInt64, originalSize: UInt64) {
            self.storedSize = storedSize; self.flags = flags; self.offset = offset; self.originalSize = originalSize
        }
        func bytes() -> Data {
            var d = Data()
            d.appendLE(storedSize | UInt64(flags) << 56); d.appendLE(offset); d.appendLE(originalSize)
            return d
        }
        static let empty = Resource(storedSize: 0, flags: 0, offset: 0, originalSize: 0)
    }

    /// One lookup-table entry.
    public struct Entry: Equatable, Sendable {
        public var resource: Resource
        public var partNumber: UInt16
        public var refCount: UInt32
        public var hash: Data   // SHA-1 of the unpacked data (20 bytes)
        public var isMetadata: Bool { resource.flags & WimSplitter.resMetadata != 0 }

        func bytes() -> Data {
            var d = resource.bytes()
            d.appendLE(partNumber); d.appendLE(refCount); d.append(hash)
            return d
        }
    }

    /// What the header and lookup table say.
    public struct Wim: Sendable {
        public var header: Data
        public var flags: UInt32
        public var partNumber: UInt16
        public var totalParts: UInt16
        public var imageCount: UInt32
        public var lookup: Resource
        public var xml: Resource
        public var bootMetadata: Resource
        public var integrity: Resource
        public var entries: [Entry]
    }

    public static func read(_ url: URL) throws -> Wim {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        guard let h = try fh.read(upToCount: headerSize), h.count == headerSize, h.prefix(8) == Data("MSWIM\0\0\0".utf8) else {
            throw WimError.notWim
        }
        let flags = h.le32(16)
        let wim = Wim(header: h, flags: flags, partNumber: h.le16(40), totalParts: h.le16(42), imageCount: h.le32(44),
                      lookup: Resource(h, 48), xml: Resource(h, 72), bootMetadata: Resource(h, 96),
                      integrity: Resource(h, 124), entries: [])
        guard wim.totalParts == 1, wim.partNumber == 1 else { throw WimError.unsupported(L("it is already split")) }
        guard h.le32(8) == UInt32(headerSize) else { throw WimError.unsupported(L("unknown header size")) }
        // Lookup tables are stored unpacked; a packed one means a newer layout we don't know.
        guard wim.lookup.flags & 0x04 == 0, wim.lookup.storedSize % UInt64(entrySize) == 0 else {
            throw WimError.unsupported(L("the lookup table is compressed or in an unknown layout"))
        }
        try fh.seek(toOffset: wim.lookup.offset)
        guard let table = try fh.read(upToCount: Int(wim.lookup.storedSize)), table.count == Int(wim.lookup.storedSize) else {
            throw WimError.damaged(L("the lookup table is cut short"))
        }
        var w = wim
        for i in 0 ..< table.count / entrySize {
            let o = i * entrySize
            let e = Entry(resource: Resource(table, o), partNumber: table.le16(o + 24), refCount: table.le32(o + 26),
                          hash: table.subdata(in: table.startIndex + o + 30 ..< table.startIndex + o + 50))
            if e.resource.flags & 0x01 != 0 { continue }   // free (unused) entry
            w.entries.append(e)
        }
        // Solid resources (LZMS, as in install.esd) span many files and can't be moved one by one.
        if w.entries.contains(where: { $0.resource.flags & 0x10 != 0 }) {
            throw WimError.unsupported(L("it uses solid compression (ESD); such images are usually small enough to copy as they are"))
        }
        return w
    }

    /// Which entries go to which part. Part 1 gets every metadata resource first, then file resources in their
    /// original order fill each part up to `partSize` (header, lookup table and XML included).
    public static func plan(_ wim: Wim, partSize: UInt64) throws -> [[Entry]] {
        let overhead = UInt64(headerSize) + wim.xml.storedSize
        let metadata = wim.entries.filter(\.isMetadata).sorted { $0.resource.offset < $1.resource.offset }
        let files = wim.entries.filter { !$0.isMetadata }.sorted { $0.resource.offset < $1.resource.offset }
        var parts: [[Entry]] = [metadata]
        var used = overhead + metadata.reduce(0) { $0 + $1.resource.storedSize + UInt64(entrySize) }
        for e in files {
            let cost = e.resource.storedSize + UInt64(entrySize)
            if overhead + cost > partSize { throw WimError.resourceTooBig(e.resource.storedSize) }
            if used + cost > partSize {
                parts.append([])
                used = overhead
            }
            parts[parts.count - 1].append(e)
            used += cost
        }
        return parts
    }

    /// Part names as Windows Setup expects them: install.swm, install2.swm, install3.swm …
    public static func partNames(base: String = "install", count: Int) -> [String] {
        (1 ... max(1, count)).map { $0 == 1 ? "\(base).swm" : "\(base)\($0).swm" }
    }

    /// Writes the parts into `folder` (usually the stick's `sources`). `progress` gets bytes copied so far;
    /// `cancelled` is polled between blocks. Returns the part files.
    @discardableResult
    public static func split(_ url: URL, into folder: URL, partSize: UInt64 = defaultPartSize,
                             progress: (UInt64) -> Void = { _ in }, cancelled: () -> Bool = { false },
                             partStarted: (_ number: Int, _ of: Int, _ name: String) -> Void = { _, _, _ in }) throws -> [URL] {
        let wim = try read(url)
        let parts = try plan(wim, partSize: partSize)
        let src = try FileHandle(forReadingFrom: url)
        defer { try? src.close() }
        try src.seek(toOffset: wim.xml.offset)
        guard let xml = try src.read(upToCount: Int(wim.xml.storedSize)), xml.count == Int(wim.xml.storedSize) else {
            throw WimError.damaged(L("the XML description is cut short"))
        }
        let names = partNames(count: parts.count)
        var written: [URL] = []
        var copied: UInt64 = 0
        let bootHash = wim.entries.first { $0.isMetadata && $0.resource.offset == wim.bootMetadata.offset }?.hash
        for (i, entries) in parts.enumerated() {
            let partNo = UInt16(i + 1)
            let out = folder.appendingPathComponent(names[i])
            partStarted(i + 1, parts.count, names[i])
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let dst = try FileHandle(forWritingTo: out)
            written.append(out)
            defer { try? dst.close() }
            try dst.write(contentsOf: Data(count: headerSize))   // filled in last
            var offset = UInt64(headerSize)
            var newEntries: [Entry] = []
            var boot = Resource.empty
            for e in entries {
                try src.seek(toOffset: e.resource.offset)
                var left = e.resource.storedSize
                while left > 0 {
                    if cancelled() { throw CancellationError() }
                    let n = Int(min(left, 8 << 20))
                    guard let chunk = try src.read(upToCount: n), chunk.count == n else {
                        throw WimError.damaged(L("a resource is cut short"))
                    }
                    try dst.write(contentsOf: chunk)
                    left -= UInt64(n)
                    copied += UInt64(n)
                    progress(copied)
                }
                var moved = e
                moved.resource.offset = offset
                moved.partNumber = partNo
                if e.isMetadata && e.hash == bootHash { boot = moved.resource }
                newEntries.append(moved)
                offset += e.resource.storedSize
            }
            let table = newEntries.reduce(into: Data()) { $0.append($1.bytes()) }
            let lookup = Resource(storedSize: UInt64(table.count), flags: wim.lookup.flags, offset: offset, originalSize: UInt64(table.count))
            try dst.write(contentsOf: table)
            offset += UInt64(table.count)
            let xmlRes = Resource(storedSize: UInt64(xml.count), flags: wim.xml.flags, offset: offset, originalSize: wim.xml.originalSize)
            try dst.write(contentsOf: xml)

            var h = wim.header
            h.putLE(wim.flags | flagSpanned, at: 16)
            h.putLE(partNo, at: 40)
            h.putLE(UInt16(parts.count), at: 42)
            h.replaceSubrange(48 ..< 72, with: lookup.bytes())
            h.replaceSubrange(72 ..< 96, with: xmlRes.bytes())
            h.replaceSubrange(96 ..< 120, with: boot.bytes())   // only part 1 holds the boot image's metadata
            h.replaceSubrange(124 ..< 148, with: Resource.empty.bytes())   // the optional integrity table is dropped
            try dst.seek(toOffset: 0)
            try dst.write(contentsOf: h)
            try dst.synchronize()
        }
        return written
    }
}

extension WimSplitter {
    /// Reads every part back and checks that each resource is byte for byte the one in the original image, that
    /// every resource is there once, and that the headers agree. `progress` gets bytes read since the last call.
    public static func verify(parts: [URL], against source: URL, progress: (UInt64) -> Void = { _ in }) throws {
        let original = try read(source)
        var byHash: [Data: Entry] = [:]
        for e in original.entries { byHash[e.hash] = e }
        let src = try FileHandle(forReadingFrom: source)
        defer { try? src.close() }
        var found = Set<Data>()
        for (i, url) in parts.enumerated() {
            let fh = try FileHandle(forReadingFrom: url)
            defer { try? fh.close() }
            _ = fcntl(fh.fileDescriptor, F_NOCACHE, 1)
            guard let h = try fh.read(upToCount: headerSize), h.count == headerSize, h.prefix(8) == Data("MSWIM\0\0\0".utf8),
                  h.le16(40) == UInt16(i + 1), h.le16(42) == UInt16(parts.count),
                  h.subdata(in: 24 ..< 40) == original.header.subdata(in: 24 ..< 40) else {
                throw WimError.damaged(String(format: L("part %d has a wrong header"), i + 1))
            }
            let lookup = Resource(h, 48)
            try fh.seek(toOffset: lookup.offset)
            guard let table = try fh.read(upToCount: Int(lookup.storedSize)), table.count == Int(lookup.storedSize) else {
                throw WimError.damaged(String(format: L("part %d is cut short"), i + 1))
            }
            for k in 0 ..< table.count / entrySize {
                let r = Resource(table, k * entrySize)
                let hash = table.subdata(in: table.startIndex + k * entrySize + 30 ..< table.startIndex + k * entrySize + 50)
                guard let orig = byHash[hash], orig.resource.storedSize == r.storedSize, found.insert(hash).inserted else {
                    throw WimError.damaged(String(format: L("part %d lists an unknown or repeated piece"), i + 1))
                }
                var left = r.storedSize, a = r.offset, b = orig.resource.offset
                while left > 0 {
                    let n = Int(min(left, 8 << 20))
                    try fh.seek(toOffset: a); try src.seek(toOffset: b)
                    guard let x = try fh.read(upToCount: n), let y = try src.read(upToCount: n), x == y else {
                        throw WimError.damaged(String(format: L("part %d differs from the image"), i + 1))
                    }
                    left -= UInt64(n); a += UInt64(n); b += UInt64(n)
                    progress(UInt64(n))
                }
            }
        }
        guard found.count == byHash.count else { throw WimError.damaged(L("some pieces of the image are missing")) }
    }
}

extension Data {
    func le16(_ o: Int) -> UInt16 { UInt16(self[startIndex + o]) | UInt16(self[startIndex + o + 1]) << 8 }
    func le32(_ o: Int) -> UInt32 { UInt32(le16(o)) | UInt32(le16(o + 2)) << 16 }
    func le64(_ o: Int) -> UInt64 { UInt64(le32(o)) | UInt64(le32(o + 4)) << 32 }
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func putLE<T: FixedWidthInteger>(_ v: T, at o: Int) {
        Swift.withUnsafeBytes(of: v.littleEndian) { replaceSubrange(startIndex + o ..< startIndex + o + MemoryLayout<T>.size, with: $0) }
    }
}
