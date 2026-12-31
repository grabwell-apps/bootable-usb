import Compression
import CSysCompression
import CZstd
import Foundation

/// What an image file is, from its first and last bytes (never from the name alone).
public enum ImageFormat: String, Codable, Sendable {
    case raw          // written as it is: .img, .iso, .raw, .bin, .wic …
    case gzip, bzip2, xz, zstd, zip
    case appleDiskImage  // .dmg: converted to a raw image first (decompress-first step)
    case macInstallerApp // "Install macOS ….app": made into a drive by Apple's createinstallmedia (D9)
    case vhd, vhdx       // Windows virtual hard disks: their contents are written (B-P1.7, B-P10.5)

    public var isCompressed: Bool { ![.raw, .macInstallerApp, .vhd, .vhdx].contains(self) }
    public var label: String {
        switch self {
        case .raw: return L("Disk image")
        case .gzip: return L("gzip-compressed image")
        case .bzip2: return L("bzip2-compressed image")
        case .xz: return L("xz-compressed image")
        case .zstd: return L("Zstandard-compressed image")
        case .zip: return L("Image inside a zip archive")
        case .appleDiskImage: return L("Apple disk image")
        case .macInstallerApp: return L("macOS installer")
        case .vhd: return L("Windows virtual disk (VHD)")
        case .vhdx: return L("Windows virtual disk (VHDX)")
        }
    }
}

/// What the app found when it looked at an image (B-P1.10).
public struct ImageFacts: Equatable, Sendable {
    public var format: ImageFormat
    public var fileSize: UInt64
    /// Size once decompressed, when the file says so (zip, zstd, raw); nil when only writing will tell.
    public var imageSize: UInt64?
    /// ISO 9660 file system present (CD001 at sector 16).
    public var isISO: Bool
    /// A boot record (55 AA) or GPT header in the first sectors: the image can boot when written byte for byte.
    public var hasPartitionTable: Bool
    /// The entry used inside a zip archive.
    public var zipEntry: String?
    /// ISO only: the volume name, and the size the ISO says it has (B-P1.14: smaller file = cut short).
    public var volumeLabel: String?
    public var declaredSize: UInt64?
    /// A Windows installer: the size of sources/install.wim (or .esd) and which one it is.
    public var windowsImageSize: UInt64? = nil
    public var windowsImageIsESD = false
    /// Editions in the Windows image, from its XML description (empty when unreadable).
    public var windowsEditions: [WindowsEdition] = []
    /// The ISO brings its own answer file (autounattend.xml or sources/$OEM$/$$/Panther/unattend.xml, B-P5.28).
    public var hasOwnAnswerFile = false
    /// A macOS installer app (format .macInstallerApp).
    public var macInstaller: MacInstallerInfo? = nil
    public var isWindows: Bool { windowsImageSize != nil }
    /// The ISO also carries a UDF file system (Microsoft's ISOs keep their files only there).
    public var hasUDF = false
    /// ISO only: whether its files include UEFI start files (EFI/BOOT/BOOT*.EFI). nil when the app can't tell
    /// without mounting (files kept only in UDF), or for other kinds of image.
    public var hasEFIBoot: Bool? = nil
    /// Copying the files can start a computer: not when the ISO is known to have no UEFI start files.
    public var fileCopyCanStart: Bool { hasEFIBoot != false }

    public init(format: ImageFormat, fileSize: UInt64, imageSize: UInt64?, isISO: Bool = false,
                hasPartitionTable: Bool = false, zipEntry: String? = nil, volumeLabel: String? = nil, declaredSize: UInt64? = nil) {
        self.format = format; self.fileSize = fileSize; self.imageSize = imageSize; self.isISO = isISO
        self.hasPartitionTable = hasPartitionTable; self.zipEntry = zipEntry
        self.volumeLabel = volumeLabel; self.declaredSize = declaredSize
    }

    /// An ISO that also carries a boot record or GPT ("hybrid"): can be written byte for byte (B-P4.2).
    public var isHybridISO: Bool { isISO && hasPartitionTable }
    /// How many bytes are missing when the ISO file is shorter than it says (a download cut short).
    public var missingBytes: UInt64? {
        guard format == .raw, let d = declaredSize, d > fileSize else { return nil }
        return d - fileSize
    }
}

