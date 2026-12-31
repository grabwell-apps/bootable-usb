import AppKit
import BootUSBCore
import Foundation

/// A cancel request that the copying thread can read.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

struct MultibootCopyState: Equatable {
    var name: String
    var index: Int
    var count: Int
    var fraction: Double
}

extension AppModel {
    /// The drive the multi-boot sheet works on: exactly one chosen drive.
    var mbTarget: Drive? { selectedDrives.count == 1 ? selectedDrives[0] : nil }

    func openMultiboot() {
        if mbRelease == nil { mbRelease = MultibootRelease.newestPrepared(base: releaseBase) }
        mbFetchError = nil
        showingMultiboot = true
        inspectMultiboot()
    }

    // MARK: The drive

    /// Reads what the chosen drive is, without administrator rights: the partition layout from macOS, the version and
    /// Secure Boot state from the boot partition (mounted read-only if macOS hadn't mounted it), and the images.
    func inspectMultiboot() {
        guard let d = mbTarget else { mbDrive = nil; mbInspectedKey = nil; mbDataVolume = nil; mbLibrary = []; return }
        let key = d.info.selectionKey, bsd = d.id, system = self.system, actions = self.actions
        mbInspecting = true
        Task.detached(priority: .userInitiated) {
            var drive = MultibootInspect.layout(bsd, system: system)
            var volume: String?, fs: String?, items: [MultibootLibrary.Item] = []
            if drive != nil {
                let boot = bsd + "s2"
                var mp = (try? system.info(boot))?["MountPoint"] as? String
                var mountedHere = false
                if mp?.isEmpty != false { mp = actions.mountReadOnly(boot); mountedHere = mp != nil }
                if let mp {
                    let files = MultibootInspect.readBootFiles(mp)
                    drive?.version = files.version
                    drive?.secureBoot = files.secureBoot
                    if mountedHere { actions.unmountVolume(boot) }
                }
                let data = (try? system.info(bsd + "s1")) ?? [:]
                volume = (data["MountPoint"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                fs = (data["FilesystemName"] as? String) ?? (data["FilesystemType"] as? String)
                if let volume { items = MultibootLibrary.items(on: volume) }
            }
            let found = drive, vol = volume, fsName = fs, list = items
            await MainActor.run {
                guard self.mbTarget?.info.selectionKey == key else { return }
                self.applyInspection(key: key, drive: found, volume: vol, fileSystem: fsName, items: list)
            }
        }
    }

    /// Mounts the data partition (plain `diskutil mount`, no password), then looks at the drive again.
    func mountMultibootData() {
        guard let d = mbTarget, !busy else { return }
        let actions = self.actions, part = d.id + "s1"
        mbInspecting = true
        Task.detached(priority: .userInitiated) {
            actions.mountVolume(part)
            await MainActor.run { self.inspectMultiboot() }
        }
    }

    func applyInspection(key: String, drive: MultibootDrive?, volume: String?, fileSystem: String?, items: [MultibootLibrary.Item]) {
        mbInspecting = false
        mbInspectedKey = key
        mbDrive = drive
        mbDataVolume = volume
        mbDataFileSystem = fileSystem
        mbLibrary = items
        // Update applies the drive's own Secure Boot choice unless the user changes it (B-P7.12).
        if let sb = drive?.version != nil ? drive?.secureBoot : mbWritten[key]?.secureBoot { mbJob.secureBoot = sb }
        if drive != nil { mbJob.action = .update } else { mbJob.action = .install }
    }

    var mbStatus: String {
        if mbTarget == nil { return selectedDrives.isEmpty ? L("Choose one drive in the main window.") : L("Choose only one drive.") }
        if mbInspecting { return L("Looking at the drive…") }
        return MultibootPlan.status(mbDrive, fileSystem: mbDataFileSystem, appVersion: mbRelease?.version,
                                    written: mbTarget.flatMap { mbWritten[$0.info.selectionKey]?.version })
    }

    var mbLayout: Result<MultibootLayout, MultibootLayout.Problem>? {
        guard let d = mbTarget else { return nil }
        do { return .success(try MultibootLayout.make(driveBytes: d.info.size, sectorSize: d.info.blockSize, style: mbJob.style,
                                                      reserveBytes: mbJob.reserveBytes, align4K: mbJob.align4K)) }
        catch let p as MultibootLayout.Problem { return .failure(p) } catch { return nil }
    }

    /// Why the action can't start, in a sentence; nil when it can.
    func mbProblem(_ action: MultibootJob.Action) -> String? {
        if busy { return L("Wait for the current job to finish.") }
        if mbCopy != nil { return L("Wait for the copy to finish.") }
        guard let d = mbTarget else { return mbStatus }
        if mbInspecting { return L("Looking at the drive…") }
        if case let .offered(b, _) = d.verdict, b.contains(.locked) { return String(format: L("%@ is locked (write-protected)."), d.info.displayName) }
        switch action {
        case .install:
            if mbRelease == nil { return L("Download the multi-boot release first.") }
            if case let .failure(p)? = mbLayout { return p.localizedDescription }
        case .update:
            if mbDrive == nil { return L("Update needs a drive that is already a multi-boot drive.") }
            if mbRelease == nil { return L("Download the multi-boot release first.") }
        case .reformat:
            if mbDrive == nil { return L("Only the data partition of a multi-boot drive can be reformatted.") }
        }
        return nil
    }

    // MARK: Install, update, reformat

    func beginMultiboot(_ action: MultibootJob.Action) {
        guard mbProblem(action) == nil, let d = mbTarget else { return }
        var job = mbJob
        job.action = action
        job.release = action == .reformat ? nil : mbRelease
        if let drive = mbDrive, action == .update { job.style = drive.style }
        var badges: [DriveBadge] = []
        if case let .offered(b, _) = d.verdict { badges = b }
        pendingMultiboot = job
        questions = MultibootPlan.questions(job, drive: d.info, badges: badges, existing: mbDrive, releaseVersion: mbRelease?.version, size: size)
        questionIndex = 0
    }

    func launchMultiboot(_ mb: MultibootJob) {
        guard !busy, let d = mbTarget else { return }
        guard let writer = writerURL else {
            log.add(.failure, L("The writer tool is missing from the app. Reinstall the app."))
            return
        }
        var job = WriteJob(imagePath: "", targets: [JobTarget(d.info)], verify: true, eject: false, mode: .multiboot,
                           testImagesFolder: testFolder?.path)
        job.multiboot = mb
        let written = (mb.action == .reformat ? nil : mb.release?.version).map { MultibootWritten(version: $0, secureBoot: mb.secureBoot) }
        mbLaunched = (d.info.selectionKey, written)
        let title: String
        switch mb.action {
        case .install: title = L("Multi-boot install")
        case .update: title = L("Multi-boot update")
        case .reformat: title = L("Reformat data partition")
        }
        launch(job, writer: writer, title: title, logLine: String(format: L("%@: %@"), title, d.info.displayName), admin: true,
               prompt: String(format: L("%@ needs your password for %@ on %@."), AppInfo.name, title, d.info.displayName))
    }

    // MARK: The release (downloaded only when asked)

    func downloadLatestRelease() {
        guard mbFetching == nil else { return }
        mbFetchError = nil
        mbFetching = L("Asking GitHub for the newest release…")
        log.add(.start, String(format: L("Looking up the newest release at %@"), MultibootRelease.releasesPage.absoluteString))
        let fetcher = self.fetcher, base = releaseBase
        Task {
            do {
                let got = try await MultibootRelease.fetchLatest(fetcher: fetcher, base: base) { step in
                    Task { @MainActor in self.mbFetching = step }
                }
                finishRelease(.success(got.prepared), note: got.alreadyHad ? String(format: L("Version %@ was already downloaded."), got.prepared.version) : nil)
            } catch {
                finishRelease(.failure(error), note: nil)
            }
        }
    }

    /// A release zip the user downloaded themselves: still checked against the release's checksum list (the one next
    /// to it, or fetched from the release page for that version).
    func useDownloadedZip(_ zip: URL) {
        guard mbFetching == nil else { return }
        mbFetchError = nil
        guard let version = MultibootRelease.version(inZipName: zip.lastPathComponent) else {
            mbFetchError = L("Choose the release's Windows zip, named like ventoy-1.0.99-windows.zip.")
            return
        }
        mbFetching = L("Checking the zip…")
        let fetcher = self.fetcher, base = releaseBase
        Task {
            do {
                let beside = zip.deletingLastPathComponent().appendingPathComponent("sha256.txt")
                let sums: String
                if let local = try? String(contentsOf: beside, encoding: .utf8) { sums = local } else {
                    mbFetching = L("Getting the release's checksum list…")
                    sums = String(decoding: try await fetcher.data(from: MultibootRelease.downloadURL(version, file: "sha256.txt")), as: UTF8.self)
                }
                let prepared = try await Task.detached {
                    let sha = try MultibootRelease.verify(zip: zip, checksumList: sums)
                    return try MultibootRelease.prepare(zip: zip, zipSHA256: sha, into: MultibootRelease.cacheFolder(base: base, version: version))
                }.value
                finishRelease(.success(prepared), note: nil)
            } catch {
                finishRelease(.failure(error), note: nil)
            }
        }
    }

    func finishRelease(_ r: Result<MultibootRelease.Prepared, Error>, note: String?) {
        mbFetching = nil
        switch r {
        case let .success(p):
            mbRelease = p
            log.add(.success, note ?? String(format: L("Multi-boot release %@ is ready (zip SHA-256 %@)."), p.version, p.zipSHA256))
        case let .failure(e):
            mbFetchError = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
            log.add(.failure, mbFetchError ?? "")
        }
    }

    // MARK: Library

    func addImages(_ files: [URL]) {
        guard let volume = mbDataVolume, mbCopy == nil, !busy, !files.isEmpty else { return }
        do { try MultibootLibrary.check(files, into: volume) } catch {
            log.add(.failure, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            mbFetchError = nil
            mbCopyError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return
        }
        mbCopyError = nil
        let flag = CancelFlag()
        mbCopyCancel = flag
        let sums = settings.multibootChecksumFiles
        mbCopy = MultibootCopyState(name: files[0].lastPathComponent, index: 1, count: files.count, fraction: 0)
        Task.detached(priority: .userInitiated) {
            var failure: String?, copied = 0
            for (i, f) in files.enumerated() {
                let total = Double(max(1, (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 1))
                await MainActor.run { self.mbCopy = MultibootCopyState(name: f.lastPathComponent, index: i + 1, count: files.count, fraction: 0) }
                var last = Date.distantPast
                do {
                    let hex = try MultibootLibrary.copy(f, into: volume, checksumFile: sums,
                                                        cancelled: { flag.isSet },
                                                        progress: { done in
                        guard Date().timeIntervalSince(last) > 0.2 else { return }
                        last = Date()
                        let v = Double(done) / total
                        Task { @MainActor in self.mbCopy?.fraction = v }
                    })
                    guard let hex else { break }
                    copied += 1
                    await MainActor.run { self.log.add(.success, String(format: L("Copied %@ to the drive (SHA-256 %@)."), f.lastPathComponent, hex)) }
                } catch {
                    failure = String(format: L("%@ couldn't be copied: %@"), f.lastPathComponent, error.localizedDescription)
                    break
                }
            }
            let why = failure, done = copied
            await MainActor.run {
                let cancelled = flag.isSet
                self.mbCopy = nil
                if let why { self.mbCopyError = why; self.log.add(.failure, why) }
                else if cancelled { self.log.add(.warning, String(format: L("Copy cancelled after %d of %d files."), done, files.count)) }
                self.mbLibrary = MultibootLibrary.items(on: volume)
            }
        }
    }

    func cancelCopy() { mbCopyCancel?.set() }

    func deleteImage(_ item: MultibootLibrary.Item) {
        guard let volume = mbDataVolume, mbCopy == nil, !busy else { return }
        let path = volume + "/" + item.path
        do {
            try FileManager.default.removeItem(atPath: path)
            for ext in ["md5", "sha1", "sha256", "sha512"] { try? FileManager.default.removeItem(atPath: path + "." + ext) }
            log.add(.info, String(format: L("Deleted %@ from the drive."), item.path))
        } catch {
            mbCopyError = error.localizedDescription
        }
        mbLibrary = MultibootLibrary.items(on: volume)
    }

    var mbFreeSpace: UInt64? {
        guard let v = mbDataVolume else { return nil }
        return (try? URL(fileURLWithPath: v).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map { UInt64($0) }
    }
}

/// What a multi-boot install or update wrote, remembered for the rest of the session.
struct MultibootWritten: Equatable {
    var version: String
    var secureBoot: Bool
}
