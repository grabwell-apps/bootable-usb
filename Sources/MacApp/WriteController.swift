import AppKit
import BootUSBCore
import Foundation
import UserNotifications

/// Sound, notification and Dock bounce when a job ends (B-P4.4). The self-test records instead.
protocol Announcer: AnyObject {
    func announce(title: String, body: String, success: Bool, sound: Bool, notify: Bool)
}

final class SystemAnnouncer: Announcer {
    func announce(title: String, body: String, success: Bool, sound: Bool, notify: Bool) {
        if sound { NSSound(named: success ? "Glass" : "Basso")?.play() }
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        // Notifications need a real app bundle (not the bare development binary).
        guard notify, Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}

final class RecordingAnnouncer: Announcer {
    private(set) var announcements: [(title: String, success: Bool)] = []
    func announce(title: String, body: String, success: Bool, sound: Bool, notify: Bool) { announcements.append((title, success)) }
}

/// What the window shows while and after a job runs.
struct WriteState {
    var folder: JobFolder
    var token: String
    var imageName: String
    var targets: [JobTarget]
    var phase: WritePhase = .preparing
    var mode: WriteMode = .raw
    var progress: WriteProgress?
    var outcomes: [TargetOutcome] = []
    var result: WriteResult?
    /// Refused before anything was written (by the writer, or the password prompt was cancelled).
    var refusal: String?
    var started = Date()
    var cancelRequested = false
    var skipRequested = false
    var offset: UInt64 = 0
    var running = true

    func driveCount(_ n: Int) -> String { n == 1 ? L("1 drive") : String(format: L("%d drives"), n) }