public enum ImageError: Error, Equatable, LocalizedError {
    case cannotOpen(String)
    case unreadable(String)
    case corrupt(String)
    case zipHasNoImage
    case zipHasSeveralImages([String])
    case zipMethod(Int)
    case needsConversion
    case archive(String)
    case virtualHardDisk

    public var errorDescription: String? {
        switch self {
        case let .cannotOpen(why): return String(format: L("The image can't be opened: %@"), why)
        case let .unreadable(why): return String(format: L("The image can't be read: %@"), why)
        case let .corrupt(why): return String(format: L("The image is damaged: %@"), why)
        case .zipHasNoImage: return L("The zip archive holds no disk image.")
        case let .zipHasSeveralImages(names):
            return String(format: L("The zip archive holds several images (%@). Unzip it and choose one."), names.joined(separator: ", "))
        case let .zipMethod(m): return String(format: L("The zip archive uses a compression method this app can't read (%d)."), m)
        case .needsConversion: return L("This Apple disk image must be converted first.")
        case .virtualHardDisk:
            return L("This is a Windows virtual hard disk (VHD or VHDX). Convert it to a raw image (.img) first, for example with qemu-img.")
        case let .archive(kind):
            return String(format: L("This is a %@ archive, not a disk image. Extract it first, then choose the image inside."), kind)
        }
    }
}

/// A stream of image bytes (decompressed when needed), read in order once.
public protocol ByteSource: AnyObject {
    /// Fills up to `buffer.count` bytes; 0 means the end.
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int
    /// How far through the file on disk the reader is (compressed bytes), for progress before the image size is known.
    var fileBytesRead: UInt64 { get }
}

public enum ImageSource {
    static let imageExtensions: Set<String> = ["img", "iso", "raw", "bin", "dsk", "wic", "hddimg", "sdcard", "rpi-sdimg", "image"]

    /// Looks at the file's bytes and says what it is. Reads at most a few KB plus a zip's central directory.
    public static func inspect(_ url: URL) throws -> ImageFacts {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            let info = try MacInstaller.inspect(url)
            var f = ImageFacts(format: .macInstallerApp, fileSize: info.appBytes, imageSize: info.requiredBytes)
            f.macInstaller = info
            return f
        }
        let fh: FileHandle
        do { fh = try FileHandle(forReadingFrom: url) } catch { throw ImageError.cannotOpen(error.localizedDescription) }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        try? fh.seek(toOffset: 0)
        let head = (try? fh.read(upToCount: 64 * 1024)) ?? Data()
        var tail = Data()
        if size >= 512 { try? fh.seek(toOffset: size - 512); tail = (try? fh.read(upToCount: 512)) ?? Data() }

