import XCTest
@testable import BootUSBCore

/// Image reading and the write engine, on ordinary temporary files only (no disk, no tool that touches a disk).
final class ImageSourceTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-img-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    static func sample(_ size: Int, seed: UInt64 = 7) -> Data {
        var d = Data(count: size)
        var x = seed
        d.withUnsafeMutableBytes { b in
            for i in 0 ..< size { x = x &* 6364136223846793005 &+ 1442695040888963407; b[i] = UInt8(truncatingIfNeeded: x >> 59) }
        }
        if size >= 512 { d[510] = 0x55; d[511] = 0xAA }
        return d
    }

    @discardableResult
    func tool(_ path: String, _ args: [String], cwd: URL? = nil) throws -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        p.currentDirectoryURL = cwd ?? dir
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit(); return p.terminationStatus
    }

    func readAll(_ url: URL) throws -> (ImageFacts, Data) {
        let facts = try ImageSource.inspect(url)
        let src = try ImageSource.open(url, facts: facts)
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 100_000)
        while true {
            let n = try buf.withUnsafeMutableBytes { try src.read(into: $0) }
            if n == 0 { break }
            out.append(contentsOf: buf[0 ..< n])
        }
        return (facts, out)
    }

    func testRawImageFacts() throws {
        let url = dir.appendingPathComponent("disk.img")
        try Self.sample(3 << 20).write(to: url)
        let (facts, data) = try readAll(url)
        XCTAssertEqual(facts.format, .raw)
        XCTAssertEqual(facts.imageSize, 3 << 20)
        XCTAssertTrue(facts.hasPartitionTable)
        XCTAssertFalse(facts.isISO)
        XCTAssertEqual(data.count, 3 << 20)
    }

    func testHybridISODetected() throws {
        var d = Self.sample(64 * 1024)
        d.replaceSubrange(0x8001 ..< 0x8006, with: Data("CD001".utf8))
        let url = dir.appendingPathComponent("linux.iso")
        try d.write(to: url)
        let facts = try ImageSource.inspect(url)
        XCTAssertTrue(facts.isISO && facts.isHybridISO)
    }

    func testCompressedFormatsDecompressToTheSameBytes() throws {
        let original = Self.sample(5 << 20 + 777)
        let raw = dir.appendingPathComponent("disk.img")
        try original.write(to: raw)
        var cases: [(String, ImageFormat, [String], String)] = [
            ("/usr/bin/gzip", .gzip, ["-k", "-f", "disk.img"], "disk.img.gz"),
            ("/usr/bin/bzip2", .bzip2, ["-k", "-f", "disk.img"], "disk.img.bz2"),
            ("/usr/bin/zip", .zip, ["-q", "disk.zip", "disk.img"], "disk.zip"),
        ]
        for xz in ["/opt/homebrew/bin/xz", "/usr/local/bin/xz", "/usr/bin/xz"] where FileManager.default.fileExists(atPath: xz) {
            cases.append((xz, .xz, ["-k", "-f", "disk.img"], "disk.img.xz")); break
        }
        for zstd in ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"] where FileManager.default.fileExists(atPath: zstd) {
            cases.append((zstd, .zstd, ["-q", "-k", "-f", "disk.img"], "disk.img.zst")); break
        }
        for (path, format, args, out) in cases {
            XCTAssertEqual(try tool(path, args), 0, path)
            let (facts, data) = try readAll(dir.appendingPathComponent(out))
            XCTAssertEqual(facts.format, format, out)
            XCTAssertEqual(data, original, out)
            if format == .zip { XCTAssertEqual(facts.imageSize, UInt64(original.count)); XCTAssertTrue(facts.hasPartitionTable) }
            if format == .zstd { XCTAssertEqual(facts.imageSize, UInt64(original.count)) }
        }
    }

    func testGzipWithSeveralMembers() throws {
        let a = Self.sample(100_000, seed: 1), b = Self.sample(50_000, seed: 2)
        try a.write(to: dir.appendingPathComponent("a")); try b.write(to: dir.appendingPathComponent("b"))
        try tool("/usr/bin/gzip", ["a", "b"])
        var joined = try Data(contentsOf: dir.appendingPathComponent("a.gz"))
        joined.append(try Data(contentsOf: dir.appendingPathComponent("b.gz")))
        let url = dir.appendingPathComponent("ab.img.gz")
        try joined.write(to: url)
        XCTAssertEqual(try readAll(url).1, a + b)
    }

    func testTruncatedGzipIsReportedDamaged() throws {
        try Self.sample(1 << 20).write(to: dir.appendingPathComponent("disk.img"))
        try tool("/usr/bin/gzip", ["disk.img"])
        let full = try Data(contentsOf: dir.appendingPathComponent("disk.img.gz"))
        let cut = dir.appendingPathComponent("cut.img.gz")
        try full.prefix(full.count / 2).write(to: cut)
        XCTAssertThrowsError(try readAll(cut)) { XCTAssertTrue($0 is ImageError) }
    }

    func testAppleDiskImageIsConvertedToRaw() throws {
        // A read-write UDIF image is plain data (read as raw); a compressed one (UDZO) needs converting.
        let plain = dir.appendingPathComponent("plain.dmg")
        XCTAssertEqual(try tool("/usr/bin/hdiutil", ["create", "-quiet", "-size", "2m", "-layout", "NONE", "-type", "UDIF", plain.path]), 0)
        XCTAssertEqual(try ImageSource.inspect(plain).format, .raw)
        let dmg = dir.appendingPathComponent("t.dmg")
        XCTAssertEqual(try tool("/usr/bin/hdiutil", ["convert", "-quiet", plain.path, "-format", "UDZO", "-o", dmg.path]), 0)
        let facts = try ImageSource.inspect(dmg)
        XCTAssertEqual(facts.format, .appleDiskImage)
        var steps: [Double] = []
        let raw = try ImageConverter().convert(dmg, into: dir.appendingPathComponent("converted")) { steps.append($0) }
        XCTAssertEqual(try ImageSource.inspect(raw).format, .raw)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: raw.path)[.size] as? UInt64, 2 << 20)
        // Leftovers older than an hour go at the next write.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: raw.path)
        ImageConverter.cleanUp(dir.appendingPathComponent("converted"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
    }

    func testChecksumsAndPastedComparison() throws {
        let url = dir.appendingPathComponent("abc.iso")
        try Data("abc".utf8).write(to: url)
        let sums = try ImageChecksums.compute(url)
        // Published test vectors for "abc".
        XCTAssertEqual(sums.md5, "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(sums.sha1, "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(sums.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(sums.match("BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"), "SHA-256")
        XCTAssertEqual(sums.match("900150983cd24fb0d6963f7d28e17f72  abc.iso"), "MD5")
        XCTAssertEqual(sums.match("SHA256 (abc.iso) = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "SHA-256")
        XCTAssertNil(sums.match("0000000000000000000000000000000000000000000000000000000000000000"))
        XCTAssertFalse(ImageChecksums.looksLikeChecksum("hello"))
    }

    func testOtherArchivesAreRefusedNotWrittenRaw() throws {
        var tar = Data(count: 1024); tar.replaceSubrange(257 ..< 262, with: Data("ustar".utf8))
        let seven = Data([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c]) + Data(count: 100)
        for (name, data, kind) in [("a.tar", tar, "tar"), ("a.7z", seven, "7-Zip"), ("a.rar", Data("Rar!".utf8) + Data(count: 100), "RAR")] {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            XCTAssertThrowsError(try ImageSource.inspect(url)) { XCTAssertEqual($0 as? ImageError, .archive(kind)) }
        }
    }

    func testZipWithTwoImagesIsRefused() throws {
        try Data(count: 1024).write(to: dir.appendingPathComponent("a.img"))
        try Data(count: 1024).write(to: dir.appendingPathComponent("b.iso"))
        try tool("/usr/bin/zip", ["-q", "two.zip", "a.img", "b.iso"])
        XCTAssertThrowsError(try ImageSource.inspect(dir.appendingPathComponent("two.zip"))) {
            XCTAssertEqual($0 as? ImageError, .zipHasSeveralImages(["a.img", "b.iso"]))
        }
        try Data(count: 10).write(to: dir.appendingPathComponent("readme.txt"))
        try tool("/usr/bin/zip", ["-q", "none.zip", "readme.txt"])
        XCTAssertThrowsError(try ImageSource.inspect(dir.appendingPathComponent("none.zip"))) {
            XCTAssertEqual($0 as? ImageError, .zipHasNoImage)
        }
    }
}

final class RawWriteEngineTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-eng-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func target(_ name: String, capacity: UInt64) -> WriteTarget {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data())
        return WriteTarget(id: name, path: url.path, capacity: capacity, name: name)
    }

    func engine(_ image: Data, _ targets: [WriteTarget], verify: Bool = true) throws -> RawWriteEngine {
        let url = dir.appendingPathComponent("image.img")
        try image.write(to: url)
        return RawWriteEngine(source: try FileSource(url), imageSize: UInt64(image.count), fileSize: UInt64(image.count),
                              targets: targets, verify: verify, chunk: 1 << 20)
    }

    func testWritesSeveralTargetsFromOneReadAndVerifies() throws {
        let image = ImageSourceTests.sample(10 << 20 + 123)
        let a = target("a", capacity: 20 << 20), b = target("b", capacity: 20 << 20)
        var phases = Set<WritePhase>()
        let result = try engine(image, [a, b]).run { p, _ in phases.insert(p.phase) }
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.succeeded.map(\.id), ["a", "b"])
        XCTAssertEqual(result.outcomes.map(\.verified), [true, true])
        XCTAssertTrue(phases.isSuperset(of: [.writing, .flushing, .finished]))
        for t in [a, b] {
            let written = try Data(contentsOf: URL(fileURLWithPath: t.path))
            XCTAssertEqual(written.prefix(image.count), image)
            // The old end of the drive (where a backup partition table lives) is cleared.
            XCTAssertEqual(written.count, 20 << 20)
            XCTAssertTrue(written.suffix(1 << 20).allSatisfy { $0 == 0 })
        }
    }

    func testOldBackupPartitionTableAtTheEndIsCleared() throws {
        let t = target("old", capacity: 8 << 20)
        var old = Data(repeating: 0xEE, count: 8 << 20)
        old.replaceSubrange((8 << 20) - 512 ..< (8 << 20) - 504, with: Data("EFI PART".utf8))
        try old.write(to: URL(fileURLWithPath: t.path))
        _ = try engine(ImageSourceTests.sample(1 << 20), [t]).run()
        let after = try Data(contentsOf: URL(fileURLWithPath: t.path))
        XCTAssertFalse(after.suffix(512).starts(with: Data("EFI PART".utf8)))
    }

    func testTooSmallTargetFailsAloneOthersCarryOn() throws {
        let image = ImageSourceTests.sample(3 << 20)
        let result = try engine(image, [target("small", capacity: 1 << 20), target("big", capacity: 8 << 20)]).run()
        XCTAssertEqual(result.failed.map(\.id), ["small"])
        XCTAssertEqual(result.succeeded.map(\.id), ["big"])
    }

    func testMissingTargetFailsAlone() throws {
        let image = ImageSourceTests.sample(2 << 20)
        let gone = WriteTarget(id: "gone", path: dir.appendingPathComponent("nope/x").path, capacity: 8 << 20, name: "gone")
        let result = try engine(image, [gone, target("ok", capacity: 8 << 20)]).run()
        XCTAssertEqual(result.failed.map(\.id), ["gone"])
        XCTAssertEqual(result.succeeded.map(\.id), ["ok"])
    }

    func testCancelStopsAndSaysTheDriveIsIncomplete() throws {
        let image = ImageSourceTests.sample(6 << 20)
        let control = WriteControl()
        var blocks = 0
        control.poll = { blocks += 1; if blocks == 3 { control.cancelled = true } }
        let result = try engine(image, [target("a", capacity: 8 << 20)]).run(control: control)
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.outcomes.first?.state, .cancelled)
        XCTAssertLessThan(result.imageBytes, UInt64(image.count))
    }

    func testSkipVerify() throws {
        let control = WriteControl(); control.skipVerify = true
        let result = try engine(ImageSourceTests.sample(2 << 20), [target("a", capacity: 8 << 20)]).run(control: control)
        XCTAssertTrue(result.verifySkipped)
        XCTAssertEqual(result.outcomes.first?.state, .succeeded)
        XCTAssertNil(result.outcomes.first?.verified)
    }

    func testVerifyOffIsReportedAsSkipped() throws {
        let result = try engine(ImageSourceTests.sample(1 << 20), [target("a", capacity: 8 << 20)], verify: false).run()
        XCTAssertTrue(result.verifySkipped)
    }
}

