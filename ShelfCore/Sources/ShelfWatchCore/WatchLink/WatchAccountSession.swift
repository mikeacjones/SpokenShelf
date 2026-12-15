import Foundation
import Observation
import ShelfCore

/// Keeps the watch signed in to the account the phone is signed in to,
/// with a session of its own.
///
/// The watch cannot share the phone's tokens: the server replaces the
/// refresh token each time it is used, so two devices on one session would
/// keep signing each other out. Instead the phone says which account it is
/// on (`WatchAccountMarker`, in the context) and hands over the address,
/// user name and password on request (`WatchCredentials`, a live message),
/// and the watch signs in with `AuthStore` and keeps its own tokens in its
/// own Keychain. From then on it refreshes by itself, with or without the
/// phone.
///
/// An account the phone signed in to through single sign-on has no
/// password to hand over. For that one the phone lends its current access
/// token (`WatchLentToken`). The watch uses it until the server refuses
/// it, then asks the phone for another, and never renews one itself; with
/// the phone out of reach it waits, and what is already on the watch
/// still plays.
@Observable
@MainActor
public final class WatchAccountSession {
    public enum Status: Equatable, Sendable {
        /// The phone has not said which account it is on, and the watch
        /// has no session of its own.
        case waitingForPhone
        case signedOut
        /// Credentials are needed and the phone cannot be reached to give
        /// them.
        case needsPhone
        case signingIn
        case signedIn(username: String)
        /// Signed in on a token lent by the phone, which has run out; the
        /// phone is needed for another.
        case needsPhoneToRenew(username: String)
        case failed(String)
    }

    public private(set) var status: Status = .waitingForPhone

    @ObservationIgnored private let link: WatchSideLink
    @ObservationIgnored public let auth: AuthStore
    @ObservationIgnored private let defaults: UserDefaults
    /// The marker revision a credentials request is out for, so one is
    /// asked for at a time.
    @ObservationIgnored private var requestedRevision: String?
    @ObservationIgnored private var isSigningIn = false
    @ObservationIgnored private static let revisionKey = "watch.account.revision"
    /// Whether the session here is on a token lent by the phone. Kept
    /// across launches: the store must know before it first talks to the
    /// server, which is before the phone has said anything.
    @ObservationIgnored private static let lentKey = "watch.account.lent"
    /// When the phone last said it had no token to lend. For a while
    /// after, the watch asks only when a request of its own is refused,
    /// not each time it looks at its state.
    @ObservationIgnored private var refusedAt: Date?
    /// How long after such a "no" before the watch asks again unprompted.
    public var askAgainAfter: TimeInterval = 15

    public init(link: WatchSideLink, auth: AuthStore, defaults: UserDefaults = .standard) {
        self.link = link
        self.auth = auth
        self.defaults = defaults
        link.onAccountChange = { [weak self] in
            // Whatever was being waited for belonged to the account the
            // phone was on.
            self?.answerBorrowers(nil)
            self?.requestedRevision = nil
            self?.reconcile()
        }
        link.onReachabilityChange = { [weak self] in
            // A request that went unanswered while the phone was away is
            // not still out: back in reach, it may be made again.
            self?.requestedRevision = nil
            self?.refusedAt = nil
            self?.reconcile()
        }
        link.onNoTokenToLend = { [weak self] in
            guard let self else { return }
            self.requestedRevision = nil
            let refused = Date()
            self.refusedAt = refused
            self.answerBorrowers(nil)
            self.reconcile()
            // Once, when the quiet period is over: the phone may be able
            // to lend by then, and nothing else might prompt the asking.
            Task { [weak self] in
                guard let wait = self?.askAgainAfter else { return }
                try? await Task.sleep(for: .seconds(wait + 0.05))
                guard let self, self.refusedAt == refused else { return }
                self.reconcile()
            }
        }
        link.onCredentials = { [weak self] credentials in
            Task { await self?.signIn(with: credentials) }
        }
        link.onLentToken = { [weak self] lent in
            Task { await self?.take(lent) }
        }
    }

