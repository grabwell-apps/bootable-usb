import Foundation

extension MultibootRelease {
    /// The newest release as GitHub's public API describes it.
    public struct Latest: Equatable, Sendable {
        public var version: String
        public var zipURL: URL
        /// GitHub's own SHA-256 of the zip ("sha256:…"), when it publishes one.
        public var zipDigest: String?
        public var checksumsURL: URL
    }

    public static func latest(fromAPI data: Data) throws -> Latest {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = o["tag_name"] as? String else {
            throw Problem.badFile(L("the release list"))
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard !version.isEmpty, version.allSatisfy({ $0.isNumber || $0 == "." }) else { throw Problem.badFile(L("the release list")) }
        let assets = o["assets"] as? [[String: Any]] ?? []
        func asset(_ name: String) -> [String: Any]? { assets.first { ($0["name"] as? String) == name } }
        guard let zip = asset(zipName(version)), let zipURL = (zip["browser_download_url"] as? String).flatMap(URL.init(string:)),
              zipURL.scheme == "https" else { throw Problem.fileMissing(zipName(version)) }
        let sums = (asset("sha256.txt")?["browser_download_url"] as? String).flatMap(URL.init(string:)) ?? downloadURL(version, file: "sha256.txt")
        return Latest(version: version, zipURL: zipURL, zipDigest: zip["digest"] as? String, checksumsURL: sums)
    }

    /// The version in a release zip's file name ("ventoy-1.0.99-windows.zip" → "1.0.99").
    public static func version(inZipName name: String) -> String? {
        guard name.hasPrefix("ventoy-"), name.hasSuffix("-windows.zip") else { return nil }
        let v = String(name.dropFirst(7).dropLast(12))
        return !v.isEmpty && v.allSatisfy({ $0.isNumber || $0 == "." }) ? v : nil
    }

    /// Where the app keeps prepared releases: one folder per version.
    public static func cacheFolder(base: URL, version: String) -> URL { base.appendingPathComponent(version, isDirectory: true) }

    /// The newest prepared release under `base`, if any (no network).
    public static func newestPrepared(base: URL) -> Prepared? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        return names.compactMap { load(base.appendingPathComponent($0)) }
            .max { MultibootFiles.compare($0.version, $1.version) < 0 }
    }
}

/// What the multi-boot sheet offers for a drive, and the questions before each action (B-P2.12, B-P3.21).
public enum MultibootPlan {
    /// The status line for the drive (B-P2.12).
    /// `written`: the version this app wrote to the drive in this session, used when macOS can't read the boot
    /// partition itself (MBR drives: macOS never opens a partition of type EF, seen in the walkthrough 31 Dec).
    public static func status(_ d: MultibootDrive?, fileSystem: String?, appVersion: String?, written: String? = nil) -> String {
        guard var d else { return L("Not a multi-boot drive. Install puts the multi-boot system on it (erasing it).") }
        let fromThisApp = d.version == nil && written != nil
        if fromThisApp { d.version = written }
        var parts = [String(format: L("Multi-boot drive, version %@"), d.version ?? L("unknown"))]
        parts.append(d.style == .gpt ? "GPT" : "MBR")
        if let fileSystem, !fileSystem.isEmpty { parts.append(fileSystem) }
        if let sb = d.secureBoot { parts.append(sb ? L("Secure Boot support on") : L("Secure Boot support off")) }
        var line = parts.joined(separator: ", ") + "."
        if let v = d.version, let a = appVersion {
            let c = MultibootFiles.compare(a, v)
            if c > 0 { line += " " + String(format: L("Version %@ is ready to update it."), a) }
            else if c == 0 { line += " " + L("It is up to date.") }
            else { line += " " + String(format: L("The drive is newer than the release here (%@)."), a) }
        }
        if fromThisApp {
            line += " " + L("(macOS can't open the boot partition of an MBR drive; this is the version this app just wrote.)")
        } else if d.version == nil && d.style == .mbr {
            line += " " + L("macOS can't open the boot partition of an MBR drive, so its version isn't shown here. Update works as usual.")
        } else if d.version == nil {
            line += " " + L("Its boot files couldn't be read: Update can repair them.")
        }
        return line
    }

