import CryptoKit
import XCTest
@testable import BootUSBCore

/// A stand-in multi-boot release made on the fly (tests never download anything): our own boot record, random core
/// bytes, and a 32 MiB FAT16 image holding files with the release's names. Made with hdiutil on a disk image only.
enum FakeRelease {
    static let version = "1.1.99"

    static func run(_ tool: String, _ args: [String]) throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "\(tool) \(args)"]) }
    }

    /// The 32 MiB boot partition image with Ventoy's file names (contents are ours).
    static func bootPartition(in dir: URL) throws -> Data {
        let dmg = dir.appendingPathComponent("efi.dmg"), raw = dir.appendingPathComponent("efi.cdr")
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "32m", "-fs", "MS-DOS FAT16", "-layout", "NONE", "-volname", "VTOYEFI", "-o", dmg.path])
        let mount = dir.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, dmg.path])
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: mount.appendingPathComponent("EFI/BOOT"), withIntermediateDirectories: true)
            try fm.createDirectory(at: mount.appendingPathComponent("grub"), withIntermediateDirectories: true)
            try Data("set VENTOY_VERSION=\"\(version)\"\n".utf8).write(to: mount.appendingPathComponent("grub/grub.cfg"))
            for (name, seed) in [("BOOTX64.EFI", 1), ("grubx64_real.efi", 2), ("mmx64.efi", 3), ("BOOTIA32.EFI", 4),
                                 ("grubia32.efi", 5), ("grubia32_real.efi", 6), ("mmia32.efi", 7), ("BOOTAA64.EFI", 8)] {
                try ImageSourceTests.sample(40_000 + seed * 1000, seed: UInt64(seed)).write(to: mount.appendingPathComponent("EFI/BOOT/" + name))
            }
            try Data("key".utf8).write(to: mount.appendingPathComponent("ENROLL_THIS_KEY_IN_MOKMANAGER.cer"))
        }
        try run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path])
        try run("/usr/bin/hdiutil", ["convert", "-quiet", dmg.path, "-format", "UDTO", "-o", raw.path])
        return try Data(contentsOf: raw)
    }

    static func xz(_ d: Data) throws -> Data { try (d as NSData).compressed(using: .lzma) as Data }

    /// Writes ventoy-<v>-windows.zip and sha256.txt into `dir`; returns the zip.
    static func make(in dir: URL) throws -> URL {
        let root = dir.appendingPathComponent("ventoy-\(version)")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("boot"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("ventoy"), withIntermediateDirectories: true)
        var boot = Data(repeating: 0xEB, count: 512); boot[510] = 0x55; boot[511] = 0xAA
        try boot.write(to: root.appendingPathComponent("boot/boot.img"))
        try xz(ImageSourceTests.sample(2047 * 512, seed: 21)).write(to: root.appendingPathComponent("boot/core.img.xz"))
        try xz(try bootPartition(in: dir)).write(to: root.appendingPathComponent("ventoy/ventoy.disk.img.xz"))
        try Data("\(version)\n".utf8).write(to: root.appendingPathComponent("ventoy/version"))
        let zip = dir.appendingPathComponent(MultibootRelease.zipName(version))
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", root.path, zip.path])
        try "\(try MultibootRelease.sha256(zip))  \(zip.lastPathComponent)\n0000000000000000000000000000000000000000000000000000000000000000  other.tar.gz\n"
            .write(to: dir.appendingPathComponent("sha256.txt"), atomically: true, encoding: .utf8)
        return zip
    }

    static func prepared(in dir: URL) throws -> MultibootRelease.Prepared {
        let zip = try make(in: dir)
        let sum = try MultibootRelease.verify(zip: zip, checksumList: try String(contentsOf: dir.appendingPathComponent("sha256.txt"), encoding: .utf8))
        return try MultibootRelease.prepare(zip: zip, zipSHA256: sum, into: dir.appendingPathComponent("prepared"))
    }
}

