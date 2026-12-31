import XCTest
@testable import BootUSBCore

/// Runs the real tools, but only on small disk images attached as virtual disks in a temporary folder (the user's
/// rule: never a real disk). Reading `diskutil info` of the Mac's own disks is read-only. Set BOOTUSB_SKIP_IMAGES=1 to
/// skip these.
final class VirtualDiskTests: XCTestCase {
    var images: TestDiskImages!

    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-tests-\(UUID().uuidString.prefix(8))"))
    }

    override func tearDown() { images?.cleanUp() }

    func testScannerOffersOnlyOurImagesInTestMode() throws {
        let a = try images.attachBlank(name: "stick-a", megabytes: 16)
        let b = try images.attachBlank(name: "stick-b", megabytes: 24)
        let system = SystemDiskSystem()
        let scan = DriveScanner(system: system, testGuard: images.guardian).scan()
        XCTAssertEqual(scan.drives.map(\.id), [a, b], "smallest first, and nothing but our images")
        for d in scan.drives {
            XCTAssertEqual(d.verdict, .offered(badges: [.testImage], hidden: false))
            XCTAssertTrue(d.info.isVirtual)
        }
    }

    func testRealModeRefusesImages() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 16)
        let scan = DriveScanner(system: SystemDiskSystem()).scan()
        XCTAssertFalse(scan.drives.contains { $0.id == a })
        XCTAssertFalse(scan.hidden.contains { $0.id == a })
        XCTAssertTrue(scan.refused.contains { $0.id == a && $0.verdict == .refused(.virtualDisk) })
    }

    func testGuardRefusesTheStartupDisk() throws {
        let system = SystemDiskSystem()
        guard let dev = system.volumeDevice(forPath: "/") else { return XCTFail("no device for /") }
        let scanner = DriveScanner(system: system)
        let disks = scanner.wholeDisks(forDevice: dev)
        XCTAssertFalse(disks.isEmpty)
        for d in disks { XCTAssertThrowsError(try images.guardian.check(d, system: system)) }
        XCTAssertFalse(scanner.systemDisks().isEmpty, "the startup disk must be found")
    }

    func testGuardAcceptsAttachedImageAndRefusesAfterDetach() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 16)
        XCTAssertNoThrow(try images.guardian.check("/dev/r\(a)", system: SystemDiskSystem()))
        images.detach(a)
        XCTAssertThrowsError(try images.guardian.check("/dev/r\(a)", system: SystemDiskSystem()))
    }
}

/// The whole writer job on real virtual disks: test mode, no admin rights, no real drive.
final class WriterVirtualDiskTests: XCTestCase {
    var images: TestDiskImages!

    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-tests-\(UUID().uuidString.prefix(8))"))
    }
    override func tearDown() { images?.cleanUp() }

    func makeJob(_ imageURL: URL, _ disks: [String]) throws -> (JobFolder, WriteJob) {
        let scan = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        let targets = try disks.map { d in JobTarget(try XCTUnwrap(scan.drives.first { $0.id == d }).info) }
        let job = WriteJob(imagePath: imageURL.path, targets: targets, verify: true, eject: true,
                           testImagesFolder: images.folder.path)
        return (try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job), job)
    }

    func readDisk(_ disk: String, _ count: Int) throws -> Data {
        let fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/r" + disk))
        defer { try? fh.close() }
        let whole = (count + 4095) / 4096 * 4096   // raw devices read whole sectors only
        return (try fh.read(upToCount: whole) ?? Data()).prefix(count)
    }

    func testWriterWritesAndVerifiesTwoVirtualDisksFromAGzipImage() throws {
        let a = try images.attachBlank(name: "stick-a", megabytes: 16)
        let b = try images.attachBlank(name: "stick-b", megabytes: 16)
        let original = ImageSourceTests.sample(5 << 20 + 300)
        let raw = images.folder.appendingPathComponent("linux.img")
        try original.write(to: raw)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip"); p.arguments = ["-k", raw.path]
        try p.run(); p.waitUntilExit()
        let (folder, job) = try makeJob(URL(fileURLWithPath: raw.path + ".gz"), [a, b])
        let actions = RecordingDiskActions()
        let code = WriterRun.run(folder: folder, token: job.token, actions: actions, chunk: 1 << 20)
        let (events, _) = folder.readEvents(from: 0)
        guard case let .finished(result)? = events.last else { return XCTFail("no result: \(events.suffix(3))") }
        XCTAssertEqual(code, 0, "\(result)")
        XCTAssertEqual(Set(result.succeeded.map(\.id)), [a, b])
        XCTAssertTrue(result.outcomes.allSatisfy { $0.verified == true })
        XCTAssertEqual(actions.calls.sorted(), ["unmount \(a)", "unmount \(b)"], "test mode never ejects")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.job.path), "a job is accepted once")
        for d in [a, b] { XCTAssertEqual(try readDisk(d, original.count), original) }
        // Running the same job again is refused: the job file is gone.
        XCTAssertEqual(WriterRun.run(folder: folder, token: job.token, actions: actions), 2)
    }

    func testWriterRefusesADiskThatIsNotATestImage() throws {
        let a = try images.attachBlank(name: "stick", megabytes: 16)
        let raw = images.folder.appendingPathComponent("x.img")
        try ImageSourceTests.sample(1 << 20).write(to: raw)
        var (folder, job) = try makeJob(raw, [a])
        // Swap in the startup disk behind the app's back: the writer's own scan never offers it.
        job.targets = [JobTarget(bsdName: "disk0", selectionKey: job.targets[0].selectionKey, size: 1, name: "Startup")]
        folder.remove()
        folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job)
        let actions = RecordingDiskActions()
        XCTAssertEqual(WriterRun.run(folder: folder, token: job.token, actions: actions), 2)
        XCTAssertTrue(actions.calls.isEmpty, "nothing unmounted, nothing written")
        guard case .refused? = folder.readEvents(from: 0).0.last else { return XCTFail("not refused") }
    }

    func testWriterProgramEndToEnd() throws {
        let writer = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Writer")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: writer.path), "Writer not built")
        let a = try images.attachBlank(name: "stick", megabytes: 16)
        let original = ImageSourceTests.sample(2 << 20)
        let raw = images.folder.appendingPathComponent("y.img")
        try original.write(to: raw)
        let (folder, job) = try makeJob(raw, [a])
        let p = Process(); p.executableURL = writer; p.arguments = [folder.url.path, job.token]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "\(folder.readEvents(from: 0).0.suffix(2))")
        XCTAssertEqual(try readDisk(a, original.count), original)
    }
}

