import Foundation

/// A release found on the update feed (GitHub releases API).
public struct ReleaseInfo: Equatable, Sendable {
    public var version: String
    public var notes: String
    public var pageURL: URL?
    public var downloadURL: URL?
    public var isPrerelease: Bool
}

public enum Updates {
    /// Compares dotted versions numerically ("0.10.0" > "0.9.2"); a leading "v" is ignored.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// The newest release in a GitHub releases list (drafts skipped; pre-releases only when wanted).
    public static func latest(fromGitHubJSON data: Data, includeBetas: Bool) -> ReleaseInfo? {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var best: ReleaseInfo?
        for r in list {
            if r["draft"] as? Bool == true { continue }
            let pre = r["prerelease"] as? Bool ?? false
            if pre && !includeBetas { continue }
            guard let tag = r["tag_name"] as? String else { continue }
            let dmg = (r["assets"] as? [[String: Any]] ?? []).first { ($0["name"] as? String)?.hasSuffix(".dmg") == true }
            let info = ReleaseInfo(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")),
                                   notes: r["body"] as? String ?? "",
                                   pageURL: (r["html_url"] as? String).flatMap(URL.init(string:)),
                                   downloadURL: (dmg?["browser_download_url"] as? String).flatMap(URL.init(string:)),
                                   isPrerelease: pre)
            if best == nil || isNewer(info.version, than: best!.version) { best = info }
        }
        return best
    }

    /// Whether a scheduled check is due. The first check waits a little after launch (B-P13.7).
    public static func isDue(interval: UpdateInterval, lastCheck: Date?, now: Date = Date()) -> Bool {
        let gap: TimeInterval
        switch interval {
        case .never: return false
        case .daily: gap = 86_400
        case .weekly: gap = 7 * 86_400
        case .monthly: gap = 30 * 86_400
        }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= gap
    }

    /// Fetches the feed. Only ever called from the app (never from a self-test).
    public static func fetch(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("\(AppInfo.name.replacingOccurrences(of: " ", with: ""))/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
