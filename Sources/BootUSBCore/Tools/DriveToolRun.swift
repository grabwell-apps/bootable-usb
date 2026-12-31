import CryptoKit
import Foundation

/// The writer's drive-tool jobs (M7). Every drive is re-checked with the window's rules first; the tool's choices
/// are checked before any drive is touched.
enum DriveToolRun {
    enum Outcome { case refused(String), done(WriteResult) }

    static func run(job: WriteJob, tool: DriveToolJob, system: DiskSystem, actions: DiskActions, chunk: Int,
                    control: WriteControl, cancelledEarly: () -> Bool, emit: @escaping (WriterEvent) -> Void) -> Outcome {
        let nothing = " " + L("Nothing was written.")
        // 1. The drives, read fresh.
        var source: WriteTarget?
        let targets: [WriteTarget]
        do {
            switch tool.tool {
            case .saveImage:
                guard let path = tool.savePath, path.hasPrefix("/") else { return .refused(L("Choose where to save the image.") + nothing) }
                // The drive holding the destination folder is refused like the drive holding an image (B-P10.4).
                targets = try JobCheck.recheck(job.targets, job: job, system: system, requiredBytes: nil,
                                               imagePath: (path as NSString).deletingLastPathComponent, reading: true)
                guard targets.count == 1 else { return .refused(L("One drive is saved at a time.") + nothing) }
            case .clone:
                guard let s = tool.source else { return .refused(L("Choose the drive to copy from.") + nothing) }
                guard !job.targets.contains(where: { $0.bsdName == s.bsdName }) else {
                    return .refused(L("A drive can't be copied onto itself.") + nothing)
                }
                source = try JobCheck.recheck([s], job: job, system: system, requiredBytes: nil, imagePath: "", reading: true).first
                // Every target must hold the whole source.
                targets = try JobCheck.recheck(job.targets, job: job, system: system, requiredBytes: source?.capacity,
                                               imagePath: "", reading: false)
            default:
                targets = try JobCheck.recheck(job.targets, job: job, system: system, requiredBytes: nil, imagePath: "", reading: false)
            }
        } catch { return .refused(error.localizedDescription) }
        for t in targets { if let why = tool.problem(driveSize: t.capacity) { return .refused(why + nothing) } }
        if cancelledEarly() { return .refused(L("Cancelled before anything started.") + nothing) }

        // Progress across all drives: drive k of n covers fractions k/n … (k+1)/n.
        var outcomes = targets.map { TargetOutcome(id: $0.id, name: $0.name) }
        func report(_ phase: WritePhase, _ k: Int, _ p: DriveToolEngine.Progress, _ note: String? = nil) {
            let f = (Double(k) + Double(p.done) / Double(max(1, p.total))) / Double(max(1, targets.count))
            let left = p.bytesPerSecond > 0 ? Double(p.total - min(p.total, p.done)) / p.bytesPerSecond : nil
            emit(.progress(WriteProgress(phase: phase, bytesDone: p.done, bytesTotal: p.total, fraction: f,
                                         bytesPerSecond: p.bytesPerSecond, secondsLeft: left, currentFile: note), outcomes))
        }
        func finish(cancelled: Bool = false, skipped: Bool = false, bytes: UInt64 = 0) -> Outcome {
            .done(WriteResult(cancelled: cancelled, verifySkipped: skipped, imageBytes: bytes, outcomes: outcomes, sourceError: nil))
        }

        switch tool.tool {
        case .saveImage:
            return saveImage(job: job, tool: tool, drive: targets[0], actions: actions, control: control, emit: emit)
        case .clone:
            guard let source else { return .refused(L("Choose the drive to copy from.") + nothing) }
            return clone(job: job, source: source, targets: targets, actions: actions, chunk: chunk, control: control, emit: emit)
        default: break
        }

        // Format, restore, zero and capacity check: each drive in turn, each ending with a plain volume.
        for t in targets {
            do { try actions.unmountDisk(t.id) } catch {
                return .refused(String(format: L("%@ is in use and couldn't be unmounted. Quit any app using it and try again."), t.name) + nothing)
            }
        }
        var cancelled = false
        for (k, t) in targets.enumerated() {
            if cancelled { outcomes[k].state = .cancelled; continue }
            outcomes[k].state = .writing
            var limit: UInt64?
            var note: String?
            // Raw work first (needs the drive's device), then the volume.
            let needsRaw = tool.tool != .format || tool.slowFormat
            if needsRaw {
                let fd = open(t.path, O_RDWR)
                guard fd >= 0 else {
                    outcomes[k].state = .failed
                    outcomes[k].message = String(format: L("The drive couldn't be opened: %@"), String(cString: strerror(errno)))
                    continue
                }
                _ = fcntl(fd, F_NOCACHE, 1)
                defer { close(fd) }
                switch tool.tool {
                case .format, .zero:
                    let passes = tool.tool == .zero ? tool.zeroPasses : 1
                    for pass in 0 ..< passes {
                        let random = pass < passes - 1
                        emit(.phase(.writing))
                        let what = random ? String(format: L("Overwriting pass %d of %d"), pass + 1, passes)
                                          : (passes > 1 ? String(format: L("Zeros, pass %d of %d"), pass + 1, passes) : L("Writing zeros"))
                        let r = DriveToolEngine.zero(fd: fd, size: t.capacity, skipEmpty: tool.skipEmpty && passes == 1, random: random,
                                                     control: control) { p in report(.writing, k, p, what) }
                        switch r {
                        case .cancelled: cancelled = true
                        case let .failed(why): outcomes[k].state = .failed; outcomes[k].message = why
                        case let .done(skipped):
                            if skipped > 0 { emit(.log(String(format: L("%@ of %@ was already zero and was left alone."), formatBytes(skipped), t.name))) }
                        }
                        if cancelled || outcomes[k].state == .failed { break }
                    }
                    if tool.tool == .zero, job.verify, !cancelled, outcomes[k].state != .failed {
                        emit(.phase(.verifying)); outcomes[k].state = .verifying
                        switch DriveToolEngine.allZero(fd: fd, size: t.capacity, control: control, progress: { p in report(.verifying, k, p) }) {
                        case .some(true): outcomes[k].verified = true
                        case .some(false):
                            outcomes[k].verified = false; outcomes[k].state = .failed
                            outcomes[k].message = L("Verification failed: some of the drive didn't read back as zeros. The drive may be faulty.")
                        case nil:
                            if control.cancelled { cancelled = true } else if !control.skipVerify {
                                outcomes[k].state = .failed; outcomes[k].message = L("The drive couldn't be read back.")
                            }
                        }
                        if outcomes[k].state == .verifying { outcomes[k].state = .writing }
                    }
                case .restore:
                    // Boot leftovers live at both ends: MBR, GPT, ISO and Ventoy headers at the start, the backup
                    // GPT at the end. Clearing 1 MiB at each end makes macOS see an empty drive again.
                    let zeros = RawWriteEngine.alignedBuffer(1 << 20); memset(zeros, 0, 1 << 20)
                    defer { free(zeros) }
                    let ends = [UInt64(0), t.capacity > 2 << 20 ? t.capacity - (1 << 20) : 0]
                    for at in Set(ends) {
                        if let e = DriveToolEngine.pwriteAll(fd, zeros, Int(min(1 << 20, t.capacity)), at) {
                            outcomes[k].state = .failed; outcomes[k].message = RawWriteEngine.errorText(e)
                        }
                    }
                    _ = fsync(fd); _ = fcntl(fd, F_FULLFSYNC)
                    emit(.log(String(format: L("Old partition maps and boot records removed from %@."), t.name)))
                case .capacityCheck:
                    emit(.phase(.writing))
                    let r = DriveToolEngine.capacityCheck(fd: fd, size: t.capacity, passes: tool.capacityPasses,
                                                          control: control) { p, what in report(.writing, k, p, what) }
                    switch r {
                    case .cancelled: cancelled = true
                    case let .failed(why): outcomes[k].state = .failed; outcomes[k].message = why
                    case let .done(rep):
                        note = CapacityCheck.describe(rep)
                        emit(.log(t.name + ": " + note!))
                        if let line = try? String(data: JSONEncoder().encode(rep), encoding: .utf8) { emit(.log("capacity-report " + t.id + " " + line)) }
                        outcomes[k].verified = rep.badBlocks == 0
                        if rep.isFake {
                            // One volume of the real size (less a margin), the rest left as free space.
                            let margin = max(UInt64(1 << 20), rep.real / 50)
                            limit = rep.real > margin * 2 ? (rep.real - margin) & ~UInt64((1 << 20) - 1) : nil
                        }
                        if rep.badBlocks > 0 && !rep.isFake { outcomes[k].state = .failed; outcomes[k].message = note }
                    }
                case .saveImage, .clone: break
                }
            }
            if cancelled {
                outcomes[k].state = .cancelled
                outcomes[k].message = L("Cancelled: the drive is partly overwritten and has no volume. Run the tool again, or use Restore to Normal Use.")
                continue
            }
            if outcomes[k].state == .failed && tool.tool != .capacityCheck { continue }

            // The volume (B-P11.1); FAT32 over 32 GB is made by macOS directly (B-P11.4).
            emit(.phase(.erasing))
            let fs = tool.fileSystem
            do {
                let mp = try actions.erasePlain(t.id, fileSystem: fs, label: tool.cleanLabel, scheme: tool.effectiveScheme(driveSize: t.capacity),
                                                partitions: tool.tool == .format ? tool.partitions : 1, limit: limit)
                if outcomes[k].state != .failed { outcomes[k].state = .succeeded }
                var parts = [note ?? doneText(tool, fs: fs, name: tool.cleanLabel)]
                if let limit { parts.append(String(format: L("Its usable volume is %@; the rest is left empty."), formatBytes(limit))) }
                if mp == nil && fs != .udf { parts.append(L("macOS didn't mount the new volume; unplug the drive and plug it in again.")) }
                outcomes[k].message = parts.joined(separator: " ")
            } catch {
                outcomes[k].state = .failed
                outcomes[k].message = (note.map { $0 + " " } ?? "") + String(format: L("macOS couldn't make the new volume: %@"), "\(error)")
            }
            report(.erasing, k, DriveToolEngine.Progress(done: 1, total: 1, bytesPerSecond: 0))
        }
        return finish(cancelled: cancelled)
    }

