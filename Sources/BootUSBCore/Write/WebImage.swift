import Foundation

/// Rules for "Open from Web Address" (B-P1.3, D8): http and https only; the file lands in Downloads under its own
/// name, never overwriting another file.
public enum WebImage {
    public static func validate(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    public static func destination(for url: URL, suggested: String?, in folder: URL) -> URL {
        var name = (suggested?.isEmpty == false ? suggested! : url.lastPathComponent)
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if name.isEmpty || name == "/" { name = "download.img" }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    /// Official download pages, opened in the browser (our own list).
    public static let downloadPages: [(String, String)] = [
        ("Ubuntu", "https://ubuntu.com/download"),
        ("Fedora", "https://fedoraproject.org/workstation/download"),
        ("Debian", "https://www.debian.org/distrib/"),
        ("Linux Mint", "https://linuxmint.com/download.php"),
        ("Raspberry Pi OS", "https://www.raspberrypi.com/software/operating-systems/"),
        ("Windows 11", "https://www.microsoft.com/software-download/windows11"),
        ("macOS", "https://support.apple.com/en-us/102662"),
    ]
}

/// How to start a computer from the finished drive (B-P6.11), shown on the results page.
public enum StartupHelp {
    public static func text(mode: WriteMode) -> String {
        if mode == .macInstaller { return MacInstaller.startupTips }
        var t = L("To start a PC from it: plug it in, switch the PC on and press its boot-menu key (often F12, F11, F10 or Esc), then pick the USB drive. On an Intel Mac, hold Option (⌥) at startup. Macs with Apple silicon can't start Windows or Linux from a USB drive.")
        if mode == .multiboot {
            t += " " + L("Copy ISO, WIM, IMG, VHD or EFI files onto its data partition (in any folder); the menu at startup lists them. The first start on each PC with Secure Boot asks to enrol a key: follow the on-screen steps once.")
        }
        if mode == .fileCopy || mode == .windows {
            t += " " + L("This drive starts UEFI computers only; if it isn't offered, check that the PC starts in UEFI mode.")
        }
        return t
    }
}