/// The writer's job checks, with recorded drive data (no tool runs).
final class JobCheckTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-job-\(UUID().uuidString.prefix(8))")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func job(token: String = "T", created: Date = Date(), targets: [JobTarget] = [JobTarget(bsdName: "disk6", selectionKey: "k", size: 1, name: "Stick")]) -> WriteJob {
        WriteJob(token: token, created: created, imagePath: "/Users/me/linux.iso", targets: targets, verify: true, eject: true,
                 testImagesFolder: nil, homePath: "/Users/me", appBundlePath: "/Applications/X.app")
    }

    func testAcceptsAFreshJobFromThisUser() throws {
        let f = try JobFolder.create(in: dir, job: job())
        XCTAssertEqual(try JobCheck.load(folder: f, token: "T").token, "T")
        XCTAssertEqual(try JobCheck.load(folder: f, token: "T", runningAs: 0).token, "T", "root (admin dialog) may run it")
    }

    func testRefusesWrongTokenOldJobOtherUserAndLooseFiles() throws {
        let f = try JobFolder.create(in: dir, job: job())
        XCTAssertThrowsError(try JobCheck.load(folder: f, token: "X")) { XCTAssertEqual($0 as? JobRefusal, .wrongToken) }
        XCTAssertThrowsError(try JobCheck.load(folder: f, token: "T", now: Date().addingTimeInterval(600))) { XCTAssertEqual($0 as? JobRefusal, .tooOld) }
        XCTAssertThrowsError(try JobCheck.load(folder: f, token: "T", runningAs: getuid() + 1)) { XCTAssertEqual($0 as? JobRefusal, .wrongUser) }
        chmod(f.job.path, 0o644)
        XCTAssertThrowsError(try JobCheck.load(folder: f, token: "T")) {
            if case .badJobFile = $0 as? JobRefusal {} else { XCTFail("\($0)") }
        }
    }

    func testRecheckFindsTheSameDriveAndRefusesChanges() throws {
        let s = DriveScannerTests().externalBootMac()
        let scan = DriveScanner(system: s).scan(protectedPaths: DriveScanner.protectedPaths(home: "/Users/me", appBundle: "/Applications/X.app"))
        let stick = try XCTUnwrap(scan.drives.first { $0.id == "disk6" })
        let ok = try JobCheck.recheck(job(targets: [JobTarget(stick.info)]), system: s, requiredBytes: 1000)
        XCTAssertEqual(ok.map(\.path), ["/dev/rdisk6"])

        var changed = JobTarget(stick.info); changed.selectionKey += "x"
        XCTAssertThrowsError(try JobCheck.recheck(job(targets: [changed]), system: s, requiredBytes: nil)) {
            XCTAssertEqual($0 as? JobRefusal, .driveChanged(changed.name))
        }
        let startup = JobTarget(bsdName: "disk4", selectionKey: "whatever", size: 1, name: "Samsung T7")
        XCTAssertThrowsError(try JobCheck.recheck(job(targets: [startup]), system: s, requiredBytes: nil))
        let gone = JobTarget(bsdName: "disk9", selectionKey: "k", size: 1, name: "Gone")
        XCTAssertThrowsError(try JobCheck.recheck(job(targets: [gone]), system: s, requiredBytes: nil)) {
            XCTAssertEqual($0 as? JobRefusal, .driveGone("Gone"))
        }
        // The image on the stick: refused even though the app offered it before the image was chosen.
        var onStick = job(targets: [JobTarget(stick.info)]); onStick.imagePath = "/Volumes/Stick/linux.iso"
        XCTAssertThrowsError(try JobCheck.recheck(onStick, system: s, requiredBytes: nil))
        // Too small for the image.
        XCTAssertThrowsError(try JobCheck.recheck(job(targets: [JobTarget(stick.info)]), system: s, requiredBytes: 64_000_000_000))
    }
}

