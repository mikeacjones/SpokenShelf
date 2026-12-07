import Foundation

/// Asks an address whether an Audiobookshelf server answers there, before
/// any credentials are sent. It reads `/status`, which the server serves
/// without signing in.
public struct ServerProbe: Sendable {
    public enum Result: Equatable, Sendable {
        /// Audiobookshelf answered; its version when it said one.
        case reachable(version: String?)
        /// Something answered, but not as Audiobookshelf: a different
        /// site, a proxy's sign-in page, or a wrong path.
        case notAudiobookshelf(status: Int)
        /// Nothing answered: the reason, as the system words it.
        case unreachable(reason: String)
        /// The text is not an address.
        case invalidAddress

        public var isReachable: Bool {
            if case .reachable = self { return true }
            return false
        }

        /// One line for the sign-in screen.
        public var message: String {
            switch self {
            case .reachable(let version?): "Audiobookshelf \(version) answered."
            case .reachable(nil): "Audiobookshelf answered."
            case .notAudiobookshelf(let status):
                "Something answered (HTTP \(status)), but not as an Audiobookshelf server. Check the address, port and any path."
            case .unreachable(let reason): "No answer. \(reason)"
            case .invalidAddress: "That isn't an address. Try audiobooks.example.com or http://192.168.1.10:13378."
            }
        }
    }

    private struct Status: Decodable {
        let app: String?
        let serverVersion: String?
    }

    /// Short timeouts: this is a button someone is waiting on.
    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private let session: URLSession

    public init(session: URLSession = ServerProbe.defaultSession) {
        self.session = session
    }

    /// `address` is as typed: a scheme is added the way sign-in adds it.
    /// `headers` are the custom headers a proxy may need.
    public func check(_ address: String, headers: [String: String] = [:]) async -> Result {
        guard let base = ServerConfig.normalize(address) else { return .invalidAddress }
        var request = URLRequest(url: base.appendingPathComponent("status"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code), let status = try? JSONDecoder().decode(Status.self, from: data),
                  status.app?.lowercased() == "audiobookshelf" else {
                return .notAudiobookshelf(status: code)
            }
            return .reachable(version: status.serverVersion?.nonEmptyString)
        } catch {
            return .unreachable(reason: (error as? URLError).map(Self.reason) ?? error.localizedDescription)
        }
    }

    /// The common failures in words that say what to check.
    public static func reason(_ error: URLError) -> String {
        switch error.code {
        case .timedOut: "The address did not respond in time."
        case .cannotFindHost, .dnsLookupFailed: "That host name could not be found."
        case .cannotConnectToHost: "The host refused the connection. Check the port."
        case .notConnectedToInternet, .networkConnectionLost: "This iPhone is offline."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            "The secure connection failed. If the server uses plain HTTP, start the address with http://."
        case .appTransportSecurityRequiresSecureConnection: "The address needs https://."
        default: error.localizedDescription
        }
    }
}

extension String {
    public var nonEmptyString: String? { isEmpty ? nil : self }
}

/// Sign-in options reported by the server's `/status` endpoint.
/// Defaults to allowing local sign-in without OpenID so unreachable or older
/// servers stay usable while the check is pending or fails.
public struct ServerAuthOptions: Equatable, Sendable, Decodable {
    public let allowsLocal: Bool
    public let allowsOpenID: Bool
    public let openIDButtonText: String?

    public static let `default` = ServerAuthOptions(allowsLocal: true, allowsOpenID: false, openIDButtonText: nil)

    public init(allowsLocal: Bool, allowsOpenID: Bool, openIDButtonText: String? = nil) {
        self.allowsLocal = allowsLocal
        self.allowsOpenID = allowsOpenID
        let trimmed = openIDButtonText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.openIDButtonText = trimmed?.isEmpty == false ? trimmed : nil
    }

    public func openIDButtonLabel(fallback: String) -> String {
        openIDButtonText ?? fallback
    }

    /// Whether local sign-in can be submitted. Password may be empty for
    /// passwordless Audiobookshelf accounts.
    public func canSubmitLocal(url: String, username: String, isSubmitting: Bool) -> Bool {
        allowsLocal
            && !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSubmitting
    }

    public func canSubmitOpenID(url: String, isSubmitting: Bool) -> Bool {
        allowsOpenID
            && !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSubmitting
    }

    private enum CodingKeys: String, CodingKey {
        case authMethods
        case authFormData
    }

    private struct AuthFormData: Decodable {
        let authOpenIDButtonText: String?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let methods = try container.decodeIfPresent([String].self, forKey: .authMethods)?
            .map { $0.lowercased() } ?? []
        let formData = try container.decodeIfPresent(AuthFormData.self, forKey: .authFormData)
        let hasOpenID = methods.contains("openid")
        let hasLocal = methods.contains("local")
        self.init(
            allowsLocal: !hasOpenID || hasLocal,
            allowsOpenID: hasOpenID,
            openIDButtonText: formData?.authOpenIDButtonText
        )
    }
}
