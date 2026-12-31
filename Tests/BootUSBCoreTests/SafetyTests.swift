import XCTest
@testable import BootUSBCore

/// The rules that decide which disks may be written. These use recorded descriptions only: no tool runs, no disk is
/// touched.
final class TargetPolicyTests: XCTestCase {
    func stick(_ id: String = "disk4", size: UInt64 = 16_000_000_000) -> DiskInfo {
        DiskInfo(bsdName: id, size: size, mediaName: "SanDisk Ultra")
    }
    var real: TargetContext { TargetContext(externalPhysical: ["disk4", "disk5", "disk6"]) }

    func testPlainStickIsOffered() {
        XCTAssertEqual(TargetPolicy.verdict(for: stick(), in: real), .offered(badges: [], hidden: false))
    }

    func testInternalDiskAlwaysRefused() {
        var d = stick(); d.isInternal = true
        XCTAssertEqual(TargetPolicy.verdict(for: d, in: real), .refused(.internalDisk))
        // even with every "show" setting on
        var c = real; c.showExternalHardDrives = true
        XCTAssertEqual(TargetPolicy.verdict(for: d, in: c), .refused(.internalDisk))
        var o = stick(); o.isOSInternal = true
        XCTAssertEqual(TargetPolicy.verdict(for: o, in: c), .refused(.internalDisk))
    }

    func testExternalStartupDiskRefused() {
        // A Mac started from an external SSD: the disk is external and physical, but holds "/".
        var c = real; c.systemDisks = ["disk4": "the startup disk"]
        c.showExternalHardDrives = true
        XCTAssertEqual(TargetPolicy.verdict(for: stick(), in: c), .refused(.systemDisk("the startup disk")))
    }

    func testDiskHoldingImageRefused() {
        var c = real; c.imageDisks = ["disk4"]
        XCTAssertEqual(TargetPolicy.verdict(for: stick(), in: c), .refused(.holdsImage))
    }

    func testPartitionAndUnknownSizeRefused() {
        var p = stick("disk4s1"); p.isWhole = false
        XCTAssertEqual(TargetPolicy.verdict(for: p, in: real), .refused(.notWholeDisk))
        XCTAssertEqual(TargetPolicy.verdict(for: stick(size: 0), in: real), .refused(.unknownSize))
    }

    func testVirtualDisksRefusedInRealMode() {
        var d = stick(); d.isVirtual = true; d.busProtocol = "Disk Image"
        XCTAssertEqual(TargetPolicy.verdict(for: d, in: real), .refused(.virtualDisk))
    }

    func testOnlyListedExternalPhysicalDisks() {
        XCTAssertEqual(TargetPolicy.verdict(for: stick("disk9"), in: real), .refused(.notExternalPhysical))
    }

    func testTestModeOffersOnlyCheckedImages() {
        var img = stick("disk7"); img.isVirtual = true; img.busProtocol = "Disk Image"
        let c = TargetContext(externalPhysical: ["disk4"], testImages: ["disk7"])
        XCTAssertEqual(TargetPolicy.verdict(for: img, in: c), .offered(badges: [.testImage], hidden: false))
        // a real stick is refused in test mode, even though it is external and physical
        XCTAssertEqual(TargetPolicy.verdict(for: stick("disk4"), in: c), .refused(.notTestImage))
        // an image that didn't pass the guard is refused
        var other = img; other.bsdName = "disk8"
        XCTAssertEqual(TargetPolicy.verdict(for: other, in: c), .refused(.notTestImage))
    }

