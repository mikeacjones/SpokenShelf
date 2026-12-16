import Foundation
import Observation

@Observable
@MainActor
public final class AuthStore {
    public enum State: Equatable {
        case loading
        case signedOut
        case signedIn(user: AuthUser)
    }

    public var state: State = .loading
    public var lastError: String?

    private let keychain: Keychain
    private let clientFactory: @Sendable (ServerConfig, String?) -> APIClient
    public private(set) var serverStore: ServerConfigStore
    @ObservationIgnored private var activeRefresh: (id: UUID, task: Task<String?, Never>)?
    /// Bumped whenever the stored session is discarded or replaced. A token
    /// response that started under an older epoch is dropped, so a refresh
    /// that lands after sign-out can't quietly sign the user back in.
    @ObservationIgnored private var sessionEpoch = 0

    public init(
        keychain: Keychain = .init(),
        serverStore: ServerConfigStore = ServerConfigStore(),
        clientFactory: @escaping @Sendable (ServerConfig, String?) -> APIClient = APIClient.default
    ) {
        self.keychain = keychain
        self.serverStore = serverStore
        self.clientFactory = clientFactory
    }

    /// The bearer token for API requests: the current access token, or the
    /// legacy token on servers (or installs) that predate refresh tokens.
    public var token: String? { Self.bearerToken(in: keychain) }

    /// Reads the token straight from the Keychain, so API clients can fetch
    /// the current one from any thread.
    public nonisolated static func bearerToken(in keychain: Keychain) -> String? {
        if let access = keychain.get(Keychain.Key.accessToken), !access.isEmpty { return access }
        return keychain.get(Keychain.Key.token)
    }

    /// A session is saved on this device: the shell can draw from the
    /// cache before the server confirms it.
    public var hasStoredSession: Bool {
        token?.isEmpty == false && serverStore.config.baseURL != nil
    }

    private var refreshToken: String? {
        let value = keychain.get(Keychain.Key.refreshToken)
        return value?.isEmpty == false ? value : nil
    }

    /// A client that always sends the current token and transparently
    /// refreshes it when the server answers 401.
    public var client: APIClient {
        var client = clientFactory(serverStore.config, token)
        client.extraHeaders = serverStore.customHeaders
        client.currentToken = { [keychain] in AuthStore.bearerToken(in: keychain) }
        client.authRecovery = { [weak self] rejected in
            await self?.recoverToken(rejected: rejected)
        }
        // With the session ended there is no token to send: nothing goes
        // out until there is a session again.
        client.isHeld = { [keychain] in keychain.get(Keychain.Key.sessionEnded) != nil }
        return client
    }

    /// A client with no token and no recovery, for the auth endpoints.
    private func bareClient(_ config: ServerConfig? = nil) -> APIClient {
        var client = clientFactory(config ?? serverStore.config, nil)
        client.extraHeaders = serverStore.customHeaders
        return client
    }

    /// Reads `/status` to discover which sign-in methods the server offers and
    /// any custom OpenID button label. Falls back to `.default` if the address
    /// is invalid or `/status` cannot be reached so local sign-in stays usable.
    public func serverAuthOptions(url: String) async -> ServerAuthOptions {
        guard let base = ServerConfig.normalize(url) else { return .default }
        let config = ServerConfig(url: base.absoluteString, username: "")
        return (try? await bareClient(config).get("/status")) ?? .default
    }

    public func restore() async {
        guard let token, !token.isEmpty, serverStore.config.baseURL != nil else {
            // No session, but the account is still here: the server ended
            // it on an earlier run, and the listener has not signed in
            // again yet.
            if keepsAccountWhenSessionEnds, keychain.get(Keychain.Key.sessionEnded) != nil, serverStore.config.baseURL != nil {
                sessionEnded = true
                state = .signedIn(user: offlineUser)
                await retryEndedSession()
            } else {
                keychain.delete(Keychain.Key.sessionEnded)
                state = .signedOut
            }
            return
        }
        // (Not a password the server has already refused: that one is
        // tried on the schedule of retryEndedSession, not at every launch.)
        if refreshToken == nil, tokenLender == nil, passwordRefusals.count == 0 {
            // Signed in before the app used refresh tokens. Swap the legacy
            // token for an access/refresh pair while the saved password can
            // still do it silently. Failure is fine: the legacy token keeps
            // working until the server stops accepting it.
            _ = await reauthenticateWithSavedPassword()
        }
        do {
            let user: AuthUser = try await client.get("/api/me")
            state = .signedIn(user: user)
        } catch APIError.http(let status, _) where (status == 401 || status == 403) && tokenLender != nil && isWaitingForLender {
            // A borrowed token ran out and the lender is away. The session
            // is not over: it resumes when the lender can be asked.
            openWithoutServer()
        } catch APIError.transport {
            openWithoutServer()
        } catch {
            // Refused, or an answer that says nothing (a server error, a
            // proxy's page). The attempt to renew has already run: if it
            // found the session over, it said so, and the account is
            // signed out or kept as it is set to be. If it got no
            // verdict, the tokens are still here and this is no time to
            // show a sign-in screen over an account that may be fine:
            // carry on as when offline, and the next request asks again.
            if sessionEnded {
                // Ended and kept: endSession has set the state.
            } else if keepsAccountWhenSessionEnds, self.token != nil {
                openWithoutServer()
            } else {
                state = .signedOut
            }
        }
    }

