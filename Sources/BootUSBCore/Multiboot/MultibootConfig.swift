import Foundation

/// The boot menu settings file on a multi-boot drive (`/ventoy/ventoy.json` on the data partition, B-P7.17–B-P7.30),
/// using the plugin names from Ventoy's public documentation. Keys this editor doesn't manage are kept as they are;
/// saving is atomic and the file is backed up once per editing session.
public struct MultibootConfig {
    public var root: [String: Any]

    public static let relativePath = "ventoy/ventoy.json"

    /// Per-firmware variants: `theme` applies everywhere, `theme_uefi` only in x86-64 UEFI, and so on.
    public enum Firmware: String, CaseIterable, Identifiable, Sendable {
        case all = "", legacy = "_legacy", uefi = "_uefi", ia32 = "_ia32", aa64 = "_aa64", mips = "_mips"
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .all: return L("All start modes")
            case .legacy: return L("Legacy BIOS")
            case .uefi: return L("UEFI (x86-64)")
            case .ia32: return L("UEFI (32-bit)")
            case .aa64: return L("UEFI (ARM64)")
            case .mips: return L("UEFI (MIPS)")
            }
        }
    }

    /// Global settings (the `control` plugin) the settings sheet offers, with their documented values.
    public static let controlKeys: [(key: String, label: String, choices: [(String, String)]?)] = [
        ("VTOY_MENU_LANGUAGE", L("Menu language (e.g. en_US)"), nil),
        ("VTOY_DEFAULT_MENU_MODE", L("Menu style"), [("0", L("List")), ("1", L("Tree (folders)"))]),
        ("VTOY_TREE_VIEW_MENU_STYLE", L("Tree view shows"), [("0", L("Names and sizes")), ("1", L("Names only"))]),
        ("VTOY_FILT_DOT_UNDERSCORE_FILE", L("Hide macOS \"._\" files"), [("1", L("Yes")), ("0", L("No"))]),
        ("VTOY_SORT_CASE_SENSITIVE", L("Sorting"), [("0", L("Ignore case")), ("1", L("Case-sensitive"))]),
        ("VTOY_MAX_SEARCH_LEVEL", L("Search depth (number or max)"), nil),
        ("VTOY_DEFAULT_SEARCH_ROOT", L("Search only in folder (e.g. /ISO)"), nil),
        ("VTOY_MENU_TIMEOUT", L("Start the default image after (seconds)"), nil),
        ("VTOY_DEFAULT_IMAGE", L("Default image (path)"), nil),
        ("VTOY_SECONDARY_BOOT_MENU", L("Second menu before booting"), [("1", L("Show")), ("0", L("Skip"))]),
        ("VTOY_SECONDARY_TIMEOUT", L("Second menu timeout (seconds)"), nil),
        ("VTOY_DEFAULT_KBD_LAYOUT", L("Keyboard layout (e.g. QWERTY_USA)"), nil),
        ("VTOY_WIN11_BYPASS_CHECK", L("Windows 11: skip hardware checks"), [("1", L("Yes")), ("0", L("No"))]),
        ("VTOY_WIN11_BYPASS_NRO", L("Windows 11: allow a local account"), [("1", L("Yes")), ("0", L("No"))]),
        ("VTOY_WIN_UEFI_RES_LOCK", L("Windows: keep the screen resolution"), [("1", L("Yes")), ("0", L("No"))]),
        ("VTOY_VHD_NO_WARNING", L("No warning for VHD on a non-NTFS partition"), [("1", L("Yes")), ("0", L("No"))]),
        ("VTOY_SHOW_PASSWORD_ASTERISK", L("Show * while typing passwords"), [("1", L("Yes")), ("0", L("No"))]),
        ("VTOY_HELP_TXT_LANGUAGE", L("Help language (e.g. en_US)"), nil),
        ("VTOY_SECURE_BOOT_POLICY", L("Secure Boot policy"), [("0", L("Bypass for everything")), ("1", L("Follow the firmware's policy"))]),
    ]

    public init(root: [String: Any] = [:]) { self.root = root }

    public enum Problem: Error, LocalizedError, Equatable {
        case syntax(String)
        public var errorDescription: String? {
            switch self { case let .syntax(why): return String(format: L("The settings file isn't valid JSON: %@"), why) }
        }
    }

    public static func parse(_ data: Data) throws -> MultibootConfig {
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return MultibootConfig() }
        do {
            guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Problem.syntax(L("the top level must be { … }")) }
            return MultibootConfig(root: d)
        } catch let p as Problem { throw p } catch {
            throw Problem.syntax((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription)
        }
    }

    public static func load(volume: String) throws -> MultibootConfig {
        let url = URL(fileURLWithPath: volume).appendingPathComponent(relativePath)
        guard let data = try? Data(contentsOf: url) else { return MultibootConfig() }
        return try parse(data)
    }

    public var text: String {
        let d = (try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: d, as: UTF8.self)
    }

    /// Writes atomically; the first save of a session keeps the old file as `ventoy_backup_<time>.json`.
    public func save(volume: String, backup: Bool, now: Date = Date()) throws {
        try Self.fixFolderCase(volume: volume)
        let folder = URL(fileURLWithPath: volume).appendingPathComponent("ventoy")
        let existed = FileManager.default.fileExists(atPath: folder.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // macOS tags a new folder with extended attributes, which exFAT and FAT keep in a "._ventoy" file next to it
        // (walkthrough 31 Dec). Removing that file removes the attributes; the folder itself is untouched.
        if !existed { unlink(URL(fileURLWithPath: volume).appendingPathComponent("._ventoy").path) }
        let file = folder.appendingPathComponent("ventoy.json")
        if backup, FileManager.default.fileExists(atPath: file.path) {
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
            try? FileManager.default.copyItem(at: file, to: folder.appendingPathComponent("ventoy_backup_\(f.string(from: now)).json"))
        }
        try Data(text.utf8).write(to: file, options: .atomic)
        unlink(folder.appendingPathComponent("._ventoy.json").path)
    }

    /// The boot menu looks for "ventoy" in lower case: a "Ventoy" or "VENTOY" folder (exFAT keeps the case it
    /// was made with) is renamed. Returns the old name when it was renamed.
    @discardableResult
    public static func fixFolderCase(volume: String) throws -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: volume)) ?? []
        guard !names.contains("ventoy"), let wrong = names.first(where: { $0.lowercased() == "ventoy" }) else { return nil }
        let tmp = volume + "/.ventoy-rename-" + UUID().uuidString.prefix(8)
        try FileManager.default.moveItem(atPath: volume + "/" + wrong, toPath: tmp)
        try FileManager.default.moveItem(atPath: tmp, toPath: volume + "/ventoy")
        return wrong
    }

    // MARK: Typed access (each takes the firmware variant)

    public func control(_ fw: Firmware = .all) -> [String: String] {
        var out: [String: String] = [:]
        for item in root["control" + fw.rawValue] as? [[String: Any]] ?? [] {
            for (k, v) in item { out[k] = "\(v)" }
        }
        return out
    }

    /// Sets or removes (empty value) one global setting, keeping the others and their order.
    public mutating func setControl(_ key: String, _ value: String, _ fw: Firmware = .all) {
        var list = root["control" + fw.rawValue] as? [[String: Any]] ?? []
        if let i = list.firstIndex(where: { $0[key] != nil }) {
            if value.isEmpty { list.remove(at: i) } else { list[i] = [key: value] }
        } else if !value.isEmpty { list.append([key: value]) }
        set("control", fw, list.isEmpty ? nil : list)
    }

    public func object(_ plugin: String, _ fw: Firmware = .all) -> [String: Any] { root[plugin + fw.rawValue] as? [String: Any] ?? [:] }
    public func list(_ plugin: String, _ fw: Firmware = .all) -> [[String: Any]] { root[plugin + fw.rawValue] as? [[String: Any]] ?? [] }
    public func strings(_ plugin: String, _ fw: Firmware = .all) -> [String] { root[plugin + fw.rawValue] as? [String] ?? [] }

    public mutating func set(_ plugin: String, _ fw: Firmware, _ value: Any?) {
        let key = plugin + fw.rawValue
        if let value { root[key] = value } else { root.removeValue(forKey: key) }
    }

    /// Per-file pairs such as `menu_alias` ({image|dir, alias}) or `menu_tip`'s tips ({image|dir, tip}).
    public func pairs(_ plugin: String, value: String, _ fw: Firmware = .all, inside: String? = nil) -> [(path: String, value: String)] {
        let items = inside.map { (object(plugin, fw)[$0] as? [[String: Any]]) ?? [] } ?? list(plugin, fw)
        return items.compactMap { i in
            guard let p = (i["image"] ?? i["dir"] ?? i["file"] ?? i["parent"]) as? String else { return nil }
            return (p, (i[value] as? String) ?? "")
        }
    }

    public mutating func setPairs(_ plugin: String, value: String, _ pairs: [(path: String, value: String)], _ fw: Firmware = .all, inside: String? = nil) {
        let items: [[String: Any]] = pairs.filter { !$0.path.isEmpty }.map { p in
            [(p.path.hasSuffix("/") ? "dir" : (plugin == "password" ? "file" : "image")): p.path, value: p.value]
        }
        if let inside {
            var o = object(plugin, fw)
            if items.isEmpty { o.removeValue(forKey: inside) } else { o[inside] = items }
            set(plugin, fw, o.isEmpty ? nil : o)
        } else {
            set(plugin, fw, items.isEmpty ? nil : items)
        }
    }

    /// Whether a path in the settings exists on the drive (paths start with "/"; "*" wildcards can't be checked).
    public enum PathState: Equatable { case ok, missing, wildcard }
    public static func check(_ path: String, volume: String) -> PathState {
        if path.contains("*") { return .wildcard }
        return FileManager.default.fileExists(atPath: volume + (path.hasPrefix("/") ? path : "/" + path)) ? .ok : .missing
    }

    /// A password as Ventoy stores it: "txt#…" (plain) unless already "md5#…".
    public static func storedPassword(_ typed: String) -> String {
        typed.isEmpty || typed.hasPrefix("txt#") || typed.hasPrefix("md5#") ? typed : "txt#" + typed
    }

    /// A starting point for a new drive: hide macOS "._" files (Ventoy's own sample does the same).
    public static var sample: MultibootConfig {
        var c = MultibootConfig()
        c.setControl("VTOY_FILT_DOT_UNDERSCORE_FILE", "1")
        return c
    }
}
