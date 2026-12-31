import AppKit
import BootUSBCore
import SwiftUI

/// What the image panel shows for a macOS installer app (B-P8.2, B-P8.3).
struct MacInstallerSummary: View {
    @EnvironmentObject var model: AppModel
    let info: MacInstallerInfo
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(info.version.map { String(format: L("%@ (version %@)"), info.systemName, $0) } ?? info.systemName)
            Text(String(format: L("Needs a drive of at least %@. Apple's createinstallmedia makes the drive; it starts Macs that can run this macOS."),
                        model.size(info.requiredBytes)))
        }
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Find a macOS installer on this Mac, or download a full installer with Apple's software update tool (B-P8.2,
/// B-P8.6, B-P8.7). Nothing goes online until the user asks for the list.
struct MacInstallersSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var installed: [MacInstallerInfo]?
    @State private var available: [DownloadableInstaller]?
    @State private var listing = false
    @State private var downloading: String?
    @State private var status: String?
    @State private var process: Process?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("macOS Installers")).font(.headline)
            GroupBox(L("On this Mac")) {
                VStack(alignment: .leading, spacing: 6) {
                    if let installed {
                        if installed.isEmpty { Text(L("No macOS installer in Applications.")).foregroundStyle(.secondary).font(.callout) }
                        ForEach(installed, id: \.path) { i in
                            HStack {
                                Image(systemName: "applelogo")
                                VStack(alignment: .leading) {
                                    Text(i.name)
                                    Text(model.size(i.appBytes)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(L("Use")) { model.chooseImage(URL(fileURLWithPath: i.path)); dismiss() }.disabled(model.busy)
                            }
                        }
                    } else { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox(L("Download from Apple")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Full installers this Mac can download, with Apple's software update tool. They are saved in Applications (about 13–16 GB each)."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let available {
                        if available.isEmpty { Text(L("Apple offered no full installers for this Mac.")).font(.callout).foregroundStyle(.secondary) }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(available, id: \.build) { a in
                                    HStack {
                                        Text("\(a.title) \(a.version)")
                                        if let s = a.sizeBytes { Text(model.size(s)).font(.caption).foregroundStyle(.secondary) }
                                        Spacer()
                                        Button(L("Download")) { download(a) }.disabled(downloading != nil)
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: 160)
                    } else {
                        Button(listing ? L("Asking Apple…") : L("Show Available Versions")) { list() }.disabled(listing)
                    }
                    if let status { Text(status).font(.caption).fixedSize(horizontal: false, vertical: true) }
                    Button(L("Other versions on Apple's website")) { NSWorkspace.shared.open(MacInstaller.downloadPage) }
                        .buttonStyle(.link).font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            HStack {
                Spacer()
                if downloading != nil { Button(L("Stop Download")) { process?.terminate() } }
                Button(L("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 380)
        .onAppear { refreshInstalled() }
    }

    func refreshInstalled() {
        Task.detached { let found = MacInstaller.findInstallers(); await MainActor.run { installed = found } }
    }

    func list() {
        listing = true
        status = nil
        Task.detached {
            let r = try? SystemDiskSystem.run("/usr/sbin/softwareupdate", ["--list-full-installers"])
            let text = r.map { String(decoding: $0.stdout, as: UTF8.self) } ?? ""
            await MainActor.run {
                listing = false
                available = InstallerCatalog.parse(text)
                if r == nil || r?.status != 0 { status = L("Apple's software update tool couldn't list installers. Check the internet connection.") }
            }
        }
    }

    func download(_ a: DownloadableInstaller) {
        downloading = a.version
        status = String(format: L("Downloading %@ %@…"), a.title, a.version)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/softwareupdate")
        p.arguments = ["--fetch-full-installer", "--full-installer-version", a.version]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            if let pct = text.split(whereSeparator: { !$0.isNumber && $0 != "." && $0 != "%" }).last(where: { $0.hasSuffix("%") }) {
                DispatchQueue.main.async { status = String(format: L("Downloading %@ %@: %@"), a.title, a.version, String(pct)) }
            }
        }
        p.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                downloading = nil
                process = nil
                status = proc.terminationStatus == 0 ? L("Downloaded. The installer is in Applications.")
                    : L("The download stopped. macOS may need an administrator account to save installers in Applications.")
                refreshInstalled()
            }
        }
        do { try p.run(); process = p } catch { downloading = nil; status = error.localizedDescription }
    }
}