    /// Opens the account without the server's word on who the user is.
    /// A store that already knows its user keeps knowing: it may be in
    /// use on screen while something else asks it to restore, and a
    /// server that does not answer that once has not unsaid who they are.
    private func openWithoutServer() {
        if case .signedIn(let user) = state, !user.isOfflinePlaceholder { return }
        state = .signedIn(user: offlineUser)
    }

    private var offlineUser: AuthUser {
        let username = serverStore.config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return AuthUser(id: AuthUser.offlinePlaceholderID, username: username.isEmpty ? "Offline" : username, type: nil)
    }

    public func signIn(url: String, username: String, password: String) async {
        lastError = nil
        sessionEpoch += 1
        let epoch = sessionEpoch
        do {
            // Saved only once the server has taken it: until then the
            // account here, and its token, are still the one before.
            var config = serverStore.config
            config.url = url
            config.useLocal = false
            let user = try await login(username: username, password: password, at: config)
            guard epoch == sessionEpoch else { return }
            try serverStore.save(url: url, username: username, password: password)
            onAccountChange?()
            try store(user)
            sessionBegan()
            state = .signedIn(user: AuthUser(from: user))
        } catch let APIError.http(status, message) {
            lastError = message ?? "Sign-in failed (\(status))"
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Stores the tokens from a sign-in that didn't use a password (single
    /// sign-on). Without a saved password, a refused refresh token ends
    /// the session and the sign-in screen returns, which is correct.
    public func completeExternalSignIn(url: String, user: LoginUser) throws {
        sessionEpoch += 1
        try serverStore.save(url: url, username: user.username)
        onAccountChange?()
        try store(user)
        sessionBegan()
        state = .signedIn(user: AuthUser(from: user))
    }

    // MARK: - A session the server ended

    /// When true, a session the server has ended for good (it refuses the
    /// refresh token and the saved password) does not take the listener
    /// to the sign-in screen. The account stays as it is on this device:
    /// its library and downloads can be used, as when offline, and
    /// `sessionEnded` says that signing in again is needed to sync. The
    /// app sets it; the watch, which gets its sign-in from the phone,
    /// does not.
    @ObservationIgnored public var keepsAccountWhenSessionEnds = false

    /// True from the moment the server ends the session until the
    /// listener signs in again or signs out. Kept across launches.
    public private(set) var sessionEnded = false

    private func endSession() {
        clearTokens()
        guard keepsAccountWhenSessionEnds, serverStore.config.baseURL != nil else {
            state = .signedOut
            return
        }
        try? keychain.set("1", for: Keychain.Key.sessionEnded)
        sessionEnded = true
        state = .signedIn(user: offlineUser)
    }

    private func sessionBegan() {
        keychain.delete(Keychain.Key.passwordRefused)
        renewalPausedUntil = nil
        keychain.delete(Keychain.Key.sessionEnded)
        sessionEnded = false
    }

    /// With the session ended and a password still saved: tries it once
    /// more, quietly. The server may have refused it in a bad moment (a
    /// proxy answering 401 for everything while it restarted), and the
    /// listener should not have to type a password that was right all
    /// along. Called at launch and on return to the foreground.
    ///
    /// A password the server goes on refusing is tried less and less
    /// often and then not at all (after the ending: at once, since the
    /// refusal may have been a passing one, then a minute, ten, an hour,
    /// a day), so that an account with a changed password does not
    /// send a failed sign-in every time the app is opened, which a
    /// server may answer by locking the account out.
    public func retryEndedSession() async {
        guard sessionEnded else { return }
        let refusals = passwordRefusals
        guard refusals.count <= Self.retryGaps.count else { return }
        let gap = refusals.count == 0 ? 0 : Self.retryGaps[refusals.count - 1]
        // (A session ended with no password refused has none saved, and
        // the try does nothing.)
        guard now().timeIntervalSince(refusals.last) >= gap else { return }
        _ = await reauthenticateWithSavedPassword()
    }

    /// How long after each refusal of the saved password the next quiet
    /// try may be made. After the last, none is.
    static let retryGaps: [TimeInterval] = [0, 60, 600, 3600, 86400]
    /// Short: long enough that a burst of requests shares one renewal,
    /// not so long that a server's passing error is felt after it.
    static let renewalPause: TimeInterval = 5
    @ObservationIgnored private var renewalPausedUntil: Date?
    /// The clock, for tests.
    @ObservationIgnored public var now: () -> Date = { Date() }

    /// How many times in a row the server has refused the saved
    /// password, and when it last did. Kept across launches.
    private var passwordRefusals: (count: Int, last: Date) {
        let parts = (keychain.get(Keychain.Key.passwordRefused) ?? "").split(separator: "|")
        guard parts.count == 2, let count = Int(parts[0]), let at = TimeInterval(parts[1]) else { return (0, .distantPast) }
        return (count, Date(timeIntervalSince1970: at))
    }

    private func notePasswordRefused() {
        try? keychain.set("\(passwordRefusals.count + 1)|\(now().timeIntervalSince1970)", for: Keychain.Key.passwordRefused)
    }

    /// An account opened without the server (no connection at launch,
    /// or no verdict from it) is shown under its saved name. Once the
    /// server answers, this asks it who the user is, so that what waits
    /// on a known user (live updates, the account's label) can start
    /// without a relaunch.
    public func confirmUser() async {
        guard case .signedIn(let user) = state, user.isOfflinePlaceholder, !sessionEnded, token != nil else { return }
        if let known: AuthUser = try? await client.get("/api/me") { state = .signedIn(user: known) }
    }

    /// Signs in again to the same server as the same user, with a
    /// password typed now. The saved password is replaced only once the
    /// server has accepted the new one.
    public func signInAgain(password: String) async {
        lastError = nil
        let config = serverStore.config
        sessionEpoch += 1
        let epoch = sessionEpoch
        do {
            let user = try await login(username: config.username, password: password)
            guard epoch == sessionEpoch else { return }
            try serverStore.save(url: config.url, username: config.username, password: password)
            try store(user)
            sessionBegan()
            state = .signedIn(user: AuthUser(from: user))
        } catch APIError.http(let status, _) where status == 401 || status == 403 {
            lastError = "That password wasn't accepted."
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - A borrowed session

    /// Set on a device that has no credentials of its own for the account
    /// (the watch, when the phone signed in through single sign-on): the
    /// way to ask the account's owner for its current access token, given
    /// the one the server just refused. While it is set this store never
    /// refreshes or signs in again by itself, since only the owner may:
    /// the server replaces a refresh token each time it is used, and two
    /// devices using one would keep signing each other out.
    @ObservationIgnored public var tokenLender: (@MainActor (_ rejected: String?) async -> String?)?

    /// True while the borrowed token has been refused and the lender could
    /// not be asked for another. What is already on the device still
    /// plays; talking to the server waits.
    public private(set) var isWaitingForLender = false

    /// Starts a session on a token lent by the account's owner. Nothing
    /// that could renew it is kept here.
    public func adoptLentSession(url: String, username: String, token: String) async {
        lastError = nil
        sessionEpoch += 1
        let epoch = sessionEpoch
        do {
            try serverStore.save(url: url, username: username)
            onAccountChange?()
            try keychain.set(token, for: Keychain.Key.accessToken)
            keychain.delete(Keychain.Key.token)
            keychain.delete(Keychain.Key.refreshToken)
            isWaitingForLender = false
            let user: AuthUser = try await client.get("/api/me")
            guard epoch == sessionEpoch else { return }
            state = .signedIn(user: user)
        } catch APIError.transport {
            guard epoch == sessionEpoch else { return }
            state = .signedIn(user: offlineUser)
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Takes a newer token from the lender for the session already here.
    public func acceptLentToken(_ token: String) {
        guard !token.isEmpty, (try? keychain.set(token, for: Keychain.Key.accessToken)) != nil else { return }
        isWaitingForLender = false
    }

    private func borrow(rejected: String?) async -> String? {
        guard let tokenLender else { return nil }
        let epoch = sessionEpoch
        let lent = await tokenLender(rejected)
        guard epoch == sessionEpoch else { return nil }
        if let lent, !lent.isEmpty, lent != rejected {
            acceptLentToken(lent)
            return lent
        }
        isWaitingForLender = true
        return nil
    }

    /// Called as the account here changes: after a sign-out, and on a
    /// sign-in or a lent session once its address and user are saved
    /// and before its token is, so that nothing still running for the
    /// account before sends with the new one.
    @ObservationIgnored public var onAccountChange: (() -> Void)?

    public func signOut() {
        defer { onAccountChange?() }
        let refresh = refreshToken
        let client = bareClient()
        clearTokens()
        sessionBegan()
        serverStore.clear()
        state = .signedOut
        if let refresh {
            // Best effort: invalidate the session server-side so the refresh
            // token can't be used again.
            Task {
                _ = try? await client.post("/logout", body: EmptyBody(), headers: ["x-refresh-token": refresh]) as EmptyResponse
            }
        }
    }

    // MARK: - Tokens

    /// POST /login asking for the refresh token in the body
    /// (`x-return-tokens`). The caller stores the tokens, after checking
    /// the session wasn't discarded while the request was in flight.
    private func login(username: String, password: String, at config: ServerConfig? = nil) async throws -> LoginUser {
        let resp: LoginResponse = try await bareClient(config).post(
            "/login",
            body: LoginRequest(username: username, password: password),
            headers: ["x-return-tokens": "true"]
        )
        guard resp.user.bearerToken != nil else { throw AuthError.noTokenInResponse }
        return resp.user
    }

    private func store(_ user: LoginUser) throws {
        guard let bearer = user.bearerToken else { throw AuthError.noTokenInResponse }
        if let access = user.accessToken, !access.isEmpty {
            try keychain.set(access, for: Keychain.Key.accessToken)
            keychain.delete(Keychain.Key.token)
        } else {
            // Server older than 2.26: only the legacy token exists.
            try keychain.set(bearer, for: Keychain.Key.token)
            keychain.delete(Keychain.Key.accessToken)
        }
        if let refresh = user.refreshToken, !refresh.isEmpty {
            try keychain.set(refresh, for: Keychain.Key.refreshToken)
        }
    }

    private func clearTokens() {
        sessionEpoch += 1
        keychain.delete(Keychain.Key.token)
        keychain.delete(Keychain.Key.accessToken)
        keychain.delete(Keychain.Key.refreshToken)
    }

    /// Returns a token to retry a 401'd request with. Concurrent callers
    /// share one refresh, because the server rotates the refresh token on
    /// every use and a second parallel refresh would present a stale one.
    public func recoverToken(rejected: String?) async -> String? {
        if let current = token, current != rejected { return current }
        if let activeRefresh { return await activeRefresh.task.value }
        let borrowed = tokenLender != nil
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.activeRefresh?.id == id {
                    self?.activeRefresh = nil
                }
            }
            return borrowed ? await self?.borrow(rejected: rejected) : await self?.refreshOrReauthenticate()
        }
        activeRefresh = (id, task)
        return await task.value
    }

    private enum RefreshOutcome {
        case token(String)
        case rejected
        case unavailable
    }

    private func refreshOrReauthenticate() async -> String? {
        // After a renewal that got no verdict, not again for a little
        // while: every request in a burst would otherwise each cost a
        // refresh and a sign-in against a server that is already busy.
        if let until = renewalPausedUntil, now() < until { return nil }
        let epoch = sessionEpoch
        // With no refresh token there is nothing to refuse: the access
        // token's refusal is the server's word.
        let presented = refreshToken
        let tried = serverStore.storedPassword()
        var refreshRefused = refreshToken == nil
        if let refresh = refreshToken {
            switch await exchange(refreshToken: refresh) {
            case .token(let token): return token
            case .unavailable:
                renewalPausedUntil = now().addingTimeInterval(Self.renewalPause)
                return nil
            case .rejected: refreshRefused = true
            }
        }
        let hasPassword = serverStore.storedPassword()?.isEmpty == false && !serverStore.config.username.isEmpty
        let over: Bool
        switch await reauthenticateWithSavedPassword() {
        case .token(let token): return token
        // The server said no to the password itself.
        case .rejected: over = true
        // Not tried, or tried and not answered (the server busy, or out
        // of reach). With a saved password that is no verdict: the
        // session is not ended on a guess, and the next request asks
        // again. With none, a refused refresh token is the end.
        case .unavailable: over = refreshRefused && !hasPassword
        }
        if over, epoch == sessionEpoch {
            // A refusal is of what was presented. If another holder of
            // this Keychain has signed in since (a new refresh token, a
            // new password), the refusal says nothing about that
            // sign-in, and must not clear it.
            guard keychain.get(Keychain.Key.refreshToken) == presented, serverStore.storedPassword() == tried else {
                return Self.bearerToken(in: keychain)
            }
            endSession()
        } else {
            renewalPausedUntil = now().addingTimeInterval(Self.renewalPause)
        }
        return nil
    }

    private func exchange(refreshToken: String) async -> RefreshOutcome {
        let epoch = sessionEpoch
        do {
            let resp: LoginResponse = try await bareClient().post(
                "/auth/refresh",
                body: EmptyBody(),
                headers: ["x-refresh-token": refreshToken]
            )
            guard epoch == sessionEpoch else { return .unavailable }
            // Another holder of this account's Keychain (the app has one
            // store for the account on screen and may have another
            // sending an account's listening) signed out or renewed
            // while this was on its way. Its word stands: a sign-out is
            // not undone by tokens arriving late.
            guard keychain.get(Keychain.Key.refreshToken) == refreshToken else {
                return Self.bearerToken(in: keychain).map(RefreshOutcome.token) ?? .unavailable
            }
            try store(resp.user)
            return resp.user.bearerToken.map(RefreshOutcome.token) ?? .unavailable
        } catch APIError.http(let status, _) where status == 401 || status == 403 {
            return .rejected
        } catch {
            return .unavailable
        }
    }

    private func reauthenticateWithSavedPassword() async -> RefreshOutcome {
        let username = serverStore.config.username
        guard let password = serverStore.storedPassword(), !password.isEmpty, !username.isEmpty else {
            return .unavailable
        }
        let epoch = sessionEpoch
        do {
            let user = try await login(username: username, password: password)
            // Signed out meanwhile, here or by another holder of the
            // Keychain: the password is gone, and the sign-in is not kept.
            guard epoch == sessionEpoch, serverStore.storedPassword() == password else { return .unavailable }
            try store(user)
            // A session that had been ended has one again.
            if sessionEnded {
                sessionBegan()
                state = .signedIn(user: AuthUser(from: user))
            }
            return user.bearerToken.map(RefreshOutcome.token) ?? .unavailable
        } catch APIError.http(let status, _) where status == 401 || status == 403 {
            notePasswordRefused()
            return .rejected
        } catch {
            return .unavailable
        }
    }

    #if DEBUG
    /// Ends the session as the server would, for UI tests: a server's
    /// access tokens outlive anything a test can do to them. Launch with
    /// `-debugEndSession`.
    public func debugEndSessionIfRequested() {
        // Once per launch, and with the saved password gone too, as when
        // the server has refused it: the account first on screen, not
        // every account the app goes on to open.
        guard ProcessInfo.processInfo.arguments.contains("-debugEndSession"), token != nil, !Self.debugDidEndSession else { return }
        Self.debugDidEndSession = true
        keychain.delete(Keychain.Key.password)
        endSession()
    }

    private static var debugDidEndSession = false

    /// Auto-signs-in using env vars if present. For simulator smoke tests only.
    /// Launch via: SIMCTL_CHILD_SPOKENSHELF_DEBUG_URL=... SIMCTL_CHILD_SPOKENSHELF_DEBUG_USER=...
    /// SIMCTL_CHILD_SPOKENSHELF_DEBUG_PASS=... xcrun simctl launch booted <bundle>
    public func debugAutoLoginIfRequested() async {
        guard case .signedOut = state else { return }
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_DEBUG_URL"],
              let user = env["SPOKENSHELF_DEBUG_USER"],
              let pass = env["SPOKENSHELF_DEBUG_PASS"]
        else { return }
        await signIn(url: url, username: user, password: pass)
    }
    #endif
}

public enum AuthError: LocalizedError {
    case noTokenInResponse

    public var errorDescription: String? {
        switch self {
        case .noTokenInResponse: return "The server's sign-in response did not include a token"
        }
    }
}