        func starts(_ bytes: [UInt8]) -> Bool { head.count >= bytes.count && Array(head.prefix(bytes.count)) == bytes }
        if starts([0x1f, 0x8b]) { return ImageFacts(format: .gzip, fileSize: size, imageSize: nil) }
        if starts([0x42, 0x5a, 0x68]) { return ImageFacts(format: .bzip2, fileSize: size, imageSize: nil) }
        if starts([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]) { return ImageFacts(format: .xz, fileSize: size, imageSize: nil) }
        if starts([0x28, 0xb5, 0x2f, 0xfd]) {
            let n = head.withUnsafeBytes { ZSTD_getFrameContentSize($0.baseAddress, $0.count) }
            let known = n != ZSTD_CONTENTSIZE_UNKNOWN && n != ZSTD_CONTENTSIZE_ERROR
            return ImageFacts(format: .zstd, fileSize: size, imageSize: known ? UInt64(n) : nil)
        }
        if starts([0x50, 0x4b, 0x03, 0x04]) {
            let entry = try ZipReader.findImage(in: url)
            // Look inside the stored or deflated entry for the same boot marks as a plain image.
            var facts = ImageFacts(format: .zip, fileSize: size, imageSize: entry.uncompressedSize, zipEntry: entry.name)
            if let src = try? ZipReader.open(url, entry: entry) {
                let probe = readPrefix(src, 64 * 1024)
                facts.isISO = Self.isISO(probe); facts.hasPartitionTable = Self.hasPartitionTable(probe)
            }
            return facts
        }
        // Archives this app doesn't open are refused, never written as they are.
        if starts([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c]) { throw ImageError.archive("7-Zip") }
        if starts(Array("Rar!".utf8)) { throw ImageError.archive("RAR") }
        // Virtual hard disks (Windows): macOS can't open them, and writing one as it is gives a broken drive.
        if starts(Array("vhdxfile".utf8)) || (tail.count == 512 && tail.prefix(8) == Data("conectix".utf8)) {
            guard let layout = try VirtualDiskReader.layout(url) else { throw ImageError.virtualHardDisk }
            var facts = ImageFacts(format: layout.kind == .vhdx ? .vhdx : .vhd, fileSize: size, imageSize: layout.virtualSize)
            let probe = readPrefix(try VirtualDiskSource(url, layout: layout), 64 * 1024)
            facts.isISO = isISO(probe); facts.hasPartitionTable = hasPartitionTable(probe)
            return facts
        }
        if head.count >= 262, head.subdata(in: 257 ..< 262) == Data("ustar".utf8) { throw ImageError.archive("tar") }
        if tail.count == 512, tail.prefix(4) == Data("koly".utf8) {
            return ImageFacts(format: .appleDiskImage, fileSize: size, imageSize: nil)
        }
        var facts = ImageFacts(format: .raw, fileSize: size, imageSize: size, isISO: isISO(head), hasPartitionTable: hasPartitionTable(head))
        if facts.isISO, head.count >= 0x8082 {
            // Primary volume descriptor (ECMA-119): volume name at 40, block count at 80, block size at 128.
            let pvd = head.subdata(in: 0x8000 ..< 0x8082)
            facts.volumeLabel = String(decoding: pvd.subdata(in: 40 ..< 72), as: UTF8.self).trimmingCharacters(in: .whitespaces.union(.controlCharacters))
            let blocks = ZipReader.u32(pvd, 80), blockSize = ZipReader.u16(pvd, 128)
            if blocks > 0, blockSize >= 512 { facts.declaredSize = blocks * blockSize }
            facts.hasUDF = (16 ..< 32).contains { k in
                let o = k * 2048 + 1
                guard head.count >= o + 5 else { return false }
                let id = head.subdata(in: o ..< o + 5)
                return id == Data("NSR02".utf8) || id == Data("NSR03".utf8)
            }
            // Files kept only in UDF can't be seen here: then the answer waits (nil) rather than a wrong "no".
            let efi = ISODirectory.hasEFIBoot(in: url)
            facts.hasEFIBoot = efi ? true : (facts.hasUDF ? nil : false)
            if let w = ISODirectory.windowsImage(in: url) {
                facts.windowsImageSize = w.size
                facts.windowsImageIsESD = w.name.hasSuffix(".ESD")
                facts.windowsEditions = (try? WimInfo.editions(url, offset: w.offset)) ?? []
                facts.hasOwnAnswerFile = ISODirectory.find("autounattend.xml", in: url) != nil
            }
        }
        return facts
    }

    static func isISO(_ d: Data) -> Bool {
        d.count >= 0x8006 && d.subdata(in: 0x8001 ..< 0x8006) == Data("CD001".utf8)
    }

    static func hasPartitionTable(_ d: Data) -> Bool {
        let mbr = d.count >= 512 && d[510] == 0x55 && d[511] == 0xAA
        let gpt = d.count >= 520 && d.subdata(in: 512 ..< 520) == Data("EFI PART".utf8)
        return mbr || gpt
    }

    static func readPrefix(_ src: ByteSource, _ n: Int) -> Data {
        var out = Data(count: n), got = 0
        out.withUnsafeMutableBytes { buf in
            while got < n, let r = try? src.read(into: UnsafeMutableRawBufferPointer(rebasing: buf[got...])), r > 0 { got += r }
        }
        return out.prefix(got)
    }

    /// Opens a reader that yields the image's bytes, decompressing on the fly.
    public static func open(_ url: URL, facts: ImageFacts) throws -> ByteSource {
        switch facts.format {
        case .raw: return try FileSource(url)
        case .gzip: return try ZlibSource(FileSource(url), gzip: true)
        case .bzip2: return try Bzip2Source(FileSource(url))
        case .xz: return try XzSource(FileSource(url))
        case .zstd: return try ZstdSource(FileSource(url))
        case .zip: return try ZipReader.open(url, entry: ZipReader.findImage(in: url))
        case .appleDiskImage: throw ImageError.needsConversion
        case .macInstallerApp: throw MacInstaller.Problem.notAnInstaller
        case .vhd, .vhdx:
            guard let layout = try VirtualDiskReader.layout(url) else { throw ImageError.virtualHardDisk }
            return try VirtualDiskSource(url, layout: layout)
        }
    }
}

