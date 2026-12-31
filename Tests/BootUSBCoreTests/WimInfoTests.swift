import XCTest
@testable import BootUSBCore

/// Editions, architecture and version read from a Windows image's XML description (B-P1.11).
final class WimInfoTests: XCTestCase {
    func utf16(_ s: String) -> Data { Data([0xFF, 0xFE]) + s.data(using: .utf16LittleEndian)! }

    let sample = """
    <WIM><TOTALBYTES>123</TOTALBYTES>
    <IMAGE INDEX="1"><NAME>Windows 11 Home</NAME><WINDOWS><ARCH>9</ARCH><EDITIONID>Core</EDITIONID>
    <LANGUAGES><LANGUAGE>en-US</LANGUAGE></LANGUAGES><VERSION><MAJOR>10</MAJOR><MINOR>0</MINOR><BUILD>26100</BUILD></VERSION></WINDOWS></IMAGE>
    <IMAGE INDEX="2"><NAME>Windows 11 Pro</NAME><WINDOWS><ARCH>9</ARCH><EDITIONID>Professional</EDITIONID>
    <VERSION><MAJOR>10</MAJOR><MINOR>0</MINOR><BUILD>26100</BUILD></VERSION></WINDOWS></IMAGE>
    </WIM>
    """

    func testEditionsAndProduct() throws {
        let e = try WimInfo.parse(utf16(sample))
        XCTAssertEqual(e.map(\.name), ["Windows 11 Home", "Windows 11 Pro"])
        XCTAssertEqual(e.map(\.index), [1, 2])
        XCTAssertEqual(e[0].architectureName, "x64")
        XCTAssertEqual(e[0].languages, ["en-US"])
        XCTAssertEqual(e[0].product, .windows11)
        XCTAssertEqual(WimInfo.summary(e), "Windows 11 (build 26100), x64, 2 editions")
    }

    func testVersionsAndServer() {
        XCTAssertEqual(WindowsEdition(index: 1, name: "x", major: 10, build: 19045).product, .windows10)
        XCTAssertEqual(WindowsEdition(index: 1, name: "x", major: 6, minor: 1, build: 7601).product, .windows7)
        XCTAssertEqual(WindowsEdition(index: 1, name: "Windows Server 2025 Standard", editionID: "ServerStandard",
                                      major: 10, build: 26100).product, .server)   // never "Windows 11"
    }

    func testDamagedXMLIsAnError() {
        XCTAssertThrowsError(try WimInfo.parse(Data([0xFF, 0xFE, 0x3C])))
    }

    func testReadsAWimMadeBy7Zip() throws {
        let z = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"].first { FileManager.default.isExecutableFile(atPath: $0) }
        try XCTSkipIf(z == nil, "7-Zip not installed")
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-wiminfo-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dir.appendingPathComponent("src/a.txt"))
        let p = Process(); p.executableURL = URL(fileURLWithPath: z!); p.arguments = ["a", "-twim", "../x.wim", "."]
        p.currentDirectoryURL = dir.appendingPathComponent("src"); p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        // Placed after 4,096 bytes of something else, as inside an ISO.
        var blob = Data(count: 4096); blob.append(try Data(contentsOf: dir.appendingPathComponent("x.wim")))
        let iso = dir.appendingPathComponent("blob.bin"); try blob.write(to: iso)
        XCTAssertEqual(try WimInfo.editions(iso, offset: 4096).count, 1)
    }
}
