import Foundation

/// One drive as the user confirmed it. The writer finds it again by these facts, never by number alone.
public struct JobTarget: Codable, Equatable, Sendable {
    public var bsdName: String
    public var selectionKey: String
    public var size: UInt64
    public var name: String
    public init(bsdName: String, selectionKey: String, size: UInt64, name: String) {
        self.bsdName = bsdName; self.selectionKey = selectionKey; self.size = size; self.name = name
    }
    public init(_ info: DiskInfo) {
        self.init(bsdName: info.bsdName, selectionKey: info.selectionKey, size: info.size, name: info.displayName)
    }
}

/// How the image goes onto the drive.
public enum WriteMode: String, Codable, Sendable {
    /// Byte for byte onto the whole drive (DD mode): needs administrator rights for real drives.
    case raw
    /// Erase as FAT32 and copy the ISO's files (UEFI only): erasing and copying need no administrator rights.
    case fileCopy
    /// A Windows installer: file copy, with install.wim over 4 GB split into install.swm parts (D2).
    case windows
    /// A macOS installer: erase as Mac OS Extended (GPT), then Apple's createinstallmedia (D9); always as root.
    case macInstaller
    /// A drive tool (M7): format, restore, zero, capacity check, save to image or clone; see `WriteJob.tool`.
    case driveTool
    /// A multi-boot drive (M8): install, update or reformat; see `WriteJob.multiboot`.
    case multiboot
}

/// The single job the app hands the writer (B-P12.24): written to a private folder only the user can open, named
/// on the writer's command line together with a one-time token. The writer accepts it once, only when fresh.
public struct WriteJob: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maxAge: TimeInterval = 120

    public var version = WriteJob.currentVersion
    public var token: String
    public var created: Date
    public var userID: UInt32
    public var imagePath: String
    public var targets: [JobTarget]
    public var verify: Bool
    public var eject: Bool
    public var mode: WriteMode = .raw
    /// File-copy mode: the FAT32 volume name (at most 11 characters).
    public var label: String? = nil
    /// File-copy and Windows modes: a zip whose files are copied on top of the ISO's (B-P1.16).
    public var extraFilesZip: String? = nil
    /// Windows mode: setup options written as an answer file (D7).
    public var windowsSetup: WindowsSetupOptions? = nil
    /// Drive-tool mode: which tool and its choices (M7).
    public var tool: DriveToolJob? = nil
    /// Multi-boot mode: what to do and with which prepared release (M8).
    public var multiboot: MultibootJob? = nil
    /// Tests only (honoured in test mode only): split install.wim above this size, into parts of this size, so the
    /// Windows path can be tried on small virtual disks.
    public var testSplitAbove: UInt64? = nil
    public var testPartSize: UInt64? = nil
    /// Test mode: only virtual disks from this folder are accepted (checked again by the writer).
    public var testImagesFolder: String?
    /// The user's home folder and the app, so the writer (which may run as root) protects the right disks.
    public var homePath: String
    public var appBundlePath: String

    public init(token: String = UUID().uuidString, created: Date = Date(), userID: UInt32 = getuid(), imagePath: String,
                targets: [JobTarget], verify: Bool, eject: Bool, mode: WriteMode = .raw, label: String? = nil,
                testImagesFolder: String?,
                homePath: String = NSHomeDirectory(), appBundlePath: String = Bundle.main.bundlePath) {
        self.token = token; self.created = created; self.userID = userID; self.imagePath = imagePath
        self.targets = targets; self.verify = verify; self.eject = eject; self.mode = mode; self.label = label
        self.testImagesFolder = testImagesFolder
        self.homePath = homePath; self.appBundlePath = appBundlePath
    }
}

/// What the writer reports, one JSON object per line in the job folder's status file.
public enum WriterEvent: Codable, Equatable, Sendable {
    case phase(WritePhase)
    case progress(WriteProgress, [TargetOutcome])
    case log(String)
    /// The writer refused the job before touching anything.
    case refused(String)
    case finished(WriteResult)
}

/// The files of one job: `job.json` (from the app), `status.jsonl` (from the writer), and the `cancel` and
/// `skip-verify` files the app creates when the user asks.
public struct JobFolder: Sendable {
    public let url: URL
    public init(_ url: URL) { self.url = url }
    public var job: URL { url.appendingPathComponent("job.json") }
    public var status: URL { url.appendingPathComponent("status.jsonl") }
    public var cancel: URL { url.appendingPathComponent("cancel") }
    public var skipVerify: URL { url.appendingPathComponent("skip-verify") }

    /// Makes a fresh private folder (0700) under `parent` and writes the job (0600) and an empty status file (0600).
    public static func create(in parent: URL, job: WriteJob) throws -> JobFolder {
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = JobFolder(parent.appendingPathComponent("job-" + UUID().uuidString))
        try fm.createDirectory(at: folder.url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .secondsSince1970
        guard fm.createFile(atPath: folder.job.path, contents: try enc.encode(job), attributes: [.posixPermissions: 0o600]),
              fm.createFile(atPath: folder.status.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return folder
    }

    public func remove() { try? FileManager.default.removeItem(at: url) }

    /// Reads every complete event line written so far, from `offset`; returns the events and the new offset.
    public func readEvents(from offset: UInt64) -> ([WriterEvent], UInt64) {
        guard let fh = try? FileHandle(forReadingFrom: status) else { return ([], offset) }
        defer { try? fh.close() }
        try? fh.seek(toOffset: offset)
        let data = (try? fh.readToEnd()) ?? Data()
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return ([], offset) }
        let complete = data[data.startIndex ... lastNewline]
        let dec = JSONDecoder()
        let events = complete.split(separator: 0x0A).compactMap { try? dec.decode(WriterEvent.self, from: Data($0)) }
        return (events, offset + UInt64(complete.count))
    }
}

public enum JobRefusal: Error, Equatable, LocalizedError {
    case badJobFile(String)
    case wrongToken
    case tooOld
    case wrongUser
    case driveChanged(String)
    case driveRefused(String, String)
    case driveGone(String)