/// File-copy mode on a real virtual disk: erase as FAT32, copy an ISO's files, verify.
final class FileCopyVirtualDiskTests: XCTestCase {
    var images: TestDiskImages!
    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-tests-\(UUID().uuidString.prefix(8))"))
    }
    override func tearDown() { images?.cleanUp() }

    func testWriterCopiesAnISOsFilesToAVirtualDisk() throws {
        let src = images.folder.appendingPathComponent("isosrc")
        let files: [String: Data] = ["EFI/BOOT/BOOTX64.EFI": ImageSourceTests.sample(200_000, seed: 3),
                                     "boot/grub/grub.cfg": Data("menuentry test {}".utf8),
                                     "casper/filesystem.squashfs": ImageSourceTests.sample(3 << 20, seed: 4)]
        for (rel, data) in files {
            let url = src.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let iso = images.folder.appendingPathComponent("live.iso")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "TESTLIVE", "-o", iso.path, src.path]
        try p.run(); p.waitUntilExit()
        try XCTSkipIf(p.terminationStatus != 0, "hdiutil makehybrid unavailable")

        let stick = try images.attachBlank(name: "stick", megabytes: 64)
        let scan = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        let target = try XCTUnwrap(scan.drives.first { $0.id == stick })
        // Extra files from a zip, copied on top (B-P1.16): one new file and one replacing the ISO's grub.cfg.
        let extra = images.folder.appendingPathComponent("extra")
        try FileManager.default.createDirectory(at: extra.appendingPathComponent("drivers"), withIntermediateDirectories: true)
        try Data("driver".utf8).write(to: extra.appendingPathComponent("drivers/x.inf"))
        try FileManager.default.createDirectory(at: extra.appendingPathComponent("boot/grub"), withIntermediateDirectories: true)
        try Data("menuentry custom {}".utf8).write(to: extra.appendingPathComponent("boot/grub/grub.cfg"))
        let zip = images.folder.appendingPathComponent("extra.zip")
        let d = Process(); d.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        d.arguments = ["-c", "-k", "--norsrc", extra.path, zip.path]; try d.run(); d.waitUntilExit()
        var job = WriteJob(imagePath: iso.path, targets: [JobTarget(target.info)], verify: true, eject: true, mode: .fileCopy,
                           label: "MYDRIVE", testImagesFolder: images.folder.path)
        job.extraFilesZip = zip.path
        let folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job)
        let code = WriterRun.run(folder: folder, token: job.token)
        let events = folder.readEvents(from: 0).0
        guard case let .finished(result)? = events.last else { return XCTFail("no result: \(events.suffix(3))") }
        XCTAssertEqual(code, 0, "\(result)")
        XCTAssertEqual(result.succeeded.first?.verified, true)
        // The stick now holds a FAT32 volume with the same files.
        let info = try SystemDiskSystem().info(stick + "s1")
        let mount = try XCTUnwrap(info["MountPoint"] as? String)
        XCTAssertEqual(info["FilesystemType"] as? String, "msdos")
        XCTAssertEqual(info["VolumeName"] as? String, "MYDRIVE")
        var expected = files
        expected["boot/grub/grub.cfg"] = Data("menuentry custom {}".utf8)
        expected["drivers/x.inf"] = Data("driver".utf8)
        for (rel, data) in expected { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: mount + "/" + rel)), data, rel) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.url.appendingPathComponent("extras").path), "unpacked extras removed")
    }
}