final class FileCopyTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-fc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func put(_ rel: String, _ data: Data) throws {
        let url = dir.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func testTreeScanFindsEFIAndProblems() throws {
        try put("EFI/BOOT/BOOTX64.EFI", Data(count: 1000))
        try put(".disk/info", Data("Test".utf8))
        try put("casper/vmlinuz", Data(count: 5000))
        var tree = try ISOTree.scan(root: dir.path)
        XCTAssertTrue(tree.hasEFIBoot)
        XCTAssertEqual(Set(tree.files.map(\.path)), ["EFI/BOOT/BOOTX64.EFI", ".disk/info", "casper/vmlinuz"], "hidden files are copied too")
        XCTAssertEqual(tree.totalBytes, 6004)
        XCTAssertNil(tree.refusal)

        // A file over 4 GB (sparse, takes no space) can't go on FAT32.
        let big = dir.appendingPathComponent("casper/filesystem.squashfs")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let fh = try FileHandle(forWritingTo: big); try fh.truncate(atOffset: 5 << 30); try fh.close()
        tree = try ISOTree.scan(root: dir.path)
        XCTAssertEqual(tree.tooBigForFAT32.map(\.path), ["casper/filesystem.squashfs"])
        XCTAssertNotNil(tree.refusal)
        try FileManager.default.removeItem(at: big)

        try FileManager.default.removeItem(at: dir.appendingPathComponent("EFI"))
        XCTAssertNotNil(try ISOTree.scan(root: dir.path).refusal, "no EFI start files: refused")
        try put("sources/install.wim", Data(count: 10))
        XCTAssertTrue(try ISOTree.scan(root: dir.path).isWindowsInstaller)
    }

