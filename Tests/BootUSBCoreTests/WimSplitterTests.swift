import CryptoKit
import XCTest
@testable import BootUSBCore

/// Our .swm splitter, checked two ways: our own reading of every part, and 7-Zip (an independent WIM reader, used
/// only here as a test tool, never shipped) extracting the split set. The WIM itself is made by 7-Zip.
final class WimSplitterTests: XCTestCase {
    var dir: URL!
    let sevenZip = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz", "/opt/homebrew/bin/7z"].first { FileManager.default.isExecutableFile(atPath: $0) }

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-wim-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src/sub"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    func run(_ tool: String, _ args: [String], cwd: URL) throws -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args; p.currentDirectoryURL = cwd
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit(); return p.terminationStatus
    }

    func makeWim() throws -> (URL, [String: Data]) {
        let z = try XCTUnwrap(sevenZip, "7-Zip not installed")
        var files: [String: Data] = [:]
        for i in 1 ... 6 { files["file\(i).bin"] = ImageSourceTests.sample(i * 40_000 + 123, seed: UInt64(i)) }
        files["sub/a.txt"] = Data("hello\n".utf8)
        for (rel, data) in files { try data.write(to: dir.appendingPathComponent("src/" + rel)) }
        XCTAssertEqual(try run(z, ["a", "-twim", "../install.wim", "."], cwd: dir.appendingPathComponent("src")), 0)
        return (dir.appendingPathComponent("install.wim"), files)
    }

    func testSplitIntoSeveralPartsKeepsEveryResource() throws {
        try XCTSkipIf(sevenZip == nil, "7-Zip not installed")
        let (wim, files) = try makeWim()
        let original = try WimSplitter.read(wim)
        let out = dir.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let parts = try WimSplitter.split(wim, into: out, partSize: 300_000)
        XCTAssertGreaterThan(parts.count, 2)
        XCTAssertEqual(parts.map(\.lastPathComponent).prefix(3), ["install.swm", "install2.swm", "install3.swm"])

        // Our own reading: same set id, numbered parts, spanned flag, every resource where its table says.
        let guid = original.header.subdata(in: 24 ..< 40)
        var seen = Set<Data>()
        for (i, url) in parts.enumerated() {
            let data = try Data(contentsOf: url)
            XCTAssertLessThanOrEqual(data.count, 300_000)
            let h = data.prefix(WimSplitter.headerSize)
            XCTAssertEqual(h.subdata(in: 24 ..< 40), guid)
            XCTAssertEqual(h.le16(40), UInt16(i + 1))
            XCTAssertEqual(h.le16(42), UInt16(parts.count))
            XCTAssertNotEqual(h.le32(16) & 0x08, 0, "spanned")
            let lookup = WimSplitter.Resource(h, 48)
            for k in 0 ..< Int(lookup.storedSize) / WimSplitter.entrySize {
                let o = Int(lookup.offset) + k * WimSplitter.entrySize
                let r = WimSplitter.Resource(data, o)
                XCTAssertEqual(data.le16(o + 24), UInt16(i + 1))
                let hash = data.subdata(in: o + 30 ..< o + 50)
                if r.flags & 0x04 == 0 {   // stored unpacked: its SHA-1 is the hash
                    let bytes = data.subdata(in: Int(r.offset) ..< Int(r.offset + r.storedSize))
                    XCTAssertEqual(Data(Insecure.SHA1.hash(data: bytes)), hash)
                }
                seen.insert(hash)
                if r.flags & 0x02 != 0 { XCTAssertEqual(i, 0, "metadata only in part 1") }
            }
        }
        XCTAssertEqual(seen, Set(original.entries.map(\.hash)), "every resource is in exactly one part")

        // 7-Zip, an independent reader, extracts the split set to the same files.
        let z = try XCTUnwrap(sevenZip)
        let x = dir.appendingPathComponent("x")
        let status = try run(z, ["x", "-y", "-o" + x.path, out.appendingPathComponent("install.swm").path], cwd: out)
        XCTAssertEqual(status, 0, "7-Zip couldn't read the split set")
        for (rel, data) in files {
            let found = FileManager.default.enumerator(atPath: x.path)?.compactMap { $0 as? String }.first { $0.hasSuffix(rel) }
            XCTAssertEqual(found.flatMap { try? Data(contentsOf: x.appendingPathComponent($0)) }, data, rel)
        }
    }

    func testPlanRefusesAPieceBiggerThanAPart() throws {
        try XCTSkipIf(sevenZip == nil, "7-Zip not installed")
        let (wim, _) = try makeWim()
        XCTAssertThrowsError(try WimSplitter.plan(WimSplitter.read(wim), partSize: 50_000)) {
            if case .resourceTooBig = $0 as? WimSplitter.WimError {} else { XCTFail("\($0)") }
        }
        XCTAssertEqual(WimSplitter.partNames(count: 3), ["install.swm", "install2.swm", "install3.swm"])
    }

    func testNotAWim() throws {
        let f = dir.appendingPathComponent("x.wim")
        try Data(count: 300).write(to: f)
        XCTAssertThrowsError(try WimSplitter.read(f)) { XCTAssertEqual($0 as? WimSplitter.WimError, .notWim) }
    }
}
