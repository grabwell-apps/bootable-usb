import AppKit
import BootUSBCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updates: UpdateController

    var body: some View {
        TabView {
            Form {
                Picker(L("Sizes in"), selection: $model.settings.sizeUnits) {
                    Text(L("GB (as drive makers count)")).tag(SizeUnits.decimal)
                    Text(L("GiB (binary)")).tag(SizeUnits.binary)
                }
                Toggle(L("Play a sound when done"), isOn: $model.settings.playSoundWhenDone)
                Toggle(L("Show a notification when done"), isOn: $model.settings.notifyWhenDone)
                Toggle(L("Eject drives when done"), isOn: $model.settings.ejectWhenDone)
                Toggle(L("Show advanced options"), isOn: $model.settings.showAdvanced)
                Divider()
                Button(L("Reset All Settings…")) { resetAll() }
            }
            .padding(20)
            .tabItem { Label(L("General"), systemImage: "gearshape") }

            Form {
                Toggle(L("Show external hard drives and drives over 128 GB"), isOn: $model.settings.showExternalHardDrives)
                Text(L("Internal disks and the disks your Mac needs are never listed, whatever this setting says."))
                    .font(.caption).foregroundStyle(.secondary)
                Section(L("Drives you chose never to list")) {
                    if model.settings.hiddenDriveKeys.isEmpty {
                        Text(L("None")).foregroundStyle(.secondary)
                    } else {
                        List {
                            ForEach(model.settings.hiddenDriveKeys, id: \.self) { key in
                                HStack {
                                    Text(key.split(separator: "|").first.map(String.init) ?? key)
                                    Spacer()
                                    Button(L("List Again")) { model.settings.hiddenDriveKeys.removeAll { $0 == key } }
                                }
                            }
                        }
                        .frame(minHeight: 80, maxHeight: 160)
                    }
                }
            }
            .padding(20)
            .tabItem { Label(L("Drives"), systemImage: "externaldrive") }

            Form {
                Toggle(L("Check for updates"), isOn: Binding(
                    get: { model.settings.updateChecksAllowed ?? false },
                    set: { model.settings.updateChecksAllowed = $0 }))
                Picker(L("How often"), selection: $model.settings.updateInterval) {
                    Text(L("Daily")).tag(UpdateInterval.daily)
                    Text(L("Weekly")).tag(UpdateInterval.weekly)
                    Text(L("Monthly")).tag(UpdateInterval.monthly)
                    Text(L("Never")).tag(UpdateInterval.never)
                }
                .disabled(model.settings.updateChecksAllowed != true)
                Toggle(L("Include beta versions"), isOn: $model.settings.includeBetas)
                    .disabled(model.settings.updateChecksAllowed != true)
                HStack {
                    Button(L("Check Now")) { updates.checkNow(model: model, userAsked: true) }
                    if let s = updates.status { Text(s).font(.caption).foregroundStyle(.secondary) }
                }
                Text(L("Checks ask GitHub for the latest release. Nothing about you or your drives is sent."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
            .tabItem { Label(L("Updates"), systemImage: "arrow.triangle.2.circlepath") }
        }
        .frame(width: 480, height: 300)
    }

    func resetAll() {
        let a = NSAlert()
        a.messageText = L("Reset all settings?")
        a.informativeText = L("Every option goes back to its default, and hidden drives are listed again.")
        a.addButton(withTitle: L("Reset"))
        a.addButton(withTitle: L("Cancel"))
        if a.runModal() == .alertFirstButtonReturn {
            model.store.reset()
            model.settings = AppSettings()
            model.log.add(.info, L("Settings reset"))
        }
    }
}

struct LogView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            List(model.logEntries) { e in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(e.time, style: .time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Image(systemName: icon(e.kind)).foregroundStyle(color(e.kind)).frame(width: 14)
                    Text(e.text).textSelection(.enabled)
                }
            }
            HStack {
                Button(L("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.log.text, forType: .string)
                }
                Button(L("Save…")) { save() }
                Spacer()
                Button(L("Clear")) { model.log.clear(); model.objectWillChange.send() }
            }
            .padding(8)
        }
        .frame(minWidth: 420, minHeight: 200)
    }

    func icon(_ k: LogEntry.Kind) -> String {
        switch k {
        case .info: return "info.circle"
        case .start: return "play.circle"
        case .success: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .failure: return "xmark.octagon"
        case .skipped: return "forward.circle"
        }
    }

    func color(_ k: LogEntry.Kind) -> Color {
        switch k {
        case .success: return .green
        case .warning: return .orange
        case .failure: return .red
        default: return .secondary
        }
    }

    func save() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "\(AppInfo.name) log.txt"
        if p.runModal() == .OK, let url = p.url { try? model.log.text.write(to: url, atomically: true, encoding: .utf8) }
    }
}

