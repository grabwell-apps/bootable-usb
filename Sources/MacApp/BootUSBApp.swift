import AppKit
import BootUSBCore
import SwiftUI
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // One copy at a time (B-P3.16): a second launch brings the first forward and quits.
        let mine = ProcessInfo.processInfo.processIdentifier
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: AppInfo.bundleID)
            .first(where: { $0.processIdentifier != mine }) {
            other.activate()
            exit(0)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Finder "Open With", files dropped on the Dock icon, `open -a` (B-P1.2). Ignored while writing.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: \.isFileURL) else { return }
        MainActor.assumeIsolated { AppState.model?.chooseImage(url) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A file path given on the command line at launch (option values such as -TestImagesFolder's are skipped).
        if let url = LaunchOptions.imageArgument(Array(CommandLine.arguments.dropFirst())) {
            DispatchQueue.main.async { MainActor.assumeIsolated { AppState.model?.chooseImage(url) } }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting while a drive is being written would leave it half written: ask first (B-P3.10).
        guard let model = AppState.model, model.busy else { return .terminateNow }
        let a = NSAlert()
        a.messageText = L("A drive is being written")
        a.informativeText = L("Quitting now leaves the drive unusable until it is written or formatted again.")
        a.addButton(withTitle: L("Keep Writing"))
        a.addButton(withTitle: L("Quit Anyway"))
        a.alertStyle = .warning
        return a.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

/// The one app model, reachable from the app delegate.
@MainActor enum AppState {
    static var model: AppModel?
}

struct BootUSBApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model: AppModel
    @StateObject private var updates = UpdateController()

    init() {
        let m = AppModel(system: SystemDiskSystem(), defaults: .standard, testFolder: LaunchOptions.testImagesFolder,
                         logFile: SessionLog.defaultFile)
        _model = StateObject(wrappedValue: m)
        AppState.model = m
    }

    var body: some Scene {
        Window(AppInfo.name, id: "main") {
            MainView()
                .environmentObject(model)
                .environmentObject(updates)
                .onAppear { model.rescan(); updates.start(model: model) }
        }
        .defaultSize(width: 900, height: 520)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(String(format: L("About %@"), AppInfo.name)) { AboutPanel.show() }
            }
            CommandGroup(after: .appInfo) {
                Button(L("Check for Updates…")) { updates.checkNow(model: model, userAsked: true) }
            }
            CommandGroup(replacing: .newItem) {
                Button(L("Choose Image…")) { ImagePicker.choose(model) }.keyboardShortcut("o").disabled(model.busy)
                Button(L("Open from Web Address…")) { model.showingWebSheet = true }
                Button(L("macOS Installers…")) { model.showingMacInstallers = true }
                    .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(model.busy)
                Button(L("Image Checksums…")) { model.showingChecksums = true }
                    .keyboardShortcut("k", modifiers: [.command, .option]).disabled(model.imageURL == nil)
            }
            CommandMenu(L("Tools")) {
                ForEach(DriveTool.allCases) { t in
                    Button(t.title + "…") { model.openDriveTools(t) }.disabled(model.busy)
                }
                Divider()
                Button(L("Multi-Boot Drive…")) { model.openMultiboot() }
                    .keyboardShortcut("m", modifiers: [.command, .shift]).disabled(model.busy)
            }
            CommandGroup(after: .sidebar) {
                Button(L("Refresh Drive List")) { model.rescan() }.keyboardShortcut("r")
            }
            CommandGroup(replacing: .help) {
                HelpCommands()
            }
        }

        Window(L("Log"), id: "log") {
            LogView().environmentObject(model)
        }
        .defaultSize(width: 640, height: 360)
        .keyboardShortcut("l", modifiers: [.command, .shift])

        Window(L("Help"), id: "help") {
            HelpView()
        }
        .defaultSize(width: 680, height: 480)

        Settings {
            SettingsView().environmentObject(model).environmentObject(updates)
        }
    }
}

struct HelpCommands: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(String(format: L("%@ Help"), AppInfo.name)) { openWindow(id: "help") }
        Button(L("Show Log")) { openWindow(id: "log") }
        Menu(L("Download Pages")) {
            ForEach(WebImage.downloadPages, id: \.0) { page in
                Button(page.0) { if let u = URL(string: page.1) { NSWorkspace.shared.open(u) } }
            }
        }
        Divider()
        if let home = AppInfo.homeURL { Button(L("Website")) { NSWorkspace.shared.open(home) } }
        if let src = AppInfo.sourceURL {
            Button(L("Report a Problem…")) { NSWorkspace.shared.open(src.appendingPathComponent("issues")) }
        }
    }
}

enum AboutPanel {
    static func show() {
        let credits = NSAttributedString(
            string: L("Makes bootable USB drives from Windows, Linux and macOS installers.\nOpen source, MIT licence. Third-party notices: THIRD-PARTY-NOTICES.md in the source repository."),
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: AppInfo.name, .credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum ImagePicker {
    static let extensions = ["iso", "img", "raw", "bin", "dmg", "wic", "gz", "xz", "bz2", "zst", "zip", "dsk", "cdr", "hddimg", "sdcard", "vhd", "vhdx"]

    @MainActor static func choose(_ model: AppModel) {
        guard !model.busy else { return }
        let p = NSOpenPanel()
        p.title = L("Choose an Image")
        p.message = L("Choose an ISO or disk image, or a macOS installer.")
        // Image types only (B-P1.1); any file can still be dropped on the window and is checked by its contents.
        p.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) } + [.applicationBundle]
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        if p.runModal() == .OK, let url = p.url { model.chooseImage(url) }
    }
}

enum ExtraFilesPicker {
    @MainActor static func choose(_ model: AppModel) {
        guard !model.busy else { return }
        let p = NSOpenPanel()
        p.title = L("Add Extra Files")
        p.message = L("Choose a zip whose files are copied onto the drive after the ISO's files.")
        p.allowedContentTypes = [.zip]
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        if p.runModal() == .OK, let url = p.url { model.extraFilesZip = url }
    }
}