    public var errorDescription: String? {
        switch self {
        case let .badJobFile(why): return String(format: L("The write job can't be accepted: %@"), why)
        case .wrongToken: return L("The write job didn't come from this app.")
        case .tooOld: return L("The write job is too old. Start writing again.")
        case .wrongUser: return L("The write job belongs to another user.")
        case let .driveChanged(name):
            return String(format: L("%@ is no longer the drive you chose (it was unplugged or replaced). Nothing was written."), name)
        case let .driveRefused(name, why): return String(format: L("%@ can't be written: %@ Nothing was written."), name, why)
        case let .driveGone(name): return String(format: L("%@ is no longer connected. Nothing was written."), name)
        }
    }
}

/// The writer's own checks, before it touches anything. Everything is read fresh: nothing from the app is trusted
/// except which drives the user confirmed.
public enum JobCheck {
    /// Opens the job file and checks who made it, how, and when. `runningAs` is the writer's user id.
    public static func load(folder: JobFolder, token: String, runningAs uid: UInt32 = getuid(), now: Date = Date()) throws -> WriteJob {
        let fm = FileManager.default
        guard let folderAttrs = try? fm.attributesOfItem(atPath: folder.url.path),
              let fileAttrs = try? fm.attributesOfItem(atPath: folder.job.path) else { throw JobRefusal.badJobFile(L("missing")) }
        guard (fileAttrs[.type] as? FileAttributeType) == .typeRegular, (folderAttrs[.type] as? FileAttributeType) == .typeDirectory else {
            throw JobRefusal.badJobFile(L("not a plain file"))
        }
        let fileMode = (fileAttrs[.posixPermissions] as? Int ?? 0o777) & 0o777
        let folderMode = (folderAttrs[.posixPermissions] as? Int ?? 0o777) & 0o777
        guard fileMode & 0o077 == 0, folderMode & 0o077 == 0 else { throw JobRefusal.badJobFile(L("other users could change it")) }
        let fileOwner = (fileAttrs[.ownerAccountID] as? NSNumber)?.uint32Value
        let folderOwner = (folderAttrs[.ownerAccountID] as? NSNumber)?.uint32Value
        let data: Data
        do { data = try Data(contentsOf: folder.job) } catch { throw JobRefusal.badJobFile(error.localizedDescription) }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .secondsSince1970
        guard let job = try? dec.decode(WriteJob.self, from: data), job.version == WriteJob.currentVersion else {
            throw JobRefusal.badJobFile(L("unreadable"))
        }
        guard job.token == token else { throw JobRefusal.wrongToken }
        guard fileOwner == job.userID, folderOwner == job.userID, uid == 0 || uid == job.userID else { throw JobRefusal.wrongUser }
        let age = now.timeIntervalSince(job.created)
        guard age >= -5, age <= WriteJob.maxAge else { throw JobRefusal.tooOld }
        guard !job.targets.isEmpty else { throw JobRefusal.badJobFile(L("no drive")) }
        return job
    }

    /// Re-reads every drive and applies the same rules as the window. Returns what to open, or the first refusal.
    public static func recheck(_ job: WriteJob, system: DiskSystem, requiredBytes: UInt64?) throws -> [WriteTarget] {
        try recheck(job.targets, job: job, system: system, requiredBytes: requiredBytes, imagePath: job.imagePath, reading: false)
    }

    /// The same check for any list of drives. `reading`: the drives are only read (saving to an image, a clone's
    /// source), so a locked or small drive is fine, but system, internal and image-holding drives are still refused.
    /// `imagePath`: a file whose drive must not be among them (for saving, the folder the image goes to, B-P10.4).
    public static func recheck(_ wanted: [JobTarget], job: WriteJob, system: DiskSystem, requiredBytes: UInt64?,
                               imagePath: String, reading: Bool) throws -> [WriteTarget] {
        let guardian = job.testImagesFolder.map { VirtualDiskGuard(folder: URL(fileURLWithPath: $0)) }
        let scanner = DriveScanner(system: system, testGuard: guardian)
        var settings = AppSettings()
        settings.showExternalHardDrives = true   // the window asked for the extra confirmation already
        let scan = scanner.scan(imagePath: imagePath, requiredBytes: requiredBytes, settings: settings,
                                protectedPaths: DriveScanner.protectedPaths(home: job.homePath, appBundle: job.appBundlePath))
        let everything = scan.drives + scan.hidden + scan.refused
        var out: [WriteTarget] = []
        for t in wanted {
            guard let d = everything.first(where: { $0.id == t.bsdName }) else { throw JobRefusal.driveGone(t.name) }
            guard d.info.selectionKey == t.selectionKey else { throw JobRefusal.driveChanged(t.name) }
            switch d.verdict {
            case let .refused(r): throw JobRefusal.driveRefused(t.name, r.message)
            case let .offered(badges, _):
                if !reading, let blocking = badges.first(where: \.blocksSelection) { throw JobRefusal.driveRefused(t.name, blocking.explanation) }
            }
            out.append(WriteTarget(id: t.bsdName, path: "/dev/r" + t.bsdName, capacity: d.info.size, name: t.name))
        }
        return out
    }
}