/// Help topics (B-P12.20). Written in our own words.
struct HelpView: View {
    struct Topic: Identifiable { let id: String; let title: String; let body: String }
    static let topics: [Topic] = [
        Topic(id: "start", title: L("Making a bootable drive"), body: L("1. Choose an image: a Windows or Linux ISO, a disk image, or a macOS installer.\n2. Choose the USB drive. Only external drives are listed; internal disks and the disks your Mac needs are never offered.\n3. Click Write and confirm. Everything on the drive is erased.\nThe app checks what the image is and writes it the right way: Windows installers are copied file by file, Linux images are written as they are.")),
        Topic(id: "drives", title: L("Why isn't my drive listed?"), body: L("External hard drives, SSDs and drives over 128 GB are hidden so a backup drive isn't erased by mistake: tick \"Show external hard drives\" under the list. Drives you chose never to list come back in Settings › Drives. Internal disks, the startup disk, the disk with your home folder and the disk holding the image can never be used.")),
        Topic(id: "boot", title: L("My PC doesn't start from the drive"), body: L("Open the PC's boot menu (often F12, F11, F8 or Esc right after switching on) and pick the USB drive. If it isn't there, the PC may be set to UEFI only or legacy only: drives made by this app start in UEFI mode. If the PC says Secure Boot blocked the drive, the image's boot loader isn't trusted by that PC: try a newer image, or switch Secure Boot off in the PC's settings.")),
        Topic(id: "mac", title: L("Starting a Mac from a macOS installer drive"), body: L("Apple silicon: shut down, then press and hold the power button until the startup options appear, and choose the installer. Intel: restart and hold the Option key.")),
        Topic(id: "unusable", title: L("Making a drive usable again"), body: L("After a Linux image a drive may look empty or show odd partitions in Finder. That is normal. To use it for files again, format it with this app's drive tools or with Disk Utility (choose View › Show All Devices, select the drive, Erase).")),
        Topic(id: "first", title: L("Opening the app the first time"), body: L("The app isn't notarised by Apple, so macOS asks before the first start. Open System Settings › Privacy & Security and click Open Anyway next to the app's name.")),
    ]
    @State private var selection: String? = "start"

    var body: some View {
        NavigationSplitView {
            List(Self.topics, selection: $selection) { Text($0.title).tag($0.id) }
                .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            ScrollView {
                if let t = Self.topics.first(where: { $0.id == selection }) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(t.title).font(.title2.weight(.semibold))
                        Text(t.body).textSelection(.enabled)
                    }
                    .padding(20).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 320)
    }
}

/// Update checks: the first-run question, scheduled checks and Check Now (B-P12.3–12.5, B-P13.7).
@MainActor
final class UpdateController: ObservableObject {
    @Published var status: String?
    private var started = false
    static let lastCheckKey = "state.lastUpdateCheck"

    func start(model: AppModel) {
        guard !started else { return }
        started = true
        if model.settings.updateChecksAllowed == nil && !model.testMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.askFirstTime(model) }
        }
        // The first scheduled check waits 15 s after launch, then once an hour we look whether one is due.
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in self.checkIfDue(model) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { self.checkIfDue(model) }
    }

    func askFirstTime(_ model: AppModel) {
        let a = NSAlert()
        a.messageText = String(format: L("Should %@ check for updates?"), AppInfo.name)
        a.informativeText = L("It asks GitHub once a week whether a new version is out. Nothing about you or your drives is sent. You can change this in Settings.")
        a.addButton(withTitle: L("Check Automatically"))
        a.addButton(withTitle: L("Don't Check"))
        model.settings.updateChecksAllowed = a.runModal() == .alertFirstButtonReturn
    }

    func checkIfDue(_ model: AppModel) {
        guard model.settings.updateChecksAllowed == true, !model.busy, !model.testMode else { return }
        let last = model.store.defaults.object(forKey: Self.lastCheckKey) as? Date
        if Updates.isDue(interval: model.settings.updateInterval, lastCheck: last) { checkNow(model: model, userAsked: false) }
    }

    func checkNow(model: AppModel, userAsked: Bool) {
        guard let feed = AppInfo.updateFeedURL else { status = L("Update checks are off in this build."); return }
        status = L("Checking…")
        let betas = model.settings.includeBetas
        Task {
            do {
                let data = try await Updates.fetch(feed)
                model.store.defaults.set(Date(), forKey: Self.lastCheckKey)
                if let r = Updates.latest(fromGitHubJSON: data, includeBetas: betas), Updates.isNewer(r.version, than: AppInfo.version) {
                    status = String(format: L("Version %@ is available."), r.version)
                    model.log.add(.info, status!)
                    offer(r)
                } else {
                    status = L("You have the latest version.")
                    if userAsked { model.log.add(.info, status!) }
                }
            } catch {
                status = L("Couldn't reach GitHub. Try again later.")
                if userAsked { model.log.add(.warning, status!) }
            }
        }
    }

    func offer(_ r: ReleaseInfo) {
        let a = NSAlert()
        a.messageText = String(format: L("%@ %@ is available"), AppInfo.name, r.version)
        a.informativeText = String(format: L("You have version %@.\n\n%@"), AppInfo.version, String(r.notes.prefix(800)))
        a.addButton(withTitle: L("Download"))
        a.addButton(withTitle: L("Later"))
        if a.runModal() == .alertFirstButtonReturn, let url = r.downloadURL ?? r.pageURL { NSWorkspace.shared.open(url) }
    }
}