    func testFATLabels() {
        XCTAssertEqual(FATLabel.make(from: "ARCH_202612").label, "ARCH_202612")
        XCTAssertTrue(FATLabel.make(from: "ARCH_202612").exact)
        XCTAssertEqual(FATLabel.make(from: "Fedora-WS-Live-41").label, "FEDORA-WS-L")
        XCTAssertFalse(FATLabel.make(from: "Fedora-WS-Live-41").exact)
        XCTAssertEqual(FATLabel.make(from: "Ubuntu 24.04").label, "UBUNTU_24_0")
        XCTAssertEqual(FATLabel.make(from: nil).label, "BOOTUSB")
    }

    func testModesAndNotes() {
        let hybrid = ImageFacts(format: .raw, fileSize: 1, imageSize: 1, isISO: true, hasPartitionTable: true)
        let plainISO = ImageFacts(format: .raw, fileSize: 1, imageSize: 1, isISO: true, hasPartitionTable: false)
        XCTAssertEqual(KnownImages.suggestedMode(hybrid), .raw)
        XCTAssertEqual(KnownImages.suggestedMode(plainISO), .fileCopy)
        XCTAssertFalse(KnownImages.offersFileCopy(ImageFacts(format: .gzip, fileSize: 1, imageSize: nil)))
        XCTAssertTrue(KnownImages.note(fileName: "proxmox-ve_9.iso", facts: hybrid, mode: .fileCopy)?.contains("Proxmox") == true)
        XCTAssertNil(KnownImages.note(fileName: "proxmox-ve_9.iso", facts: hybrid, mode: .raw))
        // Walkthrough 31 Dec: an ISO known to have no EFI/BOOT is never offered file copy, and says it won't start.
        var noEFI = plainISO; noEFI.hasEFIBoot = false
        XCTAssertEqual(KnownImages.suggestedMode(noEFI), .raw)
        XCTAssertFalse(KnownImages.offersFileCopy(noEFI))
        XCTAssertTrue(KnownImages.cannotStart(noEFI))
        XCTAssertTrue(KnownImages.note(fileName: "x.iso", facts: noEFI, mode: .raw)?.contains("won't start") == true)
        var withEFI = plainISO; withEFI.hasEFIBoot = true
        XCTAssertEqual(KnownImages.suggestedMode(withEFI), .fileCopy)
        XCTAssertTrue(KnownImages.offersFileCopy(withEFI))
        XCTAssertFalse(KnownImages.cannotStart(withEFI))
        var hybridNoEFI = hybrid; hybridNoEFI.hasEFIBoot = false
        XCTAssertFalse(KnownImages.cannotStart(hybridNoEFI), "a boot record starts it byte for byte")
        XCTAssertTrue(KnownImages.offersFileCopy(plainISO), "unknown (nil) still offers file copy")
    }

