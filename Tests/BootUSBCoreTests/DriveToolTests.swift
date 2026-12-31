import CryptoKit
import XCTest
@testable import BootUSBCore

/// Drive tools (M7) on plain files and a simulated fake stick.
final class DriveToolTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-tools-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func file(_ name: String, _ data: Data) throws -> Int32 {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return open(url.path, O_RDWR)
    }

    func testZeroAndSkipEmpty() throws {
        var data = Data(count: 9 << 20)
        data[5 << 20] = 7
        let fd = try file("z", data); defer { close(fd) }
        guard case let .done(skipped) = DriveToolEngine.zero(fd: fd, size: UInt64(data.count), skipEmpty: true, control: WriteControl(), progress: { _ in })
        else { return XCTFail() }
        XCTAssertEqual(skipped, 5 << 20, "the empty first 4 MiB piece and the last 1 MiB were left alone")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("z")), Data(count: 9 << 20))
    }

    func testRealDrivePassesCapacityCheck() throws {
        let fd = try file("ok", Data(count: 6 << 20)); defer { close(fd) }
        guard case let .done(r) = DriveToolEngine.capacityCheck(fd: fd, size: 6 << 20, passes: 2, control: WriteControl(), progress: { _, _ in })
        else { return XCTFail() }
        XCTAssertEqual(r.badBlocks, 0); XCTAssertEqual(r.real, 6 << 20); XCTAssertFalse(r.isFake)
        XCTAssertTrue(CapacityCheck.describe(r).contains("real"))
    }

    func testFakeStickIsFound() {
        // Claims 32 MiB, holds 8 MiB: every address wraps around onto the first 8 MiB, like counterfeit sticks.
        let real = 8 << 20
        var storage = [UInt8](repeating: 0, count: real)
        let r = DriveToolEngine.capacityCheck(size: 32 << 20, passes: 1, control: WriteControl(), progress: { _, _ in },
            write: { p, n, o in
                let at = Int(o) % real
                storage.withUnsafeMutableBytes { _ = memcpy($0.baseAddress! + at, p, n) }
                return nil
            },
            read: { p, n, o in
                let at = Int(o) % real
                storage.withUnsafeBytes { _ = memcpy(p, $0.baseAddress! + at, n) }
                return n
            }, flush: {})
        guard case let .done(rep) = r else { return XCTFail("\(r)") }
        XCTAssertTrue(rep.isFake && rep.wrapsAround, "\(rep)")
        XCTAssertEqual(rep.real, 8 << 20, "the repeat distance is the real size")
        XCTAssertTrue(CapacityCheck.describe(rep).contains("fake"))
    }

    func testFakeStickThatDropsWritesBeyondItsSize() {
        // Claims 32 MiB, keeps 12 MiB; writes beyond are thrown away and reads there return zeros.
        let real = 12 << 20
        var storage = [UInt8](repeating: 0, count: real)
        let r = DriveToolEngine.capacityCheck(size: 32 << 20, passes: 1, control: WriteControl(), progress: { _, _ in },
            write: { p, n, o in
                if Int(o) < real { storage.withUnsafeMutableBytes { _ = memcpy($0.baseAddress! + Int(o), p, n) } }
                return nil
            },
            read: { p, n, o in
                if Int(o) < real { storage.withUnsafeBytes { _ = memcpy(p, $0.baseAddress! + Int(o), n) } } else { memset(p, 0, n) }
                return n
            }, flush: {})
        guard case let .done(rep) = r else { return XCTFail("\(r)") }
        XCTAssertEqual(rep.real, 12 << 20)
        XCTAssertTrue(rep.isFake)
    }

    func testSaveRawVHDAndVHDXWithDigest() throws {
        let drive = ImageSourceTests.sample(5 << 20 + 4096, seed: 4)
        let src = try file("drive", drive); defer { close(src) }
        for format in [SaveFormat.img, .vhd, .vhdx] {
            let out = open(dir.appendingPathComponent("out.\(format.rawValue)").path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
            defer { close(out) }
            guard case let .done(d) = DriveToolEngine.save(from: src, size: UInt64(drive.count), to: out, format: format,
                                                         control: WriteControl(), progress: { _ in }) else { return XCTFail("\(format)") }
            XCTAssertEqual(d, SHA256.hash(data: drive), "\(format)")
            let offset: UInt64 = format == .vhdx ? VirtualDiskFormat.vhdxLayout(size: UInt64(drive.count)).dataOffset : 0
            XCTAssertEqual(DriveToolEngine.digest(fd: out, offset: offset, size: UInt64(drive.count), control: WriteControl(), progress: { _ in }), d)
        }
        let vhdSize = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("out.vhd").path)[.size] as? Int
        XCTAssertEqual(vhdSize, drive.count + 512)
    }
}

