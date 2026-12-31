import XCTest
@testable import BootUSBCore

/// macOS installers (D9): a stand-in "Install macOS Testing.app" whose tool behaves like Apple's createinstallmedia
/// (same output lines), so the whole path runs on a virtual disk with no real installer and no administrator rights.
final class MacInstallerTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-mac-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    static let fakeTool = """
    #!/bin/sh
    VOL="$2"
    [ "$1" = "--volume" ] && [ "$3" = "--nointeraction" ] || { echo "bad arguments"; exit 2; }
    if [ -f "$(dirname "$0")/fail" ]; then echo "/x does not appear to be a valid OS installer application."; exit 1; fi
    printf 'Ready to start.\\nTo continue we need to erase the volume at %s.\\n' "$VOL"
    printf 'Erasing disk: 0%%... 10%%... 20%%... 30%%... 100%%\\n'
    printf 'Making disk bootable...\\n'
    printf 'Copying to disk: 0%%... 10%%... '
    APP="$(cd "$(dirname "$0")/../.." && pwd)"
    NAME="$(basename "$APP" .app)"
    cp -R "$APP" "$VOL/" || exit 1
    diskutil rename "$VOL" "$NAME" >/dev/null || exit 1
    printf '50%%... 100%%\\n'
    printf 'Install media now available at "/Volumes/%s"\\n' "$NAME"
    """

    static func makeInstaller(in folder: URL, name: String = "Install macOS Testing", payload: Data? = Data(count: 1),
                              fail: Bool = false) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app")
        let res = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/SharedSupport"), withIntermediateDirectories: true)
        let plist: NSDictionary = ["CFBundleDisplayName": name, "CFBundleIdentifier": "com.example.installer"]
        plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        let tool = res.appendingPathComponent("createinstallmedia")
        try fakeTool.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        if fail { try Data().write(to: res.appendingPathComponent("fail")) }
        if let payload { try payload.write(to: app.appendingPathComponent("Contents/SharedSupport/SharedSupport.dmg")) }
        return app
    }

    func testInspectFindsNameVersionAndPayload() throws {
        let app = try Self.makeInstaller(in: dir, name: "Install macOS Sonoma")
        let info = try MacInstaller.inspect(app)
        XCTAssertEqual(info.systemName, "macOS Sonoma")
        XCTAssertEqual(info.version, "14")
        XCTAssertEqual(info.payload, "Contents/SharedSupport/SharedSupport.dmg")
        XCTAssertGreaterThan(info.requiredBytes, info.appBytes)
        XCTAssertEqual(MacInstaller.findInstallers(in: [dir]).map(\.name), ["Install macOS Sonoma"])
        XCTAssertEqual(try ImageSource.inspect(app).format, .macInstallerApp)
    }

    func testStubAndNonInstallersAreRefused() throws {
        let stub = try Self.makeInstaller(in: dir, name: "Install macOS Ventura", payload: nil)
        XCTAssertThrowsError(try MacInstaller.inspect(stub)) { XCTAssertEqual($0 as? MacInstaller.Problem, .incomplete("Install macOS Ventura")) }
        let other = dir.appendingPathComponent("Safari.app/Contents")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        (["CFBundleDisplayName": "Safari"] as NSDictionary).write(to: other.appendingPathComponent("Info.plist"), atomically: true)
        XCTAssertThrowsError(try MacInstaller.inspect(dir.appendingPathComponent("Safari.app")))
    }

    func testToolLinesAndFailures() {
        XCTAssertEqual(MacInstaller.parse("Erasing disk: 0%... 10%... 20%..."), .erasing(0.2))
        XCTAssertEqual(MacInstaller.parse("Making disk bootable..."), .bootable)
        XCTAssertEqual(MacInstaller.parse("Copying to disk: 0%... 10%... 100%"), .copying(1))
        XCTAssertEqual(MacInstaller.parse("Install media now available at \"/Volumes/Install macOS Sonoma\""), .done("/Volumes/Install macOS Sonoma"))
        XCTAssertNotNil(MacInstaller.explain("/x does not appear to be a valid OS installer application."))
        XCTAssertNil(MacInstaller.explain("Ready to start."))
    }

    func testSoftwareUpdateList() {
        let text = """
        Finding available software
        Software Update found the following full installers:
        * Title: macOS Sequoia, Version: 15.2, Size: 15045763KiB, Build: 24C101, Deferred: NO
        * Title: macOS Sonoma, Version: 14.7.2, Size: 13357982KiB, Build: 23H311, Deferred: NO
        """
        let list = InstallerCatalog.parse(text)
        XCTAssertEqual(list.map(\.version), ["15.2", "14.7.2"])
        XCTAssertEqual(list[0].sizeBytes, 15045763 * 1024)
        XCTAssertEqual(list[1].build, "23H311")
    }
}