    /// The revision of the phone's account the watch last signed in with.
    private var signedInRevision: String? {
        get { defaults.string(forKey: Self.revisionKey) }
        set { defaults.set(newValue, forKey: Self.revisionKey) }
    }

    private var isSignedIn: Bool {
        if case .signedIn = auth.state { return true }
        return false
    }

    private var username: String {
        if case .signedIn(let user) = auth.state { return user.username }
        return auth.serverStore.config.username
    }

    /// Restores the watch's own session, then squares it with what the
    /// phone says. Call once at launch.
    public func start() async {
        // Before the first request: a borrowed token the server refuses
        // is a reason to ask the phone, never to sign out.
        if defaults.bool(forKey: Self.lentKey) { installLender() }
        await auth.restore()
        reconcile()
    }

    private func installLender() {
        guard auth.tokenLender == nil else { return }
        auth.tokenLender = { [weak self] rejected in await self?.borrow(rejected: rejected) }
    }

    /// Brings the watch's session in line with the phone's account.
    private func reconcile() {
        guard !isSigningIn else { return }
        // Not before the saved session has been looked at: until then
        // "not signed in" only means "not known yet", and acting on it
        // would throw a good session away.
        if case .loading = auth.state { return }
        guard let marker = link.account else {
            // The phone has not spoken. A session the watch already has
            // stays: the phone may simply be elsewhere.
            if isSignedIn {
                status = auth.isWaitingForLender ? .needsPhoneToRenew(username: username) : .signedIn(username: username)
            } else {
                status = .waitingForPhone
            }
            return
        }
        switch marker.kind {
        case .signedOut:
            answerBorrowers(nil)
            auth.tokenLender = nil
            discardSession()
            status = .signedOut
        case .singleSignOn:
            let justRefused = refusedAt.map { Date().timeIntervalSince($0) < askAgainAfter } ?? false
            // The phone lends its token; this watch must never renew one.
            installLender()
            if isSignedIn, signedInRevision == marker.revision {
                status = auth.isWaitingForLender ? .needsPhoneToRenew(username: username) : .signedIn(username: username)
                // Back in reach with a token that had run out: ask now,
                // not at the next request that happens to fail.
                if auth.isWaitingForLender, link.isPhoneReachable, !justRefused { requestToken(for: marker.revision, refused: auth.token) }
            } else {
                // A session from an earlier account is not this one.
                if isSignedIn || signedInRevision != nil { discardSession() }
                // Not straight after the phone said it has none to lend:
                // asking again at once got the same answer at once, and
                // the two went round hundreds of thousands of times.
                if link.isPhoneReachable, !justRefused {
                    status = .signingIn
                    requestToken(for: marker.revision, refused: nil)
                } else {
                    status = .needsPhone
                }
            }
        case .password:
            auth.tokenLender = nil
            defaults.removeObject(forKey: Self.lentKey)
            if isSignedIn, signedInRevision == marker.revision {
                status = .signedIn(username: username)
            } else if link.isPhoneReachable {
                status = .signingIn
                requestCredentials(for: marker.revision)
            } else {
                // The account changed, or was never set up here, and only
                // the phone has the password.
                status = .needsPhone
            }
        }
    }

    private func discardSession() {
        requestedRevision = nil
        defaults.removeObject(forKey: Self.lentKey)
        guard isSignedIn || auth.hasStoredSession || signedInRevision != nil else { return }
        auth.signOut()
        signedInRevision = nil
    }

    private func requestCredentials(for revision: String) {
        guard requestedRevision != revision else { return }
        requestedRevision = revision
        Task {
            do {
                try await link.requestCredentials()
            } catch {
                // Out of reach after all: ask again when it is back.
                if requestedRevision == revision { requestedRevision = nil }
                reconcile()
            }
        }
    }

    // MARK: A lent token

