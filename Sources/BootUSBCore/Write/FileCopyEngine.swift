import CryptoKit
import Foundation

/// What is inside an ISO's file tree, checked before any drive is erased (B-P6.8).
public struct ISOTree: Equatable, Sendable {
    public struct File: Equatable, Sendable { public var path: String; public var size: UInt64 }
    public var files: [File]
    public var directories: [String]
    public var totalBytes: UInt64
    /// `EFI/BOOT/BOOT*.EFI` present (any letter case): a UEFI computer can start from the copied files.
    public var hasEFIBoot: Bool
    /// Files a FAT32 volume can't hold (4 GiB or more).
    public var tooBigForFAT32: [File]
    /// Links skipped: FAT32 has none.
    public var skippedLinks: [String]
    /// Windows installer files (sources/install.wim or .esd): Windows needs its own mode (M4).
    public var isWindowsInstaller: Bool
    /// The Windows image as it is named in the ISO ("sources/install.wim" or ".esd").
    public var windowsImage: File? = nil

    public static let fat32Limit: UInt64 = 4 * 1024 * 1024 * 1024 - 1

    public static func scan(root: String) throws -> ISOTree {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root)
        guard let walker = fm.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                                         options: []) else { throw ImageError.unreadable(root) }
        var tree = ISOTree(files: [], directories: [], totalBytes: 0, hasEFIBoot: false, tooBigForFAT32: [], skippedLinks: [],
                           isWindowsInstaller: false)
        let bases = [rootURL.standardizedFileURL.path, rootURL.resolvingSymlinksInPath().path].map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        for case let url as URL in walker {
            let full = url.standardizedFileURL.path
            guard let base = bases.first(where: { full.hasPrefix($0) }) else { continue }
            let rel = String(full.dropFirst(base.count))
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if values.isSymbolicLink == true { tree.skippedLinks.append(rel); continue }
            if values.isDirectory == true { tree.directories.append(rel); continue }
            let size = UInt64(values.fileSize ?? 0)
            let f = File(path: rel, size: size)
            tree.files.append(f)
            tree.totalBytes += size
            if size > fat32Limit { tree.tooBigForFAT32.append(f) }
            let lower = rel.lowercased()
            if lower.hasPrefix("efi/boot/boot") && lower.hasSuffix(".efi") { tree.hasEFIBoot = true }
            if lower == "sources/install.wim" || lower == "sources/install.esd" { tree.isWindowsInstaller = true; tree.windowsImage = f }
        }
        return tree
    }

    /// Why this tree can't be copied to a FAT32 stick, or nil.
    public var refusal: String? { refusal(for: .fileCopy) }

    /// The Windows image to split into .swm parts: a .wim over FAT32's limit.
    public var imageToSplit: File? { imageToSplit(above: ISOTree.fat32Limit) }
    public func imageToSplit(above limit: UInt64) -> File? {
        guard let w = windowsImage, w.size > limit, w.path.lowercased().hasSuffix(".wim") else { return nil }
        return w
    }

    public func refusal(for mode: WriteMode) -> String? {
        if mode == .windows {
            guard isWindowsInstaller else { return L("This ISO isn't a Windows installer.") }
            if let w = windowsImage, w.size > ISOTree.fat32Limit, w.path.lowercased().hasSuffix(".esd") {
                return String(format: L("The Windows image (%@, %@) is too big for FAT32 and, being an ESD image, can't be split. Use a Windows ISO from Microsoft's download page, whose image can be split."),
                              w.path, formatBytes(w.size))
            }
            if let big = tooBigForFAT32.first(where: { $0 != imageToSplit }) {
                return String(format: L("%@ is %@, too big for a FAT32 drive (4 GB at most)."), big.path, formatBytes(big.size))
            }
            if !hasEFIBoot { return L("This Windows ISO has no UEFI start files (EFI/BOOT), so it can't start a computer from a FAT32 drive.") }
            return nil
        }
        if isWindowsInstaller { return L("This is a Windows installer: choose the Windows mode.") }
        if let big = tooBigForFAT32.first {
            return String(format: L("%@ is %@, too big for a FAT32 drive (4 GB at most). Write the image byte for byte instead."),
                          big.path, formatBytes(big.size))
        }
        if !hasEFIBoot { return L("This ISO has no UEFI start files (EFI/BOOT), so copied files wouldn't start a computer. Write it byte for byte instead.") }
        return nil
    }
}

/// A FAT32 volume name made from the ISO's own name (B-P6.10): at most 11 characters, upper case, no characters FAT
/// forbids. Returns nil when the ISO's name doesn't fit as it is (some distributions look for their exact name).
public enum FATLabel {
    public static func make(from volumeName: String?) -> (label: String, exact: Bool) {
        let name = (volumeName ?? "").trimmingCharacters(in: .whitespaces)
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let upper = name.uppercased()
        let cleaned = String(upper.map { allowed.contains($0) ? $0 : "_" }.prefix(11))
        let label = cleaned.isEmpty ? "BOOTUSB" : cleaned
        return (label, !name.isEmpty && cleaned == upper && name.count <= 11)
    }
}

