import Foundation

/// A macOS installer app ("Install macOS Sonoma.app") and Apple's own tool inside it (D9, B-P8.1–8.8). The app never
/// builds installer media itself: it erases the drive, checks the new volume, and runs `createinstallmedia`.
public struct MacInstallerInfo: Equatable, Sendable, Codable {
    public var path: String
    public var name: String            // "Install macOS Sonoma"
    public var systemName: String      // "macOS Sonoma"
    public var version: String?        // "14", from our own table (the app's version is the installer's, not macOS's)
    public var appBytes: UInt64
    public var payload: String?        // the big installer image inside, relative to the app (for verification)

    public init(path: String, name: String, systemName: String, version: String?, appBytes: UInt64, payload: String?) {
        self.path = path; self.name = name; self.systemName = systemName; self.version = version
        self.appBytes = appBytes; self.payload = payload
    }

    /// Room the drive needs: the app plus the boot files createinstallmedia adds and file-system overhead.
    public var requiredBytes: UInt64 { appBytes + appBytes / 100 * 15 + (32 << 20) }
    public var toolPath: String { path + "/Contents/Resources/createinstallmedia" }
}

public enum MacInstaller {
    public enum Problem: Error, LocalizedError, Equatable {
        case notAnInstaller, incomplete(String), renamed(String)
        public var errorDescription: String? {
            switch self {
            case .notAnInstaller: return L("This app isn't a macOS installer.")
            case let .incomplete(name):
                return String(format: L("%@ is incomplete: it lacks the installer image. This happens with the small \u{201C}stub\u{201D} installer: download the full installer again."), name)
            case let .renamed(name):
                return String(format: L("Apple's tool isn't inside %@. Was the installer renamed or moved out of its folder? Download it again."), name)
            }
        }
    }

    /// macOS versions by installer name, back to El Capitan (B-P8.2).
    static let versions: [(String, String)] = [
        ("Tahoe", "26"), ("Sequoia", "15"), ("Sonoma", "14"), ("Ventura", "13"), ("Monterey", "12"), ("Big Sur", "11"),
        ("Catalina", "10.15"), ("Mojave", "10.14"), ("High Sierra", "10.13"), ("Sierra", "10.12"), ("El Capitan", "10.11"),
    ]

    public static func looksLikeInstaller(_ url: URL) -> Bool {
        url.pathExtension == "app" && (url.lastPathComponent.hasPrefix("Install macOS") || url.lastPathComponent.hasPrefix("Install OS X"))
    }

    public static func inspect(_ url: URL, sizer: (URL) -> UInt64 = folderSize) throws -> MacInstallerInfo {
        let fm = FileManager.default
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard url.pathExtension == "app", let plist = NSDictionary(contentsOf: plistURL) as? [String: Any] else { throw Problem.notAnInstaller }
        let name = (plist["CFBundleDisplayName"] as? String) ?? url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("Install macOS") || name.hasPrefix("Install OS X") else { throw Problem.notAnInstaller }
        let system = String(name.dropFirst("Install ".count))
        guard fm.isExecutableFile(atPath: url.path + "/Contents/Resources/createinstallmedia") else { throw Problem.renamed(name) }
        // Big Sur and later carry SharedSupport.dmg; older installers InstallESD.dmg. Without it, it's the stub.
        let payload = ["Contents/SharedSupport/SharedSupport.dmg", "Contents/SharedSupport/InstallESD.dmg"]
            .first { fm.fileExists(atPath: url.path + "/" + $0) }
        guard payload != nil else { throw Problem.incomplete(name) }
        let version = versions.first { system.contains($0.0) }?.1
        return MacInstallerInfo(path: url.path, name: name, systemName: system, version: version, appBytes: sizer(url), payload: payload)
    }

    /// Installers in /Applications (and one level of subfolders the user keeps them in).
    public static func findInstallers(in folders: [URL] = [URL(fileURLWithPath: "/Applications")]) -> [MacInstallerInfo] {
        let fm = FileManager.default
        var found: [MacInstallerInfo] = []
        for folder in folders {
            for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where looksLikeInstaller(item) {
                if let info = try? inspect(item) { found.append(info) }
            }
        }
        return found.sorted { ($0.version ?? "").compare($1.version ?? "", options: .numeric) == .orderedDescending }
    }

