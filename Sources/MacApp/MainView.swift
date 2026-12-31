import AppKit
import BootUSBCore
import SwiftUI

/// The main window: three steps side by side (image → drive → write). The window can't get smaller than the size at
/// which all three fit; the drive list scrolls inside its panel.
struct MainView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.testMode {
                Label(L("Test mode: only test images are listed. No real drive can be written."), systemImage: "testtube.2")
                    .font(.callout).padding(6).frame(maxWidth: .infinity).background(Color.orange.opacity(0.25))
            }
            if let notice = model.scan.notice {
                Label(notice, systemImage: "lock.shield")
                    .font(.callout).padding(6).frame(maxWidth: .infinity).background(Color.yellow.opacity(0.25))
            }
            HStack(alignment: .top, spacing: 12) {
                StepPanel(number: 1, title: L("Image")) { ImagePanel() }
                StepPanel(number: 2, title: model.multipleTargets ? L("Drives") : L("Drive")) { DrivePanel() }
                StepPanel(number: 3, title: L("Write")) { WritePanel() }
            }
            .padding(14)
        }
        .frame(minWidth: 820, minHeight: 440)
        .sheet(isPresented: $model.showingWebSheet) { WebAddressSheet().environmentObject(model) }
        .sheet(isPresented: $model.showingWindowsSetup) { WindowsSetupSheet().environmentObject(model) }
        .sheet(isPresented: $model.showingMacInstallers) { MacInstallersSheet().environmentObject(model) }
        .sheet(isPresented: $model.showingDriveTools) { DriveToolsSheet().environmentObject(model) }
        .sheet(isPresented: $model.showingMultiboot) { MultibootSheet().environmentObject(model) }
        .sheet(isPresented: $model.showingChecksums) {
            if let url = model.imageURL { ChecksumsSheet(url: url).environmentObject(model) }
        }
    }
}

struct StepPanel<Content: View>: View {
    let number: Int
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("\(number)").font(.headline).frame(width: 22, height: 22)
                    .background(Circle().fill(Color.accentColor.opacity(0.18)))
                Text(title).font(.headline)
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(12)
        .frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
    }
}

struct ImagePanel: View {
    @EnvironmentObject var model: AppModel
    @State private var dropTargeted = false

    var body: some View {
        // Scrolls when the window is too short for everything (layout rule: no content out of reach).
        ScrollView(.vertical) { content.frame(maxWidth: .infinity, alignment: .leading) }
        .scrollIndicators(.visible)   // a cut-off column shows that it scrolls (walkthrough 31 Dec)
        .scrollBounceBehavior(.basedOnSize)
        .background(RoundedRectangle(cornerRadius: 8).stroke(dropTargeted ? Color.accentColor : .clear, lineWidth: 2))
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard !model.busy, let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { model.chooseImage(url) } }
            }
            return true
        }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let url = model.imageURL {
                Label {
                    VStack(alignment: .leading) {
                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                        if let n = model.imageSize { Text(model.size(n)).font(.caption).foregroundStyle(.secondary) }
                    }
                } icon: { Image(systemName: "opticaldiscdrive") }
                if model.inspecting {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("Scanning image…")).font(.caption) }
                } else if let problem = model.imageProblem {
                    Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if let f = model.imageFacts {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.format == .raw && f.isISO ? L("ISO image") : f.format.label)
                        if let win = KnownImages.windowsSummary(f, size: model.size) { Text(win) }
                        else if f.isHybridISO { Text(L("Hybrid ISO: can start a computer when written byte for byte.")) }
                        else if f.isISO && f.hasEFIBoot == true { Text(L("ISO with UEFI start files: starts UEFI computers when its files are copied.")) }
                        else if f.isISO { Text(L("ISO without a boot record.")).foregroundStyle(.orange) }
                        else if f.hasPartitionTable { Text(L("Disk image with a partition table.")) }
                        if f.format == .appleDiskImage { Text(L("Converted to a raw image before writing (needs free space on this Mac).")) }
                        else if f.format.isCompressed { Text(L("Decompressed while writing.")) }
                        if let missing = f.missingBytes {
                            Text(String(format: L("%@ missing: the download may have stopped early."), model.size(missing))).foregroundStyle(.orange)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if f.format != .macInstallerApp {
                        Button(L("Checksums…")) { model.showingChecksums = true }.buttonStyle(.link).font(.caption)
                    }
                    if let m = f.macInstaller { MacInstallerSummary(info: m) }
                    if KnownImages.offersFileCopy(f) {
                        Picker(L("Write as"), selection: $model.writeMode) {
                            Text(L("Byte for byte")).tag(WriteMode.raw)
                            Text(L("Copy files (UEFI only)")).tag(WriteMode.fileCopy)
                        }
                        .pickerStyle(.radioGroup).disabled(model.busy)
                        .help(L("Byte for byte copies the image exactly and starts UEFI and older PCs. Copy files makes a normal FAT32 drive with the ISO's files; it starts UEFI computers only."))
                    }
                    if let url = model.imageURL, let note = KnownImages.note(fileName: url.lastPathComponent, facts: f, mode: model.writeMode) {
                        Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if model.writeMode == .fileCopy || model.writeMode == .windows { DriveOptions() }
                }
            } else {
                Text(L("Choose an ISO or disk image, or drop one here.")).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { imageButtons }
                VStack(alignment: .leading) { imageButtons }
            }
            .disabled(model.busy)
        }
        .padding(4)
    }
}

