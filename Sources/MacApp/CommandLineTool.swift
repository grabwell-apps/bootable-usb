import Foundation
import BootUSBCore

/// Command line: the same scanner, rules and refusals as the window. M1 lists only; writing from the command line
/// (M2) will still need the window's final confirmation and admin dialog. Nothing here erases or asks for a password.
enum CommandLineTool {
    static let usage = """
    Usage: \(AppInfo.name) --list-drives [--json] [--all]
      --list-drives  list drives with what the app decided about each (same rules as the window)
      --json         machine-readable output
      --all          also list hidden and refused drives, with the reason
    """

    static func run(_ args: [String], system: DiskSystem = SystemDiskSystem(),
                    settings: AppSettings = SettingsStore(defaults: .standard).load(),
                    testFolder: URL? = LaunchOptions.testImagesFolder) -> (Int32, String) {
        guard args.contains("--list-drives") else { return (64, usage) }
        let scanner = DriveScanner(system: system, testGuard: testFolder.map(VirtualDiskGuard.init(folder:)))
        let scan = scanner.scan(settings: settings)
        let all = args.contains("--all")
        var rows: [[String: Any]] = []
        func add(_ d: Drive, _ state: String) {
            var row: [String: Any] = ["device": "/dev/" + d.info.bsdName, "name": d.info.displayName,
                                      "size": d.info.size, "state": state]
            switch d.verdict {
            case let .refused(r): row["reason"] = r.message
            case let .offered(badges, _): if !badges.isEmpty { row["badges"] = badges.map(\.label) }
            }
            rows.append(row)
        }
        scan.drives.forEach { add($0, "offered") }
        if all {
            scan.hidden.forEach { add($0, "hidden") }
            scan.refused.forEach { add($0, "refused") }
        }
        if args.contains("--json") {
            var top: [String: Any] = ["drives": rows]
            if let notice = scan.notice { top["notice"] = notice }
            let data = (try? JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            return (0, String(decoding: data, as: UTF8.self))
        }
        var lines: [String] = []
        if let notice = scan.notice { lines.append(notice) }
        if rows.isEmpty { lines.append(L("No drives to list.")) }
        for r in rows {
            var line = "\(r["device"]!)  \(r["name"]!)  \(formatBytes(r["size"] as? UInt64 ?? 0))  \(r["state"]!)"
            if let b = r["badges"] as? [String] { line += "  [" + b.joined(separator: ", ") + "]" }
            if let why = r["reason"] as? String { line += ": " + why }
            lines.append(line)
        }
        if !all, !(scan.hidden.isEmpty && scan.refused.isEmpty) {
            lines.append(String(format: L("%d more hidden or refused; add --all to see them."), scan.hidden.count + scan.refused.count))
        }
        return (0, lines.joined(separator: "\n"))
    }
}