    public static func questions(_ job: MultibootJob, drive: DiskInfo, badges: [DriveBadge], existing: MultibootDrive?,
                                 releaseVersion: String?, size: (UInt64) -> String = { formatBytes($0) }) -> [WriteQuestion] {
        var out = WriteQuestions.make(image: URL(fileURLWithPath: "/"), facts: nil, drives: [drive], badges: [drive.bsdName: badges], size: size)
            .filter { $0.kind == .warning }
        let name = "\(drive.displayName) (\(size(drive.size)), \(drive.bsdName))"
        switch job.action {
        case .install:
            if existing != nil {
                out.append(WriteQuestion(id: "mb-fresh", kind: .warning, title: L("This is already a multi-boot drive"),
                    message: L("Update keeps every image on it and only replaces the boot files. Install starts again from nothing and deletes every image on the drive. To install anyway, type YES."),
                    confirmLabel: L("Install Anyway"), typed: "YES"))
            }
            let what = String(format: L("%@ will get a %@ data partition named \"%@\" and a 32 MB boot partition (%@, Secure Boot support %@)."),
                              drive.displayName, job.fileSystem.shortName, job.cleanLabel, job.style == .gpt ? "GPT" : "MBR",
                              job.secureBoot ? L("on") : L("off"))
            out.append(WriteQuestion(id: "erase", kind: .erase, title: String(format: L("Make %@ a multi-boot drive?"), drive.displayName),
                message: String(format: L("Everything on this drive will be lost:\n• %@\n\n%@"), name, what), confirmLabel: L("Erase and Install")))
        case .update:
            if let v = existing?.version, let r = releaseVersion {
                let c = MultibootFiles.compare(r, v)
                if c == 0 {
                    out.append(WriteQuestion(id: "mb-same", kind: .warning, title: L("Same version"),
                        message: String(format: L("The drive already has version %@. Write its boot files again (this repairs damaged boot files)?"), v),
                        confirmLabel: L("Write Again")))
                } else if c < 0 {
                    out.append(WriteQuestion(id: "mb-downgrade", kind: .warning, title: L("Older version"),
                        message: String(format: L("The drive has version %@, newer than %@. Go back to the older version?"), v, r),
                        confirmLabel: L("Downgrade")))
                }
            }
            out.append(WriteQuestion(id: "mb-update", kind: .warning, title: String(format: L("Update %@?"), drive.displayName),
                message: String(format: L("The boot files on %@ will be replaced with version %@ (Secure Boot support %@). The images and other files on the drive are kept."),
                                name, releaseVersion ?? "?", job.secureBoot ? L("on") : L("off")),
                confirmLabel: L("Update")))
        case .reformat:
            out.append(WriteQuestion(id: "erase", kind: .erase, title: String(format: L("Reformat the data partition of %@?"), drive.displayName),
                message: String(format: L("Every image and file on the data partition of %@ will be lost. It becomes an empty %@ partition named \"%@\"; the boot partition stays as it is."),
                                name, job.fileSystem.shortName, job.cleanLabel),
                confirmLabel: L("Erase Data Partition")))
        }
        return out
    }

    /// Help shown in the sheet (B-P7.15, B-P7.16).
    public static let firmwareHelp = L("Starts PCs with UEFI (64-bit, 32-bit and ARM64) or legacy BIOS, and Intel Macs (hold Option at startup). Apple silicon Macs can't start from it.")
    public static let biosHelp = L("Some old PCs with legacy BIOS can only read the first 137 GB (or even 8 GB) of a drive: an image stored past that point stops at a bare \"grub>\" prompt. Keep those images near the start of the drive (copy them first), or use a smaller drive.")
    public static let checksumNote = L("The SHA-256 checksum proves the download arrived complete and unchanged from the release page; it doesn't prove who made it.")
    public static let attribution = L("Multi-boot drives use Ventoy, a free open-source boot loader by longpanda, licensed under the GNU GPL version 3 or later. It is downloaded from Ventoy's official GitHub releases when you ask and isn't part of this app.")
}
