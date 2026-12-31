@testable import BootUSBCore
import XCTest

/// The multi-boot pieces the app uses: release lookup, questions, boot menu settings, the image library.
final class MultibootPlanTests: XCTestCase {
    func testLatestReleaseFromAPI() throws {
        let json = """
        {"tag_name":"v1.0.99","assets":[
          {"name":"ventoy-1.0.99-linux.tar.gz","browser_download_url":"https://github.com/ventoy/Ventoy/releases/download/v1.0.99/ventoy-1.0.99-linux.tar.gz"},
          {"name":"ventoy-1.0.99-windows.zip","browser_download_url":"https://github.com/ventoy/Ventoy/releases/download/v1.0.99/ventoy-1.0.99-windows.zip","digest":"sha256:ab12"},
          {"name":"sha256.txt","browser_download_url":"https://github.com/ventoy/Ventoy/releases/download/v1.0.99/sha256.txt"}]}
        """
        let l = try MultibootRelease.latest(fromAPI: Data(json.utf8))
        XCTAssertEqual(l.version, "1.0.99")
        XCTAssertEqual(l.zipURL.lastPathComponent, "ventoy-1.0.99-windows.zip")
        XCTAssertEqual(l.zipDigest, "sha256:ab12")
        XCTAssertEqual(l.checksumsURL.lastPathComponent, "sha256.txt")
        XCTAssertThrowsError(try MultibootRelease.latest(fromAPI: Data(#"{"tag_name":"v1.0.99","assets":[]}"#.utf8)))
        XCTAssertThrowsError(try MultibootRelease.latest(fromAPI: Data(#"{"tag_name":"v1;rm","assets":[]}"#.utf8)))
        XCTAssertEqual(MultibootRelease.version(inZipName: "ventoy-1.0.99-windows.zip"), "1.0.99")
        XCTAssertNil(MultibootRelease.version(inZipName: "ventoy-1.0.99-linux.tar.gz"))
        XCTAssertNil(MultibootRelease.version(inZipName: "ventoy-../x-windows.zip"))
    }

    func testNewestPreparedPicksHighestVersion() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        for v in ["1.0.9", "1.0.10", "1.0.2"] {
            let f = MultibootRelease.cacheFolder(base: base, version: v)
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            let p = MultibootRelease.Prepared(folder: f.path, version: v, zipSHA256: "x", hashes: [:])
            try JSONEncoder().encode(p).write(to: f.appendingPathComponent("prepared.json"))
        }
        XCTAssertEqual(MultibootRelease.newestPrepared(base: base)?.version, "1.0.10")
        XCTAssertNil(MultibootRelease.newestPrepared(base: base.appendingPathComponent("none")))
    }

    func testQuestions() {
        let d = DiskInfo(bsdName: "disk9", size: 16_000_000_000, mediaName: "SanDisk Ultra")
        var job = MultibootJob(action: .install)
        var qs = MultibootPlan.questions(job, drive: d, badges: [], existing: nil, releaseVersion: "1.0.99")
        XCTAssertEqual(qs.map(\.id), ["erase"])
        XCTAssertEqual(qs.last?.kind, .erase)
        XCTAssertTrue(qs[0].message.contains("exFAT"))
        let existing = MultibootDrive(style: .mbr, dataStart: 2048, dataSectors: 1000, bootStart: 3048, version: "1.0.98", secureBoot: true)
        qs = MultibootPlan.questions(job, drive: d, badges: [], existing: existing, releaseVersion: "1.0.99")
        XCTAssertEqual(qs.map(\.id), ["mb-fresh", "erase"])
        XCTAssertEqual(qs[0].typed, "YES", "a fresh install over a multi-boot drive asks for YES (B-P3.21)")
        job.action = .update
        XCTAssertEqual(MultibootPlan.questions(job, drive: d, badges: [], existing: existing, releaseVersion: "1.0.99").map(\.id), ["mb-update"])
        XCTAssertEqual(MultibootPlan.questions(job, drive: d, badges: [], existing: existing, releaseVersion: "1.0.98").map(\.id), ["mb-same", "mb-update"])
        XCTAssertEqual(MultibootPlan.questions(job, drive: d, badges: [], existing: existing, releaseVersion: "1.0.97").map(\.id), ["mb-downgrade", "mb-update"])
        job.action = .reformat
        XCTAssertEqual(MultibootPlan.questions(job, drive: d, badges: [], existing: existing, releaseVersion: nil).last?.kind, .erase)
        XCTAssertTrue(MultibootPlan.status(existing, fileSystem: "ExFAT", appVersion: "1.0.99").contains("1.0.99"))
        XCTAssertTrue(MultibootPlan.status(nil, fileSystem: nil, appVersion: nil).contains("Not a multi-boot drive"))
        // MBR: macOS never opens the EF boot partition, so an unknown version isn't called damage (walkthrough 31 Dec).
        let mbr = MultibootDrive(style: .mbr, dataStart: 2048, dataSectors: 1000, bootStart: 3048)
        XCTAssertTrue(MultibootPlan.status(mbr, fileSystem: "ExFAT", appVersion: "1.1.19").contains("can't open the boot partition"))
        XCTAssertFalse(MultibootPlan.status(mbr, fileSystem: "ExFAT", appVersion: "1.1.19").contains("repair"))
        let known = MultibootPlan.status(mbr, fileSystem: "ExFAT", appVersion: "1.1.19", written: "1.1.19")
        XCTAssertTrue(known.contains("version 1.1.19") && known.contains("up to date") && known.contains("just wrote"), known)
        var gpt = mbr; gpt.style = .gpt
        XCTAssertTrue(MultibootPlan.status(gpt, fileSystem: "ExFAT", appVersion: "1.1.19").contains("repair"))
    }

    func testConfigKeepsUnknownKeysAndEdits() throws {
        let text = """
        {"control":[{"VTOY_MENU_TIMEOUT":"10"},{"VTOY_DEFAULT_IMAGE":"/ISO/a.iso"}],
         "menu_class":[{"key":"ubuntu","class":"ubuntu"}],
         "theme_uefi":{"file":"/ventoy/theme/blur/theme.txt"},
         "my_own_key":{"x":[1,2,3]}}
        """
        var c = try MultibootConfig.parse(Data(text.utf8))
        XCTAssertEqual(c.control()["VTOY_MENU_TIMEOUT"], "10")
        c.setControl("VTOY_MENU_TIMEOUT", "5")
        c.setControl("VTOY_DEFAULT_IMAGE", "")
        c.setControl("VTOY_WIN11_BYPASS_CHECK", "1", .uefi)
        XCTAssertEqual(c.control(), ["VTOY_MENU_TIMEOUT": "5"])
        XCTAssertEqual(c.control(.uefi), ["VTOY_WIN11_BYPASS_CHECK": "1"])
        c.setPairs("menu_alias", value: "alias", [("/ISO/a.iso", "Ubuntu"), ("/Win/", "Windows"), ("", "skipped")])
        XCTAssertEqual(c.pairs("menu_alias", value: "alias").map(\.path), ["/ISO/a.iso", "/Win/"])
        XCTAssertEqual((c.list("menu_alias")[1]["dir"] as? String), "/Win/", "a folder uses the dir key")
        c.setPairs("menu_tip", value: "tip", [("/ISO/a.iso", "Live system")], inside: "tips")
        XCTAssertEqual(c.pairs("menu_tip", value: "tip", inside: "tips").first?.value, "Live system")
        let back = try MultibootConfig.parse(Data(c.text.utf8))
        XCTAssertNotNil(back.root["my_own_key"], "keys the editor doesn't know are kept")
        XCTAssertNotNil(back.root["menu_class"])
        XCTAssertEqual(back.object("theme", .uefi)["file"] as? String, "/ventoy/theme/blur/theme.txt")
        XCTAssertEqual(MultibootConfig.storedPassword("abc"), "txt#abc")
        XCTAssertEqual(MultibootConfig.storedPassword("md5#xyz"), "md5#xyz")
        XCTAssertThrowsError(try MultibootConfig.parse(Data("{\"a\":".utf8)))
        XCTAssertThrowsError(try MultibootConfig.parse(Data("[1]".utf8)))
        XCTAssertTrue(try MultibootConfig.parse(Data("  \n".utf8)).root.isEmpty)
        XCTAssertEqual(MultibootConfig.sample.control()["VTOY_FILT_DOT_UNDERSCORE_FILE"], "1")
    }

    func testConfigSaveBacksUpOnceAndChecksPaths() throws {
        let vol = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mbvol-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vol) }
        try FileManager.default.createDirectory(at: vol.appendingPathComponent("ventoy"), withIntermediateDirectories: true)
        try Data(#"{"old":1}"#.utf8).write(to: vol.appendingPathComponent("ventoy/ventoy.json"))
        var c = try MultibootConfig.load(volume: vol.path)
        c.setControl("VTOY_MENU_TIMEOUT", "3")
        try c.save(volume: vol.path, backup: true, now: Date(timeIntervalSince1970: 0))
        try c.save(volume: vol.path, backup: false)
        let names = try FileManager.default.contentsOfDirectory(atPath: vol.appendingPathComponent("ventoy").path).sorted()
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.contains("ventoy.json")); XCTAssertTrue(names.contains { $0.hasPrefix("ventoy_backup_") })
        XCTAssertEqual(try MultibootConfig.load(volume: vol.path).control()["VTOY_MENU_TIMEOUT"], "3")
        XCTAssertEqual(try MultibootConfig.load(volume: vol.path).root["old"] as? Int, 1)
        XCTAssertEqual(MultibootConfig.check("/ventoy/ventoy.json", volume: vol.path), .ok)
        // A wrongly cased folder is renamed to lower case.
        let vol2 = vol.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: vol2.appendingPathComponent("Ventoy"), withIntermediateDirectories: true)
        try MultibootConfig.sample.save(volume: vol2.path, backup: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vol2.path), ["ventoy"])
        XCTAssertEqual(MultibootConfig.check("/ISO/none.iso", volume: vol.path), .missing)
        XCTAssertEqual(MultibootConfig.check("/ISO/*.iso", volume: vol.path), .wildcard)
    }

    func testLibraryListsCopiesAndRefuses() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mblib-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = root.appendingPathComponent("vol"), src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: vol.appendingPathComponent("Linux"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data(count: 10).write(to: vol.appendingPathComponent("Linux/a.iso"))
        try Data(count: 10).write(to: vol.appendingPathComponent("notes.txt"))
        var pvd = Data(count: 0x8000 + 2048)
        pvd.replaceSubrange(0x8000 + 318 ..< 0x8000 + 335, with: Data("VENTOY COMPATIBLE".utf8))
        try pvd.write(to: src.appendingPathComponent("b.iso"))
        let data = ImageSourceTests.sample(3 << 20, seed: 9)
        try data.write(to: src.appendingPathComponent("c.img"))
        try MultibootLibrary.check([src.appendingPathComponent("b.iso")], into: vol.path)
        for f in ["b.iso", "c.img"] {
            let hex = try XCTUnwrap(try MultibootLibrary.copy(src.appendingPathComponent(f), into: vol.path, checksumFile: true, cancelled: { false }, progress: { _ in }))
            XCTAssertEqual(try String(contentsOf: vol.appendingPathComponent(f + ".sha256"), encoding: .utf8), "\(hex)  \(f)\n")
        }
        XCTAssertEqual(try Data(contentsOf: vol.appendingPathComponent("c.img")), data)
        let items = MultibootLibrary.items(on: vol.path)
        XCTAssertEqual(items.map(\.path), ["Linux/a.iso", "b.iso", "c.img"])
        XCTAssertEqual(items.map(\.hasChecksumFile), [false, true, true])
        XCTAssertEqual(items.map(\.compatible), [false, true, false], "the volume descriptor's mark is seen (B-P7.7)")
        XCTAssertThrowsError(try MultibootLibrary.check([src.appendingPathComponent("c.img")], into: vol.path)) {
            XCTAssertEqual($0 as? MultibootLibrary.Problem, .exists("c.img"))
        }
        XCTAssertNil(try MultibootLibrary.copy(src.appendingPathComponent("b.iso"), into: root.path, checksumFile: false, cancelled: { true }, progress: { _ in }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("b.iso").path), "a cancelled copy leaves nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".b.iso.partial").path))
    }
}