    func testHashTextSplitsATrailingChecksum() {
        let hex = String(repeating: "ab12", count: 16)
        let r = HashText.split("Saved to /tmp/x.img. SHA-256 of the drive's contents: " + hex)
        XCTAssertEqual(r.hash, hex)
        XCTAssertEqual(r.text, "Saved to /tmp/x.img. SHA-256 of the drive's contents:")
        XCTAssertNil(HashText.split("Written and verified").hash)
        XCTAssertNil(HashText.split(hex + " is the hash, then more words").hash, "only a checksum at the end is split off")
    }

    func testISOFactsFromAMadeISO() throws {
        try put("src/EFI/BOOT/BOOTX64.EFI", Data(count: 1000))
        let iso = dir.appendingPathComponent("t.iso")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "TESTLIVE", "-o", iso.path, dir.appendingPathComponent("src").path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        try XCTSkipIf(p.terminationStatus != 0, "hdiutil makehybrid unavailable")
        let facts = try ImageSource.inspect(iso)
        XCTAssertTrue(facts.isISO)
        XCTAssertEqual(facts.volumeLabel, "TESTLIVE")
        XCTAssertEqual(facts.hasEFIBoot, true)
        let declared = try XCTUnwrap(facts.declaredSize)
        XCTAssertLessThanOrEqual(declared, facts.fileSize, "hdiutil pads after the ISO's own end")
        XCTAssertNil(facts.missingBytes)
        // Cut short: the missing part is reported (B-P1.14).
        let data = try Data(contentsOf: iso)
        let cut = dir.appendingPathComponent("cut.iso")
        try data.prefix(Int(declared) - 4096).write(to: cut)
        XCTAssertEqual(try ImageSource.inspect(cut).missingBytes, 4096)
    }

