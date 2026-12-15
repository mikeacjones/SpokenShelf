import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The account handoff: the phone says which account it is on and hands
/// over the credentials, and the watch signs in for itself. Both ends are
/// real (`WatchAccount`, `PhoneSideLink`, `WatchSideLink`,
/// `WatchAccountSession`, `AuthStore`), joined in memory, signing in to
/// the in-process demo server.
@MainActor
final class WatchAccountTests: XCTestCase {
    private var phoneWire: InMemoryWatchLinkTransport!
    private var watchWire: InMemoryWatchLinkTransport!
    private var phoneLink: PhoneSideLink!
    private var watchLink: WatchSideLink!
    private var phoneAuth: AuthStore!
    private var watchAuth: AuthStore!
    private var watchKeychain: Keychain!
    private var phoneKeychain: Keychain!
    private var session: WatchAccountSession!
    private var defaults: UserDefaults!
    /// How many times the watch was handed credentials.
    private var handoffs = 0

    override func setUp() async throws {
        (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
        defaults = UserDefaults(suiteName: "watch-account-\(UUID().uuidString)")!
        phoneKeychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.phone.\(UUID().uuidString)")
        watchKeychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)")
        phoneAuth = AuthStore(keychain: phoneKeychain, serverStore: ServerConfigStore(keychain: phoneKeychain), clientFactory: DemoMode.clientFactory)
        watchAuth = AuthStore(keychain: watchKeychain, serverStore: ServerConfigStore(keychain: watchKeychain), clientFactory: DemoMode.clientFactory)
        phoneLink = PhoneSideLink(transport: phoneWire)
        phoneLink.credentials = { [unowned self] in
            self.handoffs += 1
            return WatchAccount.credentials(auth: self.phoneAuth, isDemo: false, defaults: self.defaults)
        }
        watchLink = WatchSideLink(transport: watchWire, coverDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        session = WatchAccountSession(link: watchLink, auth: watchAuth, defaults: defaults)
        handoffs = 0
    }

    override func tearDown() async throws {
        for keychain in [phoneKeychain!, watchKeychain!] {
            for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                        Keychain.Key.username, Keychain.Key.password, Keychain.Key.localURL, Keychain.Key.customHeaders] {
                keychain.delete(key)
            }
        }
    }