/// Plain file reader.
public final class FileSource: ByteSource {
    let fd: Int32
    public private(set) var fileBytesRead: UInt64 = 0
    var limit: UInt64?

    public init(_ url: URL, offset: UInt64 = 0, length: UInt64? = nil) throws {
        fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ImageError.cannotOpen(String(cString: strerror(errno))) }
        if offset > 0, lseek(fd, off_t(offset), SEEK_SET) < 0 { Darwin.close(fd); throw ImageError.unreadable(String(cString: strerror(errno))) }
        limit = length
    }
    deinit { Darwin.close(fd) }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        var want = buffer.count
        if let limit { want = Int(min(UInt64(want), limit - fileBytesRead)) }
        if want == 0 { return 0 }
        while true {
            let n = Darwin.read(fd, buffer.baseAddress, want)
            if n < 0 {
                if errno == EINTR { continue }
                throw ImageError.unreadable(String(cString: strerror(errno)))
            }
            fileBytesRead += UInt64(n)
            return n
        }
    }
}

/// Shared input buffering for the decoders below.
class InputBuffer {
    let input: ByteSource
    var buf = [UInt8](repeating: 0, count: 1 << 20)
    var start = 0, end = 0
    var eof = false
    init(_ input: ByteSource) { self.input = input }
    var fileBytesRead: UInt64 { input.fileBytesRead }
    var available: Int { end - start }
    func refill() throws {
        guard start == end, !eof else { return }
        let n = try buf.withUnsafeMutableBytes { try input.read(into: $0) }
        start = 0; end = n
        if n == 0 { eof = true }
    }
}

/// gzip (several members in a row allowed) or raw deflate (zip entries).
final class ZlibSource: InputBuffer, ByteSource {
    var stream = z_stream()
    var finished = false
    let gzip: Bool

    init(_ input: ByteSource, gzip: Bool) throws {
        self.gzip = gzip
        super.init(input)
        let bits: Int32 = gzip ? 15 + 16 : -15
        guard inflateInit2_(&stream, bits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ImageError.unreadable("zlib")
        }
    }
    deinit { inflateEnd(&stream) }

    func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !finished else { return 0 }
        while true {
            try refill()
            if available == 0 && eof {
                if gzip && stream.total_in == 0 { finished = true; return 0 }  // clean end after a member
                throw ImageError.corrupt(L("the compressed data ends too early"))
            }
            let produced: Int = try buf.withUnsafeMutableBytes { inp in
                stream.next_in = inp.baseAddress!.advanced(by: start).assumingMemoryBound(to: Bytef.self)
                stream.avail_in = uInt(available)
                stream.next_out = out.baseAddress!.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(out.count)
                let rc = inflate(&stream, Z_NO_FLUSH)
                start = end - Int(stream.avail_in)
                let n = out.count - Int(stream.avail_out)
                switch rc {
                case Z_STREAM_END:
                    if gzip { inflateReset(&stream); stream.total_in = 0 } else { finished = true }
                case Z_OK, Z_BUF_ERROR: break
                default: throw ImageError.corrupt(stream.msg.map { String(cString: $0) } ?? "inflate \(rc)")
                }
                return n
            }
            if produced > 0 { return produced }
            if finished { return 0 }
        }
    }
}