    func testBadgesAndHiding() {
        var locked = stick(); locked.isWritable = false
        XCTAssertEqual(TargetPolicy.verdict(for: locked, in: real), .offered(badges: [.locked], hidden: false))
        XCTAssertFalse(TargetPolicy.verdict(for: locked, in: real).isSelectable)

        var c = real; c.requiredBytes = 20_000_000_000
        XCTAssertEqual(TargetPolicy.verdict(for: stick(), in: c), .offered(badges: [.tooSmall], hidden: false))

        let big = stick(size: 500_000_000_000)
        XCTAssertEqual(TargetPolicy.verdict(for: big, in: real), .offered(badges: [.large], hidden: true))
        var hdd = stick(); hdd.isRemovableMedia = false
        XCTAssertEqual(TargetPolicy.verdict(for: hdd, in: real), .offered(badges: [.externalHardDrive], hidden: true))

        var shown = real; shown.showExternalHardDrives = true
        XCTAssertEqual(TargetPolicy.verdict(for: hdd, in: shown), .offered(badges: [.externalHardDrive], hidden: false))
        XCTAssertTrue(TargetPolicy.verdict(for: hdd, in: shown).isSelectable)

        var userHidden = real; userHidden.hiddenDriveKeys = [stick().identityKey]
        XCTAssertEqual(TargetPolicy.verdict(for: stick(), in: userHidden), .offered(badges: [], hidden: true))
    }

    func testIncompleteDescriptionIsCautious() {
        // diskutil leaves out facts: the disk must come out internal, read-only and virtual → refused.
        let d = DiskInfo(info: ["DeviceIdentifier": "disk4", "TotalSize": 1_000_000])!
        XCTAssertTrue(d.isInternal)
        XCTAssertFalse(d.isWritable)
        XCTAssertTrue(d.isVirtual)
        XCTAssertEqual(TargetPolicy.verdict(for: d, in: real), .refused(.internalDisk))
    }
}

final class DiskInfoTests: XCTestCase {
    /// What `diskutil info -plist` reported for a 16 MB test image on macOS 27.2 (flows/PROBES.md, probe 3).
    let probe: [String: Any] = [
        "DeviceIdentifier": "disk4", "DeviceNode": "/dev/disk4", "Internal": false, "Removable": true,
        "RemovableMedia": true, "Ejectable": true, "VirtualOrPhysical": "Virtual", "BusProtocol": "Disk Image",
        "MediaName": "Disk Image", "IORegistryEntryName": "Apple read/write Media", "WholeDisk": true, "Writable": true,
        "WritableMedia": true, "SystemImage": false, "OSInternalMedia": false, "TotalSize": 16_777_216, "DeviceBlockSize": 512,
    ]

    func testParsesProbe() {
        let d = DiskInfo(info: probe)!
        XCTAssertEqual(d.bsdName, "disk4")
        XCTAssertEqual(d.size, 16_777_216)
        XCTAssertFalse(d.isInternal)
        XCTAssertTrue(d.isVirtual)
        XCTAssertTrue(d.isWritable)
        XCTAssertEqual(d.busProtocol, "Disk Image")
    }

    func testVolumesFromListEntry() {
        let entry: [String: Any] = ["DeviceIdentifier": "disk4", "Partitions": [
            ["DeviceIdentifier": "disk4s1", "VolumeName": "EFI", "Size": 209_715_200, "Content": "EFI"],
            ["DeviceIdentifier": "disk4s2", "VolumeName": "UNTITLED", "MountPoint": "/Volumes/UNTITLED", "Size": 15_000_000_000],
        ]]
        let d = DiskInfo(info: probe, listEntry: entry)!
        XCTAssertEqual(d.volumes.count, 2)
        XCTAssertEqual(d.volumeSummary, "EFI, UNTITLED")
    }

    func testFormatBytes() {
        XCTAssertEqual(formatBytes(16_000_000_000), "16.0 GB")
        XCTAssertEqual(formatBytes(16_000_000_000, units: .binary), "14.9 GiB")
        XCTAssertEqual(formatBytes(512), "512 bytes")
        XCTAssertEqual(formatBytes(128_000_000_000), "128 GB")
    }
}

final class VirtualDiskGuardTests: XCTestCase {
    func system(image: String) -> RecordingDiskSystem {
        let s = RecordingDiskSystem()
        s.infos["disk7"] = ["DeviceIdentifier": "disk7", "BusProtocol": "Disk Image", "VirtualOrPhysical": "Virtual"]
        s.infos["disk4"] = ["DeviceIdentifier": "disk4", "BusProtocol": "USB", "VirtualOrPhysical": "Physical"]
        s.images = ["disk7": image]
        return s
    }

