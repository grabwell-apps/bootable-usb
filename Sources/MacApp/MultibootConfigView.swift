import BootUSBCore
import SwiftUI

/// The boot menu settings of a multi-boot drive (B-P7.17–B-P7.30): a native editor for `/ventoy/ventoy.json` on
/// the data partition. Keys it doesn't show are kept; Save writes atomically and backs up the old file once.
struct MultibootConfigView: View {
    @EnvironmentObject var model: AppModel
    @State private var config = MultibootConfig()
    @State private var loadedFrom: String?
    @State private var loadError: String?
    @State private var dirty = false
    @State private var backedUp = false
    @State private var section: Section
    init(section: Section = .settings) { _section = State(initialValue: section) }
    @State private var firmware = MultibootConfig.Firmware.all
    @State private var raw = ""
    @State private var rawError: String?
    @State private var saved: String?

    enum Section: String, CaseIterable, Identifiable {
        case settings, theme, names, tips, list, passwords, autoInstall, injection, raw
        var id: String { rawValue }
        var label: String {
            switch self {
            case .settings: return L("Menu settings")
            case .theme: return L("Theme")
            case .names: return L("Display names")
            case .tips: return L("Tips")
            case .list: return L("Image list")
            case .passwords: return L("Passwords")
            case .autoInstall: return L("Unattended install")
            case .injection: return L("File injection")
            case .raw: return L("JSON")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.mbDrive == nil {
                Text(L("This drive isn't a multi-boot drive yet.")).foregroundStyle(.secondary).padding(20)
            } else if model.mbDataVolume == nil {
                NotMountedNote().padding(20)
            } else if let loadError {
                VStack(alignment: .leading, spacing: 8) {
                    Label(loadError, systemImage: "xmark.octagon").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Text(L("Fix it in the JSON view below, or start from empty settings.")).font(.caption)
                    Button(L("Start from Empty Settings")) { config = .sample; self.loadError = nil; dirty = true; raw = config.text }
                }
                .padding(20)
                rawEditor.padding(.horizontal, 20)
            } else {
                HStack {
                    Picker(L("Section:"), selection: $section) { ForEach(Section.allCases) { Text($0.label).tag($0) } }.fixedSize()
                    if section != .raw {
                        Picker(L("Applies to:"), selection: $firmware) { ForEach(MultibootConfig.Firmware.allCases) { Text($0.label).tag($0) } }
                            .fixedSize()
                            .help(L("Settings can differ per start mode: a variant overrides \"All start modes\" on those PCs."))
                    }
                }
                .padding([.horizontal, .top], 20).padding(.bottom, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) { sectionView }
                        .padding(.horizontal, 20).padding(.bottom, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if model.mbDataVolume != nil, model.mbDrive != nil {
                Divider()
                HStack {
                    if let saved { Text(saved).font(.caption).foregroundStyle(.secondary) }
                    if let rawError, section == .raw { Text(rawError).font(.caption).foregroundStyle(.red).lineLimit(2) }
                    Spacer()
                    Button(L("Revert")) { load() }.disabled(!dirty)
                    Button(L("Save to Drive")) { save() }.disabled(!dirty || (section == .raw && rawError != nil) || model.busy)
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
            }
        }
        .onAppear { load() }
        .onChange(of: model.mbDataVolume) { _, _ in load() }
        .onChange(of: section) { old, new in
            if new == .raw { raw = config.text; rawError = nil }
            if old == .raw { applyRaw() }
        }
    }

    // MARK: Load and save

    func load() {
        saved = nil; dirty = false; rawError = nil
        guard let v = model.mbDataVolume else { return }
        if loadedFrom != v { backedUp = false }
        loadedFrom = v
        do { config = try MultibootConfig.load(volume: v); loadError = nil } catch {
            loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            raw = (try? String(contentsOfFile: v + "/" + MultibootConfig.relativePath, encoding: .utf8)) ?? ""
        }
        raw = loadError == nil ? config.text : raw
    }

    func applyRaw() {
        do { config = try MultibootConfig.parse(Data(raw.utf8)); rawError = nil; loadError = nil } catch {
            rawError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func save() {
        guard let v = model.mbDataVolume else { return }
        if section == .raw || loadError != nil { applyRaw(); if rawError != nil { return } }
        do {
            try config.save(volume: v, backup: !backedUp)
            backedUp = true
            dirty = false
            saved = L("Saved to /ventoy/ventoy.json.")
            model.log.add(.success, L("Saved the boot menu settings to the drive."))
        } catch {
            saved = String(format: L("Couldn't save: %@"), error.localizedDescription)
        }
    }

    func edit(_ f: (inout MultibootConfig) -> Void) { f(&config); dirty = true; saved = nil }

    // MARK: Sections

    @ViewBuilder var sectionView: some View {
        switch section {
        case .settings: settingsSection
        case .theme: themeSection
        case .names:
            PairsEditor(title: L("Names shown in the menu instead of file names"), valueLabel: L("Shown as"),
                        pairs: config.pairs("menu_alias", value: "alias", firmware), volume: model.mbDataVolume) { p in
                edit { $0.setPairs("menu_alias", value: "alias", p, firmware) }
            }
        case .tips:
            PairsEditor(title: L("One-line tips shown when an image is highlighted"), valueLabel: L("Tip"),
                        pairs: config.pairs("menu_tip", value: "tip", firmware, inside: "tips"), volume: model.mbDataVolume) { p in
                edit { $0.setPairs("menu_tip", value: "tip", p, firmware, inside: "tips") }
            }
        case .list: listSection
        case .passwords: passwordSection
        case .autoInstall:
            PairsEditor(title: L("Answer file used for an image (Windows unattend.xml, kickstart, preseed, autoyast, cloud-init)"),
                        valueLabel: L("Answer file on the drive"), checkValues: true,
                        pairs: config.list("auto_install", firmware).compactMap { i in
                            guard let p = (i["image"] ?? i["parent"]) as? String else { return nil }
                            return (p, (i["template"] as? [String])?.first ?? (i["template"] as? String) ?? "")
                        }, volume: model.mbDataVolume) { p in
                edit { c in
                    let old = c.list("auto_install", firmware)
                    let items: [[String: Any]] = p.filter { !$0.path.isEmpty }.map { pair in
                        var item = old.first { (($0["image"] ?? $0["parent"]) as? String) == pair.path } ?? [:]
                        item.removeValue(forKey: "image"); item.removeValue(forKey: "parent")
                        item[pair.path.hasSuffix("/") ? "parent" : "image"] = pair.path
                        var t = (item["template"] as? [String]) ?? []
                        if t.isEmpty { t = [pair.value] } else { t[0] = pair.value }
                        item["template"] = t.filter { !$0.isEmpty }
                        return item
                    }
                    c.set("auto_install", firmware, items.isEmpty ? nil : items)
                }
            }
            Text(L("More answer files per image, the pick menu and its timeout can be set in the JSON view (keys template, autosel, timeout)."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .injection:
            PairsEditor(title: L("Archive of extra files added to an image as it starts (WinPE or Linux initramfs)"),
                        valueLabel: L("Archive on the drive"), checkValues: true,
                        pairs: config.pairs("injection", value: "archive", firmware), volume: model.mbDataVolume) { p in
                edit { c in
                    let items: [[String: Any]] = p.filter { !$0.path.isEmpty }.map {
                        [($0.path.hasSuffix("/") ? "parent" : "image"): $0.path, "archive": $0.value]
                    }
                    c.set("injection", firmware, items.isEmpty ? nil : items)
                }
            }
        case .raw: rawEditor
        }
    }

    @ViewBuilder var settingsSection: some View {
        let values = config.control(firmware)
        ForEach(MultibootConfig.controlKeys, id: \.key) { k in
            HStack {
                Text(k.label).frame(width: 260, alignment: .leading)
                if let choices = k.choices {
                    Picker(k.label, selection: Binding(get: { values[k.key] ?? "" }, set: { v in edit { $0.setControl(k.key, v, firmware) } })) {
                        Text(L("Default")).tag("")
                        ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .labelsHidden().fixedSize()
                } else {
                    TextField(L("Default"), text: Binding(get: { values[k.key] ?? "" }, set: { v in edit { $0.setControl(k.key, v, firmware) } }))
                        .frame(maxWidth: 220)
                }
            }
            .help(k.key)
        }
        Text(L("Left on Default, a setting isn't written and the boot menu uses its own default."))
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder var themeSection: some View {
        let theme = config.object("theme", firmware)
        let fields: [(String, String)] = [("file", L("Theme file (e.g. /ventoy/theme/blur/theme.txt)")), ("gfxmode", L("Resolution (e.g. 1920x1080)")),
                                          ("ventoy_left", L("Version text left (e.g. 5%)")), ("ventoy_top", L("Version text top (e.g. 95%)")),
                                          ("ventoy_color", L("Version text colour (e.g. #0000ff)")), ("serial_param", L("Serial settings"))]
        ForEach(fields, id: \.0) { f in
            HStack {
                Text(f.1).frame(width: 300, alignment: .leading)
                TextField(L("Default"), text: Binding(get: { (theme[f.0] as? String) ?? "" }, set: { v in setTheme(f.0, v) })).frame(maxWidth: 220)
                if f.0 == "file", let path = theme["file"] as? String, !path.isEmpty, let vol = model.mbDataVolume {
                    PathBadge(state: MultibootConfig.check(path, volume: vol))
                }
            }
        }
        HStack {
            Text(L("Display")).frame(width: 300, alignment: .leading)
            Picker("", selection: Binding(get: { (theme["display_mode"] as? String) ?? "" }, set: { setTheme("display_mode", $0) })) {
                Text(L("Default")).tag("")
                Text(L("Graphics")).tag("GUI")
                Text(L("Text")).tag("CLI")
                Text(L("Serial")).tag("serial")
                Text(L("Serial and screen")).tag("serial_console")
            }
            .labelsHidden().fixedSize()
        }
        Text(L("Put the theme folder on the drive first (inside /ventoy is usual). Fonts and a list of themes to pick at random can be set in the JSON view."))
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    func setTheme(_ key: String, _ value: String) {
        edit { c in
            var t = c.object("theme", firmware)
            if value.isEmpty { t.removeValue(forKey: key) } else { t[key] = value }
            c.set("theme", firmware, t.isEmpty ? nil : t)
        }
    }

    @ViewBuilder var listSection: some View {
        let white = config.strings("image_list", firmware), black = config.strings("image_blacklist", firmware)
        let isBlack = white.isEmpty && !black.isEmpty
        Picker(L("Mode:"), selection: Binding(get: { isBlack ? 1 : 0 }, set: { m in
            edit { c in
                let items = isBlack ? black : white
                c.set("image_list", firmware, m == 0 && !items.isEmpty ? items : nil)
                c.set("image_blacklist", firmware, m == 1 && !items.isEmpty ? items : nil)
            }
        })) {
            Text(L("Show only these, in this order")).tag(0)
            Text(L("Hide these")).tag(1)
        }
        .pickerStyle(.radioGroup)
        PathListEditor(paths: isBlack ? black : white, volume: model.mbDataVolume) { list in
            edit { $0.set(isBlack ? "image_blacklist" : "image_list", firmware, list.isEmpty ? nil : list) }
        }
        Text(L("With \"Show only these\", the menu doesn't search the drive at all."))
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder var passwordSection: some View {
        let pw = config.object("password", firmware)
        let kinds: [(String, String)] = [("bootpwd", L("To open the menu")), ("isopwd", L("For every ISO")), ("wimpwd", L("For every WIM")),
                                         ("imgpwd", L("For every IMG")), ("vhdpwd", L("For every VHD")), ("efipwd", L("For every EFI file")),
                                         ("vtoypwd", L("For every .vtoy file"))]
        Text(L("Simple protection only: the passwords are stored in plain text on the drive unless you enter an \"md5#\" value.")).font(.caption).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        ForEach(kinds, id: \.0) { k in
            HStack {
                Text(k.1).frame(width: 200, alignment: .leading)
                TextField(L("None"), text: Binding(get: { Self.plain((pw[k.0] as? String) ?? "") }, set: { v in setPassword(k.0, v) })).frame(maxWidth: 220)
            }
        }
        PairsEditor(title: L("Per file or folder"), valueLabel: L("Password"),
                    pairs: ((pw["menupwd"] as? [[String: Any]]) ?? []).compactMap { i in
                        guard let p = (i["file"] ?? i["parent"]) as? String else { return nil }
                        return (p, Self.plain((i["pwd"] as? String) ?? ""))
                    }, volume: model.mbDataVolume) { pairs in
            edit { c in
                var o = c.object("password", firmware)
                let items: [[String: Any]] = pairs.filter { !$0.path.isEmpty }.map {
                    [($0.path.hasSuffix("/") ? "parent" : "file"): $0.path, "pwd": MultibootConfig.storedPassword($0.value)]
                }
                if items.isEmpty { o.removeValue(forKey: "menupwd") } else { o["menupwd"] = items }
                c.set("password", firmware, o.isEmpty ? nil : o)
            }
        }
    }

    static func plain(_ stored: String) -> String { stored.hasPrefix("txt#") ? String(stored.dropFirst(4)) : stored }

    func setPassword(_ key: String, _ value: String) {
        edit { c in
            var o = c.object("password", firmware)
            if value.isEmpty { o.removeValue(forKey: key) } else { o[key] = MultibootConfig.storedPassword(value) }
            c.set("password", firmware, o.isEmpty ? nil : o)
        }
    }

    @ViewBuilder var rawEditor: some View {
        Text(L("The whole file. Keys the other sections don't show are kept as they are.")).font(.caption).foregroundStyle(.secondary)
        TextEditor(text: Binding(get: { raw }, set: { raw = $0; dirty = true; saved = nil
            do { _ = try MultibootConfig.parse(Data($0.utf8)); rawError = nil } catch { rawError = (error as? LocalizedError)?.errorDescription } }))
            .font(.system(.body, design: .monospaced)).frame(minHeight: 260)
            .border(Color.secondary.opacity(0.3))
    }
}

struct PathBadge: View {
    let state: MultibootConfig.PathState
    var body: some View {
        switch state {
        case .ok: Image(systemName: "checkmark.circle").foregroundStyle(.green).help(L("Found on the drive"))
        case .missing: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(L("Not found on the drive"))
        case .wildcard: Image(systemName: "asterisk.circle").foregroundStyle(.secondary).help(L("Wildcard: matched at startup"))
        }
    }
}

/// Rows of path → value with add, remove and a check that the path exists on the drive.
struct PairsEditor: View {
    let title: String
    let valueLabel: String
    var checkValues = false
    let pairs: [(path: String, value: String)]
    let volume: String?
    let changed: ([(path: String, value: String)]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            let dupes = Set(Dictionary(grouping: pairs.map(\.path), by: { $0 }).filter { $0.value.count > 1 && !$0.key.isEmpty }.keys)
            ForEach(Array(pairs.enumerated()), id: \.offset) { i, p in
                HStack {
                    TextField(L("/path/on/drive.iso or /folder/"), text: Binding(get: { p.path }, set: { v in var a = pairs; a[i].path = v; changed(a) }))
                    if let volume, !p.path.isEmpty { PathBadge(state: MultibootConfig.check(p.path, volume: volume)) }
                    TextField(valueLabel, text: Binding(get: { p.value }, set: { v in var a = pairs; a[i].value = v; changed(a) }))
                    if checkValues, let volume, !p.value.isEmpty { PathBadge(state: MultibootConfig.check(p.value, volume: volume)) }
                    Button { var a = pairs; a.remove(at: i); changed(a) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                }
                if dupes.contains(p.path) { Text(L("This path is listed twice: only the first one counts.")).font(.caption).foregroundStyle(.orange) }
            }
            Button { changed(pairs + [("", "")]) } label: { Label(L("Add"), systemImage: "plus") }
            Text(L("Paths start at the drive's top (/). A path ending in / means a whole folder; * matches any characters."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct PathListEditor: View {
    let paths: [String]
    let volume: String?
    let changed: ([String]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(paths.enumerated()), id: \.offset) { i, p in
                HStack {
                    TextField(L("/path/on/drive.iso"), text: Binding(get: { p }, set: { v in var a = paths; a[i] = v; changed(a.filter { !$0.isEmpty || $0 == v }) }))
                    if let volume, !p.isEmpty { PathBadge(state: MultibootConfig.check(p, volume: volume)) }
                    Button { var a = paths; a.swapAt(i, max(0, i - 1)); changed(a) } label: { Image(systemName: "arrow.up") }
                        .buttonStyle(.borderless).disabled(i == 0)
                    Button { var a = paths; a.remove(at: i); changed(a) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                }
            }
            Button { changed(paths + [""]) } label: { Label(L("Add"), systemImage: "plus") }
        }
    }
}
