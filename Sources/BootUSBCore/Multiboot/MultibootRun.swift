import Foundation

/// What the user chose for a multi-boot drive. Travels inside the write job.
public struct MultibootJob: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case install, update, reformat }
    public var action: Action
    public var style: MultibootStyle = .mbr
    public var secureBoot = true
    public var fileSystem: MultibootFileSystem = .exfat
    public var reserveBytes: UInt64 = 0
    public var align4K = true
    public var label = "Ventoy"
    public var clusterBytes: Int? = nil
    public var release: MultibootRelease.Prepared?
    public init(action: Action) { self.action = action }

    /// The data partition's name: at most 11 characters (exFAT and FAT limits), no characters FAT forbids.
    public var cleanLabel: String {
        let bad = CharacterSet(charactersIn: "\"*/:<>?\\|").union(.controlCharacters)
        let l = String(label.unicodeScalars.filter { !bad.contains($0) }.map(Character.init).prefix(11)).trimmingCharacters(in: .whitespaces)
        return l.isEmpty ? "Ventoy" : l
    }
}

/// The writer's multi-boot jobs (M8). Install order: clear the old tables, write and verify the boot
/// partition, write and verify the boot core, write the tables last (backup GPT first), then format the data
/// partition and check it. Update rewrites only the boot partition, the core and sector 0's boot code, keeping the
/// table, the data partition, the disk id and sectors 2,040–2,047. Reformat formats only the data partition.
enum MultibootRun {
    enum Outcome { case refused(String), done(WriteResult) }

