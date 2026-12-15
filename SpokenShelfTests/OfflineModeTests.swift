import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

final class OfflineURLProtocol: URLProtocol {
    static var statusCode: Int? {
        get { lock.withLock { _statusCode } }
        set { lock.withLock { _statusCode = newValue } }
    }
    static var responseBody: Data {
        get { lock.withLock { _responseBody } }
        set { lock.withLock { _responseBody = newValue } }
    }
    nonisolated(unsafe) private static var _statusCode: Int?
    nonisolated(unsafe) private static var _responseBody = Data()
    /// `@Sendable` because it runs on a URL-loading thread: a handler that
    /// inherited a test's main-actor isolation would trap in Swift 6.
    /// Behind a lock, as are the requests: a request from a player of an
    /// earlier test can arrive while a test sets them, and a handler
    /// released under a reader crashed the tests.
    static var handler: (@Sendable (URLRequest) -> (Int, Data))? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }
    static var receivedRequests: [URLRequest] {
        get { lock.withLock { _requests } }
        set { lock.withLock { _requests = newValue } }
    }
    static var receivedBodies: [Data] {
        get { lock.withLock { _bodies } }
        set { lock.withLock { _bodies = newValue } }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: (@Sendable (URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private static var _requests: [URLRequest] = []
    nonisolated(unsafe) private static var _bodies: [Data] = []
    /// A status for `handler` to answer with: see `startLoading`.
    static let hangs = Int.min

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = request.capturedBody
        Self.lock.withLock {
            Self._requests.append(request)
            if let body { Self._bodies.append(body) }
        }

        if let handler = Self.handler {
            let (statusCode, data) = handler(request)
            // Nought: the request arrived and no answer came back.
            if statusCode == 0 { return client?.urlProtocol(self, didFailWithError: URLError(.timedOut)) ?? () }
            // Nor is the request ever told so: it is left to time out.
            if statusCode == Self.hangs { return }
            send(statusCode: statusCode, data: data)
        } else if let statusCode = Self.statusCode {
            send(statusCode: statusCode, data: Self.responseBody)
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    private func send(statusCode: Int, data: Data) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset() {
        statusCode = nil
        responseBody = Data()
        handler = nil
        receivedRequests = []
        receivedBodies = []
    }
}

extension URLRequest {
    var capturedBody: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 1_024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data.isEmpty ? nil : data
    }
}

/// Unit tests do not assert how fast something is: the same code is a
/// hundred times slower on a shared CI machine than on a laptop, and a
/// limit tight enough to mean something fails there at random. Speed is
/// measured by `PerformanceTests`, on a known device. What a unit test can
/// usefully say is that work on a large or hostile input finishes at all,
/// so this only fails on something pathological (a hang, an accidental
/// quadratic loop).
enum TestClock {
    static let runaway: TimeInterval = 120

    static func assertNotRunaway(since start: Date, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(Date().timeIntervalSince(start), runaway, "\(what) took far too long", file: file, line: line)
    }
}

func offlineClient(config: ServerConfig, token: String?) -> APIClient {
    let sessionConfig = URLSessionConfiguration.ephemeral
    sessionConfig.protocolClasses = [OfflineURLProtocol.self]
    return APIClient(
        baseURL: config.baseURL ?? URL(string: "https://offline.example.com")!,
        token: token,
        session: URLSession(configuration: sessionConfig),
        decoder: JSONDecoder(),
        encoder: JSONEncoder()
    )
}

/// The demo server, which a test can take out of reach: an account built
/// on `clientFactory` talks to it until `isOffline` is set, and then
/// finds no network.
final class DemoReach: @unchecked Sendable {
    var isOffline = false
    var clientFactory: @Sendable (ServerConfig, String?) -> APIClient {
        { [self] config, token in
            isOffline ? offlineClient(config: config, token: token)
                : APIClient(baseURL: config.baseURL ?? DemoMode.baseURL, token: token, session: Self.session, decoder: JSONDecoder(), encoder: JSONEncoder())
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        DemoServer.register(in: config)
        config.protocolClasses?.insert(LatePlayURLProtocol.self, at: 0)
        return URLSession(configuration: config)
    }()
}

/// Answers the demo server's requests to open a playback session (or
/// whatever ends in one of `paths`) after `delay`, as a slow server does,
/// on the thread that asked, and keeps the last body of each.
final class LatePlayURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var delay: TimeInterval = 0
    /// A status to refuse with instead, as for a book the server no
    /// longer has.
    nonisolated(unsafe) static var refusal: Int?
    nonisolated(unsafe) static var paths: Set<String> = ["play"]
    nonisolated(unsafe) static var bodies: [String: Data] = [:]
    /// How many such requests have been answered, for tests of order.
    nonisolated(unsafe) static var answered = 0

    override class func canInit(with request: URLRequest) -> Bool {
        (delay > 0 || refusal != nil) && DemoMode.isDemoURL(request.url) && paths.contains(request.url?.lastPathComponent ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.capturedBody
        if let body, let last = request.url?.lastPathComponent { Self.bodies[last] = body }
        nonisolated(unsafe) let runLoop = CFRunLoopGetCurrent()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { self.answer(body) }
            CFRunLoopWakeUp(runLoop)
        }
    }

    private func answer(_ body: Data?) {
        let response = Self.refusal.map { DemoResponse(status: $0, headers: [:], body: Data()) } ?? DemoServer.respond(to: request, body: body)
        guard let url = request.url, let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers) else { return }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
        Self.answered += 1
    }

    override func stopLoading() {}
}

@MainActor
final class OfflineAuthTests: XCTestCase {
    override func tearDown() {
        OfflineURLProtocol.reset()
        super.tearDown()
    }

    func test_restoreKeepsSavedSessionOnTransportFailure() async throws {
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        try keychain.set("saved-token", for: Keychain.Key.token)
        try keychain.set("https://offline.example.com", for: Keychain.Key.serverURL)
        try keychain.set("mjones", for: Keychain.Key.username)
        let serverStore = ServerConfigStore(keychain: keychain)
        let auth = AuthStore(keychain: keychain, serverStore: serverStore, clientFactory: offlineClient)

        await auth.restore()

        guard case .signedIn(let user) = auth.state else {
            return XCTFail("Expected saved session to remain signed in while offline")
        }
        XCTAssertEqual(user.username, "mjones")
    }

    func test_restoreSignsOutWhenServerRejectsToken() async throws {
        OfflineURLProtocol.statusCode = 401
        OfflineURLProtocol.responseBody = Data("Unauthorized".utf8)
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        try keychain.set("expired-token", for: Keychain.Key.token)
        try keychain.set("https://offline.example.com", for: Keychain.Key.serverURL)
        try keychain.set("mjones", for: Keychain.Key.username)
        let serverStore = ServerConfigStore(keychain: keychain)
        let auth = AuthStore(keychain: keychain, serverStore: serverStore, clientFactory: offlineClient)

        await auth.restore()

        XCTAssertEqual(auth.state, .signedOut)
    }

    /// - Parameters:
    ///   - keychain: an existing one, for a "relaunch" over the same secrets.
    ///   - seed: whether to write the server and user (not on a relaunch
    ///     that must see only what was left).
    private func makeAuth(password: String? = nil, keychain existing: Keychain? = nil, seed: Bool = true) throws -> (AuthStore, Keychain) {
        let keychain = existing ?? Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        if seed, existing == nil {
            try keychain.set("https://offline.example.com", for: Keychain.Key.serverURL)
            try keychain.set("mjones", for: Keychain.Key.username)
        }
        if let password { try keychain.set(password, for: Keychain.Key.password) }
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain), clientFactory: offlineClient)
        return (auth, keychain)
    }

    private nonisolated static func loginJSON(access: String, refresh: String?) -> Data {
        let refreshJSON = refresh.map { "\"\($0)\"" } ?? "null"
        return Data("""
        {"user": {"id": "user-1", "username": "mjones", "type": "root", "token": "legacy", "accessToken": "\(access)", "refreshToken": \(refreshJSON)}}
        """.utf8)
    }

    private nonisolated static let meJSON = Data(#"{"id": "user-1", "username": "mjones", "type": "root"}"#.utf8)

    func test_signInAsksForRefreshTokenAndStoresBothTokens() async throws {
        OfflineURLProtocol.handler = { _ in (200, Self.loginJSON(access: "access-1", refresh: "refresh-1")) }
        let (auth, keychain) = try makeAuth()

        await auth.signIn(url: "https://offline.example.com", username: "mjones", password: "hunter2")

        guard case .signedIn = auth.state else { return XCTFail("Expected sign-in to succeed: \(auth.lastError ?? "")") }
        let login = try XCTUnwrap(OfflineURLProtocol.receivedRequests.first)
        XCTAssertEqual(login.url?.path, "/login")
        XCTAssertEqual(login.value(forHTTPHeaderField: "x-return-tokens"), "true")
        XCTAssertEqual(auth.token, "access-1")
        XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-1")
        XCTAssertNil(keychain.get(Keychain.Key.token), "the legacy token is not kept once an access token exists")
    }

    func test_expiredAccessTokenIsRefreshedAndTheRequestRetried() async throws {
        let (auth, keychain) = try makeAuth()
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-1", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/auth/refresh":
                guard request.value(forHTTPHeaderField: "x-refresh-token") == "refresh-1" else { return (401, Data()) }
                return (200, Self.loginJSON(access: "access-new", refresh: "refresh-2"))
            case "/api/me":
                let ok = request.value(forHTTPHeaderField: "Authorization") == "Bearer access-new"
                return ok ? (200, Self.meJSON) : (401, Data("Unauthorized".utf8))
            default:
                return (404, Data())
            }
        }

        await auth.restore()

        guard case .signedIn = auth.state else { return XCTFail("Expected the session to survive an expired access token") }
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.compactMap { $0.url?.path }, ["/api/me", "/auth/refresh", "/api/me"])
        XCTAssertEqual(auth.token, "access-new")
        XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-2", "the rotated refresh token replaces the used one")
    }

    func test_clientCreatedBeforeARefreshSendsTheCurrentToken() async throws {
        let (auth, keychain) = try makeAuth()
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        let client = auth.client
        try keychain.set("access-new", for: Keychain.Key.accessToken)
        OfflineURLProtocol.handler = { _ in (200, Self.meJSON) }

        let _: AuthUser = try await client.get("/api/me")

        XCTAssertEqual(OfflineURLProtocol.receivedRequests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer access-new")
    }

    func test_rejectedRefreshTokenFallsBackToSavedPassword() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/auth/refresh": return (401, Data())
            case "/login": return (200, Self.loginJSON(access: "access-new", refresh: "refresh-new"))
            case "/api/me":
                let ok = request.value(forHTTPHeaderField: "Authorization") == "Bearer access-new"
                return ok ? (200, Self.meJSON) : (401, Data())
            default: return (404, Data())
            }
        }

        await auth.restore()

        guard case .signedIn = auth.state else { return XCTFail("Expected re-login with the saved password") }
        XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-new")
    }

    func test_rejectedRefreshTokenWithoutPasswordSignsOutAndClearsTokens() async throws {
        let (auth, keychain) = try makeAuth()
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.statusCode = 401

        await auth.restore()

        XCTAssertEqual(auth.state, .signedOut)
        XCTAssertNil(auth.token)
        XCTAssertNil(keychain.get(Keychain.Key.refreshToken))
    }

    // MARK: A session the server ended, with the account kept

    /// The phone app: the server ends the session, and the listener is
    /// not thrown out to the sign-in screen. The account stays, marked,
    /// until they sign in again.
    func test_whenTheAccountIsKeptAnEndedSessionLeavesItInPlace() async throws {
        let (auth, keychain) = try makeAuth()
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.statusCode = 401

        await auth.restore()
        guard case .signedIn(let user) = auth.state else { return XCTFail("the account is kept, as when offline") }
        XCTAssertEqual(user.id, "offline")
        XCTAssertTrue(auth.sessionEnded)
        XCTAssertNil(auth.token, "the dead tokens are gone")
        XCTAssertNotNil(auth.serverStore.config.baseURL, "the server and user are still known")

        // The next launch: still no session, still the account.
        let (relaunched, _) = try makeAuth(keychain: keychain)
        relaunched.keepsAccountWhenSessionEnds = true
        await relaunched.restore()
        XCTAssertTrue(relaunched.sessionEnded)
        XCTAssertNotEqual(relaunched.state, .signedOut)

        // Signing in again as the same user ends it.
        OfflineURLProtocol.statusCode = nil
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/login": return (200, Self.loginJSON(access: "access-new", refresh: "refresh-new"))
            default: return (200, Self.meJSON)
            }
        }
        await relaunched.signIn(url: relaunched.serverStore.config.url, username: relaunched.serverStore.config.username, password: "hunter2")
        XCTAssertFalse(relaunched.sessionEnded)
        XCTAssertEqual(relaunched.token, "access-new")
        XCTAssertNil(keychain.get(Keychain.Key.sessionEnded))
    }

    /// The refresh token is refused and the saved password gets no
    /// verdict (the server is busy, or cannot be reached): the session
    /// is not ended on that. It used to be, with a good password saved.
    func test_aRefusedRefreshWithAPasswordThatGotNoAnswerDoesNotEndTheSession() async throws {
        for status in [429, 503] {
            let (auth, keychain) = try makeAuth(password: "hunter2")
            auth.keepsAccountWhenSessionEnds = true
            try keychain.set("access-old", for: Keychain.Key.accessToken)
            try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
            OfflineURLProtocol.handler = { request in
                switch request.url?.path {
                case "/auth/refresh": return (401, Data())
                case "/login": return (status, Data())
                default: return (401, Data())
                }
            }
            _ = await auth.recoverToken(rejected: "access-old")
            XCTAssertFalse(auth.sessionEnded, "\(status): no verdict on the password")
            XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-expired", "\(status): nothing thrown away")
        }
    }

    /// Ended in a bad moment (everything answered 401 while a proxy
    /// restarted), with the right password still saved: the next launch
    /// signs in again by itself.
    func test_anEndedSessionWithAGoodSavedPasswordRecoversAtTheNextLaunch() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.statusCode = 401
        await auth.restore()
        XCTAssertTrue(auth.sessionEnded, "the server refused the password too")

        OfflineURLProtocol.statusCode = nil
        OfflineURLProtocol.handler = { request in
            request.url?.path == "/login" ? (200, Self.loginJSON(access: "access-new", refresh: "refresh-new")) : (200, Self.meJSON)
        }
        let (relaunched, _) = try makeAuth(keychain: keychain)
        relaunched.keepsAccountWhenSessionEnds = true
        await relaunched.restore()
        XCTAssertFalse(relaunched.sessionEnded, "the saved password was good all along")
        XCTAssertEqual(relaunched.token, "access-new")
        guard case .signedIn(let user) = relaunched.state else { return XCTFail("signed in") }
        XCTAssertNotEqual(user.id, "offline")
    }

    /// A launch where the server refuses the token and gives no verdict
    /// on renewing it: the account opens as it does offline, with its
    /// tokens. It used to open on the sign-in screen.
    func test_aLaunchWithNoVerdictOpensTheAccountAndKeepsItsTokens() async throws {
        let cases: [(refresh: Int, login: Int)] = [(401, 503), (401, 429), (500, 200), (500, 401)]
        for answers in cases {
            let (auth, keychain) = try makeAuth(password: "hunter2")
            auth.keepsAccountWhenSessionEnds = true
            try keychain.set("access-old", for: Keychain.Key.accessToken)
            try keychain.set("refresh-old", for: Keychain.Key.refreshToken)
            OfflineURLProtocol.handler = { request in
                switch request.url?.path {
                case "/auth/refresh": return (answers.refresh, Data())
                case "/login": return (answers.login, Data())
                default: return (401, Data())
                }
            }
            await auth.restore()
            guard case .signedIn = auth.state else { return XCTFail("\(answers): the account, not the sign-in screen") }
            XCTAssertFalse(auth.sessionEnded, "\(answers)")
            XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-old", "\(answers)")
        }
    }

    /// No refresh token and no password: a refused access token is all
    /// there is, and its refusal is the end.
    func test_aRefusedTokenWithNothingToRenewItEndsTheSession() async throws {
        let (auth, keychain) = try makeAuth()
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        OfflineURLProtocol.statusCode = 401
        await auth.restore()
        XCTAssertTrue(auth.sessionEnded)
    }

    /// A saved password the server goes on refusing is tried less and
    /// less often, then not at all: not once for every time the app is
    /// opened.
    func test_aRefusedSavedPasswordIsNotTriedEveryTimeTheAppIsOpened() async throws {
        let (auth, keychain) = try makeAuth(password: "changed-on-the-server")
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        nonisolated(unsafe) var logins = 0
        OfflineURLProtocol.handler = { request in
            if request.url?.path == "/login" { logins += 1 }
            return (401, Data())
        }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        auth.now = { clock }
        await auth.restore()
        XCTAssertTrue(auth.sessionEnded)
        XCTAssertEqual(logins, 1, "the refusal that ended it")
        for _ in 0..<5 { await auth.retryEndedSession() }
        XCTAssertEqual(logins, 2, "once more at once, in case the refusal was a passing one, and then not")
        // Across a relaunch too.
        let (relaunched, _) = try makeAuth(keychain: keychain)
        relaunched.keepsAccountWhenSessionEnds = true
        relaunched.now = { clock }
        await relaunched.restore()
        XCTAssertEqual(logins, 2)
        // A week of opening the app every ten minutes.
        for _ in 0..<1000 {
            clock += 600
            await relaunched.retryEndedSession()
        }
        XCTAssertEqual(logins, 6, "a minute, ten, an hour and a day later, and then no more")
    }

    /// The refresh token is refused and the password gets no answer:
    /// a burst of requests does not each try both again.
    func test_aRenewalWithNoVerdictIsNotRepeatedForEveryRequest() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        nonisolated(unsafe) var renewals = 0
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/auth/refresh": renewals += 1; return (401, Data())
            case "/login": renewals += 1; return (429, Data())
            default: return (401, Data())
            }
        }
        for _ in 0..<5 { _ = await auth.recoverToken(rejected: "access-old") }
        XCTAssertEqual(renewals, 2, "one refresh and one sign-in, not five of each")
    }

    /// The refresh itself gets no answer: the same, a burst shares one.
    func test_aRefreshWithNoAnswerIsNotRepeatedForEveryRequestAndIsTriedAgainSoon() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-old", for: Keychain.Key.refreshToken)
        nonisolated(unsafe) var refreshes = 0
        OfflineURLProtocol.handler = { request in
            if request.url?.path == "/auth/refresh" { refreshes += 1; return (500, Data()) }
            return (401, Data())
        }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        auth.now = { clock }
        for _ in 0..<5 { _ = await auth.recoverToken(rejected: "access-old") }
        XCTAssertEqual(refreshes, 1)
        clock += 6
        _ = await auth.recoverToken(rejected: "access-old")
        XCTAssertEqual(refreshes, 2, "a few seconds on, the server is asked again")
    }

    /// Opened with no verdict from the server, the account goes by its
    /// saved name; once the server answers, it is asked who the user is.
    func test_anAccountOpenedWithoutTheServerLearnsItsUserOnceTheServerAnswers() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-old", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.statusCode = 500
        await auth.restore()
        guard case .signedIn(let before) = auth.state else { return XCTFail("opened") }
        XCTAssertEqual(before.id, "offline")
        OfflineURLProtocol.statusCode = nil
        OfflineURLProtocol.handler = { _ in (200, Self.meJSON) }
        await auth.confirmUser()
        guard case .signedIn(let after) = auth.state else { return XCTFail("still open") }
        XCTAssertNotEqual(after.id, "offline")
    }

    /// The app can hold two stores over one account's Keychain. One
    /// signs out while the other's token renewal is on its way: the
    /// tokens that arrive late are not kept.
    func test_aSignOutIsNotUndoneByAnotherStoresRenewalArrivingLate() async throws {
        let (first, keychain) = try makeAuth()
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-old", for: Keychain.Key.refreshToken)
        let (second, _) = try makeAuth(keychain: keychain)
        OfflineURLProtocol.handler = { request in
            if request.url?.path == "/auth/refresh" {
                // While the first store's refresh is on its way, the second signs out.
                DispatchQueue.main.sync { second.signOut() }
                return (200, Self.loginJSON(access: "access-new", refresh: "refresh-new"))
            }
            return (200, Data())
        }
        let token = await first.recoverToken(rejected: "access-old")
        XCTAssertNil(token)
        XCTAssertNil(keychain.get(Keychain.Key.accessToken), "signed out stays signed out")
        XCTAssertNil(keychain.get(Keychain.Key.refreshToken))
    }

    /// One store's renewal is refused late, after another store over the
    /// same Keychain has signed the account in afresh. The refusal was
    /// of the old tokens: the new sign-in is not cleared.
    func test_aLateRefusalOfOldTokensDoesNotEndAFreshSignIn() async throws {
        let (first, keychain) = try makeAuth()
        first.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-old", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.handler = { request in
            if request.url?.path == "/auth/refresh" {
                // Meanwhile: signed out and in again elsewhere.
                try? keychain.set("access-fresh", for: Keychain.Key.accessToken)
                try? keychain.set("refresh-fresh", for: Keychain.Key.refreshToken)
                return (401, Data())
            }
            return (401, Data())
        }
        let token = await first.recoverToken(rejected: "access-old")
        XCTAssertEqual(token, "access-fresh", "the fresh sign-in's token is the one to use")
        XCTAssertFalse(first.sessionEnded)
        XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-fresh")
        XCTAssertNil(keychain.get(Keychain.Key.sessionEnded))
    }

    /// A store in use, knowing its user, is asked to restore while the
    /// server does not answer: it goes on knowing its user.
    func test_restoringAStoreThatKnowsItsUserDoesNotForgetThemWhenTheServerDoesNotAnswer() async throws {
        let (auth, keychain) = try makeAuth()
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access", for: Keychain.Key.accessToken)
        try keychain.set("refresh", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.handler = { _ in (200, Self.meJSON) }
        await auth.restore()
        guard case .signedIn(let known) = auth.state, known.id != "offline" else { return XCTFail("signed in as a known user") }
        OfflineURLProtocol.handler = nil
        OfflineURLProtocol.statusCode = 500
        await auth.restore()
        guard case .signedIn(let after) = auth.state else { return XCTFail("still signed in") }
        XCTAssertEqual(after.id, known.id)
    }

    /// With the session ended nothing is sent: there is no token to
    /// send it with.
    func test_nothingIsSentWhileTheSessionIsEnded() async throws {
        let (auth, keychain) = try makeAuth()
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        OfflineURLProtocol.statusCode = 401
        await auth.restore()
        XCTAssertTrue(auth.sessionEnded)
        nonisolated(unsafe) var sent = 0
        OfflineURLProtocol.statusCode = nil
        OfflineURLProtocol.handler = { _ in sent += 1; return (200, Self.meJSON) }
        do {
            let _: AuthUser = try await auth.client.get("/api/me")
            XCTFail("held")
        } catch APIError.transport {
        } catch { XCTFail("as with no connection, not \(error)") }
        XCTAssertEqual(sent, 0)
    }

    func test_signingInAgainReplacesTheSavedPasswordOnlyWhenTheServerAcceptsIt() async throws {
        let (auth, keychain) = try makeAuth(password: "old-password")
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.statusCode = 401
        await auth.restore()
        await auth.signInAgain(password: "typo")
        XCTAssertEqual(keychain.get(Keychain.Key.password), "old-password", "a password the server refused is not saved")
        XCTAssertEqual(auth.lastError, "That password wasn't accepted.")
        XCTAssertTrue(auth.sessionEnded)

        OfflineURLProtocol.statusCode = nil
        OfflineURLProtocol.handler = { request in
            request.url?.path == "/login" ? (200, Self.loginJSON(access: "access-new", refresh: "refresh-new")) : (200, Self.meJSON)
        }
        await auth.signInAgain(password: "new-password")
        XCTAssertFalse(auth.sessionEnded)
        XCTAssertEqual(keychain.get(Keychain.Key.password), "new-password")
    }

    func test_aWrongPasswordWhenSigningInAgainKeepsTheAccountAndSaysWhy() async throws {
        let (auth, keychain) = try makeAuth()
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.statusCode = 401
        await auth.restore()
        XCTAssertTrue(auth.sessionEnded)
        await auth.signIn(url: auth.serverStore.config.url, username: auth.serverStore.config.username, password: "wrong")
        XCTAssertTrue(auth.sessionEnded, "still ended")
        XCTAssertNotEqual(auth.state, .signedOut, "and still not thrown out")
        XCTAssertNotNil(auth.lastError)
    }

    func test_signingOutOfAnEndedSessionIsAnOrdinarySignOut() async throws {
        let (auth, keychain) = try makeAuth()
        auth.keepsAccountWhenSessionEnds = true
        try keychain.set("access-old", for: Keychain.Key.accessToken)
        try keychain.set("refresh-expired", for: Keychain.Key.refreshToken)
        OfflineURLProtocol.statusCode = 401
        await auth.restore()
        auth.signOut()
        XCTAssertEqual(auth.state, .signedOut)
        XCTAssertFalse(auth.sessionEnded)
        let (relaunched, _) = try makeAuth(keychain: keychain, seed: false)
        relaunched.keepsAccountWhenSessionEnds = true
        await relaunched.restore()
        XCTAssertEqual(relaunched.state, .signedOut, "nothing is left to come back to")
    }

    func test_legacyTokenIsUpgradedOnRestoreWhenPasswordIsSaved() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        try keychain.set("legacy-token", for: Keychain.Key.token)
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/login": return (200, Self.loginJSON(access: "access-1", refresh: "refresh-1"))
            case "/api/me": return (200, Self.meJSON)
            default: return (404, Data())
            }
        }

        await auth.restore()

        guard case .signedIn = auth.state else { return XCTFail("Expected restore to succeed") }
        XCTAssertEqual(auth.token, "access-1")
        XCTAssertNil(keychain.get(Keychain.Key.token))
        XCTAssertEqual(
            OfflineURLProtocol.receivedRequests.last?.value(forHTTPHeaderField: "Authorization"),
            "Bearer access-1"
        )
    }

    func test_signOutForgetsTokensAndPasswordAndEndsTheServerSession() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        try keychain.set("access-1", for: Keychain.Key.accessToken)
        try keychain.set("refresh-1", for: Keychain.Key.refreshToken)
        let loggedOut = expectation(description: "logout request")
        OfflineURLProtocol.handler = { request in
            if request.url?.path == "/logout", request.value(forHTTPHeaderField: "x-refresh-token") == "refresh-1" {
                loggedOut.fulfill()
            }
            return (200, Data("{}".utf8))
        }

        auth.signOut()

        XCTAssertEqual(auth.state, .signedOut)
        XCTAssertNil(auth.token)
        XCTAssertNil(keychain.get(Keychain.Key.refreshToken))
        XCTAssertNil(keychain.get(Keychain.Key.password))
        XCTAssertEqual(keychain.get(Keychain.Key.username), "mjones", "kept to prefill the login form")
        await fulfillment(of: [loggedOut], timeout: 2)
    }

    func test_passwordlessAccountCanSignInAndSignInAgainWithEmptyPassword() async throws {
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/login": return (200, Self.loginJSON(access: "access-1", refresh: "refresh-1"))
            default: return (200, Self.meJSON)
            }
        }
        let (auth, keychain) = try makeAuth(seed: false)
        auth.keepsAccountWhenSessionEnds = true

        await auth.signIn(url: "https://offline.example.com", username: "mjones", password: "")

        guard case .signedIn(let user) = auth.state else {
            return XCTFail("Expected passwordless sign-in to succeed: \(auth.lastError ?? "")")
        }
        XCTAssertEqual(user.username, "mjones")
        let signInBody = try XCTUnwrap(OfflineURLProtocol.receivedBodies.last)
        let signInPayload = try XCTUnwrap(try JSONSerialization.jsonObject(with: signInBody) as? [String: String])
        XCTAssertEqual(signInPayload["username"], "mjones")
        XCTAssertEqual(signInPayload["password"], "")

        // End the session, then sign in again with an empty password.
        OfflineURLProtocol.handler = { _ in (401, Data()) }
        await auth.restore()
        XCTAssertTrue(auth.sessionEnded)

        OfflineURLProtocol.handler = { request in
            request.url?.path == "/login" ? (200, Self.loginJSON(access: "access-2", refresh: "refresh-2")) : (200, Self.meJSON)
        }
        await auth.signInAgain(password: "")

        XCTAssertFalse(auth.sessionEnded)
        XCTAssertEqual(auth.token, "access-2")
        XCTAssertEqual(keychain.get(Keychain.Key.password), "")
        let signInAgainBody = try XCTUnwrap(OfflineURLProtocol.receivedBodies.last)
        let signInAgainPayload = try XCTUnwrap(try JSONSerialization.jsonObject(with: signInAgainBody) as? [String: String])
        XCTAssertEqual(signInAgainPayload["username"], "mjones")
        XCTAssertEqual(signInAgainPayload["password"], "")
    }
}

