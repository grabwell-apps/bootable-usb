import AppKit
import BootUSBCore
import SwiftUI

/// Downloads an image from a web address into Downloads, then chooses it.
@MainActor
final class WebDownload: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var fraction: Double?
    @Published var received: Int64 = 0
    @Published var running = false
    @Published var error: String?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var source: URL?
    weak var model: AppModel?

    func start(_ url: URL, user: String, password: String) {
        guard !running else { return }
        error = nil; fraction = nil; received = 0; running = true; source = url
        var request = URLRequest(url: url)
        if !user.isEmpty {
            let token = Data("\(user):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main)
        self.session = session
        task = session.downloadTask(with: request)
        task?.resume()
        model?.log.add(.start, String(format: L("Downloading %@"), url.absoluteString))
    }

    func cancel() {
        task?.cancel(); running = false
        model?.log.add(.warning, L("Download cancelled."))
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            received = totalBytesWritten
            fraction = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let suggested = downloadTask.response?.suggestedFilename
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        // The file must be moved before this call returns.
        var moved: URL?, failure: String?
        if (200 ..< 300).contains(status), let src = downloadTask.originalRequest?.url {
            let dest = WebImage.destination(for: src, suggested: suggested, in: folder)
            do { try FileManager.default.moveItem(at: location, to: dest); moved = dest } catch { failure = error.localizedDescription }
        } else {
            failure = String(format: L("The server answered %d."), status)
        }
        MainActor.assumeIsolated {
            running = false
            if let moved {
                model?.log.add(.success, String(format: L("Downloaded to %@"), moved.path))
                model?.chooseImage(moved)
                model?.showingWebSheet = false
            } else {
                error = failure
                model?.log.add(.failure, failure ?? "")
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled else { return }
        MainActor.assumeIsolated {
            running = false
            self.error = error.localizedDescription
            model?.log.add(.failure, error.localizedDescription)
        }
    }
}

/// The "Open from Web Address" sheet: OK stays disabled until a valid http or https address is typed.
struct WebAddressSheet: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var download = WebDownload()
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Open from Web Address")).font(.headline)
            TextField(L("https://…"), text: $address).textFieldStyle(.roundedBorder).disabled(download.running)
            DisclosureGroup(L("Sign-in (only if the site asks)")) {
                TextField(L("User name"), text: $user).textFieldStyle(.roundedBorder)
                SecureField(L("Password"), text: $password).textFieldStyle(.roundedBorder)
            }
            .disabled(download.running)
            Text(L("The file is saved in your Downloads folder and then chosen as the image."))
                .font(.caption).foregroundStyle(.secondary)
            if download.running {
                if let f = download.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                Text(model.size(UInt64(max(0, download.received)))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let e = download.error { Text(e).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L("Cancel")) {
                    if download.running { download.cancel() } else { model.showingWebSheet = false }
                }
                .keyboardShortcut(.cancelAction)
                Button(L("Download")) {
                    if let url = WebImage.validate(address) { download.start(url, user: user, password: password) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(WebImage.validate(address) == nil || download.running)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { download.model = model }
    }
}
