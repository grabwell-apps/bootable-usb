import AppKit
import BootUSBCore
import SwiftUI
import UniformTypeIdentifiers

/// Multi-boot drives (M8): install, update and reformat; the images on the drive; its boot menu settings.
/// Every part scrolls when the window is too small for it (layout rule).
struct MultibootSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Int
    init(tab: Int = 0) { _tab = State(initialValue: tab) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Multi-Boot Drive")).font(.title2.weight(.semibold))
                HStack(alignment: .top) {
                    Image(systemName: model.mbDrive != nil ? "square.stack.3d.up.fill" : "externaldrive")
                    VStack(alignment: .leading, spacing: 2) {
                        if let d = model.mbTarget {
                            Text("\(d.info.displayName) — \(model.size(d.info.size)) (\(d.info.bsdName))").font(.headline)
                        }
                        Text(model.mbStatus).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(L("Look Again")) { model.inspectMultiboot() }.disabled(model.mbTarget == nil || model.mbInspecting || model.busy)
                        .help(L("Read the drive's multi-boot version and settings again."))
                }
                Picker("", selection: $tab) {
                    Text(L("Install or Update")).tag(0)
                    Text(L("Images")).tag(1)
                    Text(L("Boot Menu Settings")).tag(2)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            .padding([.top, .horizontal], 20).padding(.bottom, 10)
            Divider()
            Group {
                switch tab {
                case 1: MultibootLibraryView()
                case 2: MultibootConfigView()
                default: MultibootInstallView(close: { dismiss() })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                Spacer()
                Button(L("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 420, idealHeight: 680)
        .onChange(of: model.selected) { _, _ in model.inspectMultiboot() }
    }
}

struct MultibootInstallView: View {
    @EnvironmentObject var model: AppModel
    let close: () -> Void
    @State private var showBIOSHelp = false

    var body: some View {
        VStack(spacing: 0) {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("Holds many ISO, WIM, IMG, VHD and EFI files at once: copy them onto the drive like any other file, and pick one from a menu when the computer starts."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                releaseSection
                Divider()
                optionsSection
                Divider()
                helpSection
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
            Divider()
            actions
        }
    }

    @ViewBuilder var releaseSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Boot loader release")).font(.headline)
            if let r = model.mbRelease {
                Label(String(format: L("Ventoy %@, checked and ready"), r.version), systemImage: "checkmark.seal").foregroundStyle(.green)
                Text(String(format: L("Zip SHA-256: %@"), r.zipSHA256)).font(.caption.monospaced()).textSelection(.enabled)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            } else {
                Text(L("Not downloaded yet. Nothing is downloaded until you click Download.")).foregroundStyle(.secondary)
            }
            if let f = model.mbFetching {
                HStack { ProgressView().controlSize(.small); Text(f).font(.caption) }
            }
            if let e = model.mbFetchError {
                Label(e, systemImage: "xmark.octagon").foregroundStyle(.red).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(model.mbRelease == nil ? L("Download Latest") : L("Check for a Newer Version")) { model.downloadLatestRelease() }
                    .disabled(model.mbFetching != nil)
                Button(L("Use Downloaded Zip…")) { chooseZip() }.disabled(model.mbFetching != nil)
            }
            Text(L("Downloads from github.com/ventoy/Ventoy/releases and checks the zip against the release's SHA-256 list.") + " " + MultibootPlan.checksumNote)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(MultibootPlan.attribution).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                Link(L("Ventoy website"), destination: MultibootRelease.homePage)
                Link(L("Releases"), destination: MultibootRelease.releasesPage)
                Link(L("Licence (GPL 3)"), destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
            }
            .font(.caption)
        }
    }

    @ViewBuilder var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Options")).font(.headline)
            Picker(L("Partition style:"), selection: $model.mbJob.style) {
                ForEach(MultibootStyle.allCases) { Text($0.label).tag($0) }
            }
            .fixedSize()
            .help(L("Install only: Update keeps the drive's style. A few old PCs only start MBR drives; drives over 2 TB need GPT."))
            Toggle(L("Secure Boot support"), isOn: $model.mbJob.secureBoot)
                .help(L("Lets PCs with Secure Boot switched on start the drive. The first start on each PC asks to enrol a key once."))
            Picker(L("Data partition:"), selection: $model.mbJob.fileSystem) {
                ForEach(MultibootFileSystem.allCases) { Text($0.label).tag($0) }
            }
            .fixedSize()
            HStack {
                Text(L("Name:"))
                TextField(L("Name:"), text: $model.mbJob.label).labelsHidden().frame(maxWidth: 160)
                Text(String(format: L("Will be named: %@"), model.mbJob.cleanLabel)).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Stepper(String(format: L("Keep free at the end: %d GB"), Int(model.mbJob.reserveBytes >> 30)),
                        value: Binding(get: { Int(model.mbJob.reserveBytes >> 30) }, set: { model.mbJob.reserveBytes = UInt64(max(0, $0)) << 30 }),
                        in: 0 ... 4096)
                Toggle(L("Align to 4 KB"), isOn: $model.mbJob.align4K)
            }
            .help(L("Space left unpartitioned after the boot partition, for your own use."))
            if let layout = model.mbLayout {
                switch layout {
                case let .success(l):
                    Text(l.preview(label: model.mbJob.cleanLabel, fileSystem: model.mbJob.fileSystem, size: model.size))
                        .font(.caption.monospaced()).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                case let .failure(p):
                    Label(p.localizedDescription, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
            if model.mbJob.fileSystem == .fat32 {
                Text(L("FAT32 can't hold files of 4 GB or more (most Windows ISOs are larger)."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder var helpSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(MultibootPlan.firmwareHelp, systemImage: "desktopcomputer").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(L("Old PCs stop at a \"grub>\" prompt?"), isExpanded: $showBIOSHelp) {
                Text(MultibootPlan.biosHelp).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
            if !model.testMode {
                Label(L("Asks for your administrator password: writing a drive's boot area needs it."), systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var actions: some View {
        VStack(alignment: .trailing, spacing: 6) {
            let primary: MultibootJob.Action = model.mbDrive != nil ? .update : .install
            if let why = model.mbProblem(primary) {
                Label(why, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack {
                Button(L("Reformat Data Partition…")) { start(.reformat) }.disabled(model.mbProblem(.reformat) != nil)
                Spacer()
                Button(L("Install…")) { start(.install) }.disabled(model.mbProblem(.install) != nil)
                Button(L("Update…")) { start(.update) }.disabled(model.mbProblem(.update) != nil)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
    }

    func start(_ a: MultibootJob.Action) {
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { model.beginMultiboot(a) }
    }

    func chooseZip() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.message = L("Choose the release's Windows zip (ventoy-<version>-windows.zip). Its checksum is still checked.")
        if panel.runModal() == .OK, let url = panel.url { model.useDownloadedZip(url) }
    }
}

struct MultibootLibraryView: View {
    @EnvironmentObject var model: AppModel
    @State private var toDelete: MultibootLibrary.Item?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.mbDrive == nil {
                Text(L("This drive isn't a multi-boot drive yet.")).foregroundStyle(.secondary)
            } else if model.mbDataVolume == nil {
                NotMountedNote()
            } else {
                HStack {
                    Text(model.mbLibrary.count == 1 ? L("1 image") : String(format: L("%d images"), model.mbLibrary.count)).font(.headline)
                    if let free = model.mbFreeSpace { Text(String(format: L("%@ free"), model.size(free))).foregroundStyle(.secondary) }
                    Spacer()
                    Button(L("Add Images…")) { add() }.disabled(model.mbCopy != nil || model.busy)
                }
                if model.mbLibrary.isEmpty {
                    Text(L("No images yet. Add ISO, WIM, IMG, VHD, VHDX or EFI files, here or in Finder."))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.mbLibrary) { item in
                        HStack {
                            Image(systemName: "opticaldisc")
                            VStack(alignment: .leading) {
                                Text(item.path).lineLimit(1).truncationMode(.middle)
                                HStack(spacing: 8) {
                                    Text(model.size(item.size))
                                    if item.hasChecksumFile { Text(L("checked at startup")) }
                                    if item.compatible { Text(L("Ventoy compatible")).foregroundStyle(.green) }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { toDelete = item } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help(L("Delete from the drive")).disabled(model.mbCopy != nil)
                        }
                        .padding(.vertical, 6).padding(.horizontal, 8)
                        Divider()
                    }
                    }
                    }
                    .frame(minHeight: 140)
                    .background(Color(nsColor: .textBackgroundColor))
                    .border(Color.secondary.opacity(0.25))
                }
                if let c = model.mbCopy {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: L("Copying %@ (%d of %d)"), c.name, c.index, c.count)).font(.caption).lineLimit(1)
                        HStack { ProgressView(value: c.fraction); Button(L("Cancel")) { model.cancelCopy() } }
                    }
                }
                if let e = model.mbCopyError {
                    Label(e, systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                Toggle(L("Also write a .sha256 file next to each image, so it can be checked at startup"), isOn: $model.settings.multibootChecksumFiles)
                    .toggleStyle(.checkbox).font(.caption)
                Text(L("Images are copied without macOS's hidden \"._\" files. They can sit in any folder; the startup menu finds them."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .confirmationDialog(String(format: L("Delete %@ from the drive?"), toDelete?.path ?? ""), isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } })) {
            Button(L("Delete"), role: .destructive) { if let t = toDelete { model.deleteImage(t) }; toDelete = nil }
            Button(L("Cancel"), role: .cancel) { toDelete = nil }
        } message: { Text(L("It is deleted at once, not moved to the Trash.")) }
    }

    func add() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = MultibootLibrary.imageTypes.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { model.addImages(panel.urls) }
    }
}

/// The data partition isn't mounted (walkthrough 31 Dec: after a reformat macOS left it unmounted). Mounting needs no
/// password, so the app offers it before asking the user to unplug the drive.
struct NotMountedNote: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("The drive's data partition isn't mounted."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(L("Mount It")) { model.mountMultibootData() }.disabled(model.mbInspecting || model.busy)
            Text(L("If it doesn't mount, unplug the drive, plug it back in and click Look Again."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