    func testAcceptsOwnImage() throws {
        let g = VirtualDiskGuard(folder: URL(fileURLWithPath: "/tmp/bootusb-tests"))
        XCTAssertEqual(try g.check("/dev/rdisk7", system: system(image: "/tmp/bootusb-tests/a.img")), "/tmp/bootusb-tests/a.img")
        XCTAssertNoThrow(try g.check("disk7s1", system: system(image: "/private/tmp/bootusb-tests/a.img")))
    }

    func testRefusesPhysicalDisk() {
        let g = VirtualDiskGuard(folder: URL(fileURLWithPath: "/tmp/bootusb-tests"))
        XCTAssertThrowsError(try g.check("disk4", system: system(image: "/tmp/bootusb-tests/a.img")))
    }

    func testRefusesImageOutsideFolder() {
        let g = VirtualDiskGuard(folder: URL(fileURLWithPath: "/tmp/bootusb-tests"))
        XCTAssertThrowsError(try g.check("disk7", system: system(image: "/Users/someone/Downloads/x.dmg")))
        // a sibling folder whose name starts the same is not inside
        XCTAssertThrowsError(try g.check("disk7", system: system(image: "/tmp/bootusb-tests-other/a.img")))
    }

    func testRefusesUnattachedDevice() {
        let s = system(image: "/tmp/bootusb-tests/a.img"); s.images = [:]
        XCTAssertThrowsError(try VirtualDiskGuard(folder: URL(fileURLWithPath: "/tmp/bootusb-tests")).check("disk7", system: s))
    }

    func testWholeDiskName() {
        XCTAssertEqual(VirtualDiskGuard.wholeDiskName("/dev/rdisk12"), "disk12")
        XCTAssertEqual(VirtualDiskGuard.wholeDiskName("disk3s1s1"), "disk3")
        XCTAssertNil(VirtualDiskGuard.wholeDiskName("/dev/null"))
        XCTAssertNil(VirtualDiskGuard.wholeDiskName("disk3x"))
    }

    func testImagesFromHdiutilInfo() {
        let d: [String: Any] = ["images": [["image-path": "/tmp/a.img", "system-entities": [
            ["dev-entry": "/dev/disk7"], ["dev-entry": "/dev/disk7s1"]]]]]
        XCTAssertEqual(SystemDiskSystem.images(fromHdiutilInfo: d), ["disk7": "/tmp/a.img"])
    }
}

final class DriveScannerTests: XCTestCase {
    /// A Mac started from an external USB SSD (disk4, APFS container disk5) with a stick (disk6) and a card (disk7).
    func externalBootMac() -> RecordingDiskSystem {
        let s = RecordingDiskSystem()
        s.volumes = ["/": "disk5s1s1", "/System/Volumes/Data": "disk5s5", "/Users/me": "disk5s5", "/Volumes/Stick": "disk6s1"]
        s.infos["disk5s1s1"] = ["DeviceIdentifier": "disk5s1s1", "ParentWholeDisk": "disk5", "APFSPhysicalStores": [["APFSPhysicalStore": "disk4s2"]]]
        s.infos["disk5s5"] = ["DeviceIdentifier": "disk5s5", "ParentWholeDisk": "disk5", "APFSPhysicalStores": [["APFSPhysicalStore": "disk4s2"]]]
        s.infos["disk4s2"] = ["DeviceIdentifier": "disk4s2", "ParentWholeDisk": "disk4"]
        s.infos["disk6s1"] = ["DeviceIdentifier": "disk6s1", "ParentWholeDisk": "disk6"]
        func ext(_ id: String, _ size: Int, removable: Bool, name: String) -> [String: Any] {
            ["DeviceIdentifier": id, "TotalSize": size, "WholeDisk": true, "Internal": false, "RemovableMedia": removable,
             "Ejectable": true, "WritableMedia": true, "VirtualOrPhysical": "Physical", "BusProtocol": "USB", "MediaName": name]
        }
        s.infos["disk4"] = ext("disk4", 1_000_000_000_000, removable: false, name: "Samsung T7")
        s.infos["disk6"] = ext("disk6", 32_000_000_000, removable: true, name: "Kingston DataTraveler")
        s.infos["disk7"] = ext("disk7", 8_000_000_000, removable: true, name: "SD Card Reader")
        s.lists["external"] = ["WholeDisks": ["disk4", "disk5", "disk6", "disk7"]]
        s.lists["external physical"] = ["WholeDisks": ["disk4", "disk6", "disk7"]]
        s.infos["disk5"] = ["DeviceIdentifier": "disk5", "TotalSize": 999_000_000_000, "WholeDisk": true, "Internal": false,
                            "VirtualOrPhysical": "Virtual", "BusProtocol": "USB"]
        return s
    }

