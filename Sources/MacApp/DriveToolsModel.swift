import BootUSBCore
import Foundation

/// Drive tools (M7) in the window: they work on the drives chosen in the main list and go through the same
/// questions, writer and progress panel as writing an image.
extension AppModel {
    /// The drives the tool works on (for saving: the drive read).
    var toolDrives: [Drive] { selectedDrives }

    /// Drives a clone can copy from: listed drives that aren't targets (a locked drive is fine: it is only read).
    var toolSourceChoices: [Drive] {
        let targets = Set(selectedDrives.map(\.id))
        return (scan.drives + scan.hidden).filter { !targets.contains($0.id) && !$0.verdict.isRefused }
    }

    /// Why the tool can't start yet, in a sentence; nil when it can.
    var toolProblem: String? {
        if busy { return L("Wait for the current job to finish.") }
        let drives = toolDrives
        if drives.isEmpty {
            return toolJob.tool == .saveImage ? L("Choose the drive to save in the main window.")
                                              : L("Choose the drives in the main window.")
        }
        if toolJob.tool == .saveImage && drives.count > 1 { return L("Choose only one drive to save.") }
        if toolJob.tool == .clone, let s = toolJob.source {
            if drives.contains(where: { $0.id == s.bsdName }) { return L("The drive copied from can't also be a target.") }
            if let small = drives.first(where: { $0.info.size < s.size }) {
                return String(format: L("%@ is smaller than %@, so it can't hold the copy."), small.info.displayName, s.name)
            }
        }
        if toolJob.tool != .saveImage && toolJob.tool != .clone,
           let locked = drives.first(where: { if case let .offered(b, _) = $0.verdict { return b.contains(.locked) }; return false }) {
            return String(format: L("%@ is locked (write-protected)."), locked.info.displayName)
        }
        for d in drives { if let why = toolJob.problem(driveSize: d.info.size) { return why } }
        return nil
    }

    /// The name the volume will get, shown live as the user types.
    var toolLabelPreview: String { toolJob.cleanLabel }

    func openDriveTools(_ tool: DriveTool? = nil) {
        if let tool { toolJob.tool = tool }
        if toolJob.tool == .saveImage { toolJob.saveFormat = settings.lastSaveFormat }
        if let d = toolDrives.first, toolJob.tool == .restore { toolJob.fileSystem = PlainFileSystem.suggested(for: d.info.size) }
        showingDriveTools = true
    }

    /// The questions first (none for saving), then the writer.
    func beginTool() {
        guard toolProblem == nil else { return }
        var badges: [String: [DriveBadge]] = [:]
        for d in toolDrives { if case let .offered(b, _) = d.verdict { badges[d.id] = b } }
        if toolJob.tool == .saveImage { settings.lastSaveFormat = toolJob.saveFormat }
        let qs = WriteQuestions.forTool(toolJob, drives: toolDrives.map(\.info), badges: badges, size: size)
        if qs.isEmpty { launchTool(toolJob); return }
        pendingTool = toolJob
        questions = qs
        questionIndex = 0
    }

    func launchTool(_ tool: DriveToolJob) {
        guard !busy, !toolDrives.isEmpty else { return }
        guard let writer = writerURL else {
            log.add(.failure, L("The writer tool is missing from the app. Reinstall the app."))
            return
        }
        let targets = toolDrives.map { JobTarget($0.info) }
        var job = WriteJob(imagePath: "", targets: targets, verify: true, eject: settings.ejectWhenDone && !tool.tool.onlyReads,
                           mode: .driveTool, testImagesFolder: testFolder?.path)
        job.tool = tool
        let names = targets.map(\.name).joined(separator: ", ")
        launch(job, writer: writer, title: tool.tool.title,
               logLine: String(format: L("%@: %@"), tool.tool.title, names), admin: tool.needsAdmin,
               prompt: String(format: L("%@ needs your password for %@ on %@."), AppInfo.name, tool.tool.title, names))
    }
}