/// Virtual hard disks as images (B-P1.7, B-P10.5): what Save to Image makes can be written back.
final class VirtualDiskReaderTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-vdr-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func readAll(_ url: URL) throws -> (ImageFacts, Data) {
        let facts = try ImageSource.inspect(url)
        let src = try ImageSource.open(url, facts: facts)
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = try buf.withUnsafeMutableBytes { try src.read(into: $0) }
            if n == 0 { break }
            out.append(contentsOf: buf[0 ..< n])
        }
        return (facts, out)
    }

    func save(_ drive: Data, as format: SaveFormat) throws -> URL {
        let src = dir.appendingPathComponent("drive")
        try drive.write(to: src)
        let fd = open(src.path, O_RDONLY); defer { close(fd) }
        let url = dir.appendingPathComponent("out.\(format.rawValue)")
        let out = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644); defer { close(out) }
        guard case .done = DriveToolEngine.save(from: fd, size: UInt64(drive.count), to: out, format: format,
                                                control: WriteControl(), progress: { _ in }) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    func testSavedVHDAndVHDXReadBack() throws {
        var drive = ImageSourceTests.sample(3 << 20 + 4096, seed: 11)
        drive[510] = 0x55; drive[511] = 0xAA
        for format in [SaveFormat.vhd, .vhdx] {
            let (facts, data) = try readAll(try save(drive, as: format))
            XCTAssertEqual(facts.format, format == .vhd ? .vhd : .vhdx)
            XCTAssertEqual(facts.imageSize, UInt64(drive.count))
            XCTAssertTrue(facts.hasPartitionTable, "boot marks are seen through the container")
            XCTAssertEqual(data, drive, "\(format)")
        }
    }

    func testVHDXBlockNotPresentReadsAsZeros() throws {
        let drive = ImageSourceTests.sample(40 << 20, seed: 12)   // two 32 MiB blocks
        let url = try save(drive, as: .vhdx)
        let lay = VirtualDiskFormat.vhdxLayout(size: UInt64(drive.count))
        let fh = try FileHandle(forUpdating: url)
        try fh.seek(toOffset: lay.batOffset + 8)   // second payload block: not present
        fh.write(Data(count: 8)); try fh.close()
        let (_, data) = try readAll(url)
        XCTAssertEqual(data.prefix(32 << 20), drive.prefix(32 << 20))
        XCTAssertEqual(data.suffix(8 << 20), Data(count: 8 << 20))
    }

    func testDynamicVHD() throws {
        // Built by hand from the published layout: footer copy, dynamic header, block table, one allocated block.
        let blockSize = 2 << 20, size = UInt64(3 * blockSize)
        var footer = VirtualDiskFormat.vhdFooter(size: size)
        func put(_ d: inout Data, _ v: UInt64, _ at: Int, _ n: Int) { for i in 0 ..< n { d[at + i] = UInt8(v >> (8 * UInt64(n - 1 - i)) & 0xFF) } }
        put(&footer, 512, 16, 8); put(&footer, 3, 60, 4)   // header at 512, dynamic
        var header = Data(count: 1024)
        header.replaceSubrange(0 ..< 8, with: Data("cxsparse".utf8))
        put(&header, UInt64.max, 8, 8); put(&header, 1536, 16, 8); put(&header, 0x10000, 24, 4)
        put(&header, 3, 28, 4); put(&header, UInt64(blockSize), 32, 4)
        var bat = Data(repeating: 0xFF, count: 512)
        let blockAt = 2048                                  // sector 4: bitmap (512 bytes), then data
        put(&bat, UInt64(blockAt / 512), 4, 4)              // block 1 allocated
        let payload = ImageSourceTests.sample(blockSize, seed: 13)
        var file = footer + header + bat
        file += Data(repeating: 0xFF, count: 512) + payload + footer
        let url = dir.appendingPathComponent("dyn.vhd")
        try file.write(to: url)
        let (facts, data) = try readAll(url)
        XCTAssertEqual(facts.format, .vhd)
        XCTAssertEqual(data.count, Int(size))
        XCTAssertEqual(data.prefix(blockSize), Data(count: blockSize))
        XCTAssertEqual(data.subdata(in: blockSize ..< 2 * blockSize), payload)
        XCTAssertEqual(data.suffix(blockSize), Data(count: blockSize))
        // A differencing disk is refused with a plain reason.
        var diff = file
        put(&diff, 4, diff.count - 512 + 60, 4)
        try diff.write(to: url)
        XCTAssertThrowsError(try ImageSource.inspect(url)) { XCTAssertEqual($0 as? VirtualDiskReader.Problem, .differencing) }
    }
}