    var summary: String {
        if let refusal { return refusal }
        guard let r = result else { return phase.label }
        if mode == .driveTool || mode == .multiboot {
            // imageName holds the tool's title here.
            if r.cancelled { return String(format: L("%@ was cancelled."), imageName) }
            if r.failed.isEmpty { return String(format: L("%@ finished."), imageName) }
            return r.succeeded.isEmpty ? String(format: L("%@ failed."), imageName)
                                       : String(format: L("%@ finished on %@, failed on %@."), imageName, driveCount(r.succeeded.count), driveCount(r.failed.count))
        }
        if r.cancelled { return L("Writing was cancelled.") }
        if r.failed.isEmpty {
            return r.succeeded.count == 1 ? L("The drive is ready.") : String(format: L("All %d drives are ready."), r.succeeded.count)
        }
        if r.succeeded.isEmpty { return r.failed.count == 1 ? L("Writing failed.") : String(format: L("Writing failed on all %d drives."), r.failed.count) }
        return r.succeeded.count == 1 ? String(format: L("1 drive is ready, %d failed."), r.failed.count)
                                      : String(format: L("%d drives are ready, %d failed."), r.succeeded.count, r.failed.count)
    }
    var succeeded: Bool { refusal == nil && result.map { !$0.cancelled && $0.failed.isEmpty && $0.sourceError == nil } == true }
}

enum WriterLocation {
    /// The writer next to the app's own program: named in Info.plist in the built app, "Writer" in development.
    static func url() -> URL? {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let names = [Bundle.main.object(forInfoDictionaryKey: "AppWriterName") as? String, "Writer"].compactMap { $0 }
        return names.map { dir.appendingPathComponent($0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

extension AppModel {
    /// Ready to ask the questions: an image that could be read, at least one selectable drive, nothing running.
    var canWrite: Bool {
        imageURL != nil && imageFacts != nil && imageProblem == nil && !selectedDrives.isEmpty && !busy && !inspecting
            && windowsSetupProblem == nil && (writeMode != .macInstaller || selectedDrives.count == 1)
    }

    /// Step 1: the questions, warnings first and the erase confirmation last (shown as a sheet, one at a time).
    func beginWrite() {
        guard canWrite, let url = imageURL else { return }
        var badges: [String: [DriveBadge]] = [:]
        for d in selectedDrives { if case let .offered(b, _) = d.verdict { badges[d.id] = b } }
        questions = WriteQuestions.make(image: url, facts: imageFacts, drives: selectedDrives.map(\.info), badges: badges,
                                        mode: writeMode, label: fileCopyLabel, setup: effectiveWindowsSetup, size: size)
        questionIndex = 0
    }

    func answerQuestion(confirm: Bool) {
        guard let i = questionIndex else { return }
        if !confirm {
            log.add(.info, pendingTool == nil && pendingMultiboot == nil ? L("Writing cancelled before it started.") : L("Cancelled before anything started."))
            questionIndex = nil; questions = []; pendingTool = nil; pendingMultiboot = nil
            return
        }
        if i + 1 < questions.count { questionIndex = i + 1; return }
        questionIndex = nil; questions = []
        if let tool = pendingTool { pendingTool = nil; launchTool(tool); return }
        if let mb = pendingMultiboot { pendingMultiboot = nil; launchMultiboot(mb); return }
        startWrite()
    }

    /// Step 2: hand the job to the writer. Nothing here touches a drive; the writer re-checks everything itself.
    /// Apple disk images are converted first (B-P1.8); everything else goes straight to the writer.
    func startWrite() {
        guard let url = imageURL, !selectedDrives.isEmpty, !busy else { return }
        guard imageFacts?.format == .appleDiskImage else { return launchWriter(imagePath: url.path) }
        let folder = jobsFolder.deletingLastPathComponent().appendingPathComponent("converted")
        ImageConverter.cleanUp(folder)
        let converter = ImageConverter()
        self.converter = converter
        busy = true
        let targets = selectedDrives.map { JobTarget($0.info) }
        write = WriteState(folder: JobFolder(folder), token: "", imageName: url.lastPathComponent, targets: targets, phase: .converting)
        log.add(.start, String(format: L("Converting %@ to a raw image"), url.lastPathComponent))
        Task.detached(priority: .userInitiated) {
            let outcome = Result {
                try converter.convert(url, into: folder) { v in
                    Task { @MainActor in self.write?.progress = WriteProgress(phase: .converting, fraction: v) }
                }
            }
            await MainActor.run { self.converted(outcome) }
        }
    }

    func converted(_ outcome: Result<URL, Error>) {
        converter = nil
        busy = false
        switch outcome {
        case let .success(raw):
            convertedImage = raw
            write = nil
            launchWriter(imagePath: raw.path)
        case let .failure(error):
            let cancelled = error is CancellationError
            write?.running = false
            write?.refusal = cancelled ? L("Cancelled while converting the image. Nothing was written.")
                                       : String(format: L("The image couldn't be converted: %@ Nothing was written."), error.localizedDescription)
            log.add(cancelled ? .warning : .failure, write?.refusal ?? "")
        }
    }

    func launchWriter(imagePath: String) {
        guard let url = imageURL, !selectedDrives.isEmpty, !busy else { return }
        guard let writer = writerURL else {
            log.add(.failure, L("The writer tool is missing from the app. Reinstall the app."))
            return
        }
        let targets = selectedDrives.map { JobTarget($0.info) }
        var job = WriteJob(imagePath: imagePath, targets: targets, verify: true, eject: settings.ejectWhenDone,
                           mode: writeMode, label: fileCopyLabel, testImagesFolder: testFolder?.path)
        if writeMode == .fileCopy || writeMode == .windows { job.extraFilesZip = extraFilesZip?.path }
        job.windowsSetup = effectiveWindowsSetup
        let names = targets.map(\.name).joined(separator: ", ")
        launch(job, writer: writer, title: url.lastPathComponent,
               logLine: String(format: L("Writing %@ to %@"), url.lastPathComponent, names),
               admin: writeMode == .raw || writeMode == .macInstaller,
               prompt: String(format: L("%@ needs your password to write %@ to %@."), AppInfo.name, url.lastPathComponent, names))
    }

    /// Hands a job to the writer and follows it. `admin`: real drives go through the administrator dialog (in test
    /// mode only when asked to try that route).
    func launch(_ job: WriteJob, writer: URL, title: String, logLine: String, admin: Bool, prompt: String) {
        let folder: JobFolder
        do { folder = try JobFolder.create(in: jobsFolder, job: job) } catch {
            log.add(.failure, String(format: L("Couldn't prepare the write: %@"), error.localizedDescription))
            return
        }
        busy = true
        write = WriteState(folder: folder, token: job.token, imageName: title, targets: job.targets, mode: job.mode)
        log.add(.start, logLine)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollWriter() }
        }
        launcher.launch(writer: writer, folder: folder, token: job.token, admin: admin && (testFolder == nil || adminInTestMode), prompt: prompt) { [weak self] code, text in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.writerEnded(code: code, text: text) } }
        }
    }

    var adminInTestMode: Bool { live && LaunchOptions.adminDialogInTestMode }

    /// The Windows setup options that apply to this image (none when the ISO brings its own answer file).
    var effectiveWindowsSetup: WindowsSetupOptions? {
        guard writeMode == .windows, let f = imageFacts, !f.hasOwnAnswerFile else { return nil }
        let o = settings.windowsSetup.applicable(to: f.windowsEditions)
        return o.anyOn ? o : nil
    }
    var windowsSetupSummary: String {
        if imageFacts?.hasOwnAnswerFile == true { return L("Off: the ISO brings its own answer file.") }
        guard let o = effectiveWindowsSetup else { return L("Setup options: none") }
        if o.silentInstall { return L("Setup options: SILENT INSTALL (erases the PC's first disk)") }
        return o.count == 1 ? L("Setup options: 1 on") : String(format: L("Setup options: %d on"), o.count)
    }
    /// Why the chosen options can't be written yet, shown above the Write button.
    var windowsSetupProblem: String? {
        guard let o = effectiveWindowsSetup else { return nil }
        if o.localAccount, let why = WindowsSetup.userNameProblem(o.userName) { return why }
        return nil
    }

