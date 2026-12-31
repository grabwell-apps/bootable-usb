import AppKit
import BootUSBCore
import Foundation

/// Off-screen checks of the app layer. Never touches the Mac: scratch preferences domain (deleted at the end),
/// recording disk gateway (no tool runs, no disk is read or written), no window, no alert, no network.
enum SelfTest {
    static var failures = 0
    static var passed = 0

    static func check(_ ok: Bool, _ what: String, line: Int = #line) {
        if ok { passed += 1 } else { failures += 1; print("FAIL (line \(line)): \(what)") }
    }

    static func run() -> Int32 {
        MainActor.assumeIsolated { runAll() }
        print("selftest: \(passed) checks passed, \(failures) failed"); fflush(stdout)
        return failures == 0 ? 0 : 1
    }

    @MainActor static func runAll() {
        let domain = "\(AppInfo.bundleID).selftest.\(ProcessInfo.processInfo.processIdentifier)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }

        let sys = RecordingDiskSystem()
        func stick(_ id: String, _ size: Int, removable: Bool = true, name: String) -> [String: Any] {
            ["DeviceIdentifier": id, "TotalSize": size, "WholeDisk": true, "Internal": false, "RemovableMedia": removable,
             "Ejectable": true, "WritableMedia": true, "VirtualOrPhysical": "Physical", "BusProtocol": "USB", "MediaName": name]
        }
        sys.volumes = ["/": "disk3s1s1"]
        sys.infos["disk3s1s1"] = ["DeviceIdentifier": "disk3s1s1", "ParentWholeDisk": "disk3", "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]]]
        sys.infos["disk0s2"] = ["DeviceIdentifier": "disk0s2", "ParentWholeDisk": "disk0"]
        sys.infos["disk4"] = stick("disk4", 16_000_000_000, name: "SanDisk Ultra")
        sys.lists["external"] = ["WholeDisks": ["disk4"]]
        sys.lists["external physical"] = ["WholeDisks": ["disk4"]]

        let model = AppModel(system: sys, defaults: defaults, testFolder: nil, logFile: nil, watchDrives: false,
                             launcher: RecordingLauncher(), announcer: RecordingAnnouncer(), actions: RecordingDiskActions(),
                             writerURL: nil, fetcher: RecordingFetcher())
        let scanner = model.scanner
        func rescan() { model.apply(scanner.scan(imagePath: model.imageURL?.path, requiredBytes: model.imageSize, settings: model.settings)) }

        // One ordinary stick: listed and chosen automatically.
        rescan()
        check(model.scan.drives.map(\.id) == ["disk4"], "one stick listed")
        check(model.selectedIDs == ["disk4"], "a single ordinary stick is chosen automatically")

        // A second, large drive arrives: hidden (D14), nothing else changes.
        sys.infos["disk5"] = stick("disk5", 2_000_000_000_000, removable: false, name: "WD Elements")
        sys.lists["external"] = ["WholeDisks": ["disk4", "disk5"]]
        sys.lists["external physical"] = ["WholeDisks": ["disk4", "disk5"]]
        rescan()
        check(model.scan.drives.map(\.id) == ["disk4"] && model.scan.hidden.map(\.id) == ["disk5"], "large hard drive hidden")
        model.settings.showExternalHardDrives = true
        rescan()
        check(model.scan.drives.map(\.id) == ["disk4", "disk5"], "shown when the setting is on, smallest first")
        check(SettingsStore(defaults: defaults).load().showExternalHardDrives, "setting saved in the scratch domain")

        // Several drives at once.
        model.multipleTargets = true
        if let big = model.scan.drives.first(where: { $0.id == "disk5" }) { model.toggle(big) }
        check(model.selectedIDs == ["disk4", "disk5"], "two drives ticked")

        // The stick is pulled out: it leaves the selection, with a log line.
        sys.lists["external"] = ["WholeDisks": ["disk5"]]
        sys.lists["external physical"] = ["WholeDisks": ["disk5"]]
        rescan()
        check(model.selectedIDs == ["disk5"] && model.selected.count == 1, "unplugged drive leaves the selection")
                check(model.log.entries.contains { $0.kind == .warning && $0.text.contains("disk4") }, "unplug logged")

        // A different stick that later gets the same disk number does not inherit the selection.
        sys.appearances["disk5"] = 2
        rescan()
        check(model.selected.isEmpty, "a re-plugged drive with a reused number is not selected")
        if let big = model.scan.drives.first(where: { $0.id == "disk5" }) { model.toggle(big) }

        // "Never list this drive".
        if let big = model.scan.drives.first(where: { $0.id == "disk5" }) { model.hide(big) }
        rescan()
        check(model.scan.drives.isEmpty && model.scan.hidden.map(\.id) == ["disk5"], "hidden by the user")
        check(model.selected.isEmpty, "hidden drive deselected")

        // The internal disk is never a candidate: refused even if macOS lists it as external.
        sys.lists["external"] = ["WholeDisks": ["disk0"]]
        sys.infos["disk0"] = stick("disk0", 500_000_000_000, name: "APPLE SSD")
        rescan()
        check(model.scan.refused.contains { $0.id == "disk0" && $0.verdict == .refused(.systemDisk(L("the startup disk"))) },
              "startup disk refused")

        // Image stored on a stick refuses that stick.
        sys.infos["disk6"] = stick("disk6", 32_000_000_000, name: "Kingston")
        sys.infos["disk6s1"] = ["DeviceIdentifier": "disk6s1", "ParentWholeDisk": "disk6"]
        sys.volumes["/Volumes/K"] = "disk6s1"
        sys.lists["external"] = ["WholeDisks": ["disk6"]]
        sys.lists["external physical"] = ["WholeDisks": ["disk6"]]
        model.imageURL = URL(fileURLWithPath: "/Volumes/K/linux.iso")
        rescan()
        check(model.scan.refused.first?.verdict == .refused(.holdsImage), "image on the stick refuses it")

        // A Time Machine disk is refused; a managed Mac's storage block shows as a notice.
        sys.backups = ["/Volumes/K"]
        sys.policyNotice = "managed"
        rescan()
        check(model.scan.refused.first?.verdict == .refused(.systemDisk(L("a Time Machine backup"))), "Time Machine disk refused")
        check(model.scan.notice == "managed", "managed-Mac notice shown")
        sys.backups = []; sys.policyNotice = nil

        // The command line uses the same rules and lists only (no write, no prompt).
        let (cliStatus, cliText) = CommandLineTool.run(["--list-drives", "--all"], system: sys, settings: AppSettings(), testFolder: nil)
        check(cliStatus == 0 && cliText.contains("/dev/disk6") && cliText.contains("offered"), "command line lists with the same verdicts")
        check(CommandLineTool.run(["--erase"], system: sys, settings: AppSettings(), testFolder: nil).0 == 64, "command line has no erase")

        // No destructive call was made: only reads.
        check(sys.calls.allSatisfy { $0.hasPrefix("info ") || $0.hasPrefix("list") || $0.hasPrefix("volume ") || ["images", "backups", "policy"].contains($0) },
              "only read-only calls reached the gateway")

        writeFlow(defaults: defaults, stick: stick)

        // Update feed parsing (no network).
        let feed = #"[{"tag_name":"v0.2.0","prerelease":true,"draft":false,"body":"beta","assets":[]},{"tag_name":"v0.1.1","prerelease":false,"draft":false,"body":"fixes","html_url":"https://example.invalid/r","assets":[{"name":"App-0.1.1.dmg","browser_download_url":"https://example.invalid/a.dmg"}]}]"#
        let stable = Updates.latest(fromGitHubJSON: Data(feed.utf8), includeBetas: false)
        check(stable?.version == "0.1.1" && stable?.downloadURL != nil, "stable release found")
        check(Updates.latest(fromGitHubJSON: Data(feed.utf8), includeBetas: true)?.version == "0.2.0", "beta found when wanted")
        check(Updates.isNewer("0.10.0", than: "0.9.9") && !Updates.isNewer("0.1.0", than: "0.1"), "version order")
        check(!Updates.isDue(interval: .never, lastCheck: nil) && Updates.isDue(interval: .weekly, lastCheck: nil), "schedule")

        // Help topics and settings defaults.
        check(HelpView.topics.count >= 5, "help topics present")
        model.store.reset()
        check(model.store.load() == AppSettings(), "reset restores defaults")
    }

    /// The write flow up to the writer, and what the window makes of the writer's reports. The writer is never
    /// started: a recording launcher takes the job, and the test writes the writer's reports itself.
    @MainActor static func writeFlow(defaults: UserDefaults, stick: (String, Int, Bool, String) -> [String: Any]) {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bootusb-selftest-\(ProcessInfo.processInfo.processIdentifier)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let sys = RecordingDiskSystem()
        sys.volumes = ["/": "disk3s1s1"]
        sys.infos["disk3s1s1"] = ["DeviceIdentifier": "disk3s1s1", "ParentWholeDisk": "disk3"]
        sys.infos["disk4"] = stick("disk4", 16_000_000_000, true, "SanDisk Ultra")
        sys.infos["disk5"] = stick("disk5", 2_000_000_000_000, false, "WD Elements")
        sys.lists["external"] = ["WholeDisks": ["disk4", "disk5"]]
        sys.lists["external physical"] = ["WholeDisks": ["disk4", "disk5"]]
        let launcher = RecordingLauncher(), announcer = RecordingAnnouncer(), actions = RecordingDiskActions()
        let model = AppModel(system: sys, defaults: defaults, testFolder: nil, logFile: nil, watchDrives: false,
                             launcher: launcher, announcer: announcer, actions: actions, jobsFolder: scratch.appendingPathComponent("jobs"),
                             writerURL: URL(fileURLWithPath: "/nonexistent/Writer"), fetcher: RecordingFetcher(),
                             releaseBase: scratch.appendingPathComponent("Ventoy"))
        model.settings = AppSettings()   // the scratch domain holds earlier checks' choices (a hidden drive)
        func rescan() { model.apply(model.scanner.scan(imagePath: model.imageURL?.path, requiredBytes: model.imageSize, settings: model.settings)) }
        let image = URL(fileURLWithPath: "/Users/someone/Downloads/linux.iso")
        model.imageURL = image
        model.imageInspected(image, .success(ImageFacts(format: .raw, fileSize: 3_000_000_000, imageSize: 3_000_000_000, isISO: true, hasPartitionTable: true)))
        rescan()
        check(model.selectedIDs == ["disk4"] && model.canWrite, "ready to write")

        // Questions: just the erase confirmation for one plain stick; Cancel stops everything.
        model.beginWrite()
        check(model.questions.map(\.kind) == [.erase] && model.questions[0].title.contains("SanDisk"), "one erase question naming the drive")
        model.answerQuestion(confirm: false)
        check(model.questionIndex == nil && launcher.launches.isEmpty, "cancel at the question writes nothing")

        // Confirmed: one job handed to the writer through the admin dialog (real mode).
        model.beginWrite(); model.answerQuestion(confirm: true)
        check(launcher.launches.count == 1 && launcher.launches[0].admin, "real drives go through the admin dialog")
        check(model.busy && model.write?.running == true, "busy while writing")
        guard let w = model.write else { return check(false, "write state") }
        let attrs = try? FileManager.default.attributesOfItem(atPath: w.folder.job.path)
        check(((attrs?[.posixPermissions] as? Int) ?? 0o777) & 0o077 == 0, "job file only the user can read")
        let job = try? JobCheck.load(folder: w.folder, token: w.token)
        check(job?.targets.map(\.bsdName) == ["disk4"] && job?.verify == true && job?.testImagesFolder == nil, "job names the confirmed drive")
        let before = sys.calls.count
        rescan(); model.rescan()
        check(sys.calls.count > before, "manual scan still works")   // (the model's own rescan is a no-op while busy)

        func emit(_ events: [WriterEvent]) {
            let enc = JSONEncoder()
            guard let fh = try? FileHandle(forWritingTo: w.folder.status) else { return }
            fh.seekToEndOfFile()
            for e in events { if var d = try? enc.encode(e) { d.append(0x0A); fh.write(d) } }
            try? fh.close()
        }
        var outcome = TargetOutcome(id: "disk4", name: "SanDisk Ultra", state: .writing)
        emit([.phase(.writing), .progress(WriteProgress(phase: .writing, bytesDone: 1_500_000_000, bytesTotal: 3_000_000_000, fraction: 0.5, bytesPerSecond: 30_000_000, secondsLeft: 50), [outcome])])
        model.pollWriter()
        check(model.write?.progress?.fraction == 0.5 && model.write?.phase == .writing, "progress shown")
        outcome.state = .succeeded; outcome.verified = true
        emit([.finished(WriteResult(cancelled: false, verifySkipped: false, imageBytes: 3_000_000_000, outcomes: [outcome], sourceError: nil))])
        model.writerEnded(code: 0, text: nil)
        check(model.write?.succeeded == true && model.write?.summary == L("The drive is ready."), "success shown")
        check(!model.busy && !FileManager.default.fileExists(atPath: w.folder.url.path), "job folder removed when done")
        check(announcer.announcements.last?.success == true, "sound and notification on success")
        model.dismissResult()

        // A hard drive among the targets: its warning comes before the erase question.
        model.settings.showExternalHardDrives = true
        rescan()
        model.multipleTargets = true
        if let big = model.scan.drives.first(where: { $0.id == "disk5" }) { model.toggle(big) }
        model.beginWrite()
        check(model.questions.map(\.id) == ["big-disk5", "erase"], "warnings first, erase last: \(model.questions.map(\.id)) \(model.selectedIDs) \(model.scan.drives.map(\.id))")
        check(model.questions.last?.confirmLabel == String(format: L("Erase %d Drives and Write"), 2), "erase button names the count")
        model.answerQuestion(confirm: false)

        // Password prompt cancelled: nothing written, said plainly.
        model.beginWrite(); model.answerQuestion(confirm: true); model.answerQuestion(confirm: true)
        model.writerEnded(code: SystemWriterLauncher.userCancelled, text: nil)
        check(model.write?.refusal?.contains(L("Nothing was written.")) == true && !model.busy, "password cancel reported")
        model.dismissResult()

        // The writer stops in the middle: the window says the drives may be partly written (never stuck).
        model.beginWrite(); model.answerQuestion(confirm: true); model.answerQuestion(confirm: true)
        if let w2 = model.write {
            let enc = JSONEncoder()
            if let fh = try? FileHandle(forWritingTo: w2.folder.status), var d = try? enc.encode(WriterEvent.phase(.writing)) {
                d.append(0x0A); fh.write(d); try? fh.close()
            }
        }
        model.writerEnded(code: 9, text: nil)
        check(model.write?.refusal?.contains(L("partly written")) == true, "crash mid-write says the drive state")
        check(announcer.announcements.last?.success == false, "failure announced")

        model.dismissResult()

        // File-copy mode for a plain ISO: suggested, no password needed, the job carries the FAT32 name.
        model.multipleTargets = false
        model.selected = []
        model.imageInspected(image, .success(ImageFacts(format: .raw, fileSize: 3_000_000_000, imageSize: 3_000_000_000, isISO: true,
                                                        hasPartitionTable: false, volumeLabel: "Ubuntu 26.04")))
        rescan()
        check(model.writeMode == .fileCopy, "plain ISO suggests file copy")
        model.selected = [model.scan.drives.first { $0.id == "disk4" }!.info.selectionKey]
        let launchesBefore = launcher.launches.count
        model.beginWrite()
        check(model.questions.last?.message.contains("UBUNTU_26_0") == true, "erase question names the FAT32 name")
        model.answerQuestion(confirm: true)
        check(launcher.launches.count == launchesBefore + 1 && launcher.launches.last?.admin == false, "file copy needs no password")
        if let w3 = model.write { check((try? JobCheck.load(folder: w3.folder, token: w3.token))?.mode == .fileCopy, "job is file copy") }
        model.writerEnded(code: 0, text: nil)
        model.dismissResult()

        // An ISO with neither a boot record nor EFI/BOOT: byte for byte only, with a note (walkthrough 31 Dec).
        var noEFI = ImageFacts(format: .raw, fileSize: 50_000_000, imageSize: 50_000_000, isISO: true, hasPartitionTable: false, volumeLabel: "DATA")
        noEFI.hasEFIBoot = false
        model.imageInspected(image, .success(noEFI))
        check(model.writeMode == .raw && !KnownImages.offersFileCopy(noEFI), "an ISO without UEFI files isn't offered file copy")
        check(KnownImages.note(fileName: image.lastPathComponent, facts: noEFI, mode: .raw)?.contains("won't start") == true,
              "and says the drive won't start a computer")
        check(HashText.split("Saved. SHA-256: " + String(repeating: "0f", count: 32)).hash?.count == 64, "a trailing checksum gets its own line")

        // Windows installer ISO: Windows mode suggested, no byte-for-byte or plain file copy, no password, job says windows.
        var win = ImageFacts(format: .raw, fileSize: 6_000_000_000, imageSize: 6_000_000_000, isISO: true,
                             hasPartitionTable: false, volumeLabel: "CCCOMA_X64FRE_EN-US_DV9")
        win.windowsImageSize = 5_200_000_000
        model.imageInspected(image, .success(win))
        rescan()
        check(model.writeMode == .windows && !KnownImages.offersFileCopy(win), "Windows ISO suggests the Windows mode")
        check(KnownImages.windowsSummary(win) != nil, "Windows summary shown")
        model.selected = [model.scan.drives.first { $0.id == "disk4" }!.info.selectionKey]
        let winBefore = launcher.launches.count
        model.beginWrite(); model.answerQuestion(confirm: true)
        check(launcher.launches.count == winBefore + 1 && launcher.launches.last?.admin == false, "Windows mode needs no password")
        if let w4 = model.write { check((try? JobCheck.load(folder: w4.folder, token: w4.token))?.mode == .windows, "job is Windows mode") }
        model.writerEnded(code: 0, text: nil)
        model.dismissResult()

        // Windows setup options (D7): listed in the erase question, carried by the job; a bad user name blocks Write.
        var setup = WindowsSetupOptions()
        setup.localAccount = true; setup.userName = "a/b"; setup.skipPrivacyQuestions = true
        model.settings.windowsSetup = setup
        check(!model.canWrite && model.windowsSetupProblem != nil, "invalid user name blocks writing, with the reason")
        model.settings.windowsSetup.userName = "Tester"
        check(model.canWrite, "valid options allow writing")
        model.beginWrite()
        check(model.questions.last?.message.contains("autounattend.xml") == true, "erase question lists the setup options")
        model.answerQuestion(confirm: true)
        if let w5 = model.write {
            let j = try? JobCheck.load(folder: w5.folder, token: w5.token)
            check(j?.windowsSetup?.localAccount == true && j?.windowsSetup?.userName == "Tester", "job carries the setup options")
        }
        model.writerEnded(code: 0, text: nil)
        model.dismissResult()
        model.settings.windowsSetup.regionLikeThisMac = true
        model.settings.windowsSetup.silentInstall = true
        model.beginWrite()
        check(model.questions.first?.id == "silent" && model.fileCopyLabel == WindowsSetup.silentLabel, "silent install warned and labelled")
        model.answerQuestion(confirm: false)
        var own = win; own.hasOwnAnswerFile = true
        model.imageInspected(image, .success(own))
        check(model.effectiveWindowsSetup == nil, "an ISO with its own answer file gets no options")
        model.settings.windowsSetup = WindowsSetupOptions()

        // macOS installer (D9): its own mode, one drive only, always the administrator dialog for real drives.
        let mac = URL(fileURLWithPath: "/Applications/Install macOS Sonoma.app")
        var macFacts = ImageFacts(format: .macInstallerApp, fileSize: 13_000_000_000, imageSize: 15_000_000_000)
        macFacts.macInstaller = MacInstallerInfo(path: mac.path, name: "Install macOS Sonoma", systemName: "macOS Sonoma",
                                                 version: "14", appBytes: 13_000_000_000, payload: "Contents/SharedSupport/SharedSupport.dmg")
        model.multipleTargets = true
        model.imageURL = mac
        model.imageInspected(mac, .success(macFacts))
        rescan()
        check(model.writeMode == .macInstaller && !model.multipleTargets, "macOS installer mode, one drive")
        model.selected = [model.scan.drives.first { $0.id == "disk4" }!.info.selectionKey]
        let macBefore = launcher.launches.count
        model.beginWrite()
        check(model.questions.last?.message.contains("createinstallmedia") == true, "erase question names Apple's tool")
        model.answerQuestion(confirm: true)
        check(launcher.launches.count == macBefore + 1 && launcher.launches.last?.admin == true, "macOS installer goes through the admin dialog")
        if let w6 = model.write { check((try? JobCheck.load(folder: w6.folder, token: w6.token))?.mode == .macInstaller, "job is macOS installer") }
        model.writerEnded(code: 0, text: nil)
        model.dismissResult()
        check(StartupHelp.text(mode: .macInstaller).contains("Apple silicon"), "Mac startup tips")

        // Drive tools (M7): same questions, writer and progress panel; quick format needs no password.
        model.multipleTargets = false
        model.selected = [model.scan.drives.first { $0.id == "disk4" }!.info.selectionKey]
        model.openDriveTools(.format)
        check(model.showingDriveTools && model.toolProblem == nil, "drive tools open on the chosen drive")
        model.showingDriveTools = false
        model.toolJob.fileSystem = .exfat; model.toolJob.label = "Photos: 2026/Dec"
        check(model.toolLabelPreview == "Photos 2026Dec", "exFAT name preview drops : and / only")
        model.toolJob.fileSystem = .fat32
        check(model.toolLabelPreview == "PHOTOS__202", "FAT name preview: capitals, 11 characters")
        let toolBefore = launcher.launches.count
        model.beginTool()
        check(model.questions.last?.kind == .erase && model.questions.last?.title.contains(L("Format")) == true, "tool asks before erasing")
        model.answerQuestion(confirm: false)
        check(launcher.launches.count == toolBefore && model.pendingTool == nil, "cancel at the tool question runs nothing")
        model.beginTool(); model.answerQuestion(confirm: true)
        check(launcher.launches.count == toolBefore + 1 && launcher.launches.last?.admin == false, "quick format needs no password")
        if let w7 = model.write {
            let job7 = try? JobCheck.load(folder: w7.folder, token: w7.token)
            check(job7?.mode == .driveTool && job7?.tool?.fileSystem == .fat32 && job7?.targets.map(\.bsdName) == ["disk4"], "tool job names the drive")
            let enc = JSONEncoder()
            if let fh = try? FileHandle(forWritingTo: w7.folder.status) {
                fh.seekToEndOfFile()
                let done = TargetOutcome(id: "disk4", name: "SanDisk Ultra", state: .succeeded)
                if var d = try? enc.encode(WriterEvent.finished(WriteResult(cancelled: false, verifySkipped: false, imageBytes: 0, outcomes: [done], sourceError: nil))) {
                    d.append(0x0A); fh.write(d)
                }
                try? fh.close()
            }
        }
        model.writerEnded(code: 0, text: nil)
        check(model.write?.summary == String(format: L("%@ finished."), L("Format")), "tool result named")
        model.dismissResult()
        model.toolJob.slowFormat = true
        model.beginTool(); model.answerQuestion(confirm: true)
        check(launcher.launches.last?.admin == true, "slow format goes through the admin dialog")
        model.writerEnded(code: 0, text: nil); model.dismissResult()
        model.toolJob = DriveToolJob(tool: .saveImage)
        check(model.toolProblem == L("Choose where to save the image."), "saving needs a file first")
        model.toolJob.savePath = scratch.appendingPathComponent("stick.img").path
        let saveBefore = launcher.launches.count
        model.beginTool()
        check(model.questions.isEmpty && launcher.launches.count == saveBefore + 1 && launcher.launches.last?.admin == true,
              "saving asks nothing (the drive isn't changed) and reads as root")
        model.writerEnded(code: 0, text: nil); model.dismissResult()
        model.toolJob = DriveToolJob(tool: .clone)
        check(model.toolProblem == L("Choose the drive to copy from."), "clone needs a source")
        model.toolJob.source = JobTarget(bsdName: "disk4", selectionKey: "x", size: 16_000_000_000, name: "SanDisk Ultra")
        check(model.toolProblem == L("The drive copied from can't also be a target."), "clone source is not a target")
        model.toolJob = DriveToolJob(tool: .capacityCheck)
        model.beginTool()
        check(model.questions.last?.message.contains(L("This takes a long time")) == true, "long-job notice with the time (B-P11.5)")
        model.answerQuestion(confirm: false)
        model.toolJob = DriveToolJob(tool: .format)
        model.toolJob.fileSystem = .fat16
        check(model.toolProblem != nil, "FAT16 refused on a 16 GB drive before anything starts")
        model.toolJob = DriveToolJob(tool: .format)

        // Multi-boot drives (M8): nothing is downloaded until asked; the questions; the writer job.
        let fetcher = model.fetcher as! RecordingFetcher
        model.openMultiboot()
        check(fetcher.requests.isEmpty, "opening the multi-boot sheet downloads nothing (D5)")
        let stickKey = model.mbTarget?.info.selectionKey ?? ""
        model.applyInspection(key: stickKey, drive: nil, volume: nil, fileSystem: nil, items: [])
        check(model.mbJob.action == .install && model.mbProblem(.install) == L("Download the multi-boot release first."), "install needs the release")
        check(model.mbProblem(.update) != nil && model.mbProblem(.reformat) != nil, "update and reformat need a multi-boot drive")
        model.useDownloadedZip(URL(fileURLWithPath: "/Users/someone/Downloads/other.zip"))
        check(model.mbFetchError != nil && fetcher.requests.isEmpty, "a zip that isn't the release is refused without downloading")
        let relFolder = scratch.appendingPathComponent("Ventoy/1.0.99")
        try? FileManager.default.createDirectory(at: relFolder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(MultibootRelease.Prepared(folder: relFolder.path, version: "1.0.99", zipSHA256: "ab", hashes: [:]))
            .write(to: relFolder.appendingPathComponent("prepared.json"))
        model.mbRelease = nil
        model.openMultiboot()
        model.applyInspection(key: stickKey, drive: nil, volume: nil, fileSystem: nil, items: [])
        check(model.mbRelease?.version == "1.0.99" && fetcher.requests.isEmpty, "a release downloaded earlier is found on disk")
        check(model.mbProblem(.install) == nil, "install ready")
        let mbBefore = launcher.launches.count
        model.beginMultiboot(.install)
        check(model.questions.map(\.id) == ["erase"] && model.questions[0].kind == .erase, "one erase question for a fresh stick")
        model.answerQuestion(confirm: false)
        check(launcher.launches.count == mbBefore && model.pendingMultiboot == nil, "cancel at the multi-boot question runs nothing")
        model.beginMultiboot(.install); model.answerQuestion(confirm: true)
        check(launcher.launches.count == mbBefore + 1 && launcher.launches.last?.admin == true && model.write?.mode == .multiboot,
              "multi-boot install goes through the admin dialog")
        if let wm = model.write {   // the install succeeds: the app remembers what it wrote (MBR drives can't be read back)
            if let fh = try? FileHandle(forWritingTo: wm.folder.status) {
                fh.seekToEndOfFile()
                let done = TargetOutcome(id: wm.targets[0].bsdName, name: wm.targets[0].name, state: .succeeded)
                if var d = try? JSONEncoder().encode(WriterEvent.finished(WriteResult(cancelled: false, verifySkipped: false, imageBytes: 0, outcomes: [done], sourceError: nil))) {
                    d.append(0x0A); fh.write(d)
                }
                try? fh.close()
            }
        }
        let mbJobFile = launcher.launches.last.map { (try? Data(contentsOf: $0.folder.job)).flatMap { try? JSONDecoder().decode(WriteJob.self, from: $0) } } ?? nil
        check(mbJobFile?.multiboot?.release?.version == "1.0.99" && mbJobFile?.multiboot?.action == .install && mbJobFile?.eject == false,
              "the job carries the prepared release and keeps the drive attached")
        model.writerEnded(code: 0, text: nil); model.dismissResult()
        check(model.mbWritten[stickKey]?.version == "1.0.99", "a finished install remembers the version it wrote")
        model.applyInspection(key: stickKey, drive: MultibootDrive(style: .mbr, dataStart: 2048, dataSectors: 1000, bootStart: 3048),
                              volume: nil, fileSystem: "ExFAT", items: [])
        check(model.mbStatus.contains("1.0.99") && model.mbStatus.contains("just wrote") && !model.mbStatus.contains("repair"),
              "an MBR drive shows the version this app wrote, not a repair hint")
        let onStick = MultibootDrive(style: .gpt, dataStart: 2048, dataSectors: 1000, bootStart: 3048, version: "1.0.98", secureBoot: false)
        model.applyInspection(key: stickKey, drive: onStick, volume: nil, fileSystem: "ExFAT", items: [])
        check(model.mbJob.action == .update && model.mbJob.secureBoot == false, "a multi-boot drive suggests Update with its own Secure Boot choice")
        check(model.mbStatus.contains("1.0.98") && model.mbStatus.contains("1.0.99"), "status shows both versions (B-P2.12)")
        model.beginMultiboot(.install)
        check(model.questions.first?.typed == "YES", "installing over a multi-boot drive asks for YES (B-P3.21)")
        model.answerQuestion(confirm: false)
        model.beginMultiboot(.update)
        check(model.questions.map(\.id) == ["mb-update"], "update asks one question")
        model.answerQuestion(confirm: true)
        let upd = launcher.launches.last.map { (try? Data(contentsOf: $0.folder.job)).flatMap { try? JSONDecoder().decode(WriteJob.self, from: $0) } } ?? nil
        check(upd?.multiboot?.style == .gpt && upd?.multiboot?.action == .update, "update keeps the drive's partition style")
        model.writerEnded(code: 0, text: nil); model.dismissResult()
        check(StartupHelp.text(mode: .multiboot).contains("data partition"), "multi-boot startup tips")
        check(fetcher.requests.isEmpty, "no network in the whole self-test")

        // Eject: offered drives only, never a refused one, never while writing.
        if let stickDrive = model.scan.drives.first(where: { $0.id == "disk4" }) { model.eject(stickDrive) }
        model.eject(Drive(info: DiskInfo(bsdName: "disk3", size: 1), verdict: .refused(.internalDisk)))
        check(!actions.calls.contains("eject disk3"), "a refused drive is never ejected")

        // Small rules.
        check(WebImage.validate("https://example.invalid/a.iso") != nil && WebImage.validate("ftp://x/a.iso") == nil
              && WebImage.validate("file:///etc/passwd") == nil && WebImage.validate("") == nil, "web addresses: http and https only")
        check(LaunchOptions.imageArgument(["-TestImagesFolder", "/tmp", "--selftest"]) == nil, "option values are not images")
        check(ImageConverter.percent(fromLine: "PERCENT:42.5") == 0.425 && ImageConverter.percent(fromLine: "PERCENT:-1.0") == nil,
              "hdiutil progress lines")

        // The admin command line quotes paths safely.
        let script = SystemWriterLauncher.adminScript(writer: URL(fileURLWithPath: "/Apps/My \"App\".app/w"),
                                                      folder: JobFolder(URL(fileURLWithPath: "/tmp/it's")), token: "T", prompt: "P")
        check(script.hasSuffix("with administrator privileges") && script.contains("'/tmp/it'\\\\''s'") && script.contains("\\\"App\\\""),
              "admin command quoting")
    }
}

/// Takes the job instead of starting the writer (self-test only).
final class RecordingLauncher: WriterLauncher {
    private(set) var launches: [(folder: JobFolder, admin: Bool)] = []
    func launch(writer: URL, folder: JobFolder, token: String, admin: Bool, prompt: String,
                done: @escaping @Sendable (Int32, String?) -> Void) {
        launches.append((folder, admin))
    }
}

/// Answers instead of the network (self-test and snapshots); records what was asked.
final class RecordingFetcher: MultibootFetcher, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [URL] = []
    var requests: [URL] { lock.withLock { asked } }
    private func record(_ url: URL) { lock.withLock { asked.append(url) } }
    func data(from url: URL) async throws -> Data {
        record(url)
        throw URLError(.notConnectedToInternet)
    }
    func download(from url: URL, to dest: URL) async throws {
        record(url)
        throw URLError(.notConnectedToInternet)
    }
}