/// Windows mode on a real virtual disk: install.wim split into install.swm parts (made small for the test).
final class WindowsVirtualDiskTests: XCTestCase {
    var images: TestDiskImages!
    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-tests-\(UUID().uuidString.prefix(8))"))
    }
    override func tearDown() { images?.cleanUp() }

    func tool(_ path: String, _ args: [String], cwd: URL) throws -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.currentDirectoryURL = cwd
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit(); return p.terminationStatus
    }

    func testWindowsISOWithSplitImage() throws {
        let z = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"].first { FileManager.default.isExecutableFile(atPath: $0) }
        try XCTSkipIf(z == nil, "7-Zip not installed")
        let src = images.folder.appendingPathComponent("winsrc")
        let payload = images.folder.appendingPathComponent("payload")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        var inside: [String: Data] = [:]
        for i in 1 ... 5 { inside["f\(i).bin"] = ImageSourceTests.sample(60_000 * i, seed: UInt64(10 + i)) }
        for (n, d) in inside { try d.write(to: payload.appendingPathComponent(n)) }
        try FileManager.default.createDirectory(at: src.appendingPathComponent("sources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("efi/boot"), withIntermediateDirectories: true)
        XCTAssertEqual(try tool(z!, ["a", "-twim", src.appendingPathComponent("sources/install.wim").path, "."], cwd: payload), 0)
        try Data(count: 4096).write(to: src.appendingPathComponent("efi/boot/bootx64.efi"))
        try Data("setup".utf8).write(to: src.appendingPathComponent("setup.exe"))
        let iso = images.folder.appendingPathComponent("win.iso")
        XCTAssertEqual(try tool("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "CCCOMA_X64FRE", "-o", iso.path, src.path], cwd: images.folder), 0)

        // Recognised as Windows from the ISO's directory, without mounting it.
        let facts = try ImageSource.inspect(iso)
        XCTAssertTrue(facts.isWindows)
        XCTAssertEqual(KnownImages.suggestedMode(facts), .windows)
        XCTAssertFalse(KnownImages.offersFileCopy(facts))

        // Like Microsoft's ISOs: files only in UDF, the ISO 9660 tree nearly empty. Found by a read-only mount.
        let udf = images.folder.appendingPathComponent("win-udf.iso")
        XCTAssertEqual(try tool("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-udf", "-hide-iso", "*", "-default-volume-name", "CCCOMA_X64FRE", "-o", udf.path, src.path], cwd: images.folder), 0)
        let udfFacts = try ImageSource.inspect(udf)
        XCTAssertTrue(udfFacts.isISO && udfFacts.hasUDF, "\(udfFacts)")
        if !udfFacts.isWindows {
            XCTAssertEqual(ISODirectory.windowsImageByMounting(udf, actions: SystemDiskActions())?.path.lowercased(), "sources/install.wim")
        }

        let stick = try images.attachBlank(name: "stick", megabytes: 64)
        let scan = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        let target = try XCTUnwrap(scan.drives.first { $0.id == stick })
        var job = WriteJob(imagePath: iso.path, targets: [JobTarget(target.info)], verify: true, eject: true, mode: .windows,
                           label: "WINSETUP", testImagesFolder: images.folder.path)
        job.testSplitAbove = 100_000
        job.testPartSize = 400_000
        var setup = WindowsSetupOptions()
        setup.localAccount = true; setup.userName = "Tester"; setup.skipPrivacyQuestions = true
        job.windowsSetup = setup
        let folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job)
        let code = WriterRun.run(folder: folder, token: job.token)
        guard case let .finished(result)? = folder.readEvents(from: 0).0.last else { return XCTFail("no result") }
        XCTAssertEqual(code, 0, "\(result)")
        XCTAssertEqual(result.succeeded.first?.verified, true)
        let mount = try XCTUnwrap(try SystemDiskSystem().info(stick + "s1")["MountPoint"] as? String)
        let sources = try FileManager.default.contentsOfDirectory(atPath: mount + "/sources").filter { !$0.hasPrefix(".") }.sorted()
        XCTAssertTrue(sources.contains("install.swm") && sources.contains("install2.swm"), "\(sources)")
        XCTAssertFalse(sources.contains { $0.lowercased() == "install.wim" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount + "/setup.exe"))
        // The answer file with the chosen options sits at the root (D7).
        let answer = try String(contentsOfFile: mount + "/autounattend.xml", encoding: .utf8)
        XCTAssertTrue(XMLParser(data: Data(answer.utf8)).parse())
        XCTAssertTrue(answer.contains("<Name>Tester</Name>") && answer.contains("<ProtectYourPC>3"))

        // An ISO that brings its own answer file: options refused before anything is erased.
        try Data("<unattend/>".utf8).write(to: src.appendingPathComponent("autounattend.xml"))
        let own = images.folder.appendingPathComponent("own.iso")
        XCTAssertEqual(try tool("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-udf", "-default-volume-name", "OWN", "-o", own.path, src.path], cwd: images.folder), 0)
        let scan2 = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        var job2 = job
        job2.token = UUID().uuidString; job2.created = Date(); job2.imagePath = own.path
        job2.targets = [JobTarget(try XCTUnwrap(scan2.drives.first { $0.id == stick }).info)]
        let folder2 = try JobFolder.create(in: images.folder.appendingPathComponent("jobs2"), job: job2)
        XCTAssertEqual(WriterRun.run(folder: folder2, token: job2.token), 2)
        guard case let .refused(why)? = folder2.readEvents(from: 0).0.last else { return XCTFail("not refused") }
        XCTAssertTrue(why.contains("own answer file"), why)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount + "/autounattend.xml"), "nothing erased")

        // 7-Zip reads the split set on the stick back to the original files.
        let out = images.folder.appendingPathComponent("x")
        XCTAssertEqual(try tool(z!, ["x", "-y", "-o" + out.path, mount + "/sources/install.swm"], cwd: images.folder), 0)
        for (n, d) in inside {
            let found = FileManager.default.enumerator(atPath: out.path)?.compactMap { $0 as? String }.first { $0.hasSuffix(n) }
            XCTAssertEqual(found.flatMap { try? Data(contentsOf: out.appendingPathComponent($0)) }, d, n)
        }
    }
}