/// Copies one file tree to one or more freshly erased volumes at once (one read per file feeds every volume), then
/// reads every copy back and compares.
public final class FileCopyEngine {
    let sourceRoot: String
    let tree: ISOTree
    /// (target id, its name, the volume's mount point)
    let destinations: [(id: String, name: String, root: String)]
    let verify: Bool
    /// Windows: this file (install.wim over 4 GB) is split into .swm parts next to it instead of copied.
    let split: ISOTree.File?
    let partSize: UInt64
    let chunk = 4 << 20
    public var progressInterval: Double = 0.5

    public init(sourceRoot: String, tree: ISOTree, destinations: [(id: String, name: String, root: String)], verify: Bool,
                split: ISOTree.File? = nil, partSize: UInt64 = WimSplitter.defaultPartSize) {
        self.sourceRoot = sourceRoot; self.tree = tree; self.destinations = destinations; self.verify = verify; self.split = split
        self.partSize = partSize
    }

    public func run(control: WriteControl = WriteControl(), outcomes initial: [TargetOutcome],
                    progress: @escaping (WriteProgress, [TargetOutcome]) -> Void = { _, _ in }) -> WriteResult {
        var outcomes = Dictionary(uniqueKeysWithValues: initial.map { ($0.id, $0) })
        func live() -> [(id: String, name: String, root: String)] { destinations.filter { outcomes[$0.id]?.state == .writing || outcomes[$0.id]?.state == .verifying } }
        func fail(_ id: String, _ msg: String) { outcomes[id]?.state = .failed; outcomes[id]?.message = msg }
        for d in destinations { outcomes[d.id]?.state = .writing }
        let fm = FileManager.default
        var done: UInt64 = 0
        var digests: [String: SHA256.Digest] = [:]
        let started = Date()
        var last = Date.distantPast
        var meter = SpeedMeter()
        func report(_ phase: WritePhase, _ bytes: UInt64, _ total: UInt64, file: String?, force: Bool = false) {
            let now = Date()
            guard force || now.timeIntervalSince(last) >= progressInterval else { return }
            last = now
            let speed = meter.add(bytes, at: now.timeIntervalSince(started))
            progress(WriteProgress(phase: phase, bytesDone: bytes, bytesTotal: total,
                                   fraction: total > 0 ? Double(bytes) / Double(total) : 1, bytesPerSecond: speed,
                                   secondsLeft: speed > 0 ? Double(total - min(bytes, total)) / speed : nil, currentFile: file),
                     destinations.compactMap { outcomes[$0.id] })
        }
        func finish(cancelled: Bool, skipped: Bool) -> WriteResult {
            if cancelled {
                for d in live() {
                    outcomes[d.id]?.state = .cancelled
                    outcomes[d.id]?.message = L("Cancelled. The drive holds only some of the files and won't start a computer: write it again or erase it.")
                }
            } else {
                for d in live() { outcomes[d.id]?.state = .succeeded }
            }
            report(.finished, done, tree.totalBytes, file: nil, force: true)
            return WriteResult(cancelled: cancelled, verifySkipped: skipped, imageBytes: done,
                               outcomes: destinations.compactMap { outcomes[$0.id] }, sourceError: nil)
        }

        for d in destinations {
            for dir in tree.directories {
                do { try fm.createDirectory(atPath: d.root + "/" + dir, withIntermediateDirectories: true) }
                catch { fail(d.id, String(format: L("Couldn't create %@ on the drive: %@"), dir, error.localizedDescription)); break }
            }
        }

        let buf = RawWriteEngine.alignedBuffer(chunk)
        defer { free(buf) }
        report(.copying, 0, tree.totalBytes, file: nil, force: true)
        fileLoop: for f in tree.files where f != split {
            control.poll?()
            if control.cancelled { return finish(cancelled: true, skipped: false) }
            guard !live().isEmpty else { break }
            let src = open(sourceRoot + "/" + f.path, O_RDONLY)
            if src < 0 {
                let msg = String(format: L("Couldn't read %@ from the image: %@"), f.path, String(cString: strerror(errno)))
                for d in live() { fail(d.id, msg) }
                break
            }
            defer { close(src) }
            var outs: [(String, Int32)] = []
            for d in live() {
                let fd = open(d.root + "/" + f.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                if fd < 0 { fail(d.id, String(format: L("Couldn't create %@ on the drive: %@"), f.path, RawWriteEngine.errorText(errno))) }
                else { outs.append((d.id, fd)) }
            }
            var hasher = SHA256()
            while true {
                let n = read(src, buf, chunk)
                if n < 0 {
                    let msg = String(format: L("Couldn't read %@ from the image: %@"), f.path, String(cString: strerror(errno)))
                    for (id, fd) in outs { close(fd); fail(id, msg) }
                    break fileLoop
                }
                if n == 0 { break }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
                for (id, fd) in outs where outcomes[id]?.state == .writing {
                    var w = 0
                    while w < n {
                        let r = write(fd, buf + w, n - w)
                        if r < 0 { if errno == EINTR { continue }; fail(id, RawWriteEngine.errorText(errno)); break }
                        w += r
                    }
                }
                done += UInt64(n)
                report(.copying, done, tree.totalBytes, file: f.path)
                control.poll?()
                if control.cancelled { for (_, fd) in outs { close(fd) }; return finish(cancelled: true, skipped: false) }
            }
            for (id, fd) in outs {
                if fsync(fd) != 0, outcomes[id]?.state == .writing { fail(id, RawWriteEngine.errorText(errno)) }
                close(fd)
            }
            digests[f.path] = hasher.finalize()
        }

        // Windows: split install.wim into install.swm, install2.swm … on each drive (D2).
        var splitParts: [String: [URL]] = [:]
        if let split {
            let src = URL(fileURLWithPath: sourceRoot + "/" + split.path)
            let base = done
            let dir = (split.path as NSString).deletingLastPathComponent
            for d in live() {
                let folder = URL(fileURLWithPath: d.root + "/" + dir)
                var label = split.path
                do {
                    splitParts[d.id] = try WimSplitter.split(src, into: folder, partSize: partSize, progress: { n in
                        report(.copying, base + n / UInt64(max(1, live().count)), tree.totalBytes, file: label)
                    }, cancelled: { control.poll?(); return control.cancelled }, partStarted: { no, of, name in
                        // "Splitting install.wim: part 2 of 3 (install2.swm)" (W3-5)
                        label = String(format: L("Splitting %@: part %d of %d (%@)"), (split.path as NSString).lastPathComponent, no, of, name)
                        report(.copying, done, tree.totalBytes, file: label, force: true)
                    })
                } catch is CancellationError {
                    return finish(cancelled: true, skipped: false)
                } catch {
                    fail(d.id, String(format: L("Splitting the Windows image failed: %@"), error.localizedDescription))
                }
            }
            done = base + split.size
        }

        guard verify, !live().isEmpty else { return finish(cancelled: false, skipped: !verify) }
        for d in live() { outcomes[d.id]?.state = .verifying }
        var checked: UInt64 = 0
        let total = tree.totalBytes * UInt64(max(1, live().count))
        meter = SpeedMeter()
        for d in live() {
            for f in tree.files where f != split {
                control.poll?()
                if control.cancelled {
                    for x in live() {
                        outcomes[x.id]?.state = .cancelled
                        outcomes[x.id]?.message = L("Verification was cancelled; the files were all copied but not checked.")
                    }
                    return WriteResult(cancelled: true, verifySkipped: false, imageBytes: done,
                                       outcomes: destinations.compactMap { outcomes[$0.id] }, sourceError: nil)
                }
                if control.skipVerify {
                    for x in live() where outcomes[x.id]?.verified != true { outcomes[x.id]?.verified = nil }
                    return finish(cancelled: false, skipped: true)
                }
                let fd = open(d.root + "/" + f.path, O_RDONLY)
                guard fd >= 0 else { fail(d.id, String(format: L("%@ is missing on the drive."), f.path)); break }
                _ = fcntl(fd, F_NOCACHE, 1)
                var hasher = SHA256()
                var size: UInt64 = 0
                while true {
                    let n = read(fd, buf, chunk)
                    if n <= 0 { break }
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
                    size += UInt64(n)
                    checked += UInt64(n)
                    report(.verifying, checked, total, file: f.path)
                }
                close(fd)
                if size != f.size || hasher.finalize() != digests[f.path] {
                    fail(d.id, String(format: L("Verification failed: %@ on the drive differs from the image. The drive may be faulty or fake."), f.path))
                    outcomes[d.id]?.verified = false
                    break
                }
            }
            if let split, outcomes[d.id]?.state == .verifying, let parts = splitParts[d.id] {
                do {
                    try WimSplitter.verify(parts: parts, against: URL(fileURLWithPath: sourceRoot + "/" + split.path)) { n in
                        checked += n; report(.verifying, checked, total, file: split.path)
                    }
                } catch {
                    fail(d.id, String(format: L("Verification failed: the Windows image parts on the drive differ from the image (%@). The drive may be faulty or fake."), error.localizedDescription))
                    outcomes[d.id]?.verified = false
                }
            }
            if outcomes[d.id]?.state == .verifying { outcomes[d.id]?.verified = true }
        }
        return finish(cancelled: false, skipped: false)
    }
}