/// Name of the new FAT32 drive and extra files, for the file-copy and Windows modes (B-P5.6, B-P1.16).
struct DriveOptions: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L("Drive name")).font(.caption)
                TextField(model.proposedLabel, text: $model.driveName)
                    .textFieldStyle(.roundedBorder).font(.caption).frame(maxWidth: 150)
                    .help(L("At most 11 letters, digits, - or _; written in capitals, other characters become _."))
                    .onChange(of: model.driveName) { _, v in if v.count > 11 { model.driveName = String(v.prefix(11)) } }
            }
            if model.driveNameMayMatter {
                Text(L("This ISO's start files may look for its own name; keep it unless you know they don't."))
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if model.writeMode == .windows {
                VStack(alignment: .leading, spacing: 2) {
                    Button(L("Windows Setup Options…")) { model.showingWindowsSetup = true }.controlSize(.small).fixedSize()
                    Text(model.windowsSetupSummary).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(model.effectiveWindowsSetup?.lines.joined(separator: "\n") ?? "")
                }
            }
            HStack(spacing: 6) {
                if let zip = model.extraFilesZip {
                    Label(zip.lastPathComponent, systemImage: "doc.zipper").font(.caption).lineLimit(1).truncationMode(.middle)
                    Button { model.extraFilesZip = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).help(L("Don't add extra files"))
                } else {
                    Button(L("Add Extra Files…")) { ExtraFilesPicker.choose(model) }.controlSize(.small).fixedSize()
                        .help(L("Choose a zip whose files are copied onto the drive after the ISO's files (drivers, an answer file, tools)."))
                }
            }
        }
        .disabled(model.busy)
    }
}

extension ImagePanel {
    @ViewBuilder var imageButtons: some View {
        Button(model.imageURL == nil ? L("Choose Image…") : L("Choose Another…")) { ImagePicker.choose(model) }.fixedSize()
        Button(L("From the Web…")) { model.showingWebSheet = true }.fixedSize()
        Button(L("macOS Installer…")) { model.showingMacInstallers = true }.fixedSize()
    }
}

