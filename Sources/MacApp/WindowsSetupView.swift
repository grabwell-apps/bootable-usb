import BootUSBCore
import SwiftUI

/// Windows setup options (D7, B-P5.13–5.19, B-P3.20): edited on a copy, saved with OK. Each option says what it does;
/// options that can't apply to this image are greyed with the reason (B-P5.27).
struct WindowsSetupSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var o = WindowsSetupOptions()
    @State private var guardDisks = false
    @State private var guardKeepAway = false
    @State private var guardDataLoss = false
    @State private var showXML = false

    var editions: [WindowsEdition] { model.imageFacts?.windowsEditions ?? [] }
    var avail: (offered: Bool, hardwareChecks: Bool, reason: String?) { WindowsSetup.availability(editions) }
    var region: WindowsRegion { WindowsSetup.region() }
    var nameProblem: String? { o.localAccount ? WindowsSetup.userNameProblem(o.userName) : nil }
    var guardOK: Bool { !o.silentInstall || (guardDisks && guardKeepAway && guardDataLoss) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Windows Setup Options")).font(.headline)
            Text(L("Written as an answer file (autounattend.xml) at the root of the drive, where Windows Setup looks for it. These options may stop working when Microsoft changes Windows Setup."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.imageFacts?.hasOwnAnswerFile == true {
                Text(L("This ISO brings its own answer file, so these options are off: the image's own answers are left alone."))
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if let why = avail.reason, !avail.offered {
                Text(why).font(.callout).foregroundStyle(.orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) { options }.padding(.trailing, 6)
            }
            .disabled(!avail.offered || model.imageFacts?.hasOwnAnswerFile == true)
            HStack {
                Button(L("Turn All Off")) { o = WindowsSetupOptions(); o.userName = model.settings.windowsSetup.userName }
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("OK")) {
                    model.settings.windowsSetup = o
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(nameProblem != nil || !guardOK)
            }
        }
        .padding(18)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 560)
        .onAppear {
            o = model.settings.windowsSetup
            if o.userName.isEmpty { o.userName = WindowsSetup.proposedUserName() }
        }
    }

    @ViewBuilder var options: some View {
        Toggle(isOn: $o.removeHardwareChecks) {
            optionLabel(L("Remove the TPM 2.0, Secure Boot and 4 GB RAM requirements"),
                        avail.hardwareChecks ? L("Lets Windows 11 install on older PCs. Microsoft doesn't support such installs.")
                                             : (avail.reason ?? ""))
        }
        .disabled(!avail.hardwareChecks)
        Toggle(isOn: $o.localAccount) {
            optionLabel(L("Use a local account instead of a Microsoft account"),
                        L("Creates this administrator account with no password; Windows asks for a new password at first sign-in."))
        }
        if o.localAccount {
            HStack {
                Text(L("User name")).font(.callout)
                TextField(L("User name"), text: $o.userName).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
            }
            .padding(.leading, 22)
            if let p = nameProblem { Text(p).font(.caption).foregroundStyle(.red).padding(.leading, 22) }
        }
        Toggle(isOn: $o.regionLikeThisMac) {
            optionLabel(L("Set region, keyboard and time zone like this Mac"),
                        String(format: L("Region and keyboard %@, time zone %@."), region.locale,
                               region.timeZone ?? L("chosen by Windows")))
        }
        Toggle(isOn: $o.skipPrivacyQuestions) {
            optionLabel(L("Skip the privacy questions"), L("Answers them with the most private choices (no optional data sent)."))
        }
        Toggle(isOn: $o.noAutomaticEncryption) {
            optionLabel(L("Turn off automatic BitLocker encryption"),
                        L("Windows otherwise may encrypt the disk by itself, which can lock you out if the recovery key is lost."))
        }
        Divider()
        Toggle(isOn: $o.silentInstall) {
            optionLabel(L("Silent install: erase the PC's first disk and install with no questions"),
                        o.silentAllowed ? L("Dangerous by design. The drive will be named SILENT_WIN.")
                                        : L("Needs the local account, region and privacy options above."))
        }
        .disabled(!o.silentAllowed)
        .onChange(of: o.silentAllowed) { _, ok in if !ok { o.silentInstall = false } }
        if o.silentInstall && o.silentAllowed {
            VStack(alignment: .leading, spacing: 6) {
                if !editions.isEmpty {
                    Picker(L("Edition"), selection: Binding(get: { o.silentEdition ?? editions[0].index }, set: { o.silentEdition = $0 })) {
                        ForEach(editions, id: \.index) { e in Text("\(e.name) (\(e.architectureName))").tag(e.index) }
                    }
                    .frame(maxWidth: 380)
                }
                Text(L("Tick all three to allow it:")).font(.caption).foregroundStyle(.secondary)
                Toggle(L("I will disconnect every other disk from the PC first."), isOn: $guardDisks)
                Toggle(L("I won't leave this drive plugged into any other computer."), isOn: $guardKeepAway)
                Toggle(L("I accept that the PC's first disk is erased without a question."), isOn: $guardDataLoss)
            }
            .padding(.leading, 22).font(.callout)
        }
        DisclosureGroup(L("Show the answer file"), isExpanded: $showXML) {
            Text(WindowsSetup.answerFile(o.applicable(to: editions), editions: editions))
                .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }

    func optionLabel(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
