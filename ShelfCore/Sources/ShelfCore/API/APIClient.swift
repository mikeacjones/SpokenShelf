import Foundation

public struct APIClient: Sendable {
    public let baseURL: URL
    public let token: String?
    public private(set) var session: URLSession
    public let decoder: JSONDecoder
    public let encoder: JSONEncoder
    /// The server's custom headers, added to every request. Never logged.
    public var extraHeaders: [String: String] = [:]

    /// When set, supplies the bearer token for each request instead of the
    /// `token` snapshot. Access tokens expire (one hour by default on
    /// AudiobookShelf 2.26+), so long-lived clients must read the current one.
    public var currentToken: (@Sendable () -> String?)?

    /// Called with the rejected token when the server answers 401. Returns a
    /// replacement token to retry the request with, or nil when the session
    /// can't be recovered.
    public var authRecovery: (@Sendable (String?) async -> String?)?

    /// When set and true, nothing is sent: every request fails as it
    /// would with no connection. For a session the server has ended,
    /// where a request could only go out with no token and be refused.
    public var isHeld: (@Sendable () -> Bool)?

    public init(
        baseURL: URL,
        token: String?,
        session: URLSession,
        decoder: JSONDecoder,
        encoder: JSONEncoder,
        extraHeaders: [String: String] = [:],
        currentToken: (@Sendable () -> String?)? = nil,
        authRecovery: (@Sendable (String?) async -> String?)? = nil
    ) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
        self.decoder = decoder
        self.encoder = encoder
        self.extraHeaders = extraHeaders
        self.currentToken = currentToken
        self.authRecovery = authRecovery
    }

    /// One session for every client. `AuthStore.client` builds a new
    /// `APIClient` per call, and a `URLSession` per client is never
    /// invalidated.
    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.waitsForConnectivity = false
        // No cookies. The server sets a refresh-token cookie for its web
        // client and reads it ahead of the header this app sends; one
        // jar for every account would hand the server the last
        // account's cookie with another account's request, and signing
        // one account out would end the other's session.
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg)
    }()

    /// The same, for the few requests the server answers only after
    /// asking someone else (a search of a book source), which can take
    /// most of a minute.
    private static let patientSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 90
        cfg.waitsForConnectivity = false
        // No cookies, as above.
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg)
    }()

    public static func `default`(config: ServerConfig, token: String?) -> APIClient {
        let base = config.baseURL ?? URL(string: "https://invalid.local")!
        return APIClient(
            baseURL: base,
            token: token,
            session: sharedSession,
            decoder: JSONDecoder(),
            encoder: JSONEncoder(),
            extraHeaders: config.customHeaders
        )
    }

    /// The token requests are sent with right now.
    public var bearerToken: String? {
        let value = currentToken?() ?? token
        return value?.isEmpty == false ? value : nil
    }

    public func url(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL
        }
        let trimmed = path.hasPrefix("/") ? path : "/" + path
        comps.path = (comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).isEmpty
            ? trimmed
            : comps.path + trimmed
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw APIError.invalidURL }
        return url
    }

    private func request(_ method: String, path: String, query: [URLQueryItem], body: Data?, headers: [String: String] = [:]) throws -> URLRequest {
        let url = try url(path, query: query)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in extraHeaders {
            req.setValue(value, forHTTPHeaderField: name)
        }
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        if let token = bearerToken {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        for (name, value) in headers {
            req.setValue(value, forHTTPHeaderField: name)
        }
        return req
    }

    private func perform(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if isHeld?() == true {
            throw APIError.transport(underlying: URLError(.userAuthenticationRequired))
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw APIError.transport(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.http(status: -1, message: "Invalid response")
        }
        return (data, http)
    }

    private func send<R: Decodable>(_ req: URLRequest, as: R.Type = R.self) async throws -> R {
        var (data, http) = try await perform(req)
        if http.statusCode == 401,
           let authRecovery,
           let sent = req.value(forHTTPHeaderField: "Authorization"),
           let fresh = await authRecovery(String(sent.dropFirst("Bearer ".count))),
           "Bearer \(fresh)" != sent {
            var retry = req
            retry.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
            (data, http) = try await perform(retry)
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8)
            throw APIError.http(status: http.statusCode, message: message?.prefix(500).description)
        }
        do {
            if R.self == EmptyResponse.self {
                return EmptyResponse() as! R
            }
            return try decoder.decode(R.self, from: data)
        } catch {
            throw APIError.decoding(underlying: error)
        }
    }

    public func get<R: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> R {
        let req = try request("GET", path: path, query: query, body: nil)
        return try await send(req)
    }

    /// A GET that waits up to a minute and a half for its answer.
    public func getPatiently<R: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> R {
        var patient = self
        // Only in place of the app's own session: a session a test or
        // the demo supplied answers by itself and is kept.
        if session === Self.sharedSession { patient.session = Self.patientSession }
        let req = try patient.request("GET", path: path, query: query, body: nil)
        return try await patient.send(req)
    }

    public func post<B: Encodable, R: Decodable>(_ path: String, body: B, query: [URLQueryItem] = [], headers: [String: String] = [:]) async throws -> R {
        let data = try encoder.encode(body)
        let req = try request("POST", path: path, query: query, body: data, headers: headers)
        return try await send(req)
    }

    public func patch<B: Encodable, R: Decodable>(_ path: String, body: B, query: [URLQueryItem] = []) async throws -> R {
        let data = try encoder.encode(body)
        let req = try request("PATCH", path: path, query: query, body: data)
        return try await send(req)
    }

    public func delete(_ path: String) async throws {
        let req = try request("DELETE", path: path, query: [], body: nil)
        _ = try await send(req) as EmptyResponse
    }
}

public struct EmptyResponse: Decodable, Sendable {}

public struct EmptyBody: Encodable, Sendable {
    public init() {}
}