    public static func folderSize(_ url: URL) -> UInt64 {
        var total: UInt64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
        while let f = e?.nextObject() as? URL {
            let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if v?.isRegularFile == true { total += UInt64(v?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    /// What one line of createinstallmedia's output means (B-P8.4). Apple prints "Erasing disk: 0%... 10%...",
    /// "Making disk bootable...", "Copying to disk: 0%... 10%...", "Install media now available at \"…\"".
    public enum ToolLine: Equatable {
        case erasing(Double?), bootable, copying(Double?), done(String?), other
    }

    public static func parse(_ line: String) -> ToolLine {
        let l = line.trimmingCharacters(in: .whitespacesAndNewlines)
        func lastPercent() -> Double? {
            let numbers = l.split(whereSeparator: { !$0.isNumber && $0 != "%" }).filter { $0.hasSuffix("%") }
            return numbers.last.flatMap { Double($0.dropLast()) }.map { min(1, $0 / 100) }
        }
        if l.hasPrefix("Erasing disk") { return .erasing(lastPercent()) }
        if l.hasPrefix("Making disk bootable") { return .bootable }
        if l.hasPrefix("Copying to disk") || l.hasPrefix("Copying installer files") { return .copying(lastPercent()) }
        if l.hasPrefix("Install media now available") {
            let parts = l.split(separator: "\"")
            return .done(parts.count >= 2 ? String(parts[1]) : nil)
        }
        if l.hasPrefix("Copying boot files") { return .bootable }
        return .other
    }

    /// Apple's failure texts in plain words (B-P8.5); nil when the line isn't a known failure.
    public static func explain(_ output: String) -> String? {
        let o = output.lowercased()
        if o.contains("does not appear to be a valid os installer") || o.contains("is not a valid installer") {
            return L("Apple's tool says the installer isn't valid. Download the full installer again.")
        }
        if o.contains("must be run as root") || o.contains("needs to be run as root") {
            return L("Apple's tool needs administrator rights, which it didn't get.")
        }
        if o.contains("is not a valid volume mount point") { return L("Apple's tool couldn't find the erased drive.") }
        if o.contains("failed to erase") || o.contains("error erasing") {
            return L("Apple's tool couldn't erase the drive. Erase it in Disk Utility as Mac OS Extended (Journaled) with a GUID partition map, then try again.")
        }
        if o.contains("not enough space") || o.contains("too small") { return L("The drive is too small for this installer.") }
        return nil
    }

    /// Apple signs createinstallmedia; the writer (running as root) runs nothing else.
    public static func isSignedByApple(_ tool: String) -> Bool {
        guard let r = try? SystemDiskSystem.run("/usr/bin/codesign", ["--verify", "-R=anchor apple", tool]) else { return false }
        return r.status == 0
    }

    /// How to start a Mac from the new drive (B-P8.8).
    public static let startupTips = L("To start a Mac from this drive: on a Mac with Apple silicon, shut it down, then press and hold the power button until the startup options appear and choose the installer. On an Intel Mac, hold Option (⌥) while it starts. Macs with the T2 chip must allow starting from external media (Startup Security Utility). The Mac needs an internet connection during installation.")
    /// Where else to get installers (B-P8.7): Apple's own page with App Store links and disk images for older versions.
    public static let downloadPage = URL(string: "https://support.apple.com/en-us/102662")!
}

/// Full installers this Mac can download with Apple's software update tool (B-P8.6).
public struct DownloadableInstaller: Equatable, Sendable {
    public var title: String, version: String, build: String, sizeBytes: UInt64?
}

public enum InstallerCatalog {
    /// Parses `softwareupdate --list-full-installers` lines:
    /// "* Title: macOS Sequoia, Version: 15.2, Size: 15045763KiB, Build: 24C101, Deferred: NO"
    public static func parse(_ text: String) -> [DownloadableInstaller] {
        text.split(separator: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("* Title:") else { return nil }
            var fields: [String: String] = [:]
            for part in line.dropFirst(2).components(separatedBy: ", ") {
                let kv = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2 { fields[kv[0]] = kv[1] }
            }
            guard let title = fields["Title"], let version = fields["Version"] else { return nil }
            var size: UInt64?
            if let s = fields["Size"], s.hasSuffix("KiB"), let k = UInt64(s.dropLast(3)) { size = k * 1024 }
            return DownloadableInstaller(title: title, version: version, build: fields["Build"] ?? "", sizeBytes: size)
        }
    }
}
