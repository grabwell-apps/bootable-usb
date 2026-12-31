import CryptoKit
import Foundation

/// The writer's macOS-installer job (D9, B-P8.1–8.5): erase as Mac OS Extended with a GUID map, check the new volume
/// belongs to the chosen drive, run Apple's createinstallmedia on it (as root), then compare the installer image on
/// the drive with the original.
enum MacInstallerRun {
    enum Outcome { case refused(String), done(WriteResult) }

    static func run(info: MacInstallerInfo, job: WriteJob, targets: [WriteTarget], system: DiskSystem, actions: DiskActions,
                    control: WriteControl, cancelledEarly: () -> Bool, emit: (WriterEvent) -> Void) -> Outcome {
        guard targets.count == 1, let t = targets.first else {
            return .refused(L("A macOS installer is made on one drive at a time. Nothing was written."))
        }
        if let tests = job.testImagesFolder {
            // Test mode: only a stand-in installer from the test folder, never a real tool.
            guard info.path.hasPrefix(tests + "/") else { return .refused(L("Test mode uses only test installers.")) }
        } else if !MacInstaller.isSignedByApple(info.toolPath) {
            return .refused(String(format: L("Apple's tool inside %@ isn't signed by Apple, so it isn't run. Download the installer again. Nothing was written."), info.name))
        }
        if cancelledEarly() { return .refused(L("Cancelled before writing started. Nothing was written.")) }
        do { try actions.unmountDisk(t.id) } catch {
            return .refused(String(format: L("%@ is in use and couldn't be unmounted. Quit any app using it and try again. Nothing was written."), t.name))
        }

        var outcome = TargetOutcome(id: t.id, name: t.name, state: .writing)
        let total = info.appBytes
        func result(cancelled: Bool = false, skipped: Bool = false) -> Outcome {
            .done(WriteResult(cancelled: cancelled, verifySkipped: skipped, imageBytes: total, outcomes: [outcome], sourceError: nil))
        }
        func fail(_ message: String) -> Outcome { outcome.state = .failed; outcome.message = message; return result() }
        func progress(_ phase: WritePhase, _ fraction: Double, _ note: String?) {
            emit(.progress(WriteProgress(phase: phase, bytesDone: UInt64(Double(total) * fraction), bytesTotal: total,
                                         fraction: fraction, currentFile: note), [outcome]))
        }

        emit(.phase(.erasing))
        let volume: (device: String, mountPoint: String)
        do { volume = try actions.eraseMacExtended(t.id, label: "INSTALLER") }
        catch { return fail(String(format: L("macOS couldn't erase the drive: %@"), "\(error)")) }
        // Right before handing a volume to Apple's tool (which erases whatever it is given): it must be on our drive.
        let v = try? system.info(volume.device)
        guard v?["ParentWholeDisk"] as? String == t.id, v?["MountPoint"] as? String == volume.mountPoint else {
            return fail(L("The erased volume couldn't be matched to the chosen drive, so Apple's tool wasn't run. The drive is erased but holds no installer."))
        }

        emit(.phase(.copying))
        emit(.log(String(format: L("Running Apple's createinstallmedia from %@."), info.name)))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: info.toolPath)
        p.arguments = ["--volume", volume.mountPoint, "--nointeraction"]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return fail(String(format: L("Apple's tool couldn't be started: %@"), error.localizedDescription)) }

        // Apple's tool prints percentages on one line ("Copying to disk: 0%... 10%..."), so partial lines count too.
        var output = "", current = "", finalVolume: String?
        var fraction = 0.0
        func take(_ line: String) {
            switch MacInstaller.parse(line) {
            case let .erasing(f): fraction = max(fraction, 0.05 * (f ?? 0)); progress(.copying, fraction, L("Apple's tool is erasing the drive"))
            case .bootable: fraction = max(fraction, 0.08); progress(.copying, fraction, L("Apple's tool is making the drive bootable"))
            case let .copying(f): fraction = max(fraction, 0.08 + 0.92 * (f ?? 0)); progress(.copying, fraction, L("Apple's tool is copying the installer"))
            case let .done(path): finalVolume = path
            case .other: break
            }
        }
        let reader = pipe.fileHandleForReading
        let lock = NSLock()
        var chunks: [Data] = []
        var finished = false
        reader.readabilityHandler = { h in
            let d = h.availableData
            lock.lock(); if d.isEmpty { finished = true } else { chunks.append(d) }; lock.unlock()
            if d.isEmpty { h.readabilityHandler = nil }
        }
        var cancelled = false
        while true {
            lock.lock(); let got = chunks; chunks = []; let eof = finished; lock.unlock()
            for d in got {
                let text = String(decoding: d, as: UTF8.self)
                output += text
                current += text
                while let nl = current.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                    take(String(current[..<nl])); current = String(current[current.index(after: nl)...])
                }
                if !current.isEmpty { take(current) }
            }
            control.poll?()
            if control.cancelled && p.isRunning && !cancelled { cancelled = true; p.terminate() }
            if eof && !p.isRunning { break }
            usleep(200_000)
        }
        p.waitUntilExit()
        if !current.isEmpty { take(current) }
        if cancelled {
            outcome.state = .cancelled
            outcome.message = L("Cancelled while Apple's tool was working. The drive holds part of an installer and won't start a Mac: make it again or erase it.")
            return result(cancelled: true)
        }
        guard p.terminationStatus == 0 else {
            let tail = output.split(whereSeparator: \.isNewline).suffix(2).joined(separator: " ")
            return fail(MacInstaller.explain(output) ?? String(format: L("Apple's tool stopped with an error: %@"), tail))
        }
        progress(.copying, 1, nil)

        // Verification: the installer image on the drive is the same as the original (size and SHA-256).
        guard job.verify, let payload = info.payload else { outcome.state = .succeeded; return result(skipped: !job.verify) }
        let mount = finalVolume ?? ((try? system.info(volume.device))?["MountPoint"] as? String) ?? volume.mountPoint
        let appName = (info.path as NSString).lastPathComponent
        let copy = mount + "/" + appName + "/" + payload
        emit(.phase(.verifying))
        outcome.state = .verifying
        let original = info.path + "/" + payload
        let size = ((try? FileManager.default.attributesOfItem(atPath: original))?[.size] as? NSNumber)?.uint64Value ?? 0
        var checked: UInt64 = 0
        func digest(_ path: String, report: Bool) -> SHA256.Digest? {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            _ = fcntl(fd, F_NOCACHE, 1)
            var h = SHA256()
            let buf = UnsafeMutableRawPointer.allocate(byteCount: 4 << 20, alignment: 4096)
            defer { buf.deallocate() }
            var last = Date.distantPast
            while true {
                let n = read(fd, buf, 4 << 20)
                if n < 0 { return nil }
                if n == 0 { break }
                h.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
                checked += UInt64(n)
                control.poll?()
                if control.cancelled || control.skipVerify { return nil }
                if report, Date().timeIntervalSince(last) >= 0.5 {
                    last = Date()
                    emit(.progress(WriteProgress(phase: .verifying, bytesDone: checked, bytesTotal: size * 2,
                                                 fraction: Double(checked) / Double(max(1, size * 2)), currentFile: payload), [outcome]))
                }
            }
            return h.finalize()
        }
        let a = digest(original, report: true), b = digest(copy, report: true)
        if control.skipVerify { outcome.state = .succeeded; return result(skipped: true) }
        if control.cancelled {
            outcome.state = .cancelled
            outcome.message = L("Verification was cancelled; the installer was made but not checked.")
            return result(cancelled: true)
        }
        guard let a, let b, a == b else {
            outcome.verified = false
            return fail(L("Verification failed: the installer image on the drive differs from the original. The drive may be faulty or fake."))
        }
        outcome.state = .succeeded
        outcome.verified = true
        emit(.log(MacInstaller.startupTips))
        return result()
    }
}