    func testExternalBootDiskIsRefusedAndSticksSortedSmallestFirst() {
        let s = externalBootMac()
        let scan = DriveScanner(system: s).scan(protectedPaths: DriveScanner.protectedPaths(home: "/Users/me", appBundle: "/Applications/X.app"))
        XCTAssertEqual(scan.drives.map(\.id), ["disk7", "disk6"])
        let refused = Dictionary(uniqueKeysWithValues: scan.refused.map { ($0.id, $0.verdict) })
        XCTAssertEqual(refused["disk4"], .refused(.systemDisk(L("the startup disk"))))
        XCTAssertEqual(refused["disk5"], .refused(.systemDisk(L("the startup disk"))))
    }

    func testTimeMachineDiskIsRefused() {
        let s = externalBootMac()
        s.volumes["/Volumes/Backups"] = "disk7s2"
        s.infos["disk7s2"] = ["DeviceIdentifier": "disk7s2", "ParentWholeDisk": "disk7"]
        s.backups = ["/Volumes/Backups"]
        let scan = DriveScanner(system: s).scan(protectedPaths: DriveScanner.protectedPaths(home: "/Users/me", appBundle: "/Applications/X.app"))
        XCTAssertEqual(scan.drives.map(\.id), ["disk6"])
        XCTAssertTrue(scan.refused.contains { $0.id == "disk7" && $0.verdict == .refused(.systemDisk(L("a Time Machine backup"))) })
    }

    func testDestinationInfoMountPoints() {
        let d: [String: Any] = ["Destinations": [["Kind": "Local", "MountPoint": "/Volumes/TM"], ["Kind": "Network", "Name": "NAS"]]]
        XCTAssertEqual(SystemDiskSystem.mountPoints(fromDestinationInfo: d), ["/Volumes/TM"])
        XCTAssertEqual(SystemDiskSystem.mountPoints(fromDestinationInfo: [:]), [])
    }

    func testManagedStorageNotice() {
        XCTAssertNil(SystemDiskSystem.storagePolicyNotice(fromManagedPreferences: [:]))
        XCTAssertNotNil(SystemDiskSystem.storagePolicyNotice(fromManagedPreferences: ["mount-controls": ["harddisk-external": ["deny"]]]))
        XCTAssertTrue(SystemDiskSystem.storagePolicyNotice(fromManagedPreferences: ["mount-controls": ["removable": ["read-only"]]])?.contains("read-only") == true)
        XCTAssertNil(SystemDiskSystem.storagePolicyNotice(fromManagedPreferences: ["mount-controls": ["dvd": ["deny"]]]))
    }

    func testImageOnStickRefusesThatStick() {
        let s = externalBootMac()
        let scan = DriveScanner(system: s).scan(imagePath: "/Volumes/Stick/ubuntu.iso",
                                                protectedPaths: DriveScanner.protectedPaths(home: "/Users/me", appBundle: "/Applications/X.app"))
        XCTAssertEqual(scan.drives.map(\.id), ["disk7"])
        XCTAssertTrue(scan.refused.contains { $0.id == "disk6" && $0.verdict == .refused(.holdsImage) })
    }

