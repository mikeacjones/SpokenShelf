import Foundation

public struct ServerConfig: Equatable, Sendable {
    public var url: String
    public var username: String
    /// Optional second address tried first, typically on the home network.
    public var localURL: String = ""
    /// True while the local address answers as the same server.
    public var useLocal = false
    /// Extra headers every request carries (for proxies). Values are
    /// secrets: kept in the Keychain and never logged.
    public var customHeaders: [String: String] = [:]

    public init(
        url: String,
        username: String,
        localURL: String = "",
        useLocal: Bool = false,
        customHeaders: [String: String] = [:]
    ) {
        self.url = url
        self.username = username
        self.localURL = localURL
        self.useLocal = useLocal
        self.customHeaders = customHeaders
    }

    public var primaryURL: URL? { Self.normalize(url) }
    public var localBaseURL: URL? { Self.normalize(localURL) }

    /// The address requests go to now.
    public var baseURL: URL? {
        if useLocal, let local = localBaseURL { return local }
        return primaryURL
    }

    public static func normalize(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // "HTTP://host" is typed as often as "http://host".
        let lowered = trimmed.lowercased()
        let normalized: String
        if lowered.hasPrefix("http://") {
            normalized = "http://" + trimmed.dropFirst("http://".count)
        } else if lowered.hasPrefix("https://") {
            normalized = "https://" + trimmed.dropFirst("https://".count)
        } else {
            normalized = "https://" + trimmed
        }
        guard let url = URL(string: normalized), url.host?.isEmpty == false else { return nil }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        comps.percentEncodedPath = strippingTrailingSlashes(comps.percentEncodedPath)
        return comps.url ?? url
    }

    /// Strips any trailing `/` characters from a URL path component.
    static func strippingTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// Joins an API or asset path onto a server base URL without producing
    /// double slashes when the base URL has a subdirectory with a trailing `/`.
    public static func url(joining path: String, query: [URLQueryItem] = [], to baseURL: URL) -> URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        let basePath = strippingTrailingSlashes(comps.path)
        let trimmed = path.hasPrefix("/") ? path : "/" + path
        comps.path = basePath + trimmed
        if !query.isEmpty { comps.queryItems = query }
        return comps.url
    }
}
