import AppKit
import BootUSBCore
import SwiftUI
import UniformTypeIdentifiers

/// Drive tools (M7): format, restore, zero, capacity check, save to image and clone, on the drives chosen in the
/// main window. Scrolls when the window is too small for it (layout rule).
struct DriveToolsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var tool: DriveTool { model.toolJob.tool }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(L("Drive Tools")).font(.title2.weight(.semibold))
                    Picker(L("Tool:"), selection: $model.toolJob.tool) {
                        ForEach(DriveTool.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    .onChange(of: model.toolJob.tool) { _, t in
                        if t == .saveImage { model.toolJob.saveFormat = model.settings.lastSaveFormat }
                        if t == .restore, let d = model.toolDrives.first { model.toolJob.fileSystem = .suggested(for: d.info.size) }
                    }
                    Text(tool.explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Divider()
                    drivesSection
                    if tool == .clone { sourceSection }
                    if tool == .saveImage { saveSection } else if tool != .clone { volumeSection }
                    toolOptions
                    notes
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if let why = model.toolProblem {
                    Label(why, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(startLabel) {
                    dismiss()
                    // The questions are a sheet of their own: shown once this one has gone.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { model.beginTool() }
                }
                .disabled(model.toolProblem != nil)
            }
            .padding(12)
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 360, idealHeight: 600)
    }

    var startLabel: String {
        switch tool {
        case .saveImage: return L("Save…")
        case .capacityCheck: return L("Check…")
        case .clone: return L("Clone…")
        default: return L("Erase…")
        }
    }

    @ViewBuilder var drivesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tool == .saveImage ? L("Drive to save:") : (tool == .clone ? L("Copy onto:") : L("Drives:"))).font(.headline)
            if model.toolDrives.isEmpty {
                Text(L("None chosen. Choose them in the main window's drive list.")).foregroundStyle(.secondary)
            }
            ForEach(model.toolDrives) { d in
                Label("\(d.info.displayName) — \(model.size(d.info.size)) (\(d.info.bsdName))", systemImage: "externaldrive")
            }
        }
    }

    @ViewBuilder var sourceSection: some View {
        let choices = model.toolSourceChoices
        Picker(L("Copy from:"), selection: Binding(
            get: { model.toolJob.source?.bsdName ?? "" },
            set: { id in model.toolJob.source = choices.first { $0.id == id }.map { JobTarget($0.info) } })) {
            Text(L("Choose a drive")).tag("")
            ForEach(choices) { d in Text("\(d.info.displayName) — \(model.size(d.info.size))").tag(d.id) }
        }
        if choices.isEmpty { Text(L("Plug in the drive to copy from.")).font(.caption).foregroundStyle(.secondary) }
    }

    @ViewBuilder var volumeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tool == .format ? L("New volume:") : L("Afterwards the drive gets one empty volume:")).font(.headline)
            Picker(L("Format:"), selection: $model.toolJob.fileSystem) {
                ForEach(PlainFileSystem.allCases.filter { tool == .format || $0 != .udf }) { Text($0.label).tag($0) }
            }
            Picker(L("Scheme:"), selection: $model.toolJob.scheme) {
                ForEach(PartitionScheme.allCases) { Text($0.label).tag($0) }
            }
            .disabled(model.toolJob.fileSystem.fixedScheme != nil || !model.toolJob.fileSystem.usesScheme)
            HStack {
                Text(L("Name:"))
                TextField(L("Name:"), text: $model.toolJob.label).labelsHidden().frame(maxWidth: 220)
                Text(String(format: L("Will be named: %@"), model.toolLabelPreview)).font(.caption).foregroundStyle(.secondary)
            }
            if model.toolJob.fileSystem == .fat32, let d = model.toolDrives.first, d.info.size > 32_000_000_000 {
                Text(L("FAT32 on a drive over 32 GB works on most devices, but Windows itself won't make it; exFAT is the usual choice."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder var toolOptions: some View {
        switch tool {
        case .format:
            Stepper(String(format: L("Partitions: %d"), model.toolJob.partitions), value: $model.toolJob.partitions, in: 1 ... 4)
                .disabled(model.toolJob.fileSystem == .udf)
            Toggle(L("Slow format: overwrite every byte with zeros first"), isOn: $model.toolJob.slowFormat)
        case .zero:
            Toggle(L("Skip pieces that are already zero (faster)"), isOn: $model.toolJob.skipEmpty)
                .disabled(model.toolJob.zeroPasses > 1)
            Picker(L("Passes:"), selection: $model.toolJob.zeroPasses) {
                Text(L("1 (zeros)")).tag(1)
                Text(L("3 (two of random data, then zeros)")).tag(3)
            }
            .fixedSize()
            Text(L("On USB sticks and SSDs, extra passes don't reach the spare memory the drive keeps for itself; one pass is usually enough."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .capacityCheck:
            Picker(L("Passes:"), selection: $model.toolJob.capacityPasses) {
                ForEach([1, 2, 4], id: \.self) { Text("\($0)").tag($0) }
            }
            .pickerStyle(.segmented).fixedSize()
        default: EmptyView()
        }
    }

    @ViewBuilder var saveSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L("Type:"), selection: $model.toolJob.saveFormat) {
                ForEach(SaveFormat.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .onChange(of: model.toolJob.saveFormat) { _, f in
                if let p = model.toolJob.savePath { model.toolJob.savePath = (p as NSString).deletingPathExtension + "." + f.rawValue }
            }
            HStack {
                Text(model.toolJob.savePath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? L("No file chosen"))
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(model.toolJob.savePath == nil ? .secondary : .primary)
                Spacer()
                Button(L("Choose…")) { chooseSavePath() }
            }
            if let d = model.toolDrives.first {
                Text(String(format: L("Needs %@ of free space where it is saved."), model.size(model.toolJob.saveFormat.neededBytes(for: d.info.size))))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder var notes: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.toolJob.needsAdmin && !model.testMode {
                Label(L("Asks for your administrator password: reading or writing every byte of a drive needs it."), systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let d = model.toolDrives.map(\.info.size).max(), model.toolJob.estimatedSeconds(driveSize: d) >= 120 {
                Label(String(format: L("Takes about %@ per drive at a typical USB stick's speed."), formatDuration(model.toolJob.estimatedSeconds(driveSize: d))),
                      systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    func chooseSavePath() {
        let panel = NSSavePanel()
        let f = model.toolJob.saveFormat
        panel.allowedContentTypes = [UTType(filenameExtension: f.rawValue) ?? .data]
        let name = model.toolDrives.first?.info.displayName.replacingOccurrences(of: "/", with: "-") ?? "Drive"
        panel.nameFieldStringValue = name + "." + f.rawValue
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { model.toolJob.savePath = url.path }
    }
}
