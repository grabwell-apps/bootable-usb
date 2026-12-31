import AppKit
import BootUSBCore
import Foundation

/// Launch arguments (never saved): `-TestImagesFolder <path>` puts the app in test mode, where only disk images
/// attached from that folder are offered (the user's rule for testing on a real Mac).
enum LaunchOptions {
    /// The first plain file named on the command line, skipping "-Option value" pairs and "--flags".
    static func imageArgument(_ args: [String]) -> URL? {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") { i += 1; continue }
            if a.hasPrefix("-") { i += 2; continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: a, isDirectory: &isDir), !isDir.boolValue { return URL(fileURLWithPath: a) }
            i += 1
        }
        return nil
    }

    /// `-AdminDialogInTestMode YES`: test-mode writes also go through the macOS administrator dialog, so that route
    /// can be tried on virtual disks (the writer, running as root, still accepts only the guarded test images).
    static var adminDialogInTestMode: Bool { UserDefaults.standard.bool(forKey: "AdminDialogInTestMode") }

    static var testImagesFolder: URL? {
        UserDefaults.standard.string(forKey: "TestImagesFolder").map { URL(fileURLWithPath: $0) }
    }
}

/// The app's state: settings, the drive list, the chosen image and drives, the log.
@MainActor
final class AppModel: ObservableObject {
    let store: SettingsStore
    let system: DiskSystem
    let scanner: DriveScanner
    let monitor = DriveMonitor()
    let log: SessionLog
    let testMode: Bool
    /// Live models watch drives and rescan by themselves; self-test and snapshot models scan only when told.
    let live: Bool

    @Published var settings: AppSettings {
        didSet { if settings != oldValue { store.save(settings); if live { rescan() } } }
    }
    @Published private(set) var scan = DriveScan()
    @Published private(set) var scanning = false
    /// Chosen drives by identity (`DiskInfo.selectionKey`), never by disk number alone: macOS reuses numbers, and a
    /// different stick must never inherit a selection.
    @Published var selected: Set<String> = []
    /// Several drives at once (D11): the list shows checkboxes.
    @Published var multipleTargets = false
    @Published var imageURL: URL?
    @Published var imageSize: UInt64?
    @Published private(set) var logEntries: [LogEntry] = []
    @Published var busy = false
    /// What the image turned out to be (B-P1.10), or why it can't be used (B-P1.13).
    @Published var imageFacts: ImageFacts?
    @Published var imageProblem: String?
    @Published var inspecting = false
    /// Byte for byte or file copy (B-P4.2); suggested from the image, changeable for ISOs.
    @Published var writeMode: WriteMode = .raw
    /// File-copy and Windows modes: the drive's name typed by the user (empty = the name made from the ISO, B-P5.6).
    @Published var driveName = ""
    /// File-copy and Windows modes: a zip copied on top of the ISO's files (B-P1.16).
    @Published var extraFilesZip: URL?
    /// Questions before writing, asked one at a time; nil when none is showing.
    @Published var questions: [WriteQuestion] = []
    @Published var questionIndex: Int?
    /// The running or finished job.
    @Published var write: WriteState?
    var pollTimer: Timer?
    var converter: ImageConverter?
    @Published var showingWebSheet = false
    @Published var showingChecksums = false
    @Published var showingWindowsSetup = false
    @Published var showingMacInstallers = false
    /// Drive tools (M7): the sheet, the tool being set up, and the tool waiting for its questions to be answered.
    @Published var showingDriveTools = false
    @Published var toolJob = DriveToolJob(tool: .format)
    var pendingTool: DriveToolJob?
    /// Multi-boot drives (M8): the sheet, the action being set up, the prepared release, what the chosen drive is.
    @Published var showingMultiboot = false
    @Published var mbJob = MultibootJob(action: .install)
    @Published var mbRelease: MultibootRelease.Prepared?
    @Published var mbFetching: String?
    @Published var mbFetchError: String?
    @Published var mbDrive: MultibootDrive?
    /// Versions this app wrote in this session, by drive (selection key): shown when macOS can't read them back.
    @Published var mbWritten: [String: MultibootWritten] = [:]
    var mbLaunched: (key: String, written: MultibootWritten?)?
    @Published var mbInspectedKey: String?
    @Published var mbInspecting = false
    @Published var mbDataVolume: String?
    @Published var mbDataFileSystem: String?
    @Published var mbLibrary: [MultibootLibrary.Item] = []
    @Published var mbCopy: MultibootCopyState?
    @Published var mbCopyError: String?
    var mbCopyCancel: CancelFlag?
    var pendingMultiboot: MultibootJob?
    let fetcher: MultibootFetcher
    let releaseBase: URL
    var convertedImage: URL?
    let launcher: WriterLauncher
    let actions: DiskActions
    let announcer: Announcer
    let jobsFolder: URL
    var writerURL: URL?
    let testFolder: URL?
    private var didFirstScan = false
    private var scanGeneration = 0