@MainActor
final class PlaybackProgressStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func test_persistsPendingProgressForRestart() {
        let store = PlaybackProgressStore(directory: tempDir)
        store.save(itemId: "book-1", duration: 100, currentTime: 40, isFinished: false, pendingSync: true, updatedAt: 10)

        let reloaded = PlaybackProgressStore(directory: tempDir)

        XCTAssertEqual(reloaded.record(for: "book-1")?.currentTime, 40)
        XCTAssertEqual(reloaded.pendingRecords.map(\.itemId), ["book-1"])
    }
}

@MainActor
final class PendingProgressSyncTests: XCTestCase {
    private var tempDir: URL!
    /// The players a test loaded: their closes, landing in the next test,
    /// would close that one's session.
    private var engines: [PlayerEngine] = []

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for engine in engines {
            engine.teardown()
            await engine.waitForPendingServerCalls()
        }
        engines = []
        OfflineURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
    }

    func test_syncPendingProgressUploadsLocalProgressWhenServerIsOlder() async throws {
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/me":
                return (200, Data("""
                {
                  "id": "user-1",
                  "username": "mjones",
                  "type": "root",
                  "mediaProgress": [
                    {
                      "id": "server-progress",
                      "libraryItemId": "book-1",
                      "episodeId": null,
                      "duration": 100,
                      "progress": 0.1,
                      "currentTime": 10,
                      "isFinished": false,
                      "hideFromContinueListening": null,
                      "lastUpdate": 1000,
                      "startedAt": 1000,
                      "finishedAt": null
                    }
                  ]
                }
                """.utf8))
            case "/api/me/progress/book-1":
                return (200, Data("{}".utf8))
            default:
                return (404, Data("Not found".utf8))
            }
        }
        let service = LibraryService(client: offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "mjones"), token: "token"))
        let engine = PlayerEngine(service: { service }, tokenProvider: { "token" }, deviceID: "device", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))
        engine.progressStore.save(
            itemId: "book-1",
            duration: 100,
            currentTime: 40,
            isFinished: false,
            pendingSync: true,
            updatedAt: 2_000
        )

        await engine.syncPendingProgress()

        XCTAssertEqual(OfflineURLProtocol.receivedRequests.compactMap { $0.url?.path }, ["/api/me", "/api/me/progress/book-1"])
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.pendingSync, false)
        let body = try XCTUnwrap(OfflineURLProtocol.receivedBodies.last)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        XCTAssertEqual(json?["currentTime"] as? Double, 40)
    }

    func test_syncPendingProgressDoesNotOverwriteNewerServerProgress() async throws {
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/me":
                return (200, Data("""
                {
                  "id": "user-1",
                  "username": "mjones",
                  "type": "root",
                  "mediaProgress": [
                    {
                      "id": "server-progress",
                      "libraryItemId": "book-1",
                      "episodeId": null,
                      "duration": 100,
                      "progress": 0.7,
                      "currentTime": 70,
                      "isFinished": false,
                      "hideFromContinueListening": null,
                      "lastUpdate": 3000,
                      "startedAt": 1000,
                      "finishedAt": null
                    }
                  ]
                }
                """.utf8))
            default:
                return (500, Data("Unexpected request".utf8))
            }
        }
        let service = LibraryService(client: offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "mjones"), token: "token"))
        let engine = PlayerEngine(service: { service }, tokenProvider: { "token" }, deviceID: "device", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress-newer-server"))
        engine.progressStore.save(
            itemId: "book-1",
            duration: 100,
            currentTime: 40,
            isFinished: false,
            pendingSync: true,
            updatedAt: 2_000
        )

        await engine.syncPendingProgress()

        XCTAssertEqual(OfflineURLProtocol.receivedRequests.compactMap { $0.url?.path }, ["/api/me"])
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.pendingSync, false)
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.currentTime, 70)
    }

    private nonisolated static let multiFileSessionJSON = Data("""
    {
      "id": "sess-1",
      "libraryItemId": "book-1",
      "displayTitle": "Book",
      "duration": 100,
      "playMethod": 0,
      "serverVersion": "2.38.0",
      "currentTime": 10,
      "audioTracks": [
        {"index": 1, "duration": 60, "contentUrl": "/api/items/book-1/file/11", "mimeType": "audio/mpeg", "startOffset": 0},
        {"index": 2, "duration": 40, "contentUrl": "/api/items/book-1/file/12", "mimeType": "audio/mpeg", "startOffset": 60}
      ]
    }
    """.utf8)

    private nonisolated static let bookJSON = Data("""
    {
      "id": "book-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0,
      "media": {"id": "m1", "metadata": {"title": "Book"}, "duration": 100, "chapters": []}
    }
    """.utf8)

    /// Loads a two-file book against a fake server and returns the engine.
    private func loadMultiFileBook(sync: @escaping @Sendable (URLRequest) -> (Int, Data)) async throws -> PlayerEngine {
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/items/book-1": return (200, Self.bookJSON)
            case "/api/items/book-1/play": return (200, Self.multiFileSessionJSON)
            default: return sync(request)
            }
        }
        let service = LibraryService(client: offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "mjones"), token: "token"))
        let engine = PlayerEngine(service: { service }, tokenProvider: { "token" }, deviceID: "device", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent(UUID().uuidString))
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        engine.localURLResolver = { _ in clip }
        let item = try JSONDecoder().decode(LibraryItem.self, from: Self.bookJSON)
        await engine.load(item: item)
        XCTAssertEqual(engine.state, .ready)
        XCTAssertEqual(engine.currentTime, 10)
        engines.append(engine)
        return engine
    }

    private func waitForRequest(path: String) async throws {
        for _ in 0..<100 {
            if OfflineURLProtocol.receivedRequests.contains(where: { $0.url?.path == path }) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("No request to \(path)")
    }

    private func lastBody(path: String) throws -> [String: Any] {
        let index = try XCTUnwrap(OfflineURLProtocol.receivedRequests.lastIndex(where: { $0.url?.path == path }))
        let bodied = OfflineURLProtocol.receivedRequests[...index].filter { $0.httpMethod != "GET" }
        let body = OfflineURLProtocol.receivedBodies[bodied.count - 1]
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    func test_seekIntoSecondFileKeepsBookTimeAndSyncsThroughTheSession() async throws {
        let engine = try await loadMultiFileBook { request in
            request.url?.path == "/api/session/sess-1/sync" ? (200, Data("{}".utf8)) : (404, Data())
        }

        engine.seek(to: 75)

        XCTAssertEqual(engine.currentTime, 75, "position is in book time, not time inside the second file")
        try await waitForRequest(path: "/api/session/sess-1/sync")
        let body = try lastBody(path: "/api/session/sess-1/sync")
        XCTAssertEqual(body["currentTime"] as? Double, 75)
        XCTAssertEqual(body["duration"] as? Double, 100)
        XCTAssertNotNil(body["timeListened"])
        XCTAssertFalse(
            OfflineURLProtocol.receivedRequests.contains { $0.url?.path == "/api/me/progress/book-1" },
            "an open session carries the progress; no separate progress update"
        )
    }

    func test_syncFallsBackToProgressUpdateWhenServerDroppedTheSession() async throws {
        let engine = try await loadMultiFileBook { request in
            request.url?.path == "/api/me/progress/book-1" ? (200, Data("{}".utf8)) : (404, Data())
        }

        engine.seek(to: 30)

        try await waitForRequest(path: "/api/me/progress/book-1")
        let body = try lastBody(path: "/api/me/progress/book-1")
        XCTAssertEqual(body["currentTime"] as? Double, 30)
        for _ in 0..<50 where engine.progressStore.record(for: "book-1")?.pendingSync != false {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.pendingSync, false)
    }

    func test_teardownClosesTheSessionWithTheFinalPosition() async throws {
        let engine = try await loadMultiFileBook { _ in (200, Data("{}".utf8)) }

        engine.teardown()

        try await waitForRequest(path: "/api/session/sess-1/close")
        let body = try lastBody(path: "/api/session/sess-1/close")
        XCTAssertEqual(body["currentTime"] as? Double, 10)
    }

    // MARK: A report that got no answer

    /// A server that counts the listening it is sent for the session,
    /// and can take a report without answering it.
    private final class CountingServer: @unchecked Sendable {
        private let lock = NSLock()
        private var _time = 0.0, _syncs = 0, _closes: [Double] = [], _open = true
        /// The next report: taken and not answered, or lost on the way.
        var nextReport: Fate { get { lock.withLock { _next } } set { lock.withLock { _next = newValue } } }
        var answersQuestions: Bool { get { lock.withLock { _answers } } set { lock.withLock { _answers = newValue } } }
        var reportDelay: TimeInterval = 0
        private var _next = Fate.answered, _answers = true
        enum Fate { case answered, takenUnanswered, lost }

        var time: Double { lock.withLock { _time } }
        var syncs: Int { lock.withLock { _syncs } }
        var closes: [Double] { lock.withLock { _closes } }

        func respond(_ request: URLRequest) -> (Int, Data) {
            let path = request.url?.path ?? ""
            let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let listened = body?["timeListened"] as? Double ?? 0
            switch path {
            case "/api/session/sess-1/sync":
                if reportDelay > 0 { Thread.sleep(forTimeInterval: reportDelay) }
                return lock.withLock {
                    _syncs += 1
                    guard _open else { return (404, Data()) }
                    let fate = _next
                    _next = .answered
                    if fate != .lost { _time += listened }
                    return fate == .answered ? (200, Data("{}".utf8)) : (0, Data())
                }
            case "/api/session/sess-1/close":
                return lock.withLock {
                    guard _open else { return (404, Data()) }
                    _closes.append(listened)
                    _time += listened
                    _open = false
                    return (200, Data("{}".utf8))
                }
            case "/api/session/sess-1":
                return lock.withLock {
                    guard _answers else { return (0, Data()) }
                    guard _open else { return (404, Data()) }
                    return (200, Data(#"{"id":"sess-1","timeListening":\#(_time),"currentTime":10,"startedAt":1}"#.utf8))
                }
            default:
                return (200, Data("{}".utf8))
            }
        }
    }

    private func loadWithAJournal(_ server: CountingServer) async throws -> PlayerEngine {
        let engine = try await loadMultiFileBook { server.respond($0) }
        engine.journal = ProgressJournal(database: try LibraryDatabase.temporary())
        return engine
    }

    /// Listening as the player records it while the session is open.
    private func hear(_ seconds: Double, on engine: PlayerEngine) {
        engine.journal?.append(itemID: "book-1", position: engine.currentTime, duration: 100, listened: seconds, sessionID: "sess-1",
                               sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis())
    }

    private func report(_ engine: PlayerEngine, at position: Double) async {
        engine.seek(to: position)
        await engine.waitForPendingServerCalls()
    }

    func test_listeningWhoseReportArrivedUnansweredIsNotSentAgain() async throws {
        let server = CountingServer()
        let engine = try await loadWithAJournal(server)
        hear(30, on: engine)
        server.nextReport = .takenUnanswered
        await report(engine, at: 20)
        XCTAssertEqual(server.time, 30)
        XCTAssertFalse(engine.journal?.unsynced().isEmpty ?? true, "no answer: nothing is known to be taken")

        hear(10, on: engine)
        await report(engine, at: 25)
        XCTAssertEqual(server.time, 40, "30 heard and 10 more, not 30 twice")
        XCTAssertTrue(engine.journal?.unsynced().isEmpty ?? false)
    }

    func test_listeningWhoseReportNeverArrivedIsSentWithTheNext() async throws {
        let server = CountingServer()
        let engine = try await loadWithAJournal(server)
        hear(30, on: engine)
        server.nextReport = .lost
        await report(engine, at: 20)
        XCTAssertEqual(server.time, 0)

        hear(10, on: engine)
        await report(engine, at: 25)
        XCTAssertEqual(server.time, 40)
        XCTAssertTrue(engine.journal?.unsynced().isEmpty ?? false)
    }

    func test_withNoWordOnWhatTheServerHoldsNothingIsReportedAgain() async throws {
        let server = CountingServer()
        let engine = try await loadWithAJournal(server)
        hear(30, on: engine)
        server.nextReport = .takenUnanswered
        await report(engine, at: 20)
        server.answersQuestions = false
        hear(10, on: engine)
        await report(engine, at: 25)
        await report(engine, at: 26)
        XCTAssertEqual(server.syncs, 1, "not sent again while it is not known whether the first arrived")
        XCTAssertEqual(server.time, 30)

        server.answersQuestions = true
        await report(engine, at: 27)
        XCTAssertEqual(server.time, 40)
        XCTAssertTrue(engine.journal?.unsynced().isEmpty ?? false)
    }

    func test_aCloseAfterAnUnansweredReportSendsOnlyTheRest() async throws {
        let server = CountingServer()
        let engine = try await loadWithAJournal(server)
        hear(30, on: engine)
        server.nextReport = .takenUnanswered
        await report(engine, at: 20)
        hear(10, on: engine)
        let journal = try XCTUnwrap(engine.journal)
        engine.teardown()
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(server.closes, [10])
        XCTAssertEqual(server.time, 40)
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    /// Pause, then on to another book at once: the report of the pause
    /// is still on its way when the session is closed, and the close
    /// used to carry the same listening again.
    func test_aCloseBehindAReportStillOnItsWayDoesNotSendItsListeningAgain() async throws {
        let server = CountingServer()
        server.reportDelay = 0.2
        let engine = try await loadWithAJournal(server)
        hear(30, on: engine)
        engine.seek(to: 20)
        try await Task.sleep(for: .milliseconds(50))
        let journal = try XCTUnwrap(engine.journal)
        engine.teardown()
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(server.time, 30, "counted once")
        XCTAssertEqual(server.closes, [0])
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    func test_seekStormIsCoalescedAndTheCloseIsTheLastRequest() async throws {
        let engine = try await loadMultiFileBook { _ in
            Thread.sleep(forTimeInterval: 0.02)
            return (200, Data("{}".utf8))
        }

        for step in 0..<200 {
            engine.seek(to: Double(step % 100))
        }
        engine.seek(to: 77)
        engine.teardown()
        await engine.waitForPendingServerCalls()

        let paths = OfflineURLProtocol.receivedRequests.compactMap { $0.url?.path }
        let syncs = paths.filter { $0 == "/api/session/sess-1/sync" }
        XCTAssertLessThanOrEqual(syncs.count, 3, "201 seeks must not become 201 requests")
        XCTAssertEqual(paths.last, "/api/session/sess-1/close")
        XCTAssertEqual(try lastBody(path: "/api/session/sess-1/close")["currentTime"] as? Double, 77)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.compactMap { $0.url?.path }.last, "/api/session/sess-1/close", "nothing trails in after the close")
    }

    /// A server that keeps one place for the book, stamped with its own
    /// clock when a report sets it.
    private final class PlaceServer: @unchecked Sendable {
        private let lock = NSLock()
        private var _place = 10.0, _stamp: Int64 = 1

        var place: Double { lock.withLock { _place } }

        func respond(_ request: URLRequest) -> (Int, Data) {
            let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            switch request.url?.path {
            case "/api/session/sess-1/sync":
                Thread.sleep(forTimeInterval: 0.5)
                fallthrough
            case "/api/me/progress/book-1":
                lock.withLock { (_place, _stamp) = (body?["currentTime"] as? Double ?? _place, PlaybackProgressStore.nowMillis()) }
                return (200, Data("{}".utf8))
            case "/api/me":
                let (place, stamp) = lock.withLock { (_place, _stamp) }
                return (200, Data(#"{"id":"u","username":"mjones","type":"root","mediaProgress":[{"id":"p","libraryItemId":"book-1","duration":100,"progress":0,"currentTime":\#(place),"isFinished":false,"lastUpdate":\#(stamp)}]}"#.utf8))
            default:
                return (404, Data())
            }
        }
    }

    /// A report of an earlier place, taken by the server after a place
    /// chosen since: playing on took the player and the server back to it.
    func test_aReportLandingAfterAChosenPlaceDoesNotTakeTheBookBack() async throws {
        let server = PlaceServer()
        let engine = try await loadMultiFileBook { server.respond($0) }
        engine.play()
        await engine.waitForPendingServerCalls()
        engine.seek(to: 30)
        try await waitForRequest(path: "/api/session/sess-1/sync")
        engine.seek(to: 50)
        engine.play()
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(server.place, 50)
    }
}