struct DrivePanel: View {
    @EnvironmentObject var model: AppModel
    @State private var showRefused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.scan.drives.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.testMode ? L("No test images attached.") : L("No USB drives found.")).font(.body.weight(.medium))
                    Text(L("Plug in a USB stick or put a card in a reader. The list updates by itself."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(model.scan.drives) { DriveRow(drive: $0) }
                    }
                }
            }
            footer
        }
    }

    @ViewBuilder var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !model.scan.hidden.isEmpty || model.settings.showExternalHardDrives {
                Toggle(isOn: $model.settings.showExternalHardDrives) {
                    Text(model.scan.hidden.isEmpty ? L("Show external hard drives")
                         : String(format: L("Show external hard drives (%d hidden)"), model.scan.hidden.count))
                }
                .toggleStyle(.checkbox).font(.caption)
                .help(L("External hard drives, SSDs and drives over 128 GB are hidden so a backup drive isn't erased by mistake."))
            }
            Toggle(L("Write to several drives"), isOn: $model.multipleTargets)
                .toggleStyle(.checkbox).font(.caption).disabled(model.busy || model.writeMode == .macInstaller)
                .help(model.writeMode == .macInstaller ? L("A macOS installer is made on one drive at a time.") : "")
                .onChange(of: model.multipleTargets) { _, on in if !on, model.selected.count > 1 { model.selected = [] } }
            Button(L("Drive Tools…")) { model.openDriveTools() }
                .buttonStyle(.link).font(.caption).disabled(model.busy)
                .help(L("Format, restore, zero, check, save to an image or clone the chosen drives."))
            Button(L("Multi-Boot Drive…")) { model.openMultiboot() }
                .buttonStyle(.link).font(.caption).disabled(model.busy)
                .help(L("Make a drive that holds many ISO files and offers a menu at startup, update it, or manage its images."))
            if !model.scan.refused.isEmpty {
                Button(model.scan.refused.count == 1 ? L("1 drive can't be used…") : String(format: L("%d drives can't be used…"), model.scan.refused.count)) { showRefused.toggle() }
                    .buttonStyle(.link).font(.caption)
                    .popover(isPresented: $showRefused) { RefusedList(drives: model.scan.refused).environmentObject(model) }
            }
        }
    }
}

struct DriveRow: View {
    @EnvironmentObject var model: AppModel
    let drive: Drive
    @State private var showDetails = false

    var badges: [DriveBadge] { if case let .offered(b, _) = drive.verdict { return b }; return [] }
    var isSelected: Bool { model.selected.contains(drive.info.selectionKey) }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if model.multipleTargets {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square").foregroundStyle(Color.accentColor)
            }
            Image(systemName: icon).font(.title2).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(drive.info.displayName).lineLimit(1)
                // The device name tells two identical sticks apart (walkthrough 31 Dec: two "Disk Image 419 MB" rows).
                Text([model.size(drive.info.size), drive.info.bsdName, drive.info.volumeSummary].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if !badges.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(badges, id: \.self) { b in
                            Text(b.label).font(.caption2.weight(.semibold)).lineLimit(1).fixedSize().padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(b.blocksSelection ? Color.secondary.opacity(0.25) : Color.orange.opacity(0.3)))
                                .help(b.explanation)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            Button { showDetails.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless).help(L("Drive details"))
                .accessibilityLabel(L("Drive details"))
                .popover(isPresented: $showDetails) { DriveDetailsView(drive: drive).environmentObject(model) }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Color.accentColor.opacity(0.2) : Color.clear))
        .contentShape(Rectangle())
        .opacity(drive.verdict.isSelectable ? 1 : 0.55)
        .onTapGesture { model.toggle(drive) }
        .help(drive.verdict.isSelectable ? drive.info.bsdName : badges.filter(\.blocksSelection).map(\.explanation).joined(separator: " "))
        .contextMenu {
            Button(L("Eject")) { model.eject(drive) }.disabled(model.busy || model.testMode)
            Button(L("Never List This Drive")) { model.hide(drive) }.disabled(model.busy)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    var icon: String {
        if drive.info.busProtocol == "Disk Image" { return "doc.on.doc" }
        if drive.info.mediaName.localizedCaseInsensitiveContains("card") || drive.info.mediaName.localizedCaseInsensitiveContains("SD") {
            return "sdcard"
        }
        return drive.info.looksLikeExternalHardDrive ? "externaldrive" : "externaldrive.fill"
    }
}

struct RefusedList: View {
    @EnvironmentObject var model: AppModel
    let drives: [Drive]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("These drives can never be written:")).font(.headline)
            ForEach(drives) { d in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(d.info.displayName) (\(model.size(d.info.size)))")
                    if case let .refused(r) = d.verdict { Text(r.message).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .padding(14).frame(width: 320)
    }
}

