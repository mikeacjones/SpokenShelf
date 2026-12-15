import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The watch on an account that has no password to hand over: it borrows
/// the phone's access token and asks for another when the server refuses
/// it. Both link ends and the watch's `AuthStore` are real; the server is
/// a stub that accepts only the tokens the test says are good, and the
/// "phone" lends whatever the test gives it.
@MainActor
final class WatchLentTokenTests: XCTestCase {
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var good: Set<String> = []
        private var seen: [String] = []
        func accept(only tokens: String...) { lock.withLock { good = Set(tokens) } }
        var requests: [String] { lock.withLock { seen } }
        func handle(_ request: URLRequest) -> (Int, Data) {
            let token = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst("Bearer ".count))
            lock.withLock { seen.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "") \(token)") }
            guard lock.withLock({ good.contains(token) }) else { return (401, Data("Unauthorized".utf8)) }
            return (200, Data(#"{"id":"u1","username":"sso-user","type":"user"}"#.utf8))
        }
    }

    private var server: Server!
    private var phoneWire: InMemoryWatchLinkTransport!
    private var watchWire: InMemoryWatchLinkTransport!
    private var phoneLink: PhoneSideLink!
    private var watchLink: WatchSideLink!
    private var watchAuth: AuthStore!
    private var watchKeychain: Keychain!
    private var session: WatchAccountSession!
    private var sessionDefaults: UserDefaults!
    private var sessionSuite = ""
    /// What the phone lends next, and what it was asked with.
    private var phoneToken: String? = "t1"
    private var asked: [String?] = []
    private let marker = WatchAccountMarker(kind: .singleSignOn, username: "sso-user", revision: "rev-1")

    override func setUp() async throws {
        server = Server()
        server.accept(only: "t1")
        let server = self.server!
        OfflineURLProtocol.handler = { request in server.handle(request) }
        (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
        watchKeychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.lent.\(UUID().uuidString)")
        watchAuth = AuthStore(keychain: watchKeychain, serverStore: ServerConfigStore(keychain: watchKeychain),
                              clientFactory: { config, token in offlineClient(config: config, token: token) })
        phoneLink = PhoneSideLink(transport: phoneWire)
        phoneLink.lendToken = { [unowned self] refused in
            self.asked.append(refused)
            return self.phoneToken.map {
                WatchLentToken(serverURL: "https://sso.example.com", username: "sso-user", accessToken: $0, revision: "rev-1")
            }
        }
        watchLink = WatchSideLink(transport: watchWire, coverDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        sessionSuite = "lent-\(UUID().uuidString)"
        sessionDefaults = UserDefaults(suiteName: sessionSuite)!
        session = WatchAccountSession(link: watchLink, auth: watchAuth, defaults: sessionDefaults)
        session.lendingTimeout = .milliseconds(400)
        phoneToken = "t1"
        asked = []
    }

    override func tearDown() async throws {
        OfflineURLProtocol.handler = nil
        UserDefaults().removePersistentDomain(forName: sessionSuite)
        for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                    Keychain.Key.username, Keychain.Key.password, Keychain.Key.localURL, Keychain.Key.customHeaders] {
            watchKeychain.delete(key)
        }
    }

    private func eventually(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "\(what) (status: \(session.status))")
    }

    private func signWatchIn() async {
        phoneLink.start(); watchLink.start()
        await session.start()
        phoneLink.publish(account: marker)
        await eventually("the watch signs in on the lent token") { session.status == .signedIn(username: "sso-user") }
    }

    func test_theWatchSignsInOnALentTokenAndKeepsNothingThatCouldRenewIt() async {
        await signWatchIn()
        XCTAssertEqual(watchAuth.token, "t1")
        XCTAssertNil(watchKeychain.get(Keychain.Key.refreshToken), "no refresh token: only the phone renews")
        XCTAssertNil(watchKeychain.get(Keychain.Key.password))
        XCTAssertEqual(asked.count, 1)
        XCTAssertNil(asked.first ?? "x", "the first request names no refused token")
    }

    func test_aRefusedTokenIsReplacedByAskingThePhoneAndTheRequestGoesThrough() async throws {
        await signWatchIn()
        // The token runs out; the phone has renewed to t2.
        server.accept(only: "t2")
        phoneToken = "t2"
        let user: AuthUser = try await watchAuth.client.get("/api/me")
        XCTAssertEqual(user.username, "sso-user", "the request was retried with the new token")
        XCTAssertEqual(watchAuth.token, "t2")
        XCTAssertEqual(asked.last ?? nil, WatchLentToken.fingerprint(of: "t1"), "the phone is told which token was refused, not sent it")
        XCTAssertFalse(server.requests.contains { $0.contains("/auth/refresh") || $0.contains("/login") }, "the watch never renews by itself")
        await eventually("still signed in") { session.status == .signedIn(username: "sso-user") }
    }

    func test_withThePhoneAwayARefusedTokenWaitsAndTheSessionIsKept() async {
        await signWatchIn()
        server.accept(only: "t2")
        phoneToken = "t2"
        phoneWire.setReachable(false)
        do {
            let _: AuthUser = try await watchAuth.client.get("/api/me")
            XCTFail("the server refuses the old token and there is no one to ask")
        } catch {}
        await eventually("it says the phone is needed") { session.status == .needsPhoneToRenew(username: "sso-user") }
        XCTAssertNotEqual(watchAuth.state, .signedOut, "the session is not thrown away: downloaded books still play")
        XCTAssertEqual(watchAuth.token, "t1")

        phoneWire.setReachable(true)
        await eventually("back in reach, it asks and carries on") { session.status == .signedIn(username: "sso-user") }
        XCTAssertEqual(watchAuth.token, "t2")
    }