    func testISOWithoutEFIBootIsSeenAtInspectTime() throws {
        try put("plain/BOOT/VMLINUZ", Data(count: 1000))
        try put("plain/EFI/README.TXT", Data(count: 10))
        let iso = dir.appendingPathComponent("plain.iso")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["makehybrid", "-quiet", "-iso", "-default-volume-name", "PLAIN", "-o", iso.path, dir.appendingPathComponent("plain").path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        try XCTSkipIf(p.terminationStatus != 0, "hdiutil makehybrid unavailable")
        let facts = try ImageSource.inspect(iso)
        XCTAssertEqual(facts.hasEFIBoot, false)
        XCTAssertEqual(KnownImages.suggestedMode(facts), .raw)
        XCTAssertFalse(KnownImages.offersFileCopy(facts))
        XCTAssertEqual(ISODirectory.names(inDirectory: "EFI", in: iso), ["README.TXT"])
    }

    func testWriterRefusesFileCopyOfANonISOAndChecksBeforeErasing() throws {
        let img = dir.appendingPathComponent("x.img")
        try ImageSourceTests.sample(1 << 20).write(to: img)
        let s = DriveScannerTests().externalBootMac()
        let scan = DriveScanner(system: s).scan(protectedPaths: DriveScanner.protectedPaths(home: "/Users/me", appBundle: "/Applications/X.app"))
        let stick = try XCTUnwrap(scan.drives.first { $0.id == "disk6" })
        let job = WriteJob(imagePath: img.path, targets: [JobTarget(stick.info)], verify: true, eject: false, mode: .fileCopy,
                           testImagesFolder: nil, homePath: "/Users/me", appBundlePath: "/Applications/X.app")
        let folder = try JobFolder.create(in: dir.appendingPathComponent("jobs"), job: job)
        let actions = RecordingDiskActions()
        XCTAssertEqual(WriterRun.run(folder: folder, token: job.token, system: s, actions: actions), 2)
        XCTAssertTrue(actions.calls.isEmpty, "nothing mounted, unmounted or erased")
    }
}

/// Extra files (B-P1.16): unsafe or unusable zips are refused before anything is erased.
final class ExtraFilesTests: XCTestCase {
    func testUnsafeNames() {
        XCTAssertTrue(ExtraFiles.unsafe("../evil"))
        XCTAssertTrue(ExtraFiles.unsafe("a/../../evil"))
        XCTAssertTrue(ExtraFiles.unsafe("/etc/passwd"))
        XCTAssertTrue(ExtraFiles.unsafe("a\\..\\b"))
        XCTAssertFalse(ExtraFiles.unsafe("drivers/x..inf"))
        XCTAssertFalse(ExtraFiles.unsafe("autounattend.xml"))
    }