    static func run(job: WriteJob, mb: MultibootJob, system: DiskSystem, actions: DiskActions, control: WriteControl,
                    cancelledEarly: () -> Bool, emit: (WriterEvent) -> Void) -> Outcome {
        let nothing = " " + L("Nothing was written.")
        let targets: [WriteTarget]
        do { targets = try JobCheck.recheck(job.targets, job: job, system: system, requiredBytes: nil, imagePath: "", reading: false) }
        catch { return .refused(error.localizedDescription) }
        guard targets.count == 1, let t = targets.first else { return .refused(L("A multi-boot drive is made one at a time.") + nothing) }

        // The release, re-checked by hash (the writer may run as root; the files are in the user's folder).
        var files: (boot: Data, core: Data, disk: Data, version: String)?
        if mb.action != .reformat {
            guard let p = mb.release else { return .refused(L("Download the multi-boot release first.") + nothing) }
            do { files = try MultibootRelease.load(p) } catch { return .refused(error.localizedDescription + nothing) }
        }
        var outcome = TargetOutcome(id: t.id, name: t.name, state: .writing)
        let total: UInt64 = 4
        func step(_ phase: WritePhase, _ k: UInt64, _ note: String) {
            emit(.phase(phase))
            emit(.progress(WriteProgress(phase: phase, bytesDone: k, bytesTotal: total, fraction: Double(k) / Double(total), currentFile: note), [outcome]))
        }
        func done(_ cancelled: Bool = false) -> Outcome {
            .done(WriteResult(cancelled: cancelled, verifySkipped: false, imageBytes: 0, outcomes: [outcome], sourceError: nil))
        }
        func fail(_ why: String) -> Outcome { outcome.state = .failed; outcome.message = why; return done() }

        if cancelledEarly() { return .refused(L("Cancelled before anything started.") + nothing) }
        do { try actions.unmountDisk(t.id) } catch {
            return .refused(String(format: L("%@ is in use and couldn't be unmounted. Quit any app using it and try again."), t.name) + nothing)
        }
        let fd = open(t.path, O_RDWR)
        guard fd >= 0 else { return .refused(String(format: L("The drive couldn't be opened: %@"), String(cString: strerror(errno))) + nothing) }
        var closed = false
        func closeDrive() { if !closed { _ = fsync(fd); _ = fcntl(fd, F_FULLFSYNC); close(fd); closed = true } }
        defer { closeDrive() }
        _ = fcntl(fd, F_NOCACHE, 1)
        func write(_ d: Data, at sector: UInt64) -> Bool {
            d.withUnsafeBytes { DriveToolEngine.pwriteAll(fd, $0.baseAddress!, d.count, sector * 512) } == nil
        }
        func read(_ count: Int, at sector: UInt64) -> Data? {
            var d = Data(count: count)
            let n = d.withUnsafeMutableBytes { DriveToolEngine.preadAll(fd, $0.baseAddress!, count, sector * 512) }
            return n == count ? d : nil
        }
        func writeChecked(_ d: Data, at sector: UInt64, _ what: String) -> String? {
            guard write(d, at: sector) else { return String(format: L("Writing %@ failed."), what) }
            _ = fsync(fd)
            guard read(d.count, at: sector) == d else { return String(format: L("Verification failed: %@ read back differently. The drive may be faulty."), what) }
            return nil
        }
        // The drive as it is now (needed by update and reformat; install uses it to keep nothing).
        let existing = read(34 * 512, at: 0).flatMap(MultibootDrive.recognise(firstSectors:))

        switch mb.action {
        case .reformat:
            guard let ex = existing else { return .refused(L("This drive isn't a multi-boot drive.") + nothing) }
            closeDrive()
            let r = formatData(t, ex.style, ex.dataSectors, mb, system: system, actions: actions, step: step)
            outcome.state = r.ok ? .succeeded : .failed; outcome.message = r.message
            return done()

        case .install:
            let layout: MultibootLayout
            do { layout = try MultibootLayout.make(driveBytes: t.capacity, style: mb.style, reserveBytes: mb.reserveBytes, align4K: mb.align4K) }
            catch { return .refused(error.localizedDescription + nothing) }
            var image = files!.disk
            if !mb.secureBoot {
                guard var fat = try? FATImage(image), MultibootFiles.disableSecureBoot(&fat) else {
                    return .refused(MultibootRelease.Problem.badFile("ventoy.disk.img").localizedDescription + nothing)
                }
                image = fat.data
            }
            let area = MultibootBootArea.make(layout: layout, fileSystem: mb.fileSystem, bootImg: files!.boot, coreImg: files!.core)
            emit(.log(String(format: L("Making a multi-boot drive with %@ %@: %@"), MultibootRelease.project, files!.version,
                             layout.preview(label: mb.cleanLabel, fileSystem: mb.fileSystem))))
            // 0. Old tables cleared first, so an install cut short never leaves a drive that looks finished.
            step(.erasing, 0, L("Clearing the old partition tables"))
            guard write(Data(count: 34 * 512), at: 0), write(Data(count: 33 * 512), at: layout.totalSectors - 33) else {
                return fail(L("The drive couldn't be written."))
            }
            // 1. Boot partition.
            step(.writing, 1, L("Writing the boot partition"))
            if let why = writeChecked(image, at: layout.bootStart, L("the boot partition")) { return fail(why) }
            control.poll?(); if control.cancelled { outcome.state = .cancelled; outcome.message = L("Cancelled: the drive has no partitions now."); return done(true) }
            // 2. Boot core.
            step(.writing, 2, L("Writing the boot code"))
            if let why = writeChecked(area.core, at: area.coreStartSector, L("the boot code")) { return fail(why) }
            // 3. Tables last: backup GPT, then sector 0 and the primary GPT.
            step(.writing, 3, L("Writing the partition table"))
            if layout.style == .gpt, let why = writeChecked(area.backupGPT, at: layout.totalSectors - 33, L("the backup partition table")) { return fail(why) }
            if let why = writeChecked(area.sector0 + area.primaryGPT, at: 0, L("the partition table")) { return fail(why) }
            closeDrive()
            outcome.verified = true
            let r = formatData(t, layout.style, layout.dataSectors, mb, system: system, actions: actions, step: step, version: files!.version)
            outcome.state = r.ok ? .succeeded : .failed; outcome.message = r.message
            return done()

        case .update:
            guard let ex = existing, let old0 = read(512, at: 0), let keep = read(8 * 512, at: 2040) else {
                return .refused(L("This drive isn't a multi-boot drive, so it can't be updated. Install instead.") + nothing)
            }
            var image = files!.disk
            if !mb.secureBoot {
                guard var fat = try? FATImage(image), MultibootFiles.disableSecureBoot(&fat) else {
                    return .refused(MultibootRelease.Problem.badFile("ventoy.disk.img").localizedDescription + nothing)
                }
                image = fat.data
            }
            emit(.log(String(format: L("Updating the multi-boot files to %@ %@; the images on the drive stay as they are."), MultibootRelease.project, files!.version)))
            step(.writing, 1, L("Writing the boot partition"))
            if let why = writeChecked(image, at: ex.bootStart, L("the boot partition")) { return fail(why) }
            step(.writing, 2, L("Writing the boot code"))
            // New boot code, keeping the drive's disk id, signature, table and sectors 2,040–2,047.
            let lay = MultibootLayout(totalSectors: t.capacity / 512, style: ex.style, bootStart: ex.bootStart, reservedSectors: 0)
            let area = MultibootBootArea.make(layout: lay, fileSystem: .exfat, bootImg: files!.boot, coreImg: files!.core,
                                              diskID: old0.subdata(in: 384 ..< 400), signature: old0.subdata(in: 440 ..< 444))
            var core = area.core
            let keepAt = Int(2040 - area.coreStartSector) * 512
            if core.count >= keepAt + keep.count { core.replaceSubrange(keepAt ..< keepAt + keep.count, with: keep) }
            if let why = writeChecked(core, at: area.coreStartSector, L("the boot code")) { return fail(why) }
            var s0 = old0
            s0.replaceSubrange(0 ..< 440, with: area.sector0.prefix(440))
            if ex.style == .mbr && ex.bootPartitionActive {   // partition 1 active again
                s0[446] = 0x80; s0[462] = 0
            }
            step(.writing, 3, L("Writing the boot record"))
            if let why = writeChecked(s0, at: 0, L("the boot record")) { return fail(why) }
            if ex.style == .gpt && ex.gptBootAttributeMissing, let why = restoreGPTAttribute(fd: fd, totalSectors: t.capacity / 512, read: read, write: writeChecked) {
                return fail(why)
            }
            closeDrive()
            outcome.verified = true
            actions.unmountVolume(t.id + "s2")
            outcome.state = .succeeded
            outcome.message = String(format: L("Updated to %@ %@. Your images and files are unchanged."), MultibootRelease.project, files!.version)
            step(.writing, 4, "")
            return done()
        }
    }

