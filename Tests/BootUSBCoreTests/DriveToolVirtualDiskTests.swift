import CryptoKit
import XCTest
@testable import BootUSBCore

/// Drive tools (M7) end to end on disk images attached as virtual disks: the real diskutil and the real writer run,
/// but only in test mode, so nothing but our own images can be touched.
final class DriveToolVirtualDiskTests: XCTestCase {
    var images: TestDiskImages!

    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-tests-\(UUID().uuidString.prefix(8))"))
    }
    override func tearDown() { images?.cleanUp() }

    func target(_ disk: String) throws -> JobTarget {
        let scan = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        return JobTarget(try XCTUnwrap((scan.drives + scan.hidden).first { $0.id == disk }, "\(disk) not offered").info)
    }

    /// Runs one tool through the writer; returns the exit code, the result and the log lines.
    @discardableResult
    func run(_ tool: DriveToolJob, on disks: [String], verify: Bool = true) throws -> (Int32, WriteResult?, [String], String?) {
        var job = WriteJob(imagePath: "", targets: try disks.map(target), verify: verify, eject: true, mode: .driveTool,
                           testImagesFolder: images.folder.path)
        job.tool = tool
        let folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job)
        let code = WriterRun.run(folder: folder, token: job.token, actions: SystemDiskActions(), chunk: 1 << 20)
        let events = folder.readEvents(from: 0).0
        var result: WriteResult?, refused: String?, logs: [String] = []
        for e in events {
            switch e {
            case let .finished(r): result = r
            case let .refused(why): refused = why
            case let .log(l): logs.append(l)
            default: break
            }
        }
        return (code, result, logs, refused)
    }

    func info(_ dev: String) -> [String: Any] { (try? SystemDiskSystem().info(dev)) ?? [:] }

    func readDisk(_ disk: String, at offset: UInt64 = 0, _ count: Int) throws -> Data {
        let fd = open("/dev/r" + disk, O_RDONLY)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        var d = Data(count: count)
        let n = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        return d.prefix(max(0, n))
    }

    func writeDisk(_ disk: String, _ data: Data, at offset: UInt64 = 0) throws {
        _ = try? SystemDiskActions().unmountDisk(disk)
        let fd = open("/dev/r" + disk, O_RDWR)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        _ = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, data.count, off_t(offset)) }
    }

    func testFormatExFATAndTwoMacPartitions() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 64)
        var tool = DriveToolJob(tool: .format)
        tool.fileSystem = .exfat; tool.label = "My Files"
        let (code, result, _, refused) = try run(tool, on: [a])
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        XCTAssertEqual(info(a + "s1")["FilesystemType"] as? String, "exfat")
        XCTAssertEqual(info(a + "s1")["VolumeName"] as? String, "My Files")

        tool.fileSystem = .hfs; tool.scheme = .gpt; tool.partitions = 2; tool.label = "Half"
        XCTAssertEqual(try run(tool, on: [a]).0, 0)
        // Small drives get no EFI partition, so the volumes are s1 and s2 here (s2 and s3 on larger drives).
        let names = [a + "s1", a + "s2", a + "s3"].compactMap { info($0)["VolumeName"] as? String }.filter { $0 != "EFI" }
        XCTAssertEqual(names, ["Half", "Half2"], "two equal partitions")
    }

    func testZeroThenVolumeAndVerify() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 40)
        try writeDisk(a, ImageSourceTests.sample(3 << 20, seed: 9), at: 10 << 20)
        var tool = DriveToolJob(tool: .zero)
        tool.fileSystem = .fat32; tool.label = "clean"
        let (code, result, _, refused) = try run(tool, on: [a])
        XCTAssertEqual(code, 0, "\(String(describing: refused))")
        XCTAssertEqual(result?.outcomes.first?.verified, true, "read back as zeros before the volume was made")
        XCTAssertEqual(try readDisk(a, at: 10 << 20, 3 << 20), Data(count: 3 << 20), "old data gone")
        XCTAssertEqual(info(a + "s1")["VolumeName"] as? String, "CLEAN", "FAT names in capitals")
    }

    func testRestoreClearsBootLeftovers() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 40)
        // A Linux image written byte for byte: its own partition map at the start and data at the end.
        let junk = ImageSourceTests.sample(1 << 20, seed: 3)
        try writeDisk(a, junk)
        try writeDisk(a, junk, at: (40 << 20) - (1 << 20))
        var tool = DriveToolJob(tool: .restore)
        tool.fileSystem = .exfat; tool.label = "USB"
        let (code, result, logs, refused) = try run(tool, on: [a])
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        XCTAssertTrue(logs.contains { $0.contains("removed") })
        XCTAssertEqual(info(a + "s1")["FilesystemType"] as? String, "exfat")
        XCTAssertNotEqual(try readDisk(a, (40 << 20) - (1 << 20)).suffix(1 << 20), junk, "the end was cleared")
    }

    func testCapacityCheckOnARealVirtualDisk() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 24)
        var tool = DriveToolJob(tool: .capacityCheck)
        tool.capacityPasses = 2
        let (code, result, logs, refused) = try run(tool, on: [a])
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        XCTAssertTrue(result?.outcomes.first?.message?.contains("real") == true, "\(String(describing: result))")
        let reportLine = try XCTUnwrap(logs.first { $0.hasPrefix("capacity-report ") })
        let json = reportLine.split(separator: " ", maxSplits: 2).last.map(String.init) ?? ""
        let report = try JSONDecoder().decode(DriveToolEngine.CapacityReport.self, from: Data(json.utf8))
        XCTAssertEqual(report.badBlocks, 0); XCTAssertFalse(report.isFake)
        XCTAssertEqual(info(a + "s1")["FilesystemType"] as? String, "exfat", "a volume again afterwards")
    }

    func testFakeDriveGetsAVolumeOfItsRealSize() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 64)
        _ = try SystemDiskActions().erasePlain(a, fileSystem: .exfat, label: "REAL", scheme: .mbr, partitions: 1, limit: 30 << 20)
        let size = (info(a + "s1")["Size"] as? NSNumber)?.uint64Value ?? 0
        XCTAssertTrue(size > 25 << 20 && size <= 30 << 20, "volume limited to the real size: \(size)")
    }

    func testSaveToImageAndRefuseTheSameDrive() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 16)
        let content = ImageSourceTests.sample(16 << 20, seed: 5)
        try writeDisk(a, content)
        for format in [SaveFormat.img, .vhd, .dmg] {
            var tool = DriveToolJob(tool: .saveImage)
            tool.saveFormat = format
            tool.savePath = images.folder.appendingPathComponent("saved.\(format.rawValue)").path
            let (code, result, _, refused) = try run(tool, on: [a])
            XCTAssertEqual(code, 0, "\(format) \(String(describing: refused)) \(String(describing: result))")
            let saved = try Data(contentsOf: URL(fileURLWithPath: tool.savePath!))
            switch format {
            case .img: XCTAssertEqual(saved, content)
            case .vhd: XCTAssertEqual(saved.prefix(content.count), content); XCTAssertEqual(saved.count, content.count + 512)
            default:
                XCTAssertLessThan(saved.count, content.count, "compressed")
                let files = try FileManager.default.contentsOfDirectory(atPath: images.folder.path)
                XCTAssertFalse(files.contains { $0.hasSuffix(".partial.img") }, "the raw copy is removed")
            }
            XCTAssertTrue(result?.outcomes.first?.message?.contains(SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()) == true)
        }
        // The image can't go onto the drive being saved (B-P10.4).
        _ = try SystemDiskActions().erasePlain(a, fileSystem: .exfat, label: "SELF", scheme: .mbr, partitions: 1, limit: nil)
        let mount = try XCTUnwrap(info(a + "s1")["MountPoint"] as? String)
        var tool = DriveToolJob(tool: .saveImage)
        tool.savePath = mount + "/self.img"
        let (code, _, _, refused) = try run(tool, on: [a])
        XCTAssertEqual(code, 2)
        XCTAssertNotNil(refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mount + "/self.img"))
    }

    func testSavedVHDXWritesBack() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 16)
        let content = ImageSourceTests.sample(6 << 20, seed: 8)
        let src = images.folder.appendingPathComponent("drive.raw")
        try content.write(to: src)
        let vhdx = images.folder.appendingPathComponent("saved.vhdx")
        let fd = open(src.path, O_RDONLY), out = open(vhdx.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        _ = DriveToolEngine.save(from: fd, size: UInt64(content.count), to: out, format: .vhdx, control: WriteControl(), progress: { _ in })
        close(fd); close(out)
        let job = WriteJob(imagePath: vhdx.path, targets: [try target(a)], verify: true, eject: true, testImagesFolder: images.folder.path)
        let folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job)
        let code = WriterRun.run(folder: folder, token: job.token, actions: RecordingDiskActions(), chunk: 1 << 20)
        XCTAssertEqual(code, 0, "\(folder.readEvents(from: 0).0.suffix(2))")
        XCTAssertEqual(try readDisk(a, content.count), content, "the disk's contents, not the container, were written")
    }

    func testCloneOntoALargerDrive() throws {
        let a = try images.attachBlank(name: "source", megabytes: 16)
        let b = try images.attachBlank(name: "target", megabytes: 24)
        let content = ImageSourceTests.sample(16 << 20, seed: 6)
        try writeDisk(a, content)
        try writeDisk(b, ImageSourceTests.sample(1 << 20, seed: 7), at: 23 << 20)
        var tool = DriveToolJob(tool: .clone)
        tool.source = try target(a)
        let (code, result, _, refused) = try run(tool, on: [b])
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        XCTAssertEqual(result?.outcomes.first?.verified, true)
        XCTAssertEqual(try readDisk(b, 16 << 20), content)
        XCTAssertEqual(try readDisk(b, at: 23 << 20, 1 << 20), Data(count: 1 << 20), "old tail cleared")
        // Onto itself, or onto a smaller drive: refused before anything happens.
        XCTAssertEqual(try run(tool, on: [a]).0, 2)
        tool.source = try target(b)
        XCTAssertEqual(try run(tool, on: [a]).0, 2, "16 MB can't hold 24 MB")
    }
}
