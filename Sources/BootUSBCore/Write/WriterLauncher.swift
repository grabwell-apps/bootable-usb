import Foundation

/// Starts the writer for one job. Test images belong to the user, so the writer runs directly; real drives belong to
/// root, so it runs through the standard macOS administrator dialog (D3), once per write.
public protocol WriterLauncher: AnyObject {
    func launch(writer: URL, folder: JobFolder, token: String, admin: Bool, prompt: String,
                done: @escaping @Sendable (Int32, String?) -> Void)
}

public final class SystemWriterLauncher: WriterLauncher {
    public init() {}
    public static let userCancelled: Int32 = -128

    public static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    public static func appleScriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    /// The AppleScript line that asks for the password and runs the writer as root (only this one command).
    public static func adminScript(writer: URL, folder: JobFolder, token: String, prompt: String) -> String {
        let command = [writer.path, folder.url.path, token].map(shellQuote).joined(separator: " ")
        return "do shell script \(appleScriptString(command)) with prompt \(appleScriptString(prompt)) with administrator privileges"
    }

    public func launch(writer: URL, folder: JobFolder, token: String, admin: Bool, prompt: String,
                done: @escaping @Sendable (Int32, String?) -> Void) {
        let p = Process()
        let err = Pipe()
        if admin {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", Self.adminScript(writer: writer, folder: folder, token: token, prompt: prompt)]
        } else {
            p.executableURL = writer
            p.arguments = [folder.url.path, token]
        }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        p.terminationHandler = { proc in
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if admin && text.contains("(-128)") { done(Self.userCancelled, nil); return }
            done(proc.terminationStatus, text.isEmpty ? nil : text)
        }
        do { try p.run() } catch { done(-1, error.localizedDescription) }
    }
}