    /// The watch app is closed and opened again with a token the server
    /// now refuses and the phone away: new objects over the same Keychain
    /// and defaults, as a launch makes them. The session must survive.
    func test_aRelaunchWithARefusedTokenAndThePhoneAwayKeepsTheSession() async {
        await signWatchIn()
        server.accept(only: "t2")
        phoneToken = "t2"
        phoneWire.setReachable(false)

        let relaunchedAuth = AuthStore(keychain: watchKeychain, serverStore: ServerConfigStore(keychain: watchKeychain),
                                       clientFactory: { config, token in offlineClient(config: config, token: token) })
        let relaunched = WatchAccountSession(link: watchLink, auth: relaunchedAuth, defaults: sessionDefaults)
        relaunched.lendingTimeout = .milliseconds(400)
        await relaunched.start()
        XCTAssertNotEqual(relaunchedAuth.state, .signedOut, "not signed out")
        XCTAssertEqual(relaunchedAuth.token, "t1", "and the token is kept, to be replaced when the phone is back")
        XCTAssertEqual(relaunched.status, .needsPhoneToRenew(username: "sso-user"))

        phoneWire.setReachable(true)
        let deadline = Date().addingTimeInterval(5)
        while relaunched.status != .signedIn(username: "sso-user"), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(relaunched.status, .signedIn(username: "sso-user"))
        XCTAssertEqual(relaunchedAuth.token, "t2")
    }

    /// The phone says it has nothing to lend, goes away, and comes back
    /// able to: the watch must ask again, and must not have waited out
    /// its whole timeout for the refusal.
    func test_afterThePhoneCouldNotLendItIsAskedAgainWhenItReturns() async {
        await signWatchIn()
        server.accept(only: "t2")
        phoneToken = nil
        let began = Date()
        do { let _: AuthUser = try await watchAuth.client.get("/api/me"); XCTFail("nothing to retry with") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.3, "the phone's no is an answer: no waiting for the timeout")
        await eventually("it waits on the phone") { session.status == .needsPhoneToRenew(username: "sso-user") }

        phoneWire.setReachable(false)
        phoneToken = "t2"
        phoneWire.setReachable(true)
        await eventually("asked again on its return, and renewed") { session.status == .signedIn(username: "sso-user") }
        XCTAssertEqual(watchAuth.token, "t2")
    }

    /// The phone has no token to lend and the watch is not signed in.
    /// Each "no" used to be answered by asking again at once: 447,397
    /// messages each way in ten seconds.
    func test_aPhoneWithNothingToLendIsNotAskedOverAndOver() async {
        phoneToken = nil
        session.askAgainAfter = 0.5
        phoneLink.start(); watchLink.start()
        await session.start()
        phoneLink.publish(account: marker)
        try? await Task.sleep(for: .milliseconds(1800))
        XCTAssertLessThanOrEqual(asked.count, 6, "asked once, then once per quiet period, not in a loop (asked \(asked.count) times)")
        XCTAssertGreaterThanOrEqual(asked.count, 2, "and it does ask again by itself when the quiet period is over")
        // The phone becomes able to lend: the next asking signs it in.
        phoneToken = "t1"
        await eventually("signed in once the phone can lend") { session.status == .signedIn(username: "sso-user") }
    }

    /// At launch the check of the saved session waits on the phone when
    /// the token is refused. The token arriving must end that wait, not
    /// the timeout.
    func test_aRelaunchWithARefusedTokenAndThePhoneInReachDoesNotWaitOutTheTimeout() async {
        await signWatchIn()
        server.accept(only: "t2")
        phoneToken = "t2"
        let relaunchedAuth = AuthStore(keychain: watchKeychain, serverStore: ServerConfigStore(keychain: watchKeychain),
                                       clientFactory: { config, token in offlineClient(config: config, token: token) })
        let relaunched = WatchAccountSession(link: watchLink, auth: relaunchedAuth, defaults: sessionDefaults)
        relaunched.lendingTimeout = .seconds(5)
        let began = Date()
        await relaunched.start()
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "start returns when the token arrives")
        XCTAssertEqual(relaunchedAuth.token, "t2")
        XCTAssertEqual(relaunched.status, .signedIn(username: "sso-user"))
    }

    func test_aPhoneThatCannotRenewLeavesTheWatchWaitingNotSignedOut() async {
        await signWatchIn()
        server.accept(only: "t2")
        phoneToken = nil          // the phone could not renew (offline itself)
        do {
            let _: AuthUser = try await watchAuth.client.get("/api/me")
            XCTFail("nothing to retry with")
        } catch {}
        XCTAssertTrue(watchAuth.isWaitingForLender)
        XCTAssertNotEqual(watchAuth.state, .signedOut)
    }

    func test_aTokenForAnAccountThePhoneHasLeftIsIgnored() async {
        phoneLink.start(); watchLink.start()
        await session.start()
        phoneLink.publish(account: WatchAccountMarker(kind: .singleSignOn, username: "someone-else", revision: "rev-2"))
        // The phone answers with a token for rev-1.
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(watchAuth.token)
        XCTAssertEqual(watchAuth.state, .signedOut)
    }
}
