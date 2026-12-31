import AppKit
import BootUSBCore
import SwiftUI

/// The image's checksums with progress, copy buttons and a field to paste the expected one (B-P9.4).
struct ChecksumsSheet: View {
    @EnvironmentObject var model: AppModel
    let url: URL
    @State private var sums: ImageChecksums?
    @State private var fraction = 0.0
    @State private var error: String?
    @State private var expected = ""
    @State private var cancelFlag = CancelFlag()

    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        var value: Bool { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(format: L("Checksums of %@"), url.lastPathComponent)).font(.headline).lineLimit(1).truncationMode(.middle)
            if let sums {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                    ForEach(sums.all, id: \.name) { row in
                        GridRow {
                            Text(row.name).font(.callout.weight(.medium))
                            Text(row.value).font(.caption.monospaced()).textSelection(.enabled).lineLimit(2)
                            Button(L("Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(row.value, forType: .string)
                            }
                        }
                    }
                }
                TextField(L("Paste the checksum from the download page to compare"), text: $expected)
                    .textFieldStyle(.roundedBorder)
                if ImageChecksums.looksLikeChecksum(expected) {
                    if let hit = sums.match(expected) {
                        Label(String(format: L("%@ matches: the image is the one published."), hit), systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label(L("No match: the image is damaged or a different file. Download it again."), systemImage: "xmark.seal.fill")
                            .foregroundStyle(.red)
                    }
                }
            } else if let error {
                Text(error).foregroundStyle(.red)
            } else {
                ProgressView(value: fraction)
                Text(L("Reading the image…")).font(.caption).foregroundStyle(.secondary)
            }
            HStack { Spacer(); Button(L("Close")) { cancelFlag.value = true; model.showingChecksums = false }.keyboardShortcut(.cancelAction) }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            let flag = cancelFlag
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try ImageChecksums.compute(url, progress: { v in Task { @MainActor in fraction = v } }, cancelled: { flag.value }) }
            }.value
            switch outcome {
            case let .success(s): sums = s; model.log.add(.info, "SHA-256 \(url.lastPathComponent): \(s.sha256)")
            case let .failure(e): if !(e is CancellationError) { error = e.localizedDescription }
            }
        }
    }
}
