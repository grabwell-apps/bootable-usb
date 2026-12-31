import Foundation

/// The writer's whole job, as a function so tests can run it in-process. The `Writer` program only calls this.
/// Order: accept the job once → refuse anything not fresh, not ours or not the confirmed drives → open and check the
/// image → unmount → write all drives from one read → verify → eject → report. Exit codes: 0 all done, 1 some drive
/// failed, 2 refused (nothing written), 3 cancelled.
public enum WriterRun {
    public static func run(folder: JobFolder, token: String, system: DiskSystem = SystemDiskSystem(),
                           actions: DiskActions = SystemDiskActions(), uid: UInt32 = getuid(),
                           chunk: Int = 4 << 20) -> Int32 {
        let statusFD = open(folder.status.path, O_WRONLY | O_APPEND)
        guard statusFD >= 0 else { return 2 }
        defer { close(statusFD) }
        let enc = JSONEncoder()
        func emit(_ e: WriterEvent) {
            guard var d = try? enc.encode(e) else { return }
            d.append(0x0A)
            _ = d.withUnsafeBytes { write(statusFD, $0.baseAddress, $0.count) }
        }
        func refuse(_ text: String) -> Int32 { emit(.refused(text)); return 2 }

        let job: WriteJob
        do { job = try JobCheck.load(folder: folder, token: token, runningAs: uid) }
        catch { return refuse(error.localizedDescription) }
        try? FileManager.default.removeItem(at: folder.job)   // accepted once: it can't be run a second time

        // Byte-for-byte writing of a real drive needs root; erasing and copying files don't (B-P12.2).
        if (job.mode == .raw || job.mode == .macInstaller) && job.testImagesFolder == nil && uid != 0 {
            return refuse(L("Writing a real drive needs administrator rights."))
        }
        let control = WriteControl()
        control.poll = {
            if FileManager.default.fileExists(atPath: folder.cancel.path) { control.cancelled = true }
            if FileManager.default.fileExists(atPath: folder.skipVerify.path) { control.skipVerify = true }
        }
        let cancelledEarly = { FileManager.default.fileExists(atPath: folder.cancel.path) }

        // Multi-boot drives (M8): no image; the release files are re-checked by hash.
        if job.mode == .multiboot {
            guard let mb = job.multiboot else { return refuse(L("The job names no multi-boot action.")) }
            if job.testImagesFolder == nil && uid != 0 { return refuse(L("Making a multi-boot drive needs administrator rights.")) }
            emit(.phase(.preparing))
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Multi-boot drive")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let result: WriteResult
            switch MultibootRun.run(job: job, mb: mb, system: system, actions: actions, control: control, cancelledEarly: cancelledEarly, emit: emit) {
            case let .refused(why): return refuse(why)
            case let .done(r): result = r
            }
            emit(.finished(result))
            if result.cancelled { return 3 }
            return result.failed.isEmpty ? 0 : 1
        }

        // Drive tools (M7): no image; the tool re-checks its own drives.
        if job.mode == .driveTool {
            guard let tool = job.tool else { return refuse(L("The job names no drive tool.")) }
            if tool.needsAdmin && job.testImagesFolder == nil && uid != 0 { return refuse(L("This drive tool needs administrator rights.")) }
            emit(.phase(.preparing))
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Drive tool")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let result: WriteResult
            switch DriveToolRun.run(job: job, tool: tool, system: system, actions: actions, chunk: chunk, control: control,
                                    cancelledEarly: cancelledEarly, emit: emit) {
            case let .refused(why): return refuse(why)
            case let .done(r): result = r
            }
            if job.eject, job.testImagesFolder == nil, !result.cancelled, !tool.tool.onlyReads {
                emit(.phase(.ejecting))
                for o in result.succeeded { try? actions.eject(o.id) }
            }
            emit(.finished(result))
            if result.cancelled { return 3 }
            return result.failed.isEmpty ? 0 : 1
        }
        emit(.phase(.preparing))
        let url = URL(fileURLWithPath: job.imagePath)
        let facts: ImageFacts
        let targets: [WriteTarget]
        do {
            facts = try ImageSource.inspect(url)
            targets = try JobCheck.recheck(job, system: system,
                                           requiredBytes: job.mode == .raw || job.mode == .macInstaller ? facts.imageSize : nil)
        } catch { return refuse(error.localizedDescription) }
        emit(.log(String(format: L("Image: %@ (%@)"), url.lastPathComponent, facts.format.label)))

        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                             reason: "Writing a bootable drive")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let result: WriteResult
        switch job.mode {
        case .raw:
            // The image is opened before any drive is touched, so a missing image never leaves a cleared drive.
            let source: ByteSource
            do { source = try ImageSource.open(url, facts: facts) } catch { return refuse(error.localizedDescription) }
            // Cancelled while the password dialog was up: stop before touching anything.
            if cancelledEarly() { return refuse(L("Cancelled before writing started. Nothing was written.")) }
            if let code = unmountAll(targets, actions, refuse) { return code }
            emit(.phase(.writing))
            let engine = RawWriteEngine(source: source, imageSize: facts.imageSize, fileSize: facts.fileSize,
                                        targets: targets, verify: job.verify, chunk: chunk)
            result = engine.run(control: control) { p, o in emit(.progress(p, o)) }

        case .macInstaller:
            guard let info = facts.macInstaller else { return refuse(MacInstaller.Problem.notAnInstaller.localizedDescription) }
            switch MacInstallerRun.run(info: info, job: job, targets: targets, system: system, actions: actions,
                                       control: control, cancelledEarly: cancelledEarly, emit: emit) {
            case let .refused(why): return refuse(why)
            case let .done(r): result = r
            }

        case .driveTool, .multiboot:
            return refuse(L("The job names no drive tool."))   // handled above; never reached

        case .fileCopy, .windows:
            guard facts.format == .raw, facts.isISO else { return refuse(L("File-copy mode needs an ISO image.")) }
            let mounted: (mountPoint: String, device: String)
            do { mounted = try actions.mountImage(url.path) } catch { return refuse("\(error)") }
            defer { actions.detachImage(mounted.device) }
            // Everything about the files is checked before any drive is erased (B-P6.8, B-P3.28).
            let tree: ISOTree
            do { tree = try ISOTree.scan(root: mounted.mountPoint) } catch { return refuse(error.localizedDescription) }
            if let why = tree.refusal(for: job.mode) { return refuse(why + " " + L("Nothing was written.")) }
            // Windows setup options (D7): checked now, written after the copy as autounattend.xml at the root.
            var answerFile: String?
            if job.mode == .windows, let requested = job.windowsSetup, requested.anyOn {
                if let own = WindowsSetup.existingAnswerFile(in: tree) {
                    return refuse(String(format: L("This ISO brings its own answer file (%@), so Windows setup options can't be added. Turn them off, or use another ISO. Nothing was written."), own))
                }
                let editions = tree.windowsImage.flatMap { try? WimInfo.editions(URL(fileURLWithPath: mounted.mountPoint + "/" + $0.path)) } ?? []
                let options = requested.applicable(to: editions)
                if options.localAccount, let why = WindowsSetup.userNameProblem(options.userName) { return refuse(why + " " + L("Nothing was written.")) }
                if requested.silentInstall && !options.silentInstall {
                    return refuse(L("The silent install needs the local account, region and privacy options too. Nothing was written."))
                }
                if options.silentInstall, let n = options.silentEdition, !editions.isEmpty, !editions.contains(where: { $0.index == n }) {
                    return refuse(L("The chosen Windows edition isn't in this image. Nothing was written."))
                }
                if options.anyOn {
                    answerFile = WindowsSetup.answerFile(options, editions: editions)
                    for line in options.lines { emit(.log(L("Windows setup option: ") + line)) }
                }
            }

            // Extra files: unpacked and checked now, before any drive is erased (B-P1.16).
            var extras: ISOTree?
            let extrasFolder = folder.url.appendingPathComponent("extras")
            defer { try? FileManager.default.removeItem(at: extrasFolder) }
            if let zip = job.extraFilesZip {
                do { extras = try ExtraFiles.prepare(zip: URL(fileURLWithPath: zip), into: extrasFolder) }
                catch { return refuse(error.localizedDescription + " " + L("Nothing was written.")) }
            }
            if answerFile != nil, let extras, WindowsSetup.existingAnswerFile(in: extras) != nil {
                return refuse(L("The extra files bring their own autounattend.xml as well as the Windows setup options. Keep one of them. Nothing was written."))
            }
            let content = tree.totalBytes + (extras?.totalBytes ?? 0)
            let need = content + content / 50 + (8 << 20)   // FAT32 overhead
            // The FAT32 drive gets an MBR partition table, which can't address more than 2 TiB (B-P5.2).
            if let huge = targets.first(where: { $0.capacity > 2 << 40 }) {
                return refuse(String(format: L("%@ is larger than 2 TB, too large for a FAT32 start drive. Use a smaller drive. Nothing was written."), huge.name))
            }
            if let small = targets.first(where: { $0.capacity < need }) {
                return refuse(String(format: L("%@ is too small for these files (%@ needed). Nothing was written."), small.name, formatBytes(need)))
            }
            if cancelledEarly() { return refuse(L("Cancelled before writing started. Nothing was written.")) }
            if let code = unmountAll(targets, actions, refuse) { return code }
            emit(.phase(.erasing))
            let silent = answerFile != nil && job.windowsSetup?.silentInstall == true
            let label = silent ? WindowsSetup.silentLabel : (job.label ?? FATLabel.make(from: facts.volumeLabel).label)
            var outcomes: [TargetOutcome] = []
            var destinations: [(id: String, name: String, root: String)] = []
            for t in targets {
                var o = TargetOutcome(id: t.id, name: t.name)
                do {
                    let root = try actions.eraseFAT32(t.id, label: label)
                    destinations.append((t.id, t.name, root))
                } catch {
                    o.state = .failed
                    o.message = String(format: L("macOS couldn't erase the drive: %@"), "\(error)")
                }
                outcomes.append(o)
            }
            emit(.phase(.copying))
            let testing = job.testImagesFolder != nil
            let split = job.mode == .windows ? tree.imageToSplit(above: testing ? (job.testSplitAbove ?? ISOTree.fat32Limit) : ISOTree.fat32Limit) : nil
            if let split { emit(.log(String(format: L("%@ is over 4 GB: it is split into install.swm parts."), split.path))) }
            let engine = FileCopyEngine(sourceRoot: mounted.mountPoint, tree: tree, destinations: destinations, verify: job.verify,
                                        split: split, partSize: testing ? (job.testPartSize ?? WimSplitter.defaultPartSize) : WimSplitter.defaultPartSize)
            var r = engine.run(control: control, outcomes: outcomes.filter { o in destinations.contains { $0.id == o.id } }) { p, o in
                emit(.progress(p, o + outcomes.filter { $0.state == .failed }))
            }
            if let extras, !r.cancelled {
                let done = destinations.filter { d in r.outcomes.contains { $0.id == d.id && $0.state == .succeeded } }
                if !done.isEmpty {
                    emit(.log(String(format: L("Adding %d extra files from %@."), extras.files.count,
                                     (job.extraFilesZip! as NSString).lastPathComponent)))
                    let more = FileCopyEngine(sourceRoot: extrasFolder.path, tree: extras, destinations: done, verify: job.verify)
                    let r2 = more.run(control: control, outcomes: done.map { TargetOutcome(id: $0.id, name: $0.name) }) { p, o in
                        emit(.progress(p, o))
                    }
                    for o in r2.outcomes where o.state != .succeeded {
                        guard let i = r.outcomes.firstIndex(where: { $0.id == o.id }) else { continue }
                        r.outcomes[i].state = o.state
                        r.outcomes[i].verified = o.verified
                        r.outcomes[i].message = String(format: L("The image's files are on the drive, but the extra files failed: %@"), o.message ?? "")
                    }
                    if r2.cancelled { r.cancelled = true }
                    if r2.verifySkipped { r.verifySkipped = true }
                }
            }
            if let answerFile, !r.cancelled {
                let bytes = Data(answerFile.utf8)
                for d in destinations where r.outcomes.contains(where: { $0.id == d.id && $0.state == .succeeded }) {
                    let path = d.root + "/" + WindowsSetup.answerFileName
                    var ok = FileManager.default.createFile(atPath: path, contents: bytes)
                    if ok, let fh = FileHandle(forWritingAtPath: path) { try? fh.synchronize(); try? fh.close() }
                    ok = ok && (try? Data(contentsOf: URL(fileURLWithPath: path))) == bytes
                    if !ok, let i = r.outcomes.firstIndex(where: { $0.id == d.id }) {
                        r.outcomes[i].state = .failed
                        r.outcomes[i].message = L("The Windows files are on the drive, but the answer file with the setup options couldn't be written.")
                    }
                }
                emit(.log(L("Answer file written to the drive's root: autounattend.xml.")))
            }
            r.outcomes += outcomes.filter { $0.state == .failed }
            result = r
            if !tree.skippedLinks.isEmpty {
                emit(.log(String(format: L("%d links in the image were skipped (FAT32 can't hold them)."), tree.skippedLinks.count)))
            }
        }

        if job.eject, job.testImagesFolder == nil, !result.cancelled, !result.succeeded.isEmpty {
            emit(.phase(.ejecting))
            for o in result.succeeded {
                do { try actions.eject(o.id) } catch { emit(.log(String(format: L("%@ couldn't be ejected: %@"), o.name, "\(error)"))) }
            }
        }
        emit(.finished(result))
        if result.cancelled { return 3 }
        return result.failed.isEmpty && result.sourceError == nil ? 0 : 1
    }

    /// Unmounts every target; the first one that is busy stops the job before anything is written.
    static func unmountAll(_ targets: [WriteTarget], _ actions: DiskActions, _ refuse: (String) -> Int32) -> Int32? {
        for t in targets {
            do { try actions.unmountDisk(t.id) } catch {
                return refuse(String(format: L("%@ is in use and couldn't be unmounted. Quit any app using it and try again. Nothing was written."), t.name))
            }
        }
        return nil
    }
}