    /// Formats the data partition once macOS sees the new table, and checks the result (never reports a
    /// file system that wasn't made).
    static func formatData(_ t: WriteTarget, _ style: MultibootStyle, _ dataSectors: UInt64, _ mb: MultibootJob, system: DiskSystem,
                           actions: DiskActions, step: (WritePhase, UInt64, String) -> Void,
                           version: String? = nil) -> (ok: Bool, message: String) {
        step(.erasing, 3, L("Waiting for macOS to see the new partitions"))
        let data = t.id + "s1", boot = t.id + "s2"
        var seen = false
        for i in 0 ..< 40 {
            if let d = try? system.info(data), ((d["Size"] as? NSNumber)?.uint64Value ?? 0) == dataSectors * 512, (try? system.info(boot)) != nil {
                seen = true; break
            }
            if i == 8 { actions.mountDisk(t.id) }   // nudges macOS to read the new table
            usleep(250_000)
        }
        guard seen else {
            return (false, L("macOS didn't see the new partitions. Unplug the drive, plug it in again, and use Reformat Data Partition."))
        }
        actions.unmountVolume(data); actions.unmountVolume(boot)
        step(.erasing, 3, L("Formatting the data partition"))
        let cluster = mb.clusterBytes ?? MultibootLayout(totalSectors: 0, style: style, bootStart: MultibootLayout.dataStart + dataSectors, reservedSectors: 0)
            .defaultClusterBytes(mb.fileSystem)
        do { try actions.formatPartition(data, fileSystem: mb.fileSystem, label: mb.cleanLabel, clusterBytes: cluster) } catch {
            return (false, String(format: L("The boot files are on the drive, but formatting the data partition failed: %@. Use Reformat Data Partition."), "\(error)"))
        }
        actions.mountVolume(data)
        actions.unmountVolume(boot)   // macOS may mount the boot partition; nothing may change on it
        let fsType = ((try? system.info(data))?["FilesystemType"] as? String)?.lowercased() ?? ""
        let expected = ["exfat": ["exfat"], "fat32": ["msdos"], "udf": ["udf"]][mb.fileSystem.rawValue] ?? []
        if !expected.contains(fsType) && !fsType.isEmpty {
            return (false, String(format: L("The data partition came out as %@ instead of %@."), fsType, mb.fileSystem.rawValue))
        }
        if let mp = (try? system.info(data))?["MountPoint"] as? String, !mp.isEmpty {
            // Keep Spotlight off the data partition (it would add its own folders).
            FileManager.default.createFile(atPath: mp + "/.metadata_never_index", contents: Data())
        }
        step(.erasing, 4, "")
        return (true, version.map { String(format: L("Multi-boot drive ready (%@ %@). Copy ISO files onto %@."), MultibootRelease.project, $0, mb.cleanLabel) }
            ?? String(format: L("Data partition formatted as %@ named %@."), mb.fileSystem.shortName, mb.cleanLabel))
    }

    /// Puts back VTOYEFI's "no drive letter" attribute (bit 63) in both GPT copies.
    static func restoreGPTAttribute(fd: Int32, totalSectors n: UInt64, read: (Int, UInt64) -> Data?,
                                    write: (Data, UInt64, String) -> String?) -> String? {
        guard let primary = read(33 * 512, 1), var parts = GPTTable.parse(primary), parts.count >= 2 else { return nil }
        parts[1].attributes |= 1 << 63
        let disk = VirtualDiskFormat.uuid(primary.subdata(in: 56 ..< 72))
        let t = GPTTable.build(totalSectors: n, partitions: parts, disk: disk)
        if let why = write(t.backup, n - 33, L("the backup partition table")) { return why }
        return write(t.primary, 1, L("the partition table"))
    }
}
