import XCTest
@testable import BootUSBCore

/// Saved VHD and VHDX files (D10) read back by 7-Zip, an independent reader used only as a test tool.
final class VirtualDiskFormatTests: XCTestCase {
    let z = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"].first { FileManager.default.isExecutableFile(atPath: $0) }

    func extract(_ file: URL, into out: URL) throws -> Data? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: z!)
        p.arguments = ["x", "-y", "-o" + out.path, file.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "7-Zip couldn't read \(file.lastPathComponent)")
        let files = (try? FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? []
        return files.first.flatMap { try? Data(contentsOf: $0) }
    }

    func testVHDAndVHDXReadBackBy7Zip() throws {
        try XCTSkipIf(z == nil, "7-Zip not installed")
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-vhd-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let disk = ImageSourceTests.sample(5 << 20, seed: 21)   // 5 MiB "drive"
        let size = UInt64(disk.count)

        var vhd = disk; vhd.append(VirtualDiskFormat.vhdFooter(size: size))
        try vhd.write(to: dir.appendingPathComponent("d.vhd"))
        XCTAssertEqual(try extract(dir.appendingPathComponent("d.vhd"), into: dir.appendingPathComponent("a")), disk, "VHD")

        var vhdx = VirtualDiskFormat.vhdxHead(size: size)
        vhdx.append(disk)
        vhdx.append(Data(count: Int(VirtualDiskFormat.vhdxPadding(size: size))))
        try vhdx.write(to: dir.appendingPathComponent("d.vhdx"))
        XCTAssertEqual(try extract(dir.appendingPathComponent("d.vhdx"), into: dir.appendingPathComponent("b")), disk, "VHDX")
    }

    func testCRC32CAndGeometry() {
        XCTAssertEqual(VirtualDiskFormat.crc32c(Data("123456789".utf8)), 0xE306_9283)   // the standard check value
        let g = VirtualDiskFormat.geometry(16 << 30)
        XCTAssertLessThanOrEqual(g.cylinders * g.heads * g.sectorsPerTrack * 512, 16 << 30)
    }

    func testVHDXBlockTableSkipsSectorBitmapSlots() {
        // 129 blocks of 32 MiB: entries 0–127 data, 128 a sector-bitmap slot, 129 the last data block.
        let size = UInt64(129) * VirtualDiskFormat.vhdxBlockSize
        let lay = VirtualDiskFormat.vhdxLayout(size: size)
        XCTAssertEqual(lay.entries, 130)
        let head = VirtualDiskFormat.vhdxHead(size: size)
        func entry(_ i: Int) -> UInt64 {
            let o = Int(lay.batOffset) + i * 8
            return (0 ..< 8).reduce(UInt64(0)) { $0 | UInt64(head[o + $1]) << (8 * UInt64($1)) }
        }
        XCTAssertEqual(entry(128), 0)
        XCTAssertEqual(entry(129) & 7, 6)
        XCTAssertEqual(entry(129) >> 20, (lay.dataOffset + 128 * VirtualDiskFormat.vhdxBlockSize) >> 20)
    }
}
