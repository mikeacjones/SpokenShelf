import Foundation
import AuthenticationServices
import CryptoKit
import ShelfCore
import UIKit

/// Single sign-on through the server's OpenID mobile flow (checked against
/// AudiobookShelf 2.38.0, server/Auth.js and server/auth/OidcAuthStrategy.js):
///
/// 1. `GET /auth/openid?response_type=code&redirect_uri=audiobookshelf://oauth
///    &code_challenge=…&code_challenge_method=S256&state=…` answers with a
///    redirect to the identity provider and sets the session cookies. This
///    request goes through our own cookie-keeping URLSession, not the
///    browser, because step 3 needs the same session.
/// 2. The provider's page opens in `ASWebAuthenticationSession`; after
///    login the server's `/auth/openid/mobile-redirect` sends the browser
///    to `audiobookshelf://oauth?code=…&state=…`.
/// 3. `GET /auth/openid/callback?state=…&code=…&code_verifier=…` on the same
///    session answers with the user and, because the auth method is
///    "openid-mobile", the access and refresh tokens.
///
/// The redirect URI must be in the server's allowed mobile redirect URIs;
/// `audiobookshelf://oauth` is the server's default.
@MainActor
final class OpenIDSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let redirectURI = "audiobookshelf://oauth"
    static let callbackScheme = "audiobookshelf"

    private let base: URL
    private let headers: [String: String]
    private let session: URLSession
    private var webSession: ASWebAuthenticationSession?

    init(base: URL, headers: [String: String]) {
        self.base = base
        self.headers = headers
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        // The ephemeral configuration's own cookie store: one made with
        // HTTPCookieStorage() keeps nothing, and the server's session
        // cookie would not come back with the callback.
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    nonisolated static func pkcePair() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = base64URL(Data(bytes))
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        return (verifier, challenge)
    }

    nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Runs the whole flow and returns the signed-in user with tokens.
    /// `browse` stands in for the browser in tests: given the provider's
    /// page, it returns the callback URL.
    func run(browse: ((URL) async throws -> URL)? = nil) async throws -> LoginUser {
        let (verifier, challenge) = Self.pkcePair()
        let state = Self.base64URL(Data((0..<16).map { _ in UInt8.random(in: 0...255) }))

        var start = URLComponents(url: base.appendingPathComponent("auth/openid"), resolvingAgainstBaseURL: false)!
        start.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ]
        let (data, response) = try await session.data(for: request(start.url!))
        guard let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"), let providerURL = URL(string: location, relativeTo: base)
        else {
            throw OpenIDError.server(String(data: data, encoding: .utf8)?.prefix(200).description ?? "The server didn't start single sign-on")
        }

        let page = providerURL.absoluteURL
        let callback = if let browse { try await browse(page) } else { try await authenticate(at: page) }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = items.first(where: { $0.name == "error" })?.value { throw OpenIDError.server(error) }
        guard items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value else { throw OpenIDError.stateMismatch }

        var finish = URLComponents(url: base.appendingPathComponent("auth/openid/callback"), resolvingAgainstBaseURL: false)!
        finish.queryItems = [.init(name: "state", value: state), .init(name: "code", value: code), .init(name: "code_verifier", value: verifier)]
        var finishRequest = request(finish.url!)
        finishRequest.setValue("true", forHTTPHeaderField: "x-return-tokens")
        let (body, finishResponse) = try await session.data(for: finishRequest)
        guard let status = (finishResponse as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw OpenIDError.server(String(data: body, encoding: .utf8)?.prefix(200).description ?? "Sign-in was refused")
        }
        let login = try JSONDecoder().decode(LoginResponse.self, from: body)
        guard login.user.bearerToken != nil else { throw AuthError.noTokenInResponse }
        return login.user
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func authenticate(at url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let web = ASWebAuthenticationSession(url: url, callback: .customScheme(Self.callbackScheme)) { callback, error in
                if let callback { continuation.resume(returning: callback) }
                else { continuation.resume(throwing: error ?? OpenIDError.cancelled) }
            }
            web.presentationContextProvider = self
            web.prefersEphemeralWebBrowserSession = false
            webSession = web
            web.start()
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let key = scenes.compactMap(\.keyWindow).first { return key }
            // Sign-in is started from a visible screen, so a scene exists.
            guard let scene = scenes.first else { preconditionFailure("Single sign-on needs a window scene") }
            return UIWindow(windowScene: scene)
        }
    }
}

/// Keeps the first response's redirect (and its cookies) instead of
/// following it to the identity provider.
final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

enum OpenIDError: LocalizedError {
    case server(String)
    case stateMismatch
    case cancelled

    var errorDescription: String? {
        switch self {
        case .server(let message): message
        case .stateMismatch: "Single sign-on returned an unexpected response"
        case .cancelled: "Sign-in was cancelled"
        }
    }
}

extension AuthStore {
    /// Whether the server lists OpenID among its sign-in methods.
    func serverOffersOpenID(url: String) async -> Bool {
        guard let base = ServerConfig.normalize(url) else { return false }
        var client = APIClient.default(config: ServerConfig(url: base.absoluteString, username: ""), token: nil)
        client.extraHeaders = serverStore.customHeaders
        struct Status: Decodable { let authMethods: [String]? }
        let status: Status? = try? await client.get("/status")
        return status?.authMethods?.contains("openid") == true
    }

    /// - Parameter expecting: when signing in again to an account that
    ///   is already on this phone, the user it must be. The provider
    ///   decides who signs in; anyone else's session is not taken, and
    ///   nothing of theirs is stored.
    func signInWithOpenID(url: String, expecting: String? = nil, browse: ((URL) async throws -> URL)? = nil) async {
        guard let base = ServerConfig.normalize(url) else { return }
        lastError = nil
        do {
            let user = try await OpenIDSignIn(base: base, headers: serverStore.customHeaders).run(browse: browse)
            if let expecting, user.username.caseInsensitiveCompare(expecting) != .orderedSame {
                lastError = "That signed in as \(user.username). Sign in as \(expecting), or sign out of this account first."
                return
            }
            try completeExternalSignIn(url: url, user: user)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // The user closed the sheet: nothing to say.
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // A server's error page is not a message for a person.
            lastError = message.contains("<") ? "Single sign-on didn't work on this server." : message
        }
    }
}
