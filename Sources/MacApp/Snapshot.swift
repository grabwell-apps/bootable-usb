import AppKit
import BootUSBCore
import SwiftUI

/// `--snapshot <folder>`: renders the main window off-screen to PNG files for review, with made-up drives from the
/// recording gateway. Shows no window, runs no disk tool, saves no setting.
enum Snapshot {
    @MainActor static func run(folder: String) -> Int32 {
        _ = NSApplication.shared
        let domain = "\(AppInfo.bundleID).snapshot.\(ProcessInfo.processInfo.processIdentifier)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        let sys = RecordingDiskSystem()
        func disk(_ id: String, _ size: Int, removable: Bool = true, name: String, locked: Bool = false) -> [String: Any] {
            ["DeviceIdentifier": id, "TotalSize": size, "WholeDisk": true, "Internal": false, "RemovableMedia": removable,
             "Ejectable": true, "WritableMedia": !locked, "VirtualOrPhysical": "Physical", "BusProtocol": "USB", "MediaName": name]
        }
        sys.infos["disk4"] = disk("disk4", 16_000_000_000, name: "SanDisk Ultra")
        sys.infos["disk5"] = disk("disk5", 64_000_000_000, name: "Kingston DataTraveler")
        sys.infos["disk6"] = disk("disk6", 8_000_000_000, name: "SD Card Reader", locked: true)
        sys.infos["disk7"] = disk("disk7", 2_000_000_000_000, removable: false, name: "WD Elements")
        sys.lists["external"] = ["WholeDisks": ["disk4", "disk5", "disk6", "disk7"]]
        sys.lists["external physical"] = ["WholeDisks": ["disk4", "disk5", "disk6", "disk7"]]
        sys.lists[""] = ["AllDisksAndPartitions": [
            ["DeviceIdentifier": "disk4", "Partitions": [["DeviceIdentifier": "disk4s1", "VolumeName": "UNTITLED", "Size": 15_900_000_000]]],
            ["DeviceIdentifier": "disk5", "Partitions": [["DeviceIdentifier": "disk5s1", "VolumeName": "BACKUP", "Size": 63_900_000_000]]],
        ]]

        let model = AppModel(system: sys, defaults: defaults, testFolder: nil, logFile: nil, watchDrives: false,
                             launcher: RecordingLauncher(), announcer: RecordingAnnouncer(), actions: RecordingDiskActions(), writerURL: nil,
                             fetcher: RecordingFetcher(), releaseBase: URL(fileURLWithPath: folder).appendingPathComponent("no-release"))
        func render(_ name: String, width: CGFloat = 900, height: CGFloat = 520) {
            model.apply(model.scanner.scan(imagePath: model.imageURL?.path, requiredBytes: model.imageSize, settings: model.settings))
            let host = NSHostingView(rootView: MainView().environmentObject(model).frame(width: width, height: height))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            print("wrote \(url.path)")
        }

        func renderView<V: View>(_ name: String, _ view: V, width: CGFloat, height: CGFloat) {
            let host = NSHostingView(rootView: view.frame(width: width, height: height).background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            print("wrote \(url.path)")
        }

        render("1-empty-image")
        let iso = URL(fileURLWithPath: "/Users/example/Downloads/ubuntu-24.04-desktop-amd64.iso")
        model.imageURL = iso
        model.imageInspected(iso, .success(ImageFacts(format: .raw, fileSize: 6_100_000_000, imageSize: 6_100_000_000, isISO: true,
                                                      hasPartitionTable: true, volumeLabel: "Ubuntu 24.04 LTS amd64")))
        model.selected = []
        render("2-image-chosen")
        if let d = model.scan.drives.first(where: { $0.id == "disk5" }) { model.toggle(d) }
        render("3-drive-chosen")
        model.multipleTargets = true
        model.settings.showExternalHardDrives = true
        if let d = model.scan.drives.first(where: { $0.id == "disk4" }) { model.toggle(d) }
        render("4-several-and-hard-drives")
        render("5-minimum-size", width: 820, height: 440)

        // Writing two drives, then the results.
        let targets = model.selectedDrives.map { JobTarget($0.info) }
        var w = WriteState(folder: JobFolder(URL(fileURLWithPath: "/nonexistent")), token: "", imageName: iso.lastPathComponent, targets: targets)
        w.phase = .writing
        w.progress = WriteProgress(phase: .writing, bytesDone: 2_400_000_000, bytesTotal: 6_100_000_000, fraction: 0.39,
                                   bytesPerSecond: 28_000_000, secondsLeft: 132)
        w.outcomes = targets.map { TargetOutcome(id: $0.bsdName, name: $0.name, state: .writing) }
        model.busy = true
        model.write = w
        render("6-writing")
        render("7-writing-minimum", width: 820, height: 440)
        w.running = false
        w.phase = .finished
        var outcomes = w.outcomes
        outcomes[0].state = .succeeded; outcomes[0].verified = true
        if outcomes.count > 1 { outcomes[1].state = .failed; outcomes[1].verified = false
            outcomes[1].message = L("Verification failed: the drive gave back different data near 1.2 GB. The drive may be faulty or fake.") }
        w.result = WriteResult(cancelled: false, verifySkipped: false, imageBytes: 6_100_000_000, outcomes: outcomes, sourceError: nil)
        w.outcomes = outcomes
        model.busy = false
        model.write = w
        render("8-results")
        // File copy offered for a plain ISO.
        model.write = nil
        model.imageInspected(iso, .success(ImageFacts(format: .raw, fileSize: 6_100_000_000, imageSize: 6_100_000_000, isISO: true,
                                                      hasPartitionTable: false, volumeLabel: "Fedora-WS-Live-41")))
        render("9-file-copy", width: 820, height: 440)
        // Windows installer: the Windows mode and its summary, then splitting the image while copying.
        let winISO = URL(fileURLWithPath: "/Users/example/Downloads/Win11_25H2_English_x64.iso")
        var win = ImageFacts(format: .raw, fileSize: 7_400_000_000, imageSize: 7_400_000_000, isISO: true,
                             hasPartitionTable: false, volumeLabel: "CCCOMA_X64FRE_EN-US_DV9")
        win.windowsImageSize = 6_600_000_000
        model.imageURL = winISO
        model.imageInspected(winISO, .success(win))
        model.multipleTargets = false
        model.selected = []
        if let d = model.scan.drives.first(where: { $0.id == "disk5" }) { model.toggle(d) }
        render("10-windows")
        let wt = model.selectedDrives.map { JobTarget($0.info) }
        var ws = WriteState(folder: JobFolder(URL(fileURLWithPath: "/nonexistent")), token: "", imageName: winISO.lastPathComponent, targets: wt, mode: .windows)
        ws.phase = .copying
        ws.progress = WriteProgress(phase: .copying, bytesDone: 3_100_000_000, bytesTotal: 7_400_000_000, fraction: 0.42,
                                    bytesPerSecond: 21_000_000, secondsLeft: 205,
                                    currentFile: String(format: L("Splitting %@: part %d of %d (%@)"), "install.wim", 1, 2, "install.swm"))
        ws.outcomes = wt.map { TargetOutcome(id: $0.bsdName, name: $0.name, state: .writing) }
        model.busy = true
        model.write = ws
        render("11-windows-splitting", width: 820, height: 440)
        model.busy = false
        model.write = nil
        // The Windows setup options sheet.
        win.windowsEditions = [WindowsEdition(index: 1, name: "Windows 11 Home", architecture: 9, major: 10, build: 26100, languages: ["en-US"]),
                               WindowsEdition(index: 6, name: "Windows 11 Pro", architecture: 9, major: 10, build: 26100, languages: ["en-US"])]
        model.imageInspected(winISO, .success(win))
        var setup = WindowsSetupOptions()
        setup.removeHardwareChecks = true; setup.localAccount = true; setup.userName = "Sam"
        setup.regionLikeThisMac = true; setup.skipPrivacyQuestions = true
        model.settings.windowsSetup = setup
        render("12-windows-options-chosen")
        render("12b-windows-minimum", width: 820, height: 440)
        renderView("13-windows-setup-sheet", WindowsSetupSheet().environmentObject(model), width: 560, height: 600)
        // macOS installer.
        let mac = URL(fileURLWithPath: "/Applications/Install macOS Sonoma.app")
        var macFacts = ImageFacts(format: .macInstallerApp, fileSize: 13_400_000_000, imageSize: 15_440_000_000)
        macFacts.macInstaller = MacInstallerInfo(path: mac.path, name: "Install macOS Sonoma", systemName: "macOS Sonoma",
                                                 version: "14", appBytes: 13_400_000_000, payload: "Contents/SharedSupport/SharedSupport.dmg")
        model.imageURL = mac
        model.imageInspected(mac, .success(macFacts))
        model.selected = []
        if let d = model.scan.drives.first(where: { $0.id == "disk5" }) { model.toggle(d) }
        render("14-mac-installer")
        renderView("15-mac-installers-sheet", MacInstallersSheet().environmentObject(model), width: 520, height: 420)
        // Drive tools (M7).
        model.toolJob = DriveToolJob(tool: .format)
        model.toolJob.fileSystem = .exfat; model.toolJob.label = "Photos"
        renderView("16-drive-tools-format", DriveToolsSheet().environmentObject(model), width: 520, height: 640)
        renderView("16b-drive-tools-minimum", DriveToolsSheet().environmentObject(model), width: 480, height: 360)
        model.toolJob = DriveToolJob(tool: .capacityCheck)
        model.toolJob.capacityPasses = 2
        renderView("17-drive-tools-capacity", DriveToolsSheet().environmentObject(model), width: 520, height: 600)
        model.toolJob = DriveToolJob(tool: .saveImage)
        model.toolJob.saveFormat = .vhdx
        model.toolJob.savePath = NSHomeDirectory() + "/Documents/SanDisk Ultra.vhdx"
        renderView("18-drive-tools-save", DriveToolsSheet().environmentObject(model), width: 520, height: 560)
        let tt = model.selectedDrives.map { JobTarget($0.info) }
        var ts = WriteState(folder: JobFolder(URL(fileURLWithPath: "/nonexistent")), token: "", imageName: DriveTool.capacityCheck.title, targets: tt, mode: .driveTool)
        ts.phase = .writing
        ts.progress = WriteProgress(phase: .writing, bytesDone: 9_000_000_000, bytesTotal: 64_000_000_000, fraction: 0.14,
                                    bytesPerSecond: 18_000_000, secondsLeft: 3_000, currentFile: String(format: L("Pass %d of %d: writing test data"), 1, 2))
        ts.outcomes = tt.map { TargetOutcome(id: $0.bsdName, name: $0.name, state: .writing) }
        model.busy = true
        model.write = ts
        render("19-capacity-check-running", width: 820, height: 440)
        model.busy = false
        model.write = nil

        // Multi-boot drives (M8). The "drive" is a scratch folder under the snapshot folder.
        model.mbRelease = nil
        let key = model.mbTarget?.info.selectionKey ?? ""
        model.applyInspection(key: key, drive: nil, volume: nil, fileSystem: nil, items: [])
        renderView("20-multiboot-new", MultibootSheet().environmentObject(model), width: 620, height: 720)
        model.mbRelease = MultibootRelease.Prepared(folder: "/nonexistent", version: "1.0.99", zipSHA256: String(repeating: "3f9a", count: 16), hashes: [:])
        let vol = URL(fileURLWithPath: folder).appendingPathComponent("mb-volume")
        try? FileManager.default.createDirectory(at: vol.appendingPathComponent("Linux"), withIntermediateDirectories: true)
        for f in ["Linux/ubuntu-24.04-desktop-amd64.iso", "Win11_24H2_English_x64.iso", "Win11_24H2_English_x64.iso.sha256"] {
            FileManager.default.createFile(atPath: vol.appendingPathComponent(f).path, contents: Data(count: 4096))
        }
        var cfg = MultibootConfig.sample
        cfg.setControl("VTOY_MENU_TIMEOUT", "10")
        cfg.setPairs("menu_alias", value: "alias", [("/Win11_24H2_English_x64.iso", "Windows 11"), ("/Linux/", "Linux systems")])
        try? cfg.save(volume: vol.path, backup: false)
        let onStick = MultibootDrive(style: .mbr, dataStart: 2048, dataSectors: 31_000_000, bootStart: 31_002_048, version: "1.0.97", secureBoot: true)
        model.applyInspection(key: key, drive: onStick, volume: vol.path, fileSystem: "ExFAT", items: MultibootLibrary.items(on: vol.path))
        renderView("21-multiboot-update", MultibootSheet().environmentObject(model), width: 620, height: 720)
        renderView("21b-multiboot-minimum", MultibootSheet().environmentObject(model), width: 560, height: 420)
        renderView("22-multiboot-images", MultibootSheet(tab: 1).environmentObject(model), width: 620, height: 560)
        renderView("23-multiboot-settings", MultibootSheet(tab: 2).environmentObject(model), width: 620, height: 640)
        model.beginMultiboot(.install)
        if let q = model.questions.first {
            renderView("24-multiboot-typed-yes", QuestionSheet(question: q, step: 1, steps: model.questions.count).environmentObject(model), width: 460, height: 240)
        }
        model.answerQuestion(confirm: false)
        return 0
    }
}
