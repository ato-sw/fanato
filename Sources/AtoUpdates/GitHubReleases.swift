import Foundation

/// Matches release tags and bundle versions, including the no-leading-zeros rule.
public struct ReleaseVersion: Comparable, Sendable {
    private let components: [Int]

    public init?(_ version: String) {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let values = parts.compactMap { Int($0) }
        guard values.count == 3, values.allSatisfy({ $0 >= 0 }) else { return nil }
        components = values
        guard self.version == version else { return nil }
    }

    public init?(tag: String) {
        guard tag.first == "v" else { return nil }
        self.init(String(tag.dropFirst()))
    }

    public var version: String { components.map(String.init).joined(separator: ".") }
    public var tag: String { "v" + version }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

public struct UpdateRelease: Equatable, Sendable {
    let number: ReleaseVersion
    public var version: String { number.version }
    public var tag: String { number.tag }
    public let releaseURL: URL
    public let appcastURL: URL?
}

enum ReleaseError: Error, Equatable {
    case invalid
    case rateLimited
}

struct GitHubReleases: Sendable {
    let path: String

    init(owner: String, repository: String) {
        // Both are developer-supplied constants. Only accept single path components.
        for component in [owner, repository] {
            precondition(component != "." && component != ".."
                && component.wholeMatch(of: /[a-zA-Z0-9._-]+/) != nil)
        }
        path = "\(owner)/\(repository)"
    }

    var request: URLRequest {
        let url = URL(string: "https://api.github.com/repos/\(path)/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AtoUpdates", forHTTPHeaderField: "User-Agent")
        return request
    }

    func latest() async throws -> UpdateRelease {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request, delegate: DisallowRedirects())
        guard let http = response as? HTTPURLResponse else { throw ReleaseError.invalid }
        let limited = http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
            || http.value(forHTTPHeaderField: "Retry-After") != nil
        return try parse(data, status: http.statusCode, limited: limited)
    }

    private struct Payload: Decodable {
        struct Asset: Decodable { let name: String }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]?
    }

    func parse(_ data: Data, status: Int, limited: Bool = false) throws -> UpdateRelease {
        if (status == 403 && limited) || status == 429 { throw ReleaseError.rateLimited }
        guard status == 200,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              !payload.draft, !payload.prerelease,
              let number = ReleaseVersion(tag: payload.tag_name) else { throw ReleaseError.invalid }
        return release(number, hasAppcast: payload.assets?.contains { $0.name == "appcast.xml" } == true)
    }

    // Never load a URL supplied by the response or stored in preferences.
    func release(_ number: ReleaseVersion, hasAppcast: Bool) -> UpdateRelease {
        let base = "https://github.com/\(path)/releases"
        return UpdateRelease(
            number: number,
            releaseURL: URL(string: "\(base)/tag/\(number.tag)")!,
            appcastURL: hasAppcast ? URL(string: "\(base)/download/\(number.tag)/appcast.xml") : nil
        )
    }
}

private final class DisallowRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