    var fileCopyLabel: String? {
        guard writeMode == .fileCopy || writeMode == .windows else { return nil }
        if effectiveWindowsSetup?.silentInstall == true { return WindowsSetup.silentLabel }
        let typed = driveName.trimmingCharacters(in: .whitespaces)
        return FATLabel.make(from: typed.isEmpty ? imageFacts?.volumeLabel : typed).label
    }
    /// The name made from the ISO, shown as the placeholder of the drive-name field.
    var proposedLabel: String { FATLabel.make(from: imageFacts?.volumeLabel).label }
    /// The ISO's start files may look for its exact name: changing it is worth a word (Linux ISOs).
    var driveNameMayMatter: Bool {
        let typed = driveName.trimmingCharacters(in: .whitespaces)
        return writeMode == .fileCopy && !typed.isEmpty && FATLabel.make(from: imageFacts?.volumeLabel).exact
            && FATLabel.make(from: typed).label != proposedLabel
    }

    func pollWriter() {
        guard var w = write else { return }
        let (events, offset) = w.folder.readEvents(from: w.offset)
        w.offset = offset
        for e in events {
            switch e {
            case let .phase(p): w.phase = p
            case let .progress(p, o): w.progress = p; w.phase = p.phase; w.outcomes = o
            case let .log(text): log.add(.info, text)
            case let .refused(text): w.refusal = text
            case let .finished(r): w.result = r; w.outcomes = r.outcomes; w.phase = .finished
            }
        }
        write = w
    }

    func writerEnded(code: Int32, text: String?) {
        pollTimer?.invalidate(); pollTimer = nil
        pollWriter()
        guard var w = write else { return }
        if w.result == nil && w.refusal == nil {
            if code == SystemWriterLauncher.userCancelled {
                w.refusal = L("The password prompt was cancelled. Nothing was written.")
            } else {
                // Say what state the drives are in.
                let touched = [WritePhase.writing, .flushing, .verifying, .ejecting].contains(w.phase)
                let state = touched ? L("The drives may be partly written: write them again or erase them.")
                                    : L("Nothing was written.")
                w.refusal = String(format: L("The writer stopped unexpectedly (%d). %@"), code, state)
                if let text { log.add(.failure, text) }
            }
        }
        w.running = false
        w.phase = .finished
        write = w
        w.folder.remove()
        if let raw = convertedImage { try? FileManager.default.removeItem(at: raw); convertedImage = nil }
        busy = false
        if let r = w.result {
            for o in r.outcomes {
                let level: LogEntry.Kind = o.state == .succeeded ? .success : .failure
                var line = "\(o.name): \(o.state.rawValue)"
                if o.verified == true { line += " (" + L("verified") + ")" }
                if let m = o.message { line += ": " + m }
                log.add(level, line)
            }
        } else if let refusal = w.refusal {
            log.add(.warning, refusal)
        }
        announcer.announce(title: w.summary, body: String(format: w.mode == .driveTool || w.mode == .multiboot ? L("%@ on %@") : L("%@ to %@"), w.imageName, w.targets.map(\.name).joined(separator: ", ")),
                           success: w.succeeded, sound: settings.playSoundWhenDone, notify: settings.notifyWhenDone)
        if live { rescan() }
        // macOS mounts the new partitions a moment after the writer ends.
        if w.mode == .multiboot, let launched = mbLaunched {
            mbLaunched = nil
            if w.succeeded, let written = launched.written { mbWritten[launched.key] = written }
        }
        if w.mode == .multiboot, live {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { self.inspectMultiboot() } }
        }
    }

    func cancelWrite() {
        if let converter { converter.cancel(); write?.cancelRequested = true; return }
        guard var w = write, w.running else { return }
        FileManager.default.createFile(atPath: w.folder.cancel.path, contents: Data())
        w.cancelRequested = true
        write = w
        log.add(.warning, L("Cancel requested."))
    }

    func skipVerification() {
        guard var w = write, w.running else { return }
        FileManager.default.createFile(atPath: w.folder.skipVerify.path, contents: Data())
        w.skipRequested = true
        write = w
        log.add(.info, L("Verification skipped."))
    }

    func dismissResult() { if write?.running == false { write = nil } }
}