struct WritePanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let w = model.write {
                WriteProgressView(state: w)
            } else if model.imageURL == nil {
                Text(L("Choose an image first.")).foregroundStyle(.secondary)
                Spacer()
            } else if model.selected.isEmpty {
                Text(model.multipleTargets ? L("Tick the drives to write.") : L("Choose a drive.")).foregroundStyle(.secondary)
                Spacer()
            } else {
                Text(String(format: L("Ready to write %@ to:"), model.imageURL!.lastPathComponent)).lineLimit(2)
                ForEach(model.selectedDrives) { d in
                    Label("\(d.info.displayName) (\(model.size(d.info.size)))", systemImage: "externaldrive").font(.callout)
                }
                Text(L("Everything on the chosen drives will be erased.")).font(.caption).foregroundStyle(.orange)
                if let why = model.windowsSetupProblem {
                    Text(String(format: L("Windows setup options: %@"), why)).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.testMode && (model.writeMode == .raw || model.writeMode == .macInstaller) {
                    Text(L("macOS will ask for an administrator password to write the drive."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            if model.write == nil || model.write?.running == false {
                Button {
                    if model.write != nil { model.dismissResult() } else { model.beginWrite() }
                } label: { Text(model.write != nil ? L("Done") : L("Write")).frame(maxWidth: .infinity) }
                    .controlSize(.large).buttonStyle(.borderedProminent)
                    .disabled(model.write == nil && !model.canWrite)
            }
        }
        .sheet(isPresented: Binding(get: { model.questionIndex != nil }, set: { if !$0 { model.questionIndex = nil } })) {
            if let i = model.questionIndex, i < model.questions.count {
                QuestionSheet(question: model.questions[i], step: i + 1, steps: model.questions.count).id(model.questions[i].id)
            }
        }
    }
}

/// One question before writing. Cancel is the default button (Return and Escape both cancel); the erase button is
/// never the default (B-P3.24).
struct QuestionSheet: View {
    @EnvironmentObject var model: AppModel
    let question: WriteQuestion
    let step: Int
    let steps: Int
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: question.kind == .erase ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.largeTitle).foregroundStyle(question.kind == .erase ? .red : .orange)
                VStack(alignment: .leading, spacing: 8) {
                    Text(question.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(question.message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let word = question.typed {
                        TextField(String(format: L("Type %@"), word), text: $typed).frame(maxWidth: 160)
                    }
                }
            }
            HStack {
                if steps > 1 { Text(String(format: L("%d of %d"), step, steps)).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(L("Cancel")) { model.answerQuestion(confirm: false) }
                    .keyboardShortcut(.defaultAction)
                Button(question.confirmLabel, role: question.kind == .erase ? .destructive : nil) { model.answerQuestion(confirm: true) }
                    .disabled(question.typed.map { typed.trimmingCharacters(in: .whitespaces) != $0 } ?? false)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onExitCommand { model.answerQuestion(confirm: false) }
    }
}

struct WriteProgressView: View {
    @EnvironmentObject var model: AppModel
    let state: WriteState
    @State private var confirmCancel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.running {
                if state.mode == .driveTool || state.mode == .multiboot { Text(state.imageName).font(.subheadline).foregroundStyle(.secondary) }
                Text(state.cancelRequested ? L("Cancelling…") : state.phase.label).font(.headline)
                if let p = state.progress {
                    ProgressView(value: p.fraction)
                    HStack {
                        Text(String(format: L("%d%%"), Int(p.fraction * 100)))
                        Spacer()
                        if p.bytesPerSecond > 0 { Text(String(format: L("%@/s"), model.size(UInt64(p.bytesPerSecond)))) }
                        if let left = p.secondsLeft { Text(String(format: L("%@ left"), Self.duration(left))) }
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if let file = p.currentFile {
                        Text(file).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            } else {
                Label(state.summary, systemImage: state.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.headline).foregroundStyle(state.succeeded ? .green : .red)
                    .fixedSize(horizontal: false, vertical: true)
                if state.result?.verifySkipped == true { Text(L("Verification skipped.")).font(.caption).foregroundStyle(.orange) }
                if state.result?.succeeded.isEmpty == false && state.mode != .driveTool {
                    Text(StartupHelp.text(mode: state.mode)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rows, id: \.id) { o in
                        VStack(alignment: .leading, spacing: 1) {
                            Label(o.name, systemImage: Self.icon(o.state)).font(.callout)
                            let parts = HashText.split(Self.stateText(o))
                            Text(parts.text).font(.caption).foregroundStyle(o.state == .failed ? .red : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let hash = parts.hash { HashLine(hash: hash) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
            if state.running {
                HStack {
                    if state.phase == .verifying && !state.skipRequested {
                        Button(L("Skip Verification")) { model.skipVerification() }
                    }
                    Spacer()
                    Button(L("Cancel…")) { confirmCancel = true }.disabled(state.cancelRequested)
                }
            }
        }
        .alert(L("Stop writing?"), isPresented: $confirmCancel) {
            Button(L("Keep Writing"), role: .cancel) {}
            Button(L("Stop"), role: .destructive) { model.cancelWrite() }
        } message: {
            Text(L("The drive will be left incomplete and won't start a computer until it is written again or erased."))
        }
    }

    var rows: [TargetOutcome] {
        guard state.outcomes.isEmpty else { return state.outcomes }
        // Refused before any drive was touched: the drives weren't written, they aren't waiting any more.
        return state.targets.map {
            state.running ? TargetOutcome(id: $0.bsdName, name: $0.name)
                          : TargetOutcome(id: $0.bsdName, name: $0.name, state: .cancelled, message: L("Not written"))
        }
    }

    static func icon(_ s: TargetState) -> String {
        switch s {
        case .waiting: return "clock"
        case .writing, .verifying: return "arrow.down.circle"
        case .succeeded: return "checkmark.circle"
        case .failed: return "xmark.circle"
        case .cancelled: return "stop.circle"
        }
    }

    static func stateText(_ o: TargetOutcome) -> String {
        if let m = o.message { return m }
        switch o.state {
        case .waiting: return L("Waiting")
        case .writing: return L("Writing")
        case .verifying: return L("Verifying")
        case .succeeded: return o.verified == true ? L("Written and verified") : L("Written (not verified)")
        case .failed: return L("Failed")
        case .cancelled: return L("Cancelled")
        }
    }

    static func duration(_ s: Double) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = s >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .abbreviated
        return f.string(from: max(1, s)) ?? ""
    }
}

struct DriveDetailsView: View {
    @EnvironmentObject var model: AppModel
    let drive: Drive

    var rows: [(String, String)] {
        let i = drive.info
        var r: [(String, String)] = [
            (L("Name"), i.displayName), (L("Device"), "/dev/" + i.bsdName),
            (L("Size"), "\(model.size(i.size)) (\(i.size.formatted()) " + L("bytes") + ")"),
            (L("Connection"), i.busProtocol.isEmpty ? "—" : i.busProtocol),
            (L("Partition map"), i.partitionScheme.map(Self.scheme) ?? L("None")),
            (L("Sector size"), "\(i.blockSize) " + L("bytes")),
        ]
        if let v = i.volumeSummary { r.append((L("Volumes"), v)) }
        if let d = i.details {
            if let v = d.vendorID, let p = d.productID { r.append((L("USB ids"), String(format: "%04X:%04X", v, p))) }
            if let n = [d.vendorName, d.productName].compactMap({ $0 }).joined(separator: " ").nilIfEmpty { r.append((L("USB name"), n)) }
            if let s = d.serial, !s.isEmpty { r.append((L("Serial number"), s)) }
            if let s = d.speedText { r.append((L("Link speed"), s)) }
        }
        return r
    }

    static func scheme(_ s: String) -> String {
        switch s {
        case "GUID_partition_scheme": return "GPT"
        case "FDisk_partition_scheme": return "MBR"
        case "Apple_partition_scheme": return L("Apple (old)")
        default: return s
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(rows, id: \.0) { row in
                    GridRow {
                        Text(row.0).foregroundStyle(.secondary)
                        Text(row.1).textSelection(.enabled)
                    }
                }
            }
            if let note = drive.info.details?.slowLinkNote {
                Label(note, systemImage: "tortoise").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14).frame(width: 360)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A long checksum on its own line: monospaced, cut in the middle when narrow, selectable, with a Copy button
/// (walkthrough 31 Dec: the SHA-256 wrapped mid-word with a hyphen inside a sentence).
struct HashLine: View {
    let hash: String
    var body: some View {
        HStack(spacing: 6) {
            Text(hash).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .help(hash)
            Button(L("Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hash, forType: .string)
            }
            .buttonStyle(.link).font(.caption)
        }
    }
}
