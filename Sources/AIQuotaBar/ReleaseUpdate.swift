import Foundation

/// A manual, read-only lookup of the current public stable release. We never
/// trust response-provided links, send credentials, or download an installer.
enum ReleaseUpdate {
    static let releases = URL(string: "https://github.com/jixuan-skylake/TokenViewer/releases")!
    private static let endpoint = URL(string: "https://api.github.com/repos/jixuan-skylake/TokenViewer/releases/latest")!

    enum Outcome: Equatable {
        case newer(tag: String, page: URL)
        case noNewerStableRelease(tag: String)
        case noPublicStableRelease
    }

    enum Failure: Error {
        case invalidResponse
        case unavailable
        case rateLimited
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    /// Compare stable three-component versions numerically. Other tags are
    /// unsupported rather than silently coerced into a stable version.
    private static func version(_ tag: String) -> [Int]? {
        let value = tag.hasPrefix("v") ? tag.dropFirst() : tag[...]
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.count <= 9,
                  part.utf8.allSatisfy({ (48...57).contains($0) }),
                  part.count == 1 || part.first != "0" else { return nil }
            return Int(part)
        }
        return numbers.count == 3 ? numbers : nil
    }

    static func evaluate(_ data: Data, status: Int, installed: String) throws -> Outcome {
        if status == 404 { return .noPublicStableRelease }
        if status == 403 || status == 429 { throw Failure.rateLimited }
        guard status == 200 else { throw Failure.unavailable }
        guard data.count <= 1_048_576,
              let release = try? JSONDecoder().decode(Release.self, from: data),
              let current = version(installed) else { throw Failure.invalidResponse }
        if release.draft || release.prerelease { return .noPublicStableRelease }
        guard let candidate = version(release.tag_name) else { throw Failure.invalidResponse }
        if current.lexicographicallyPrecedes(candidate) {
            let page = releases.appendingPathComponent("tag", isDirectory: true)
                .appendingPathComponent(release.tag_name, isDirectory: false)
            return .newer(tag: release.tag_name, page: page)
        }
        return .noNewerStableRelease(tag: release.tag_name)
    }

    static func check(installed: String) async throws -> Outcome {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 14
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(appName, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.url == endpoint else { throw Failure.invalidResponse }
        return try evaluate(data, status: response.statusCode, installed: installed)
    }
}