    private func signPhoneIn(password: String = DemoMode.password) async {
        await phoneAuth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: password)
    }

    /// What `WatchBridge` does when the phone's account changes.
    private func publishPhoneAccount() {
        phoneLink.publish(account: WatchAccount.marker(auth: phoneAuth, isDemo: false, defaults: defaults))
    }

    private func eventually(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "\(what) (status: \(session.status))")
    }

    private var watchIsSignedIn: Bool {
        if case .signedIn = watchAuth.state { return true }
        return false
    }

    // MARK: Signing in

    func test_theWatchSignsInWithNoTypingAndKeepsItsOwnTokens() async throws {
        await signPhoneIn()
        phoneLink.start()
        watchLink.start()
        await session.start()
        XCTAssertEqual(session.status, .waitingForPhone, "nothing yet from the phone")

        publishPhoneAccount()
        await eventually("the watch signs in") { session.status == .signedIn(username: DemoMode.username) }
        XCTAssertTrue(watchIsSignedIn)
        XCTAssertNotNil(watchAuth.token, "the watch holds a token of its own")
        XCTAssertEqual(watchKeychain.get(Keychain.Key.password), DemoMode.password, "kept in the watch's Keychain so it can sign back in alone")
        XCTAssertEqual(watchAuth.serverStore.config.url, DemoMode.baseURLString)
    }

    func test_aWatchAppInstalledAfterThePhoneSignedInAsksAndSignsIn() async {
        await signPhoneIn()
        phoneLink.start()
        publishPhoneAccount()
        XCTAssertEqual(handoffs, 0, "no watch app to hand anything to")

        watchLink.start()
        await session.start()
        await eventually("the watch asks the phone and signs in") { session.status == .signedIn(username: DemoMode.username) }
        XCTAssertEqual(handoffs, 1)
    }

    func test_customHeadersAndTheLocalAddressComeAcross() async {
        await signPhoneIn()
        phoneAuth.serverStore.setCustomHeaders(["X-Proxy-Key": "secret"])
        phoneAuth.serverStore.setLocalURL("http://192.168.1.20:13378")
        phoneLink.start(); watchLink.start()
        await session.start()
        publishPhoneAccount()
        await eventually("the watch signs in") { watchIsSignedIn }
        XCTAssertEqual(watchAuth.serverStore.config.customHeaders, ["X-Proxy-Key": "secret"])
        XCTAssertEqual(watchAuth.serverStore.config.localURL, "http://192.168.1.20:13378")
    }

    func test_anUnchangedAccountIsNotSignedInAgainOnTheNextLaunch() async {
        await signPhoneIn()
        phoneLink.start(); watchLink.start()
        await session.start()
        publishPhoneAccount()
        await eventually("the watch signs in") { watchIsSignedIn }
        let token = watchAuth.token
        let before = handoffs

        // A later launch of the watch app: a new session object over the
        // same Keychain and defaults.
        let relaunched = WatchAccountSession(link: watchLink, auth: watchAuth, defaults: defaults)
        await relaunched.start()
        XCTAssertEqual(relaunched.status, .signedIn(username: DemoMode.username))
        XCTAssertEqual(handoffs, before, "no credentials were asked for")
        XCTAssertEqual(watchAuth.token, token)
    }

    // MARK: Following the phone

    func test_signingOutOnThePhoneSignsTheWatchOut() async {
        await signPhoneIn()
        phoneLink.start(); watchLink.start()
        await session.start()
        publishPhoneAccount()
        await eventually("the watch signs in") { watchIsSignedIn }

        phoneAuth.signOut()
        publishPhoneAccount()
        await eventually("the watch signs out") { session.status == .signedOut }
        XCTAssertEqual(watchAuth.state, .signedOut)
        XCTAssertNil(watchAuth.token)
        XCTAssertNil(watchKeychain.get(Keychain.Key.password))
    }

    func test_signOutReachesAWatchThatWasOutOfReachAtTheTime() async {
        await signPhoneIn()
        phoneLink.start(); watchLink.start()
        await session.start()
        publishPhoneAccount()
        await eventually("the watch signs in") { watchIsSignedIn }

        phoneWire.setReachable(false)
        phoneAuth.signOut()
        publishPhoneAccount()
        await eventually("the sign-out still arrives, through the context") { session.status == .signedOut }
    }

    func test_aChangedAccountSignsTheWatchInAgain() async {
        await signPhoneIn()
        phoneLink.start(); watchLink.start()
        await session.start()
        publishPhoneAccount()
        await eventually("the watch signs in") { watchIsSignedIn }
        let first = handoffs

        // Anything that changes how the phone signs in changes the
        // revision: here, a header the proxy now requires.
        phoneAuth.serverStore.setCustomHeaders(["X-Proxy-Key": "rotated"])
        publishPhoneAccount()
        await eventually("the watch picks up the change") { watchAuth.serverStore.config.customHeaders == ["X-Proxy-Key": "rotated"] }
        await eventually("and is signed in") { session.status == .signedIn(username: DemoMode.username) }
        XCTAssertGreaterThan(handoffs, first)
    }

    func test_aNewAccountWhileThePhoneIsOutOfReachWaitsForIt() async {
        phoneLink.start(); watchLink.start()
        await session.start()
        phoneWire.setReachable(false)
        await signPhoneIn()
        publishPhoneAccount()
        await eventually("the watch knows it needs the phone") { session.status == .needsPhone }
        XCTAssertFalse(watchIsSignedIn)

        phoneWire.setReachable(true)
        await eventually("back in reach, it signs in") { session.status == .signedIn(username: DemoMode.username) }
    }

    func test_changingToASingleSignOnAccountDropsTheEarlierSessionAndAsksForAToken() async {
        await signPhoneIn()
        phoneLink.start(); watchLink.start()
        await session.start()
        publishPhoneAccount()
        await eventually("the watch signs in") { watchIsSignedIn }

        // No token is lent in this test: the phone has nothing to answer with.
        phoneLink.publish(account: WatchAccountMarker(kind: .singleSignOn, username: "sso-user", revision: "r2"))
        await eventually("the earlier account's session is dropped") { watchAuth.state == .signedOut }
        XCTAssertEqual(session.status, .signingIn, "and it waits on the phone for a token")
        XCTAssertNil(watchKeychain.get(Keychain.Key.password), "nothing of the earlier account is kept")
    }

    func test_thePhoneLendsATokenOnlyForAnAccountWithNoPasswordAndRenewsARefusedOne() async throws {
        await signPhoneIn()
        let withPassword = await WatchAccount.lentToken(auth: phoneAuth, isDemo: false, refused: nil, defaults: defaults)
        XCTAssertNil(withPassword, "an account with a password hands that over instead")

        phoneKeychain.delete(Keychain.Key.password)
        let current = try XCTUnwrap(phoneAuth.token)
        let firstLent = await WatchAccount.lentToken(auth: phoneAuth, isDemo: false, refused: nil, defaults: defaults)
        let lent = try XCTUnwrap(firstLent)
        XCTAssertEqual(lent.accessToken, current)
        XCTAssertEqual(lent.revision, WatchAccount.marker(auth: phoneAuth, isDemo: false, defaults: defaults).revision)

        let other = await WatchAccount.lentToken(auth: phoneAuth, isDemo: false, refused: "not-this-token", defaults: defaults)
        XCTAssertEqual(other?.accessToken, current, "a token the phone no longer holds was refused: the current one is the answer")

        let afterRefusal = await WatchAccount.lentToken(auth: phoneAuth, isDemo: false, refused: WatchLentToken.fingerprint(of: current), defaults: defaults)
        let renewed = try XCTUnwrap(afterRefusal)
        XCTAssertNotEqual(renewed.accessToken, current, "the phone renewed it, as only the phone may")
        XCTAssertEqual(phoneAuth.token, renewed.accessToken)
    }

    // MARK: Things going wrong

    func test_aWrongPasswordLeavesTheWatchSignedOutWithTheReason() async {
        phoneLink.start(); watchLink.start()
        await session.start()
        phoneLink.credentials = {
            WatchCredentials(serverURL: DemoMode.baseURLString, username: DemoMode.username, password: "wrong", revision: "r1")
        }
        phoneLink.publish(account: WatchAccountMarker(kind: .password, username: DemoMode.username, revision: "r1"))
        await eventually("the failure is reported") { if case .failed = session.status { true } else { false } }
        XCTAssertFalse(watchIsSignedIn)
        XCTAssertNil(watchAuth.token)
    }

    func test_credentialsForAnAccountThePhoneHasLeftAreIgnored() async {
        phoneLink.start(); watchLink.start()
        await session.start()
        phoneLink.publish(account: .signedOut)
        await eventually("signed out") { session.status == .signedOut }
        // A reply to an earlier request, arriving late.
        let late = WatchCredentials(serverURL: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password, revision: "old")
        watchWire.onMessage?(try! JSONEncoder().encode(WatchLinkMessage.credentials(late)))
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(watchIsSignedIn)
        XCTAssertEqual(session.status, .signedOut)
    }

    // MARK: What the phone says about its account

    func test_theMarkerCarriesNoSecretAndItsRevisionFollowsTheAccount() async throws {
        XCTAssertEqual(WatchAccount.marker(auth: phoneAuth, isDemo: false, defaults: defaults), .signedOut)
        XCTAssertNil(WatchAccount.credentials(auth: phoneAuth, isDemo: false, defaults: defaults))

        await signPhoneIn()
        let marker = WatchAccount.marker(auth: phoneAuth, isDemo: false, defaults: defaults)
        XCTAssertEqual(marker.kind, .password)
        XCTAssertEqual(marker.username, DemoMode.username)
        // What goes into the context is the kind, the user name and the
        // revision: no password, no address, no headers.
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(marker)) as? [String: String])
        XCTAssertEqual(Set(sent.keys), ["kind", "username", "revision"])
        XCTAssertFalse(marker.revision.contains(DemoMode.password))
        XCTAssertEqual(marker.revision.count, 24, "twelve bytes of a keyed hash, in hex")
        XCTAssertEqual(WatchAccount.marker(auth: phoneAuth, isDemo: false, defaults: defaults), marker, "stable while nothing changes")
        XCTAssertEqual(WatchAccount.credentials(auth: phoneAuth, isDemo: false, defaults: defaults)?.revision, marker.revision)

        phoneAuth.serverStore.setLocalURL("http://10.0.0.2:13378")
        XCTAssertNotEqual(WatchAccount.marker(auth: phoneAuth, isDemo: false, defaults: defaults).revision, marker.revision)

        XCTAssertEqual(WatchAccount.marker(auth: phoneAuth, isDemo: true, defaults: defaults), .signedOut, "the demo library is not an account a watch can use")
        XCTAssertNil(WatchAccount.credentials(auth: phoneAuth, isDemo: true, defaults: defaults))
    }

    func test_anAccountWithNoSavedPasswordIsSingleSignOn() async {
        await signPhoneIn()
        phoneKeychain.delete(Keychain.Key.password)
        XCTAssertEqual(WatchAccount.marker(auth: phoneAuth, isDemo: false, defaults: defaults).kind, .singleSignOn)
        XCTAssertNil(WatchAccount.credentials(auth: phoneAuth, isDemo: false, defaults: defaults))
    }

    func test_revisionsDependOnTheKeyAndOnFieldBoundaries() {
        let other = UserDefaults(suiteName: "watch-account-\(UUID().uuidString)")!
        XCTAssertNotEqual(WatchAccount.revision(of: ["a", "b"], defaults: defaults), WatchAccount.revision(of: ["a", "b"], defaults: other),
                          "another phone's key gives another revision")
        XCTAssertNotEqual(WatchAccount.revision(of: ["ab", "c"], defaults: defaults), WatchAccount.revision(of: ["a", "bc"], defaults: defaults))
        XCTAssertEqual(WatchAccount.revision(of: ["a", "b"], defaults: defaults), WatchAccount.revision(of: ["a", "b"], defaults: defaults))
    }
}