final class MacInstallerVirtualDiskTests: XCTestCase {
    var images: TestDiskImages!
    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BOOTUSB_SKIP_IMAGES"] == "1")
        images = try TestDiskImages(folder: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bootusb-tests-\(UUID().uuidString.prefix(8))"))
    }
    override func tearDown() { images?.cleanUp() }

    func write(_ app: URL, to stick: String) throws -> (Int32, WriteResult?, [WriterEvent]) {
        let scan = DriveScanner(system: SystemDiskSystem(), testGuard: images.guardian).scan()
        let target = try XCTUnwrap(scan.drives.first { $0.id == stick })
        let job = WriteJob(imagePath: app.path, targets: [JobTarget(target.info)], verify: true, eject: true, mode: .macInstaller,
                           testImagesFolder: images.folder.path)
        let folder = try JobFolder.create(in: images.folder.appendingPathComponent("jobs-\(UUID().uuidString.prefix(4))"), job: job)
        let code = WriterRun.run(folder: folder, token: job.token)
        let events = folder.readEvents(from: 0).0
        if case let .finished(r)? = events.last { return (code, r, events) }
        return (code, nil, events)
    }

    func testInstallerMadeOnAVirtualDisk() throws {
        let payload = ImageSourceTests.sample(3 << 20, seed: 9)
        let app = try MacInstallerTests.makeInstaller(in: images.folder, payload: payload)
        let stick = try images.attachBlank(name: "stick", megabytes: 64)
        let (code, r, events) = try write(app, to: stick)
        XCTAssertEqual(code, 0, "\(events.suffix(3))")
        XCTAssertEqual(r?.succeeded.first?.verified, true)
        // Progress came from the tool's own lines.
        let notes = events.compactMap { e -> String? in if case let .progress(p, _) = e { return p.currentFile }; return nil }
        XCTAssertTrue(notes.contains(L("Apple's tool is copying the installer")), "\(notes)")
        // The drive: GPT, Mac OS Extended, renamed by the tool, holding the installer.
        let part = (try? SystemDiskSystem().info(stick + "s2"))?["FilesystemType"] as? String == "hfs" ? stick + "s2" : stick + "s1"
        let info = try SystemDiskSystem().info(part)
        XCTAssertEqual(info["FilesystemType"] as? String, "hfs")
        let mount = try XCTUnwrap(info["MountPoint"] as? String)
        XCTAssertEqual((mount as NSString).lastPathComponent, "Install macOS Testing")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: mount + "/Install macOS Testing.app/Contents/SharedSupport/SharedSupport.dmg")), payload)
    }

    func testToolFailureIsExplained() throws {
        let app = try MacInstallerTests.makeInstaller(in: images.folder, name: "Install macOS Failing", fail: true)
        let stick = try images.attachBlank(name: "stick", megabytes: 64)
        let (code, r, events) = try write(app, to: stick)
        XCTAssertEqual(code, 1, "\(events.suffix(2))")
        XCTAssertEqual(r?.failed.first?.message, MacInstaller.explain("does not appear to be a valid OS installer"))
    }

    func testInstallerOutsideTheTestFolderIsRefusedInTestMode() throws {
        let elsewhere = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-elsewhere-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let app = try MacInstallerTests.makeInstaller(in: elsewhere)
        let stick = try images.attachBlank(name: "stick", megabytes: 64)
        let (code, _, events) = try write(app, to: stick)
        XCTAssertEqual(code, 2)
        guard case .refused? = events.last else { return XCTFail("not refused") }
    }
}