    /// Requests for a token that are waiting for the phone's answer.
    @ObservationIgnored private var borrowers: [CheckedContinuation<String?, Never>] = []
    /// Counts answers given, so a timeout from an earlier wait does not
    /// end a later one.
    @ObservationIgnored private var borrowRound = 0
    /// How long a request waits for the phone before giving up.
    public var lendingTimeout: Duration = .seconds(10)

    private func requestToken(for revision: String, refused: String?) {
        guard requestedRevision != revision else { return }
        requestedRevision = revision
        Task {
            do {
                try await link.requestToken(refused: refused.map(WatchLentToken.fingerprint(of:)))
                // Delivered. If no answer ever comes (the phone app was
                // closed mid-way), the asking is not left standing for
                // ever: after the wait it may be made again.
                try? await Task.sleep(for: lendingTimeout)
                if requestedRevision == revision {
                    requestedRevision = nil
                    reconcile()
                }
            } catch {
                if requestedRevision == revision { requestedRevision = nil }
                reconcile()
            }
        }
    }

    /// The store's way to another token when the server refuses the one
    /// it has: ask the phone and wait for its answer, a little while.
    private func borrow(rejected: String?) async -> String? {
        guard link.isPhoneReachable else {
            Task { self.reconcile() }
            return nil
        }
        let token: String? = await withCheckedContinuation { continuation in
            borrowers.append(continuation)
            Task {
                do {
                    try await link.requestToken(refused: rejected.map(WatchLentToken.fingerprint(of:)))
                } catch {
                    answerBorrowers(nil)
                }
            }
            let round = borrowRound
            Task {
                try? await Task.sleep(for: lendingTimeout)
                if borrowRound == round { answerBorrowers(nil) }
            }
        }
        Task { self.reconcile() }
        return token
    }

    private func answerBorrowers(_ token: String?) {
        let waiting = borrowers
        borrowers = []
        borrowRound += 1
        for continuation in waiting { continuation.resume(returning: token) }
    }

    private func take(_ lent: WatchLentToken) async {
        // A token for an account the phone has since left is stale.
        guard let marker = link.account, marker.kind == .singleSignOn, marker.revision == lent.revision else { return }
        requestedRevision = nil
        auth.serverStore.setLocalURL(lent.localURL)
        auth.serverStore.setCustomHeaders(lent.customHeaders)
        if !borrowers.isEmpty {
            // A request is waiting on the phone (at launch, the check of
            // the saved session itself). For this account, here is its
            // token; for another, there is none for it, and what follows
            // the check sorts out the change of account. Either way the
            // wait ends now and not at the timeout.
            answerBorrowers(signedInRevision == lent.revision ? lent.accessToken : nil)
        } else if isSignedIn, signedInRevision == lent.revision {
            // Already on this account: a newer token for it.
            auth.acceptLentToken(lent.accessToken)
        } else if !isSigningIn {
            isSigningIn = true
            status = .signingIn
            await auth.adoptLentSession(url: lent.serverURL, username: lent.username, token: lent.accessToken)
            isSigningIn = false
            if isSignedIn {
                signedInRevision = lent.revision
                defaults.set(true, forKey: Self.lentKey)
            } else {
                status = .failed(auth.lastError ?? "Couldn't sign in")
                return
            }
        }
        reconcile()
    }

    private func signIn(with credentials: WatchCredentials) async {
        // Credentials for an account the phone has since left are stale.
        guard let marker = link.account, marker.kind == .password, marker.revision == credentials.revision else { return }
        if isSignedIn, signedInRevision == credentials.revision { return }
        guard !isSigningIn else { return }
        isSigningIn = true
        status = .signingIn
        auth.serverStore.setLocalURL(credentials.localURL)
        auth.serverStore.setCustomHeaders(credentials.customHeaders)
        await auth.signIn(url: credentials.serverURL, username: credentials.username, password: credentials.password)
        isSigningIn = false
        requestedRevision = nil
        if isSignedIn {
            signedInRevision = credentials.revision
        } else {
            status = .failed(auth.lastError ?? "Couldn't sign in")
            return
        }
        // The phone's account may have moved on while this was in flight.
        reconcile()
    }
}
