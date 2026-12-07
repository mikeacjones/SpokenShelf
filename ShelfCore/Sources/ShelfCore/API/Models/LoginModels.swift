import Foundation

public struct LoginRequest: Encodable, Sendable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public struct LoginResponse: Decodable, Sendable {
    public let user: LoginUser
}

public struct LoginUser: Decodable, Sendable {
    public let id: String
    public let username: String
    public let type: String?
    /// Legacy non-expiring token. Deprecated in AudiobookShelf 2.26.0 and
    /// due to be removed, so it is only a fallback for older servers.
    public let token: String?
    /// Short-lived JWT (AudiobookShelf 2.26+).
    public let accessToken: String?
    /// Only present when the request carried `x-return-tokens: true`
    /// (login) or `x-refresh-token` (refresh).
    public let refreshToken: String?

    public var bearerToken: String? {
        if let accessToken, !accessToken.isEmpty { return accessToken }
        if let token, !token.isEmpty { return token }
        return nil
    }
}

public struct AuthUser: Decodable, Equatable, Sendable {
    public static let offlinePlaceholderID = "offline"

    public let id: String
    public let username: String
    public let type: String?

    /// True when this user is the local placeholder created while offline
    /// or when a session ended without server verification.
    public var isOfflinePlaceholder: Bool { id == Self.offlinePlaceholderID }

    public init(id: String, username: String, type: String?) {
        self.id = id
        self.username = username
        self.type = type
    }

    public init(from login: LoginUser) {
        self.id = login.id
        self.username = login.username
        self.type = login.type
    }
}