/// bzip2 (several streams in a row allowed).
final class Bzip2Source: InputBuffer, ByteSource {
    var stream = bz_stream()
    var finished = false
    var inStream = false

    override init(_ input: ByteSource) { super.init(input) }
    deinit { if inStream { BZ2_bzDecompressEnd(&stream) } }

    func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !finished else { return 0 }
        while true {
            try refill()
            if !inStream {
                if available == 0 && eof { finished = true; return 0 }
                stream = bz_stream()
                guard BZ2_bzDecompressInit(&stream, 0, 0) == BZ_OK else { throw ImageError.unreadable("bzip2") }
                inStream = true
            }
            if available == 0 && eof { throw ImageError.corrupt(L("the compressed data ends too early")) }
            let produced: Int = try buf.withUnsafeMutableBytes { inp in
                stream.next_in = inp.baseAddress!.advanced(by: start).assumingMemoryBound(to: CChar.self)
                stream.avail_in = UInt32(available)
                stream.next_out = out.baseAddress!.assumingMemoryBound(to: CChar.self)
                stream.avail_out = UInt32(out.count)
                let rc = BZ2_bzDecompress(&stream)
                start = end - Int(stream.avail_in)
                if rc == BZ_STREAM_END { BZ2_bzDecompressEnd(&stream); inStream = false }
                else if rc != BZ_OK { throw ImageError.corrupt("bzip2 \(rc)") }
                return out.count - Int(stream.avail_out)
            }
            if produced > 0 { return produced }
        }
    }
}

/// xz through Apple's Compression framework (LZMA2 in the xz container).
final class XzSource: InputBuffer, ByteSource {
    var stream: compression_stream
    var finished = false

    override init(_ input: ByteSource) {
        stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                    src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        super.init(input)
        compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA)
    }
    deinit { compression_stream_destroy(&stream) }

    func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !finished else { return 0 }
        while true {
            try refill()
            let produced: Int = try buf.withUnsafeMutableBytes { inp in
                stream.src_ptr = UnsafePointer(inp.baseAddress!.advanced(by: start).assumingMemoryBound(to: UInt8.self))
                stream.src_size = available
                stream.dst_ptr = out.baseAddress!.assumingMemoryBound(to: UInt8.self)
                stream.dst_size = out.count
                let rc = compression_stream_process(&stream, eof ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                start = end - stream.src_size
                switch rc {
                case COMPRESSION_STATUS_END: finished = true
                case COMPRESSION_STATUS_OK: break
                default: throw ImageError.corrupt("xz")
                }
                return out.count - stream.dst_size
            }
            if produced > 0 || finished { return produced }
            if eof && available == 0 { throw ImageError.corrupt(L("the compressed data ends too early")) }
        }
    }
}

/// Zstandard (several frames in a row allowed).
final class ZstdSource: InputBuffer, ByteSource {
    let dctx: OpaquePointer
    var lastHint = 1

    override init(_ input: ByteSource) {
        dctx = ZSTD_createDStream()
        ZSTD_initDStream(dctx)
        super.init(input)
    }
    deinit { ZSTD_freeDStream(dctx) }

    func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        while true {
            try refill()
            if available == 0 && eof {
                if lastHint == 0 { return 0 }
                throw ImageError.corrupt(L("the compressed data ends too early"))
            }
            let produced: Int = try buf.withUnsafeMutableBytes { inp in
                var i = ZSTD_inBuffer(src: inp.baseAddress!.advanced(by: start), size: available, pos: 0)
                var o = ZSTD_outBuffer(dst: out.baseAddress, size: out.count, pos: 0)
                let rc = ZSTD_decompressStream(dctx, &o, &i)
                if ZSTD_isError(rc) != 0 { throw ImageError.corrupt(String(cString: ZSTD_getErrorName(rc))) }
                lastHint = rc
                start += i.pos
                return o.pos
            }
            if produced > 0 { return produced }
        }
    }
}