    static func doneText(_ tool: DriveToolJob, fs: PlainFileSystem, name: String) -> String {
        switch tool.tool {
        case .restore: return String(format: L("Restored: one %@ volume named %@ over the whole drive."), fs.label, name)
        case .zero: return String(format: L("Zeroed, then formatted as %@ named %@."), fs.label, name)
        default: return String(format: L("Formatted as %@ named %@."), fs.label, name)
        }
    }

    // MARK: Save to image (D10, B-P10.1, B-P10.2, B-P10.4)

    static func saveImage(job: WriteJob, tool: DriveToolJob, drive t: WriteTarget, actions: DiskActions, control: WriteControl,
                          emit: (WriterEvent) -> Void) -> Outcome {
        var outcomes = [TargetOutcome(id: t.id, name: t.name)]
        func report(_ phase: WritePhase, _ k: Int, _ p: DriveToolEngine.Progress, _ note: String?) {
            let left = p.bytesPerSecond > 0 ? Double(p.total - min(p.total, p.done)) / p.bytesPerSecond : nil
            emit(.progress(WriteProgress(phase: phase, bytesDone: p.done, bytesTotal: p.total, fraction: Double(p.done) / Double(max(1, p.total)),
                                         bytesPerSecond: p.bytesPerSecond, secondsLeft: left, currentFile: note), outcomes))
        }
        func finish(_ cancelled: Bool, _ skipped: Bool, _ bytes: UInt64) -> Outcome {
            .done(WriteResult(cancelled: cancelled, verifySkipped: skipped, imageBytes: bytes, outcomes: outcomes, sourceError: nil))
        }
        let path = tool.savePath!
        let folder = (path as NSString).deletingLastPathComponent
        let nothing = " " + L("Nothing was saved.")
        if let why = destinationProblem(path: path, userID: job.userID) { return .refused(why + nothing) }
        let need = tool.saveFormat.neededBytes(for: t.capacity)
        var fs = statfs()
        guard statfs(folder, &fs) == 0 else { return .refused(L("The destination folder can't be read.") + nothing) }
        let free = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
        if free < need {
            return .refused(String(format: L("Not enough free space where the image goes: %@ needed, %@ free."), formatBytes(need), formatBytes(free)) + nothing)
        }
        let fsName = withUnsafePointer(to: &fs.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) } }
        if fsName == "msdos", need >= 4 << 30 {
            return .refused(L("The destination is a FAT32 volume, which can't hold files of 4 GB or more. Save to another place.") + nothing)
        }

        do { try actions.unmountDisk(t.id) } catch {
            return .refused(String(format: L("%@ is in use and couldn't be unmounted. Quit any app using it and try again."), t.name) + nothing)
        }
        defer { actions.mountDisk(t.id) }   // the source's volumes come back afterwards
        let src = open(t.path, O_RDONLY)
        guard src >= 0 else { return .refused(String(format: L("The drive couldn't be opened: %@"), String(cString: strerror(errno))) + nothing) }
        defer { close(src) }
        _ = fcntl(src, F_NOCACHE, 1)

        let isDMG = tool.saveFormat == .dmg
        let rawPath = isDMG ? folder + "/." + (path as NSString).lastPathComponent + ".partial.img" : path
        if FileManager.default.fileExists(atPath: path) { unlink(path) }   // the user agreed to replace it in the save panel
        let out = open(rawPath, O_RDWR | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
        guard out >= 0 else { return .refused(String(format: L("The image file couldn't be created: %@"), String(cString: strerror(errno))) + nothing) }
        _ = fchown(out, job.userID, gid_t.max)
        var keep = false
        defer {
            close(out)
            if isDMG || !keep { unlink(rawPath) }   // never leave half an image behind
        }

        outcomes[0].state = .writing
        emit(.phase(.writing))
        let r = DriveToolEngine.save(from: src, size: t.capacity, to: out, format: tool.saveFormat, control: control) { p in
            report(.writing, 0, p, L("Reading the drive"))
        }
        let digest: SHA256.Digest
        switch r {
        case .cancelled:
            outcomes[0].state = .cancelled; outcomes[0].message = L("Cancelled. The drive wasn't changed; the unfinished image was deleted.")
            return finish(true, false, t.capacity)
        case let .failed(why):
            outcomes[0].state = .failed; outcomes[0].message = why + " " + L("The unfinished image was deleted.")
            return finish(false, false, t.capacity)
        case let .done(d): digest = d
        }

        var skipped = false
        if job.verify || isDMG {
            // The file is read back and compared with what was read from the drive (a .dmg's raw copy is checked
            // before compressing it, so the .dmg is made from known-good data).
            emit(.phase(.verifying)); outcomes[0].state = .verifying
            let offset = tool.saveFormat == .vhdx ? VirtualDiskFormat.vhdxLayout(size: t.capacity).dataOffset : 0
            let check = DriveToolEngine.digest(fd: out, offset: offset, size: t.capacity, control: control) { p in report(.verifying, 0, p, nil) }
            if control.cancelled {
                outcomes[0].state = .cancelled; outcomes[0].message = L("Cancelled. The unfinished image was deleted.")
                return finish(true, false, t.capacity)
            }
            if control.skipVerify && !isDMG { skipped = true }
            else if check != digest {
                outcomes[0].state = .failed; outcomes[0].verified = false
                outcomes[0].message = L("Verification failed: the image file differs from the drive. The destination may be faulty. The image was deleted.")
                return finish(false, false, t.capacity)
            } else { outcomes[0].verified = true }
        }
        if isDMG {
            emit(.phase(.converting))
            emit(.log(L("Compressing the image into a .dmg.")))
            let ok = (try? SystemDiskSystem.run("/usr/bin/hdiutil", ["convert", rawPath, "-format", "UDZO", "-o", path]))?.status == 0
                && (try? SystemDiskSystem.run("/usr/bin/hdiutil", ["verify", path]))?.status == 0
            guard ok else {
                unlink(path)
                outcomes[0].state = .failed; outcomes[0].message = L("macOS couldn't make the compressed .dmg. Try a raw image instead.")
                return finish(false, false, t.capacity)
            }
            _ = chown(path, job.userID, gid_t.max)
        }
        keep = true
        outcomes[0].state = .succeeded
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        outcomes[0].message = String(format: L("Saved to %@. SHA-256 of the drive's contents: %@"), path, hex)
        emit(.log(String(format: L("SHA-256 of the drive's contents: %@"), hex)))
        return finish(false, skipped, t.capacity)
    }

    /// The writer may run as root: the image goes only where the user could put it themselves, never through a link.
    static func destinationProblem(path: String, userID: UInt32) -> String? {
        let folder = (path as NSString).deletingLastPathComponent
        var st = stat()
        guard lstat(folder, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return L("The destination folder doesn't exist.") }
        var mount = statfs()
        let isVolumeRoot = statfs(folder, &mount) == 0 && withUnsafePointer(to: &mount.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        } == folder
        if st.st_uid != userID && !isVolumeRoot && (st.st_mode & S_IWOTH) == 0 { return L("You can't save files in that folder.") }
        var fst = stat()
        if lstat(path, &fst) == 0 {
            guard (fst.st_mode & S_IFMT) == S_IFREG, fst.st_uid == userID else { return L("The file there can't be replaced.") }
        }
        return nil
    }

    // MARK: Clone (B-P1.6)

    static func clone(job: WriteJob, source: WriteTarget, targets: [WriteTarget], actions: DiskActions, chunk: Int,
                      control: WriteControl, emit: @escaping (WriterEvent) -> Void) -> Outcome {
        let nothing = " " + L("Nothing was written.")
        for t in [source] + targets {
            do { try actions.unmountDisk(t.id) } catch {
                return .refused(String(format: L("%@ is in use and couldn't be unmounted. Quit any app using it and try again."), t.name) + nothing)
            }
        }
        defer { actions.mountDisk(source.id) }
        let input: FileSource
        do { input = try FileSource(URL(fileURLWithPath: source.path), length: source.capacity) }
        catch { return .refused(error.localizedDescription + nothing) }
        emit(.log(String(format: L("Copying every byte of %@ (%@)."), source.name, formatBytes(source.capacity))))
        emit(.phase(.writing))
        let engine = RawWriteEngine(source: input, imageSize: source.capacity, fileSize: source.capacity, targets: targets,
                                    verify: job.verify, chunk: chunk)
        var result = engine.run(control: control) { p, o in emit(.progress(p, o)) }
        // A larger target keeps its old last MiB (a stale backup GPT): cleared so only the copy is seen.
        if !result.cancelled {
            let zeros = RawWriteEngine.alignedBuffer(1 << 20); memset(zeros, 0, 1 << 20)
            defer { free(zeros) }
            for t in targets where t.capacity >= source.capacity + (1 << 20) {
                guard result.outcomes.contains(where: { $0.id == t.id && $0.state == .succeeded }) else { continue }
                let fd = open(t.path, O_RDWR)
                if fd >= 0 {
                    if let e = DriveToolEngine.pwriteAll(fd, zeros, 1 << 20, t.capacity - (1 << 20)),
                       let i = result.outcomes.firstIndex(where: { $0.id == t.id }) {
                        result.outcomes[i].message = String(format: L("Copied, but the end of the drive couldn't be cleared: %@"), RawWriteEngine.errorText(e))
                    }
                    _ = fsync(fd); close(fd)
                }
            }
        }
        return .done(result)
    }
}
