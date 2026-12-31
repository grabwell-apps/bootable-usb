import Foundation

/// Every user-facing string goes through here so it can be translated later (Localizable.strings in the app bundle).
/// "{app}" stands for the app's name (APP_NAME in app.env), so no message spells the name out.
public func L(_ s: String) -> String {
    let t = NSLocalizedString(s, bundle: .main, comment: "")
    return t.contains("{app}") ? t.replacingOccurrences(of: "{app}", with: AppInfo.name) : t
}

/// The app's name and links, read back from the Info.plist that `scripts/build-app.sh` writes from app.env.
public enum AppInfo {
    static var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }
    public static var name: String { info["AppName"] as? String ?? info["CFBundleDisplayName"] as? String ?? "Bootable USB" }
    public static var version: String { info["CFBundleShortVersionString"] as? String ?? "0.0.0" }
    public static var homeURL: URL? { (info["AppHomePage"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) } }
    public static var sourceURL: URL? { (info["AppRepository"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) } }
    public static var updateFeedURL: URL? { (info["UpdateFeedURL"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) } }
    /// The bundle id locates settings and caches; fixed for the life of the product.
    public static var bundleID: String { Bundle.main.bundleIdentifier ?? "app.grabwell.bootusb" }
}

/// Size units people see: decimal (GB, as drive makers and Finder count) or binary (GiB).
public enum SizeUnits: String, Codable, CaseIterable, Sendable { case decimal, binary }

/// How often to look for a new version.
public enum UpdateInterval: String, Codable, CaseIterable, Sendable { case never, daily, weekly, monthly }

/// All of the user's choices, stored as one JSON value. Missing fields take their defaults, so older settings keep
/// working when new options arrive.
public struct AppSettings: Codable, Equatable, Sendable {
    /// External hard drives, SSDs and drives over the large-drive limit are listed only when this is on (D14).
    public var showExternalHardDrives = false
    /// Drives the user chose never to see again, by identity (vendor, model, serial when known).
    public var hiddenDriveKeys: [String] = []
    public var sizeUnits: SizeUnits = .decimal
    public var playSoundWhenDone = true
    public var notifyWhenDone = true
    public var ejectWhenDone = true
    /// nil until the first-run question about update checks has been answered.
    public var updateChecksAllowed: Bool? = nil
    public var updateInterval: UpdateInterval = .weekly
    public var includeBetas = false
    public var showAdvanced = false
    /// Windows setup options, remembered between writes .
    /// The silent install is never remembered.
    public var windowsSetup = WindowsSetupOptions()
    /// Save to Image: the last file type chosen (B-P10.1).
    public var lastSaveFormat: SaveFormat = .img
    /// Multi-boot library: write `NAME.sha256` next to each copied image so the boot menu can check it (B-P7.34).
    public var multibootChecksumFiles = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        showExternalHardDrives = (try? c.decode(Bool.self, forKey: .showExternalHardDrives)) ?? d.showExternalHardDrives
        hiddenDriveKeys = (try? c.decode([String].self, forKey: .hiddenDriveKeys)) ?? d.hiddenDriveKeys
        sizeUnits = (try? c.decode(SizeUnits.self, forKey: .sizeUnits)) ?? d.sizeUnits
        playSoundWhenDone = (try? c.decode(Bool.self, forKey: .playSoundWhenDone)) ?? d.playSoundWhenDone
        notifyWhenDone = (try? c.decode(Bool.self, forKey: .notifyWhenDone)) ?? d.notifyWhenDone
        ejectWhenDone = (try? c.decode(Bool.self, forKey: .ejectWhenDone)) ?? d.ejectWhenDone
        updateChecksAllowed = try? c.decode(Bool.self, forKey: .updateChecksAllowed)
        updateInterval = (try? c.decode(UpdateInterval.self, forKey: .updateInterval)) ?? d.updateInterval
        includeBetas = (try? c.decode(Bool.self, forKey: .includeBetas)) ?? d.includeBetas
        showAdvanced = (try? c.decode(Bool.self, forKey: .showAdvanced)) ?? d.showAdvanced
        windowsSetup = (try? c.decode(WindowsSetupOptions.self, forKey: .windowsSetup)) ?? d.windowsSetup
        lastSaveFormat = (try? c.decode(SaveFormat.self, forKey: .lastSaveFormat)) ?? d.lastSaveFormat
        multibootChecksumFiles = (try? c.decode(Bool.self, forKey: .multibootChecksumFiles)) ?? d.multibootChecksumFiles
        windowsSetup.silentInstall = false
        windowsSetup.silentEdition = nil
    }
}

/// Reads and writes `AppSettings` in one preferences domain. Self-tests pass a scratch domain, never the real one.
public final class SettingsStore {
    public static let key = "settings.app"
    public let defaults: UserDefaults
    public init(defaults: UserDefaults) { self.defaults = defaults }

    public func load() -> AppSettings {
        guard let data = defaults.data(forKey: Self.key), let s = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return s
    }

    public func save(_ s: AppSettings) {
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Self.key) }
    }

    /// Reset all settings (the user confirmed first).
    public func reset() { defaults.removeObject(forKey: Self.key) }
}

/// Byte counts in the units the user chose ("15.9 GB" or "14.8 GiB").
public func formatBytes(_ n: UInt64, units: SizeUnits = .decimal) -> String {
    let base: Double = units == .decimal ? 1000 : 1024
    let names = units == .decimal ? ["bytes", "KB", "MB", "GB", "TB", "PB"] : ["bytes", "KiB", "MiB", "GiB", "TiB", "PiB"]
    var v = Double(n), i = 0
    while v >= base && i < names.count - 1 { v /= base; i += 1 }
    if i == 0 { return "\(n) \(names[0])" }
    return String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, names[i])
}