/// The administrator route (D3) on a virtual disk: the macOS password dialog, then the writer running as root, exactly
/// as the app starts it for a real drive. Off unless BOOTUSB_ADMIN_TEST=1, because a person must answer the dialog;
/// the user gave the go on 30 Dec 2026. The target is still only a checked test image.
final class AdminRouteVirtualDiskTests: XCTestCase {
    func testAdminDialogRunsTheWriterAsRootOnATestImage() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BOOTUSB_ADMIN_TEST"] == "1", "admin test is opt-in")
        let writer = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Writer")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: writer.path), "Writer not built")
        let images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-admin-\(UUID().uuidString.prefix(8))"))
        defer { images.cleanUp() }
        let a = try images.attachBlank(name: "stick", megabytes: 16)
        let original = ImageSourceTests.sample(3 << 20)
        let raw = images.folder.appendingPathComponent("admin.img")
        try original.write(to: raw)
        let scan = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        let target = try XCTUnwrap(scan.drives.first { $0.id == a })
        let job = WriteJob(imagePath: raw.path, targets: [JobTarget(target.info)], verify: true, eject: true,
                           testImagesFolder: images.folder.path)
        let folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs"), job: job)
        let done = expectation(description: "writer ended")
        var result: (Int32, String?) = (-99, nil)
        SystemWriterLauncher().launch(writer: writer, folder: folder, token: job.token, admin: true,
                                      prompt: "Admin route test: writes only a test disk image (\(a)).") { code, text in
            result = (code, text); done.fulfill()
        }
        wait(for: [done], timeout: 300)
        let events = folder.readEvents(from: 0).0
        print("ADMIN-TEST code=\(result.0) text=\(result.1 ?? "-") last=\(events.suffix(2))")
        XCTAssertNotEqual(result.0, SystemWriterLauncher.userCancelled, "the password dialog was cancelled")
        guard case let .finished(r)? = events.last else { return XCTFail("no result: \(events.suffix(3))") }
        XCTAssertEqual(result.0, 0, "\(r)")
        XCTAssertEqual(r.succeeded.first?.verified, true)
        let fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/r" + a))
        defer { try? fh.close() }
        XCTAssertEqual(try fh.read(upToCount: original.count), original)
    }
}