final class MultibootUnitTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-mb-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testLayout() throws {
        let gb16: UInt64 = 16_000_000_000
        let g = try MultibootLayout.make(driveBytes: gb16, style: .gpt)
        let n = gb16 / 512
        XCTAssertEqual(g.bootStart % 8, 0, "4 KB aligned")
        XCTAssertLessThanOrEqual(g.bootStart + MultibootLayout.bootSectors, n - 33, "room for the backup GPT")
        XCTAssertGreaterThan(g.bootStart + MultibootLayout.bootSectors + 8, n - 33)
        let m = try MultibootLayout.make(driveBytes: gb16, style: .mbr, reserveBytes: 2 << 30)
        XCTAssertEqual(m.reservedSectors, (2 << 30) / 512)
        XCTAssertEqual(m.defaultClusterBytes(.exfat), 32 << 10)
        XCTAssertEqual(try MultibootLayout.make(driveBytes: 64_000_000_000, style: .mbr).defaultClusterBytes(.exfat), 128 << 10)
        XCTAssertThrowsError(try MultibootLayout.make(driveBytes: 3 << 40, style: .mbr)) { XCTAssertEqual($0 as? MultibootLayout.Problem, .tooLargeForMBR) }
        XCTAssertNoThrow(try MultibootLayout.make(driveBytes: 3 << 40, style: .gpt))
        XCTAssertThrowsError(try MultibootLayout.make(driveBytes: gb16, sectorSize: 4096, style: .gpt)) { XCTAssertEqual($0 as? MultibootLayout.Problem, .fourKNative) }
        XCTAssertThrowsError(try MultibootLayout.make(driveBytes: 40 << 20, style: .gpt))
    }

    func testBootAreaIsRecognised() throws {
        var boot = Data(repeating: 0xEB, count: 512); boot[510] = 0x55; boot[511] = 0xAA
        let core = ImageSourceTests.sample(2047 * 512, seed: 3)
        for style in MultibootStyle.allCases {
            let layout = try MultibootLayout.make(driveBytes: 8_000_000_000, style: style)
            let area = MultibootBootArea.make(layout: layout, fileSystem: .exfat, bootImg: boot, coreImg: core)
            XCTAssertEqual(area.sector0.count, 512)
            let first = area.sector0 + area.primaryGPT + Data(count: max(0, 34 * 512 - 512 - area.primaryGPT.count))
            let found = try XCTUnwrap(MultibootDrive.recognise(firstSectors: first), "\(style)")
            XCTAssertEqual(found.style, style)
            XCTAssertEqual(found.bootStart, layout.bootStart)
            XCTAssertEqual(found.dataSectors, layout.dataSectors)
            XCTAssertFalse(found.gptBootAttributeMissing)
            if style == .gpt {
                XCTAssertEqual(area.core.count, 2014 * 512); XCTAssertEqual(area.core[500], 35); XCTAssertEqual(area.sector0[92], 34)
                XCTAssertEqual(area.backupGPT.count, 33 * 512)
                XCTAssertEqual(MBRTable.parse(area.sector0).first?.type, 0xEE)
            } else {
                XCTAssertEqual(MBRTable.parse(area.sector0).map(\.type), [0x07, 0xEF])
                XCTAssertTrue(MBRTable.parse(area.sector0)[0].active)
            }
        }
        // A plain stick isn't one.
        var plain = Data(count: 34 * 512); plain[510] = 0x55; plain[511] = 0xAA
        plain.replaceSubrange(446 ..< 510, with: MBRTable.bytes([MBRTable.Entry(active: false, type: 0x0C, start: 2048, count: 1_000_000)]))
        XCTAssertNil(MultibootDrive.recognise(firstSectors: plain))
    }

    func testReleaseCheckedPreparedAndTamperFound() throws {
        let p = try FakeRelease.prepared(in: dir)
        XCTAssertEqual(p.version, FakeRelease.version)
        let files = try MultibootRelease.load(p)
        XCTAssertEqual(files.core.count, 2047 * 512)
        XCTAssertEqual(files.disk.count, 32 << 20)
        // A different checksum is refused.
        let zip = dir.appendingPathComponent(MultibootRelease.zipName(FakeRelease.version))
        XCTAssertThrowsError(try MultibootRelease.verify(zip: zip, checksumList: String(repeating: "a", count: 64) + "  " + zip.lastPathComponent))
        XCTAssertThrowsError(try MultibootRelease.verify(zip: zip, checksumList: "nothing here"))
        // A prepared file changed afterwards is refused by the writer's check.
        try Data("x".utf8).write(to: URL(fileURLWithPath: p.folder).appendingPathComponent("boot.img"))
        XCTAssertThrowsError(try MultibootRelease.load(p)) { XCTAssertEqual($0 as? MultibootRelease.Problem, .changed("boot.img")) }
    }

    func testFATReadAndSecureBootEdit() throws {
        let disk = try FakeRelease.bootPartition(in: dir)
        var fat = try FATImage(disk)
        XCTAssertEqual(fat.readFile("grub/grub.cfg").flatMap { MultibootFiles.version(inGrubConfig: String(decoding: $0, as: UTF8.self)) }, FakeRelease.version)
        let realLoader = try XCTUnwrap(fat.readFile("EFI/BOOT/grubx64_real.efi"))
        let realIA32 = try XCTUnwrap(fat.readFile("EFI/BOOT/grubia32_real.efi"))
        XCTAssertTrue(MultibootFiles.disableSecureBoot(&fat))
        let after = try FATImage(fat.data)
        XCTAssertEqual(after.readFile("EFI/BOOT/BOOTX64.EFI"), realLoader)
        XCTAssertEqual(after.readFile("EFI/BOOT/BOOTIA32.EFI"), realIA32)
        for gone in ["EFI/BOOT/grubx64_real.efi", "EFI/BOOT/mmx64.efi", "ENROLL_THIS_KEY_IN_MOKMANAGER.cer", "EFI/BOOT/grubia32.efi",
                     "EFI/BOOT/grubia32_real.efi", "EFI/BOOT/mmia32.efi"] { XCTAssertNil(after.find(gone), gone) }
        XCTAssertNotNil(after.find("EFI/BOOT/BOOTAA64.EFI"), "ARM64 loader stays")
        var drive = MultibootDrive(style: .mbr, dataStart: 2048, dataSectors: 1, bootStart: 2049)
        drive.read(bootPartition: fat.data)
        XCTAssertEqual(drive.secureBoot, false); XCTAssertEqual(drive.version, FakeRelease.version)
        // macOS's own FAT driver agrees: the edited image mounts and the renamed file reads back.
        let edited = dir.appendingPathComponent("edited.img")
        try fat.data.write(to: edited)
        let mount = dir.appendingPathComponent("check")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try FakeRelease.run("/usr/bin/hdiutil", ["attach", "-quiet", "-readonly", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage",
                                                 "-mountpoint", mount.path, edited.path])
        defer { try? FakeRelease.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        XCTAssertEqual(try Data(contentsOf: mount.appendingPathComponent("EFI/BOOT/BOOTX64.EFI")), realLoader)
        let names = try FileManager.default.contentsOfDirectory(atPath: mount.appendingPathComponent("EFI/BOOT").path)
        XCTAssertFalse(names.contains { $0.lowercased() == "grubx64_real.efi" || $0.lowercased() == "mmx64.efi" })
    }

    func testVersionCompare() {
        XCTAssertEqual(MultibootFiles.compare("1.1.19", "1.1.2"), 1)
        XCTAssertEqual(MultibootFiles.compare("1.0.99", "1.1"), -1)
        XCTAssertEqual(MultibootFiles.compare("1.1.19", "1.1.19"), 0)
        XCTAssertEqual(MultibootRelease.checksums("ABC  x\n\(String(repeating: "Ab", count: 32))  ventoy-1-windows.zip").count, 1)
    }
}

