import Foundation

/// Fetching the multi-boot release. Only ever called when the user clicks Download (D5 = 2); the self-test records.
public protocol MultibootFetcher: Sendable {
    func data(from url: URL) async throws -> Data
    func download(from url: URL, to dest: URL) async throws
}

public struct SystemMultibootFetcher: MultibootFetcher {
    public init() {}
    private func session() -> URLSession { URLSession(configuration: .ephemeral) }
    private func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 60)
        // A generic client name: nothing about the user or this Mac.
        r.setValue("macOS-bootable-usb", forHTTPHeaderField: "User-Agent")
        if url.host == "api.github.com" { r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept") }
        return r
    }
    private func check(_ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200 ..< 300).contains(code) else {
            throw NSError(domain: "Download", code: code, userInfo: [NSLocalizedDescriptionKey: String(format: L("The server answered %d."), code)])
        }
    }
    public func data(from url: URL) async throws -> Data {
        let (d, r) = try await session().data(for: request(url))
        try check(r)
        return d
    }
    public func download(from url: URL, to dest: URL) async throws {
        let (tmp, r) = try await session().download(for: request(url))
        try check(r)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
    }
}

extension MultibootRelease {
    /// The whole Download step: the newest release from GitHub's list, its checksum list, the zip, the checks, and the
    /// four files unpacked into `base/<version>`. A version already prepared there is used as it is.
    public static func fetchLatest(fetcher: MultibootFetcher, base: URL,
                                   status: @escaping @Sendable (String) -> Void = { _ in }) async throws -> (prepared: Prepared, alreadyHad: Bool) {
        let latest = try latest(fromAPI: try await fetcher.data(from: latestAPI))
        if let have = load(cacheFolder(base: base, version: latest.version)) { return (have, true) }
        status(String(format: L("Downloading version %@…"), latest.version))
        let sums = String(decoding: try await fetcher.data(from: latest.checksumsURL), as: UTF8.self)
        let tmp = base.appendingPathComponent(".download-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let zip = tmp.appendingPathComponent(zipName(latest.version))
        try await fetcher.download(from: latest.zipURL, to: zip)
        status(L("Checking the download…"))
        let sha = try verify(zip: zip, checksumList: sums, githubDigest: latest.zipDigest)
        return (try prepare(zip: zip, zipSHA256: sha, into: cacheFolder(base: base, version: latest.version)), false)
    }
}