    func testZipThatLeavesItsFolderIsRefused() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-extra-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A stored (uncompressed) zip with one entry named "../evil.txt", built by hand from the zip format note.
        let name = Data("../evil.txt".utf8), body = Data("x".utf8)
        func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)]) }
        func le32(_ v: UInt32) -> Data { Data((0 ..< 4).map { UInt8(v >> (8 * $0) & 0xFF) }) }
        let crc: UInt32 = 0x8CDC1683   // CRC-32 of "x"
        var local = Data()
        for part in [le32(0x04034B50), le16(20), le16(0), le16(0), le16(0), le16(0), le32(crc), le32(1), le32(1),
                     le16(name.count), le16(0), name, body] { local.append(part) }
        var central = Data()
        for part in [le32(0x02014B50), le16(20), le16(20), le16(0), le16(0), le16(0), le16(0), le32(crc), le32(1), le32(1),
                     le16(name.count), le16(0), le16(0), le16(0), le16(0), le32(0), le32(0), name] { central.append(part) }
        var end = Data()
        for part in [le32(0x06054B50), le16(0), le16(0), le16(1), le16(1), le32(UInt32(central.count)),
                     le32(UInt32(local.count)), le16(0)] { end.append(part) }
        let zip = dir.appendingPathComponent("evil.zip")
        var all = local; all.append(central); all.append(end)
        try all.write(to: zip)
        XCTAssertThrowsError(try ExtraFiles.prepare(zip: zip, into: dir.appendingPathComponent("out"))) { e in
            XCTAssertEqual(e as? ExtraFiles.Problem, .unsafeName("../evil.txt"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("evil.txt").path))
    }
}