/// Install, update and reformat on virtual disks through the real writer (test mode, no admin rights).
final class MultibootVirtualDiskTests: XCTestCase {
    var images: TestDiskImages!
    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-tests-\(UUID().uuidString.prefix(8))"))
    }
    override func tearDown() { images?.cleanUp() }

    func info(_ dev: String) -> [String: Any] { (try? SystemDiskSystem().info(dev)) ?? [:] }

    @discardableResult
    func run(_ mb: MultibootJob, on disk: String) throws -> (Int32, WriteResult?, String?) {
        let scan = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        let t = JobTarget(try XCTUnwrap(scan.drives.first { $0.id == disk }).info)
        var job = WriteJob(imagePath: "", targets: [t], verify: true, eject: true, mode: .multiboot, testImagesFolder: images.folder.path)
        job.multiboot = mb
        let folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job)
        let code = WriterRun.run(folder: folder, token: job.token, actions: SystemDiskActions())
        var result: WriteResult?, refused: String?
        for e in folder.readEvents(from: 0).0 {
            if case let .finished(r) = e { result = r }
            if case let .refused(why) = e { refused = why }
        }
        return (code, result, refused)
    }

    func onDrive(_ disk: String) throws -> MultibootDrive? {
        let fd = open("/dev/r" + disk, O_RDONLY); defer { close(fd) }
        var first = Data(count: 34 * 512)
        _ = first.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 34 * 512, 0) }
        guard var m = MultibootDrive.recognise(firstSectors: first) else { return nil }
        var boot = Data(count: 32 << 20)
        _ = boot.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 32 << 20, off_t(m.bootStart * 512)) }
        m.read(bootPartition: boot)
        return m
    }

    func testInstallGPTUpdateKeepsFilesAndReformat() throws {
        let release = try FakeRelease.prepared(in: images.folder.appendingPathComponent("release"))
        let a = try images.attachBlank(name: "stick", megabytes: 160)
        var mb = MultibootJob(action: .install)
        mb.style = .gpt; mb.secureBoot = false; mb.release = release
        let (code, result, refused) = try run(mb, on: a)
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        XCTAssertEqual(info(a + "s1")["FilesystemType"] as? String, "exfat")
        XCTAssertEqual(info(a + "s1")["VolumeName"] as? String, "Ventoy")
        XCTAssertEqual((info(a + "s2")["Size"] as? NSNumber)?.intValue, 32 << 20)
        var drive = try XCTUnwrap(try onDrive(a), "recognised by the same rules Ventoy uses")
        XCTAssertEqual(drive.style, .gpt); XCTAssertEqual(drive.version, FakeRelease.version); XCTAssertEqual(drive.secureBoot, false)
        let fd = open("/dev/r" + a, O_RDONLY)
        var s0 = Data(count: 512); _ = s0.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 512, 0) }; close(fd)

        // A file on the data partition survives an update (which turns Secure Boot support on).
        let mp = try XCTUnwrap(info(a + "s1")["MountPoint"] as? String)
        let iso = ImageSourceTests.sample(3 << 20, seed: 31)
        try iso.write(to: URL(fileURLWithPath: mp + "/linux.iso"))
        mb.action = .update; mb.secureBoot = true
        let (code2, r2, ref2) = try run(mb, on: a)
        XCTAssertEqual(code2, 0, "\(String(describing: ref2)) \(String(describing: r2))")
        drive = try XCTUnwrap(try onDrive(a))
        XCTAssertEqual(drive.secureBoot, true)
        let fd2 = open("/dev/r" + a, O_RDONLY)
        var s0b = Data(count: 512); _ = s0b.withUnsafeMutableBytes { pread(fd2, $0.baseAddress, 512, 0) }; close(fd2)
        XCTAssertEqual(s0b.subdata(in: 384 ..< 512), s0.subdata(in: 384 ..< 512), "disk id, signature and table kept")
        SystemDiskActions().mountVolume(a + "s1")
        let mp2 = try XCTUnwrap(info(a + "s1")["MountPoint"] as? String)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: mp2 + "/linux.iso")), iso, "images stay on update")

        // Seen the same way without administrator rights: the layout from macOS, the files from the boot partition.
        let seen = try XCTUnwrap(MultibootInspect.layout(a, system: SystemDiskSystem()))
        XCTAssertEqual(seen.style, .gpt)
        XCTAssertEqual(seen.dataStart, drive.dataStart); XCTAssertEqual(seen.bootStart, drive.bootStart)
        var bootMP = info(a + "s2")["MountPoint"] as? String
        var mountedHere = false
        if bootMP?.isEmpty != false { bootMP = SystemDiskActions().mountReadOnly(a + "s2"); mountedHere = true }
        let files = MultibootInspect.readBootFiles(try XCTUnwrap(bootMP))
        XCTAssertEqual(files.version, FakeRelease.version); XCTAssertTrue(files.secureBoot)
        if mountedHere { SystemDiskActions().unmountVolume(a + "s2") }
        // The library copies onto the real exFAT partition without "._" files.
        let src = images.folder.appendingPathComponent("w.iso")
        try ImageSourceTests.sample(1 << 20, seed: 5).write(to: src)
        _ = try MultibootLibrary.copy(src, into: mp2, checksumFile: true, cancelled: { false }, progress: { _ in })
        XCTAssertEqual(MultibootLibrary.items(on: mp2).map(\.path).sorted(), ["linux.iso", "w.iso"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mp2 + "/._w.iso"))
        var cfg = MultibootConfig.sample
        cfg.setPairs("menu_alias", value: "alias", [("/w.iso", "Windows")])
        try cfg.save(volume: mp2, backup: true)
        XCTAssertEqual(try MultibootConfig.load(volume: mp2).pairs("menu_alias", value: "alias").first?.value, "Windows")

        // Reformat the data partition only.
        var re = MultibootJob(action: .reformat); re.fileSystem = .fat32; re.label = "multi"
        let (code3, _, ref3) = try run(re, on: a)
        XCTAssertEqual(code3, 0, "\(String(describing: ref3))")
        XCTAssertEqual(info(a + "s1")["FilesystemType"] as? String, "msdos")
        XCTAssertEqual(try onDrive(a)?.version, FakeRelease.version, "boot partition untouched")
    }

    /// Ventoy's real release, when a local copy is given (never downloaded by the tests): checked, prepared,
    /// installed on a virtual disk with Secure Boot off, recognised and read back without root.
    /// BOOTUSB_VENTOY_ZIP names ventoy-1.1.19-windows.zip, with the release's sha256.txt next to it.
    func testRealReleaseWhenPresent() throws {
        let path = ProcessInfo.processInfo.environment["BOOTUSB_VENTOY_ZIP"] ?? ""
        try XCTSkipIf(path.isEmpty || !FileManager.default.fileExists(atPath: path), "no local copy of the real release (BOOTUSB_VENTOY_ZIP)")
        let zip = URL(fileURLWithPath: path), dir = zip.deletingLastPathComponent()
        let sums = try String(contentsOf: dir.appendingPathComponent("sha256.txt"), encoding: .utf8)
        let sha = try MultibootRelease.verify(zip: zip, checksumList: sums)
        let release = try MultibootRelease.prepare(zip: zip, zipSHA256: sha, into: images.folder.appendingPathComponent("real"))
        XCTAssertEqual(release.version, "1.1.19")
        var fat = try FATImage(try MultibootRelease.load(release).disk)
        XCTAssertTrue(MultibootFiles.disableSecureBoot(&fat), "the real boot partition has the signed shim chain")
        let a = try images.attachBlank(name: "real", megabytes: 200)
        var mb = MultibootJob(action: .install)
        mb.secureBoot = false; mb.release = release
        let (code, result, refused) = try run(mb, on: a)
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        let drive = try XCTUnwrap(try onDrive(a))
        XCTAssertEqual(drive.version, "1.1.19"); XCTAssertEqual(drive.secureBoot, false)
        XCTAssertNotNil(MultibootInspect.layout(a, system: SystemDiskSystem()))
        mb.action = .update; mb.secureBoot = true
        let (code2, _, ref2) = try run(mb, on: a)
        XCTAssertEqual(code2, 0, "\(String(describing: ref2))")
        XCTAssertEqual(try onDrive(a)?.secureBoot, true)
    }

    /// The real Download step against GitHub, with the app's own code (opt-in: BOOTUSB_NETWORK_TEST=1, only with the
    /// user's go): newest release, checksum list and GitHub digest, the four files, then an install on a virtual disk.
    func testRealGitHubDownload() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BOOTUSB_NETWORK_TEST"] == "1", "network test is opt-in")
        let base = images.folder.appendingPathComponent("Ventoy")
        let api = try MultibootRelease.latest(fromAPI: try await SystemMultibootFetcher().data(from: MultibootRelease.latestAPI))
        print("GITHUB latest=\(api.version) zip=\(api.zipURL.absoluteString) digest=\(api.zipDigest ?? "none") sums=\(api.checksumsURL.absoluteString)")
        let got = try await MultibootRelease.fetchLatest(fetcher: SystemMultibootFetcher(), base: base) { print("STEP \($0)") }
        XCTAssertFalse(got.alreadyHad)
        XCTAssertEqual(got.prepared.version, api.version)
        print("PREPARED version=\(got.prepared.version) zipSHA256=\(got.prepared.zipSHA256)")
        XCTAssertNotNil(try? MultibootRelease.load(got.prepared))
        let again = try await MultibootRelease.fetchLatest(fetcher: SystemMultibootFetcher(), base: base)
        XCTAssertTrue(again.alreadyHad, "a version already here isn't downloaded again")
        let a = try images.attachBlank(name: "gh", megabytes: 200)
        var mb = MultibootJob(action: .install)
        mb.style = .gpt; mb.release = got.prepared
        let (code, result, refused) = try run(mb, on: a)
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        let drive = try XCTUnwrap(try onDrive(a))
        XCTAssertEqual(drive.version, api.version); XCTAssertEqual(drive.secureBoot, true)
        XCTAssertNotNil(MultibootInspect.layout(a, system: SystemDiskSystem()))
    }

    func testInstallMBRAndRefusals() throws {
        let release = try FakeRelease.prepared(in: images.folder.appendingPathComponent("release"))
        let a = try images.attachBlank(name: "stick", megabytes: 96)
        var up = MultibootJob(action: .update); up.release = release
        XCTAssertEqual(try run(up, on: a).0, 2, "an empty stick can't be updated")
        var mb = MultibootJob(action: .install); mb.release = release
        let (code, result, refused) = try run(mb, on: a)
        XCTAssertEqual(code, 0, "\(String(describing: refused)) \(String(describing: result))")
        let drive = try XCTUnwrap(try onDrive(a))
        XCTAssertEqual(drive.style, .mbr); XCTAssertEqual(drive.secureBoot, true)
        // A changed release file is refused before the drive is touched.
        try Data("x".utf8).write(to: URL(fileURLWithPath: release.folder).appendingPathComponent("core.img"))
        let (code2, _, why) = try run(mb, on: a)
        XCTAssertEqual(code2, 2); XCTAssertTrue(why?.contains("changed") == true)
        XCTAssertNotNil(try onDrive(a), "still the finished drive")
        // Too small.
        let tiny = try images.attachBlank(name: "tiny", megabytes: 40)
        mb.release = try FakeRelease.prepared(in: images.folder.appendingPathComponent("release2"))
        XCTAssertEqual(try run(mb, on: tiny).0, 2)
    }
}