    func testTestModeNeverOffersRealDrives() {
        let s = externalBootMac()
        s.images = ["disk9": "/tmp/bootusb-tests/t.img"]
        s.infos["disk9"] = ["DeviceIdentifier": "disk9", "TotalSize": 16_777_216, "WholeDisk": true, "Internal": false,
                            "RemovableMedia": true, "WritableMedia": true, "VirtualOrPhysical": "Virtual", "BusProtocol": "Disk Image"]
        let scan = DriveScanner(system: s, testGuard: VirtualDiskGuard(folder: URL(fileURLWithPath: "/tmp/bootusb-tests")))
            .scan(protectedPaths: DriveScanner.protectedPaths(home: "/Users/me", appBundle: "/Applications/X.app"))
        XCTAssertEqual(scan.drives.map(\.id), ["disk9"])
        XCTAssertTrue(scan.refused.isEmpty)   // real drives aren't even candidates in test mode
    }
}

final class DriveDetailsTests: XCTestCase {
    func testSpeedText() {
        XCTAssertEqual(DriveDetails(linkMbps: 480).speedText, "USB 2 (480 Mbit/s)")
        XCTAssertEqual(DriveDetails(linkMbps: 5000).speedText, "USB 3 (5 Gbit/s)")
        XCTAssertNotNil(DriveDetails(linkMbps: 480).slowLinkNote)
        XCTAssertNil(DriveDetails(linkMbps: 10000).slowLinkNote)
    }

    func testSerialMakesHidingSpecific() {
        var a = DiskInfo(bsdName: "disk4", size: 16_000_000_000, mediaName: "SanDisk Ultra")
        var b = a
        a.details = DriveDetails(serial: "AAA111")
        b.details = DriveDetails(serial: "BBB222")
        XCTAssertNotEqual(a.identityKey, b.identityKey, "hiding one stick must not hide another of the same model")
        let c = TargetContext(externalPhysical: ["disk4"], hiddenDriveKeys: [a.identityKey])
        XCTAssertEqual(TargetPolicy.verdict(for: a, in: c), .offered(badges: [], hidden: true))
        XCTAssertEqual(TargetPolicy.verdict(for: b, in: c), .offered(badges: [], hidden: false))
    }

    func testSelectionKeyChangesWhenReplugged() {
        var a = DiskInfo(bsdName: "disk4", size: 16_000_000_000, mediaName: "SanDisk Ultra")
        a.appearance = 100
        var b = a
        b.appearance = 250
        XCTAssertNotEqual(a.selectionKey, b.selectionKey)
    }

    /// D17: a card in the built-in SD slot is offered (badged), but only when removable, ejectable and on the SD bus.
    func testBuiltInSDSlotCard() {
        let card = DiskInfo(bsdName: "disk6", size: 32_000_000_000, isInternal: true, isRemovableMedia: true, isEjectable: true,
                            isWritable: true, isVirtual: false, busProtocol: "Secure Digital", mediaName: "SD Card Reader")
        let c = TargetContext()
        XCTAssertEqual(TargetPolicy.verdict(for: card, in: c), .offered(badges: [.builtInCardSlot], hidden: false))
        var fixed = card; fixed.isRemovableMedia = false
        XCTAssertEqual(TargetPolicy.verdict(for: fixed, in: c), .refused(.internalDisk))
        var notEjectable = card; notEjectable.isEjectable = false
        XCTAssertEqual(TargetPolicy.verdict(for: notEjectable, in: c), .refused(.internalDisk))
        var otherBus = card; otherBus.busProtocol = "Apple Fabric"
        XCTAssertEqual(TargetPolicy.verdict(for: otherBus, in: c), .refused(.internalDisk))
        var osMedia = card; osMedia.isOSInternal = true
        XCTAssertEqual(TargetPolicy.verdict(for: osMedia, in: c), .refused(.internalDisk))
        XCTAssertEqual(TargetPolicy.verdict(for: card, in: TargetContext(systemDisks: ["disk6": "the startup disk"])),
                       .refused(.systemDisk("the startup disk")))
        XCTAssertEqual(TargetPolicy.verdict(for: card, in: TargetContext(testImages: [])), .refused(.notTestImage))
    }
}