    init(system: DiskSystem, defaults: UserDefaults, testFolder: URL?, logFile: URL?, watchDrives: Bool = true,
         launcher: WriterLauncher = SystemWriterLauncher(), announcer: Announcer = SystemAnnouncer(),
         actions: DiskActions = SystemDiskActions(),
         jobsFolder: URL? = nil, writerURL: URL? = WriterLocation.url(),
         fetcher: MultibootFetcher = SystemMultibootFetcher(), releaseBase: URL? = nil) {
        self.fetcher = fetcher
        self.releaseBase = releaseBase ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppInfo.bundleID).appendingPathComponent("Ventoy")
        self.store = SettingsStore(defaults: defaults)
        self.testFolder = testFolder
        self.launcher = launcher
        self.actions = actions
        self.announcer = announcer
        self.writerURL = writerURL
        self.jobsFolder = jobsFolder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppInfo.bundleID).appendingPathComponent("jobs")
        self.system = system
        self.testMode = testFolder != nil
        self.live = watchDrives
        self.scanner = DriveScanner(system: system, testGuard: testFolder.map(VirtualDiskGuard.init(folder:)))
        self.log = SessionLog(file: logFile)
        self.settings = store.load()
        log.onAppend = { [weak self] e in
            DispatchQueue.main.async { self?.logEntries.append(e) }
        }
        log.add(.info, String(format: L("%@ %@ started"), AppInfo.name, AppInfo.version) + (testMode ? " (" + L("test mode") + ")" : ""))
        if watchDrives {
            monitor.onChange = { [weak self] in self?.rescan() }
            monitor.start()
        }
    }

    /// Reads the drive list again (off the main thread; macOS tools take a moment) and keeps the selection valid.
    func rescan() {
        // While writing, the drive list stays as it was: the writer unmounts and rewrites the drives, and the list
        // is read again when the job ends.
        guard !busy else { return }
        scanning = true
        scanGeneration += 1
        let generation = scanGeneration
        let scanner = self.scanner, settings = self.settings, image = imageURL?.path, need = imageSize
        Task.detached(priority: .userInitiated) {
            let result = scanner.scan(imagePath: image, requiredBytes: need, settings: settings)
            // Only the newest scan counts: an older one finishing late must not bring back a stale list.
            await MainActor.run { if generation == self.scanGeneration { self.apply(result) } }
        }
    }

    /// Applies a scan synchronously (also used by the self-test).
    func apply(_ result: DriveScan) {
        let before = Set(scan.drives.map(\.id))
        scan = result
        scanning = false
        let selectable = Set(result.drives.filter { $0.verdict.isSelectable }.map(\.info.selectionKey))
        let gone = selected.subtracting(selectable)
        if !gone.isEmpty {
            selected.subtract(gone)
            let names = gone.map { String($0.split(separator: "|").first ?? "") }.sorted()
            log.add(.warning, String(format: L("Drive no longer available: %@"), names.joined(separator: ", ")))
        }
        // Auto-select only when exactly one ordinary drive is there and nothing is chosen (B-P2.9): never a drive
        // that needs an extra confirmation.
        if selected.isEmpty {
            let plain = result.drives.filter { d in
                guard case let .offered(badges, false) = d.verdict else { return false }
                return badges.allSatisfy { !$0.blocksSelection && !$0.needsExtraConfirmation }
            }
            if plain.count == 1 && result.drives.count == 1 { selected = [plain[0].info.selectionKey] }
        }
        // Log drives that arrive after the first scan.
        if didFirstScan {
            for d in result.drives where !before.contains(d.id) {
                log.add(.info, String(format: L("Drive found: %@, %@"), d.info.displayName, size(d.info.size)))
            }
        }
        didFirstScan = true
    }

    func toggle(_ drive: Drive) {
        guard drive.verdict.isSelectable, !busy else { return }
        let key = drive.info.selectionKey
        if multipleTargets {
            if selected.contains(key) { selected.remove(key) } else { selected.insert(key) }
        } else {
            selected = selected == [key] ? [] : [key]
        }
    }

    /// Microsoft's ISOs keep their files only in UDF: mount the ISO read-only, hidden from Finder, to see whether it
    /// is a Windows installer. Touches no disk.
    func lookInsideUDF(_ url: URL) {
        let actions = self.actions
        Task.detached(priority: .userInitiated) {
            let found = ISODirectory.windowsImageAndEditionsByMounting(url, actions: actions)
            await MainActor.run {
                guard url == self.imageURL, let found, var f = self.imageFacts else { return }
                f.windowsImageSize = found.file.size
                f.windowsImageIsESD = found.file.path.lowercased().hasSuffix(".esd")
                f.windowsEditions = found.editions
                f.hasOwnAnswerFile = found.ownAnswerFile
                self.imageFacts = f
                self.writeMode = .windows
                self.log.add(.info, KnownImages.windowsSummary(f) ?? "")
            }
        }
    }

    /// Eject from the drive list (B-P4.6): only drives the app offers, never one it refuses, never while writing.
    func eject(_ drive: Drive) {
        guard drive.verdict.isOffered, !busy else { return }
        let actions = self.actions, id = drive.id, name = drive.info.displayName
        Task.detached {
            let outcome = Result { try actions.eject(id) }
            await MainActor.run {
                switch outcome {
                case .success: self.log.add(.info, String(format: L("Ejected %@"), name))
                case let .failure(e): self.log.add(.failure, String(format: L("%@ couldn't be ejected: %@"), name, "\(e)"))
                }
                if self.live { self.rescan() }
            }
        }
    }

    /// "Never list this drive" (B-P2.7).
    func hide(_ drive: Drive) {
        selected.remove(drive.info.selectionKey)
        if !settings.hiddenDriveKeys.contains(drive.info.identityKey) { settings.hiddenDriveKeys.append(drive.info.identityKey) }
        log.add(.info, String(format: L("Hidden from the list: %@"), drive.info.displayName))
    }

    func chooseImage(_ url: URL) {
        guard !busy else { return }
        imageURL = url
        imageSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) }
        imageFacts = nil
        imageProblem = nil
        inspecting = true
        write = nil
        log.add(.info, String(format: L("Image chosen: %@"), url.lastPathComponent))
        Task.detached(priority: .userInitiated) {
            let outcome = Result { try ImageSource.inspect(url) }
            await MainActor.run { self.imageInspected(url, outcome) }
        }
    }

    /// Applies what the image scan found (also called directly by the self-test).
    func imageInspected(_ url: URL, _ outcome: Result<ImageFacts, Error>) {
        guard url == imageURL else { return }
        inspecting = false
        switch outcome {
        case let .success(facts):
            imageFacts = facts
            writeMode = KnownImages.suggestedMode(facts)
            if writeMode == .macInstaller, multipleTargets { multipleTargets = false; selected = [] }
            driveName = ""
            extraFilesZip = nil
            // The size the drive must hold: the decompressed size when the file says so.
            imageSize = facts.imageSize ?? (facts.format.isCompressed ? nil : facts.fileSize)
            if facts.isISO && !facts.isWindows && facts.hasUDF { lookInsideUDF(url) }
            var line = facts.format.label
            if facts.isHybridISO { line += ", " + L("hybrid ISO (can be written byte for byte)") }
            else if facts.isISO { line += ", " + L("ISO without a boot record") }
            log.add(.info, line)
        case let .failure(error):
            imageProblem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log.add(.failure, imageProblem!)
        }
        if live { rescan() }
    }

    var selectedDrives: [Drive] { scan.drives.filter { selected.contains($0.info.selectionKey) } }
    var selectedIDs: Set<String> { Set(selectedDrives.map(\.id)) }

    func size(_ n: UInt64) -> String { formatBytes(n, units: settings.sizeUnits) }
}
