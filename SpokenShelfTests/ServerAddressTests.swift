import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// A listener on this machine that keeps what it is sent and answers 404:
/// for requests no `URLProtocol` sees, the player's for audio among them.
/// Plain sockets: in the simulator an `NWListener` took the connection
/// and reset it before anything was read.
private final class LoopbackRecorder: @unchecked Sendable {
    private let listening: Int32
    let port: UInt16
    private let lock = NSLock()
    private var received: [String] = []

    init() throws {
        let listening = socket(AF_INET, SOCK_STREAM, 0)
        self.listening = listening
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        // Port nought: whichever is free, read back once bound.
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listening, $0, length) == 0 && getsockname(listening, $0, &length) == 0 }
        }
        guard bound, listen(listening, 8) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(listening, nil, nil)
                guard client >= 0 else { return }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                let count = recv(client, &buffer, buffer.count, 0)
                if count > 0, let self { self.lock.withLock { self.received.append(String(decoding: buffer[..<count], as: UTF8.self)) } }
                let answer = Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                _ = send(client, answer, answer.count, 0)
                close(client)
            }
        }
    }

    deinit { close(listening) }

    /// Each request's first line and headers.
    var requests: [String] { lock.withLock { received } }
}

private final class OpenIDStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: (@Sendable (URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) private static var _requests: [URLRequest] = []

    static var handler: (@Sendable (URLRequest) -> (Int, [String: String], Data))? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    static var receivedRequests: [URLRequest] {
        get { lock.withLock { _requests } }
        set { lock.withLock { _requests = newValue } }
    }

    static func reset() {
        handler = nil
        receivedRequests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self._requests.append(request) }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let (statusCode, headers, data) = handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class ServerAddressTests: XCTestCase {
    private var environmentsToErase: [AccountEnvironment] = []

    override func tearDown() async throws {
        OfflineURLProtocol.reset()
        for environment in environmentsToErase { environment.eraseEverything() }
        environmentsToErase = []
    }

    private func stubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// Two stub hosts: the local one answers for the same user at home and
    /// isn't reachable away.
    func test_localAddressIsUsedOnlyWhenItIsTheSameServer() async {
        let resolver = ServerAddressResolver(session: stubSession())
        let local = URL(string: "http://192.168.1.10:13378")!

        OfflineURLProtocol.handler = { request in
            guard request.url?.host == "192.168.1.10" else { return (404, Data()) }
            return (200, Data(#"{"id":"user-1","username":"me"}"#.utf8))
        }
        let atHome = await resolver.localAddressAnswers(local, token: "t", userID: "user-1", headers: [:])
        XCTAssertTrue(atHome)

        let otherServer = await resolver.localAddressAnswers(local, token: "t", userID: "someone-else", headers: [:])
        XCTAssertFalse(otherServer, "a different server at that address is not used")

        OfflineURLProtocol.handler = nil
        let away = await resolver.localAddressAnswers(local, token: "t", userID: "user-1", headers: [:])
        XCTAssertFalse(away)
    }

    func test_localAddressMatchesOfflinePlaceholderByUsername() async {
        let resolver = ServerAddressResolver(session: stubSession())
        let local = URL(string: "http://192.168.1.10:13378")!
        OfflineURLProtocol.handler = { request in
            guard request.url?.host == "192.168.1.10" else { return (404, Data()) }
            return (200, Data(#"{"id":"user-1","username":"me"}"#.utf8))
        }

        let matched = await resolver.localAddressAnswers(local, token: "t", userID: "offline", username: "ME", headers: [:])
        XCTAssertTrue(matched)

        let wrongUser = await resolver.localAddressAnswers(local, token: "t", userID: "offline", username: "other", headers: [:])
        XCTAssertFalse(wrongUser)

        let emptyUser = await resolver.localAddressAnswers(local, token: "t", userID: "offline", username: "", headers: [:])
        XCTAssertFalse(emptyUser)

        let knownIDWins = await resolver.localAddressAnswers(local, token: "t", userID: "other-id", username: "me", headers: [:])
        XCTAssertFalse(knownIDWins, "when the real user id is known, it must match")
    }

    private func makeLiveModel(
        url: String = "https://primary.example.com",
        localURL: String = "http://192.168.1.10:13378",
        token: String = "access-1",
        username: String = "me"
    ) throws -> AppModel {
        let id = "test-" + UUID().uuidString.lowercased()
        let base = AccountEnvironment.live(id: id)
        let session = stubSession()
        let environment = AccountEnvironment(
            id: base.id,
            kind: .live,
            keychain: base.keychain,
            defaults: base.defaults,
            settingsDefaults: base.settingsDefaults,
            databaseURL: base.databaseURL,
            progressDirectory: base.progressDirectory,
            downloadsDirectory: base.downloadsDirectory,
            downloadSessionIdentifier: base.downloadSessionIdentifier,
            clientFactory: { config, tok in
                APIClient(
                    baseURL: config.baseURL ?? URL(string: "https://invalid.local")!,
                    token: tok,
                    session: session,
                    decoder: JSONDecoder(),
                    encoder: JSONEncoder(),
                    extraHeaders: config.customHeaders
                )
            },
            localMedia: nil,
            coverSession: nil
        )
        environmentsToErase.append(environment)
        try environment.keychain.set(token, for: Keychain.Key.accessToken)
        try environment.keychain.set(url, for: Keychain.Key.serverURL)
        try environment.keychain.set(username, for: Keychain.Key.username)
        try environment.keychain.set(localURL, for: Keychain.Key.localURL)
        let model = AppModel(environment: environment)
        model.addressResolver = ServerAddressResolver(session: session)
        return model
    }

    private nonisolated static func serverAnswer(for request: URLRequest, reachableHosts: Set<String>) -> (Int, Data) {
        guard let host = request.url?.host, reachableHosts.contains(host) else { return (0, Data()) }
        switch request.url?.path {
        case "/api/me":
            return (200, Data(#"{"id":"user-1","username":"me","type":"root","mediaProgress":[]}"#.utf8))
        case "/api/libraries":
            return (200, Data(#"{"libraries":[]}"#.utf8))
        default:
            return (404, Data())
        }
    }

    func test_returningToForegroundFallsBackFromUnreachableLocalAddressToPrimary() async throws {
        let model = try makeLiveModel()
        defer { model.prepareToBeReplaced(erasing: true) }

        // At home: local address answers.
        OfflineURLProtocol.handler = { Self.serverAnswer(for: $0, reachableHosts: ["primary.example.com", "192.168.1.10"]) }
        await model.auth.restore()
        await model.resolveServerAddress()
        XCTAssertTrue(model.auth.serverStore.config.useLocal)

        // Left home Wi-Fi while suspended: local address is gone, primary answers.
        OfflineURLProtocol.handler = { Self.serverAnswer(for: $0, reachableHosts: ["primary.example.com"]) }
        await model.willEnterForeground()

        XCTAssertFalse(model.auth.serverStore.config.useLocal)
        XCTAssertEqual(model.auth.serverStore.config.baseURL?.host, "primary.example.com")
        XCTAssertFalse(model.cache.isOffline, "must fall back to primary instead of getting stuck offline")
        XCTAssertEqual(LibraryService.coverBase?.host, "primary.example.com")

        // Back on home Wi-Fi: foreground switches back to local.
        OfflineURLProtocol.handler = { Self.serverAnswer(for: $0, reachableHosts: ["primary.example.com", "192.168.1.10"]) }
        await model.willEnterForeground()
        XCTAssertTrue(model.auth.serverStore.config.useLocal)
    }

    func test_manualSyncFallsBackFromUnreachableLocalAddressToPrimary() async throws {
        let model = try makeLiveModel()
        defer { model.prepareToBeReplaced(erasing: true) }

        OfflineURLProtocol.handler = { Self.serverAnswer(for: $0, reachableHosts: ["primary.example.com", "192.168.1.10"]) }
        await model.auth.restore()
        await model.resolveServerAddress()
        XCTAssertTrue(model.auth.serverStore.config.useLocal)

        // Local address becomes unreachable before manual pull-to-refresh.
        OfflineURLProtocol.handler = { Self.serverAnswer(for: $0, reachableHosts: ["primary.example.com"]) }
        await model.syncNow(full: true)

        XCTAssertFalse(model.auth.serverStore.config.useLocal)
        XCTAssertEqual(model.auth.serverStore.config.baseURL?.host, "primary.example.com")
        XCTAssertFalse(model.cache.isOffline)
    }

    func test_offlineLaunchResolvesLocalAddressAndConfirmsUserWhenConnectivityReturns() async throws {
        let model = try makeLiveModel()
        defer { model.prepareToBeReplaced(erasing: true) }

        // Launch offline: placeholder user, offline cache.
        OfflineURLProtocol.handler = nil
        await model.auth.restore()
        guard case .signedIn(let offline) = model.auth.state else { return XCTFail("expected offline sign-in") }
        XCTAssertEqual(offline.id, "offline")
        await model.syncNow()
        XCTAssertTrue(model.cache.isOffline)

        // Connectivity returns on home LAN (only local answers): sync resolves local and confirms real user.
        OfflineURLProtocol.handler = { Self.serverAnswer(for: $0, reachableHosts: ["192.168.1.10"]) }
        await model.syncNow()

        XCTAssertTrue(model.auth.serverStore.config.useLocal)
        guard case .signedIn(let recovered) = model.auth.state else { return XCTFail("expected signed-in user") }
        XCTAssertEqual(recovered.id, "user-1")
        XCTAssertFalse(model.cache.isOffline)
    }

    func test_offlineLaunchFallsBackToPrimaryAndConfirmsUserOnForeground() async throws {
        let model = try makeLiveModel()
        defer { model.prepareToBeReplaced(erasing: true) }

        // Launch offline.
        OfflineURLProtocol.handler = nil
        await model.auth.restore()
        guard case .signedIn(let offline) = model.auth.state else { return XCTFail("expected offline sign-in") }
        XCTAssertEqual(offline.id, "offline")

        // Connectivity returns away from home (local unreachable, primary answers).
        OfflineURLProtocol.receivedRequests = []
        OfflineURLProtocol.handler = { Self.serverAnswer(for: $0, reachableHosts: ["primary.example.com"]) }
        await model.willEnterForeground()

        XCTAssertTrue(OfflineURLProtocol.receivedRequests.contains { $0.url?.host == "192.168.1.10" }, "foreground probes local even for offline user")
        XCTAssertFalse(model.auth.serverStore.config.useLocal)
        guard case .signedIn(let recovered) = model.auth.state else { return XCTFail("expected signed-in user") }
        XCTAssertEqual(recovered.id, "user-1")
        XCTAssertFalse(model.cache.isOffline)
    }

    func test_configSwitchesTheBaseURLAndKeepsThePrimary() {
        var config = ServerConfig(url: "audiobooks.example.com", username: "me", localURL: "http://10.0.0.2:13378")
        XCTAssertEqual(config.baseURL?.host, "audiobooks.example.com")
        config.useLocal = true
        XCTAssertEqual(config.baseURL?.host, "10.0.0.2")
        config.localURL = ""
        XCTAssertEqual(config.baseURL?.host, "audiobooks.example.com", "no local address: the primary")
    }

    func test_customHeadersGoOnEveryAPIRequestAndNeverInTheURL() async throws {
        OfflineURLProtocol.statusCode = 200
        OfflineURLProtocol.responseBody = Data(#"{"libraries":[]}"#.utf8)
        var client = APIClient(baseURL: URL(string: "https://example.com")!, token: "t", session: stubSession(),
                               decoder: JSONDecoder(), encoder: JSONEncoder())
        client.extraHeaders = ["X-Proxy-Key": "secret-value"]
        let _: LibrariesResponse = try await client.get("/api/libraries")
        let request = try XCTUnwrap(OfflineURLProtocol.receivedRequests.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Proxy-Key"), "secret-value")
        XCTAssertFalse(request.url!.absoluteString.contains("secret-value"))
        XCTAssertFalse(request.url!.absoluteString.contains("token"))
    }

    /// The headers as the listener entered them in Settings.
    func test_customHeadersFromSettingsGoOnCoverRequestsAndToThePlayer() async throws {
        let environment = AccountEnvironment.live(id: "test-" + UUID().uuidString.lowercased())
        defer { environment.eraseEverything() }
        let model = AppModel(environment: environment)
        defer { model.player.teardown() }
        model.auth.serverStore.setCustomHeaders(["X-Proxy-Key": "secret-value"])
        CoverImageCache.shared.session = stubSession()
        defer { CoverImageCache.shared.session = .shared }

        let cover = URL(string: "https://covers-\(UUID().uuidString.lowercased()).test/api/items/book-1/cover")!
        _ = await CoverImageCache.shared.load(cover)
        let request = try XCTUnwrap(OfflineURLProtocol.receivedRequests.last { $0.url == cover })
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Proxy-Key"), "secret-value")
        XCTAssertEqual(model.player.extraHeaders(), ["X-Proxy-Key": "secret-value"], "which puts them on its requests for audio")
    }

    /// The player's own request for the audio, made to a listener on this
    /// machine: the stream is addressed by its session, with no token.
    func test_customHeadersGoOnStreamRequestsAndNothingSecretIsInTheURL() async throws {
        let server = try LoopbackRecorder()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try StubbedStream.engine(progress: directory, address: "http://127.0.0.1:\(server.port)")
        engine.localURLResolver = nil
        engine.extraHeaders = { ["X-Proxy-Key": "secret-value"] }

        await engine.load(item: StubbedStream.book())
        for _ in 0..<200 where server.requests.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        engine.teardown()
        let request = try XCTUnwrap(server.requests.first, "the player asked for nothing")
        let line = String(request.prefix { !$0.isNewline })
        XCTAssertTrue(line.contains("/public/session/s1/track/1"), line)
        XCTAssertTrue(request.lowercased().contains("x-proxy-key: secret-value"), "the header is on the request")
        XCTAssertFalse(line.contains("secret-value"))
        XCTAssertFalse(line.contains("access-token-value"))
    }

    func test_headerNamesAreValidatedAndReservedOnesRefused() {
        XCTAssertTrue(ServerConfigStore.isValidHeaderName("X-Proxy-Key"))
        XCTAssertFalse(ServerConfigStore.isValidHeaderName("Authorization"))
        XCTAssertFalse(ServerConfigStore.isValidHeaderName("Bad Header"))
        XCTAssertFalse(ServerConfigStore.isValidHeaderName(""))
    }

    func test_headersAreStoredInTheKeychain() throws {
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        let store = ServerConfigStore(keychain: keychain)
        store.setCustomHeaders(["X-A": "1", "Authorization": "nope"])
        XCTAssertEqual(ServerConfigStore(keychain: keychain).customHeaders, ["X-A": "1"])
        XCTAssertNotNil(keychain.get(Keychain.Key.customHeaders))
        store.setCustomHeaders([:])
        XCTAssertNil(keychain.get(Keychain.Key.customHeaders))
    }

    func test_customHeaderEditorAddsEditsRemovesAndSanitizesRows() {
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        let store = ServerConfigStore(keychain: keychain)

        // Add headers (including surrounding whitespace on name, pasted trailing newline on value, blank row, reserved header).
        var rows = CustomHeadersView.rows(from: store.customHeaders)
        XCTAssertTrue(rows.isEmpty)
        rows.append(CustomHeadersView.HeaderRow(name: " CF-Access-Client-Id ", value: "id-123\n"))
        rows.append(CustomHeadersView.HeaderRow(name: "CF-Access-Client-Secret", value: "sec-456"))
        rows.append(CustomHeadersView.HeaderRow(name: "   ", value: "ignored"))
        rows.append(CustomHeadersView.HeaderRow(name: "Authorization", value: "Bearer nope"))
        store.setCustomHeaders(CustomHeadersView.headers(from: rows))
        XCTAssertEqual(store.customHeaders, [
            "CF-Access-Client-Id": "id-123",
            "CF-Access-Client-Secret": "sec-456",
        ])

        // Reopen editor: rows load sorted, edit value, remove one header.
        rows = CustomHeadersView.rows(from: store.customHeaders)
        XCTAssertEqual(rows.map(\.name), ["CF-Access-Client-Id", "CF-Access-Client-Secret"])
        rows[0].value = "id-999"
        rows.remove(at: 1)
        store.setCustomHeaders(CustomHeadersView.headers(from: rows))
        XCTAssertEqual(store.customHeaders, ["CF-Access-Client-Id": "id-999"])
        XCTAssertEqual(ServerConfigStore(keychain: keychain).customHeaders, ["CF-Access-Client-Id": "id-999"])

        // Remove the remaining header -> Keychain entry is cleared.
        rows.removeAll()
        store.setCustomHeaders(CustomHeadersView.headers(from: rows))
        XCTAssertTrue(store.customHeaders.isEmpty)
        XCTAssertNil(keychain.get(Keychain.Key.customHeaders))
    }

    func test_loginAdvancedSummaryReflectsLocalAddressAndCustomHeaders() {
        XCTAssertNil(LoginView.advancedSummary(localURL: "", headerCount: 0))
        XCTAssertNil(LoginView.advancedSummary(localURL: "   ", headerCount: 0))
        XCTAssertEqual(LoginView.advancedSummary(localURL: "http://192.168.1.10:13378", headerCount: 0), "Local address set")
        XCTAssertEqual(LoginView.advancedSummary(localURL: "", headerCount: 1), "1 header")
        XCTAssertEqual(LoginView.advancedSummary(localURL: "", headerCount: 2), "2 headers")
        XCTAssertEqual(LoginView.advancedSummary(localURL: "http://192.168.1.10:13378", headerCount: 1), "Local address, 1 header")
        XCTAssertEqual(LoginView.advancedSummary(localURL: "http://192.168.1.10:13378", headerCount: 2), "Local address, 2 headers")
    }

    func test_openIDPKCEPairMatchesS256() {
        let (verifier, challenge) = OpenIDSignIn.pkcePair()
        XCTAssertGreaterThanOrEqual(verifier.count, 43)
        XCTAssertFalse(challenge.contains("="))
        XCTAssertFalse(challenge.contains("+"))
        XCTAssertNotEqual(verifier, challenge)
    }

    @MainActor
    func test_openIDUsesAppSpecificRedirectURI() {
        XCTAssertEqual(OpenIDSignIn.redirectURI, "spokenshelf://oauth")
        XCTAssertEqual(OpenIDSignIn.callbackScheme, "spokenshelf")
    }

    func test_openIDWebSessionAttachesConfiguredCustomHeaders() {
        let base = URL(string: "https://books.example.com")!
        let provider = URL(string: "https://idp.example.com/authorize?state=abc")!

        let headers = ["X-Proxy-Key": "secret", "CF-Access-Client-Id": "cf-id"]
        let withHeaders = OpenIDSignIn(base: base, headers: headers)
            .makeWebAuthenticationSession(url: provider) { _, _ in }
        XCTAssertEqual(withHeaders.additionalHeaderFields, headers)

        let withoutHeaders = OpenIDSignIn(base: base, headers: [:])
            .makeWebAuthenticationSession(url: provider) { _, _ in }
        XCTAssertNil(withoutHeaders.additionalHeaderFields)
    }

    func test_preLoginCustomHeadersAreSentOnLocalLoginAndPersistIntoSignedInAccount() async throws {
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        let serverStore = ServerConfigStore(keychain: keychain)
        let headers = ["CF-Access-Client-Id": "cf-id", "CF-Access-Client-Secret": "cf-secret"]
        serverStore.setCustomHeaders(headers)
        let auth = AuthStore(keychain: keychain, serverStore: serverStore, clientFactory: offlineClient)

        OfflineURLProtocol.handler = { request in
            if request.url?.path == "/login" {
                return (200, Data(#"{"user":{"id":"u1","username":"alice","type":"user","accessToken":"tok-1","refreshToken":"ref-1"}}"#.utf8))
            }
            if request.url?.path == "/api/me" {
                return (200, Data(#"{"id":"u1","username":"alice","type":"user"}"#.utf8))
            }
            return (404, Data())
        }

        await auth.signIn(url: "https://books.example.com", username: "alice", password: "secret")
        guard case .signedIn(let user) = auth.state else { return XCTFail("expected signedIn, got \(auth.state) error=\(auth.lastError ?? "")") }
        XCTAssertEqual(user.username, "alice")

        let loginRequest = try XCTUnwrap(OfflineURLProtocol.receivedRequests.first { $0.url?.path == "/login" })
        XCTAssertEqual(loginRequest.value(forHTTPHeaderField: "CF-Access-Client-Id"), "cf-id")
        XCTAssertEqual(loginRequest.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "cf-secret")

        XCTAssertEqual(auth.serverStore.customHeaders, headers)
        XCTAssertEqual(ServerConfigStore(keychain: keychain).customHeaders, headers, "persisted into the signed-in account's Keychain")

        let _: AuthUser = try await auth.client.get("/api/me")
        let meRequest = try XCTUnwrap(OfflineURLProtocol.receivedRequests.last { $0.url?.path == "/api/me" })
        XCTAssertEqual(meRequest.value(forHTTPHeaderField: "CF-Access-Client-Id"), "cf-id")
        XCTAssertEqual(meRequest.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "cf-secret")
        XCTAssertEqual(meRequest.value(forHTTPHeaderField: "Authorization"), "Bearer tok-1")
    }

    func test_preLoginCustomHeadersAreSentOnOpenIDRequestsAndPersistIntoSignedInAccount() async throws {
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        let serverStore = ServerConfigStore(keychain: keychain)
        let headers = ["CF-Access-Client-Id": "cf-id", "CF-Access-Client-Secret": "cf-secret"]
        serverStore.setCustomHeaders(headers)
        let auth = AuthStore(keychain: keychain, serverStore: serverStore, clientFactory: offlineClient)

        OpenIDStubURLProtocol.reset()
        defer { OpenIDStubURLProtocol.reset() }
        OpenIDStubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/auth/openid" {
                let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return (302, ["Location": "https://idp.example.com/authorize?state=\(state)"], Data())
            }
            if url.path == "/auth/openid/callback" {
                return (200, ["Content-Type": "application/json"], Data(#"{"user":{"id":"u2","username":"bob","type":"user","accessToken":"sso-tok","refreshToken":"sso-ref"}}"#.utf8))
            }
            return (404, [:], Data())
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OpenIDStubURLProtocol.self]
        let oidcSession = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)

        await auth.signInWithOpenID(url: "https://books.example.com", session: oidcSession) { providerPage in
            let state = URLComponents(url: providerPage, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            return URL(string: "spokenshelf://oauth?code=code-123&state=\(state)")!
        }

        guard case .signedIn(let user) = auth.state else { return XCTFail("expected signedIn, got \(auth.state) error=\(auth.lastError ?? "")") }
        XCTAssertEqual(user.username, "bob")

        let startRequest = try XCTUnwrap(OpenIDStubURLProtocol.receivedRequests.first { $0.url?.path == "/auth/openid" })
        XCTAssertEqual(startRequest.value(forHTTPHeaderField: "CF-Access-Client-Id"), "cf-id")
        XCTAssertEqual(startRequest.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "cf-secret")

        let callbackRequest = try XCTUnwrap(OpenIDStubURLProtocol.receivedRequests.first { $0.url?.path == "/auth/openid/callback" })
        XCTAssertEqual(callbackRequest.value(forHTTPHeaderField: "CF-Access-Client-Id"), "cf-id")
        XCTAssertEqual(callbackRequest.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "cf-secret")

        XCTAssertEqual(auth.serverStore.customHeaders, headers)
        XCTAssertEqual(ServerConfigStore(keychain: keychain).customHeaders, headers, "persisted into the signed-in account's Keychain")
    }

    func test_serverAuthOptionsReadsStatusAndFallsBackToLocalOnFailure() async throws {
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        let serverStore = ServerConfigStore(keychain: keychain)
        serverStore.setCustomHeaders(["X-Proxy-Key": "k"])
        let auth = AuthStore(keychain: keychain, serverStore: serverStore, clientFactory: offlineClient)

        OfflineURLProtocol.handler = { _ in
            (200, Data(#"{"app":"audiobookshelf","authMethods":["openid"],"authFormData":{"authOpenIDButtonText":"Sign in with Okta"}}"#.utf8))
        }
        let oidcOnly = await auth.serverAuthOptions(url: "books.example.com")
        XCTAssertEqual(oidcOnly, ServerAuthOptions(allowsLocal: false, allowsOpenID: true, openIDButtonText: "Sign in with Okta"))
        let request = try XCTUnwrap(OfflineURLProtocol.receivedRequests.last)
        XCTAssertEqual(request.url?.absoluteString, "https://books.example.com/status")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Proxy-Key"), "k")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))

        // Server error, non-JSON page, unreachable server, and invalid address all fall back to local sign-in.
        OfflineURLProtocol.handler = { _ in (500, Data("error".utf8)) }
        let serverError = await auth.serverAuthOptions(url: "books.example.com")
        XCTAssertEqual(serverError, .default)

        OfflineURLProtocol.handler = { _ in (200, Data("<html>proxy</html>".utf8)) }
        let htmlResponse = await auth.serverAuthOptions(url: "books.example.com")
        XCTAssertEqual(htmlResponse, .default)

        OfflineURLProtocol.handler = nil
        let unreachable = await auth.serverAuthOptions(url: "books.example.com")
        XCTAssertEqual(unreachable, .default)

        let invalidAddress = await auth.serverAuthOptions(url: "not a url with spaces")
        XCTAssertEqual(invalidAddress, .default)
    }
}

/// The sign-in screen's connection test, against a server that answers
/// well, badly, or not at all.
final class ServerProbeTests: XCTestCase {
    override func tearDown() async throws { OfflineURLProtocol.reset() }

    private func probe() -> ServerProbe {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineURLProtocol.self]
        return ServerProbe(session: URLSession(configuration: config))
    }

    func test_anAudiobookshelfServerIsReachableWithItsVersion() async throws {
        OfflineURLProtocol.handler = { _ in (200, Data(#"{"app":"audiobookshelf","serverVersion":"2.38.0","isInit":true}"#.utf8)) }
        let result = await probe().check("books.example.com", headers: ["X-Proxy-Key": "k"])
        XCTAssertEqual(result, .reachable(version: "2.38.0"))
        XCTAssertTrue(result.isReachable)
        // The scheme is added as sign-in adds it, /status is asked, and
        // the proxy's headers go along.
        let request = try XCTUnwrap(OfflineURLProtocol.receivedRequests.last)
        XCTAssertEqual(request.url?.absoluteString, "https://books.example.com/status")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Proxy-Key"), "k")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "no credentials are sent")
    }

    func test_aSubpathAndPlainHTTPAreKept() async throws {
        OfflineURLProtocol.handler = { _ in (200, Data(#"{"app":"audiobookshelf"}"#.utf8)) }
        let result = await probe().check("http://192.168.1.10:13378/abs")
        XCTAssertEqual(result, .reachable(version: nil))
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.last?.url?.absoluteString, "http://192.168.1.10:13378/abs/status")

        let trailing = await probe().check("http://192.168.1.10:13378/abs/")
        XCTAssertEqual(trailing, .reachable(version: nil))
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.last?.url?.absoluteString, "http://192.168.1.10:13378/abs/status")
    }

    func test_somethingElseAnsweringIsNotAudiobookshelf() async {
        let bodies: [(Int, String)] = [
            (200, "<html>Sign in to continue</html>"),
            (200, #"{"app":"jellyfin","serverVersion":"10"}"#),
            (200, #"{"serverVersion":"2.38.0"}"#),
            (200, ""),
            (200, "[]"),
            (404, "Not found"),
            (502, "Bad gateway"),
            // An error page that happens to carry the right JSON is still an error.
            (500, #"{"app":"audiobookshelf"}"#),
        ]
        for (status, body) in bodies {
            OfflineURLProtocol.handler = { _ in (status, Data(body.utf8)) }
            let result = await probe().check("https://example.com")
            XCTAssertEqual(result, .notAudiobookshelf(status: status), "\(status) \(body)")
            XCTAssertFalse(result.isReachable)
        }
    }

    func test_noAnswerIsUnreachableWithAReason() async {
        // No handler: every request fails as offline.
        let result = await probe().check("https://example.com")
        guard case .unreachable(let reason) = result else { return XCTFail("expected unreachable, got \(result)") }
        XCTAssertEqual(reason, "This device is offline.")
        XCTAssertEqual(ServerProbe.reason(URLError(.networkConnectionLost)), "This device is offline.")
        XCTAssertTrue(result.message.hasPrefix("No answer."))
    }

    func test_textThatIsNotAnAddressSendsNothing() async {
        for text in ["", "   ", "http://", "https:// ", "not a url with spaces"] {
            let result = await probe().check(text)
            XCTAssertEqual(result, .invalidAddress, "'\(text)'")
        }
        XCTAssertTrue(OfflineURLProtocol.receivedRequests.isEmpty)
    }

    func test_everyFailureReasonSaysWhatToCheck() {
        XCTAssertTrue(ServerProbe.reason(URLError(.cannotConnectToHost)).contains("port"))
        XCTAssertTrue(ServerProbe.reason(URLError(.cannotFindHost)).contains("host name"))
        XCTAssertTrue(ServerProbe.reason(URLError(.timedOut)).contains("in time"))
        XCTAssertTrue(ServerProbe.reason(URLError(.secureConnectionFailed)).contains("http://"))
    }

    func test_authOptionsDecodeOIDCOnlyLocalAndCustomButtonText() throws {
        let oidcOnly = try JSONDecoder().decode(ServerAuthOptions.self, from: Data("""
        {
          "authMethods": ["openid"],
          "authFormData": { "authOpenIDButtonText": "  Login with Authelia  " }
        }
        """.utf8))
        XCTAssertFalse(oidcOnly.allowsLocal)
        XCTAssertTrue(oidcOnly.allowsOpenID)
        XCTAssertEqual(oidcOnly.openIDButtonText, "Login with Authelia")
        XCTAssertEqual(oidcOnly.openIDButtonLabel(fallback: "Sign In with SSO"), "Login with Authelia")

        let bothWithBlankLabel = try JSONDecoder().decode(ServerAuthOptions.self, from: Data("""
        {
          "authMethods": ["local", "openid"],
          "authFormData": { "authOpenIDButtonText": "   " }
        }
        """.utf8))
        XCTAssertTrue(bothWithBlankLabel.allowsLocal)
        XCTAssertTrue(bothWithBlankLabel.allowsOpenID)
        XCTAssertNil(bothWithBlankLabel.openIDButtonText)
        XCTAssertEqual(bothWithBlankLabel.openIDButtonLabel(fallback: "Use Single Sign-On"), "Use Single Sign-On")

        let localOnly = try JSONDecoder().decode(ServerAuthOptions.self, from: Data(#"{"authMethods":["local"]}"#.utf8))
        XCTAssertTrue(localOnly.allowsLocal)
        XCTAssertFalse(localOnly.allowsOpenID)

        // Older servers or responses without authMethods keep local sign-in available.
        let olderServer = try JSONDecoder().decode(ServerAuthOptions.self, from: Data(#"{"app":"audiobookshelf"}"#.utf8))
        XCTAssertEqual(olderServer, .default)
        XCTAssertTrue(olderServer.allowsLocal)
        XCTAssertFalse(olderServer.allowsOpenID)

        let emptyMethods = try JSONDecoder().decode(ServerAuthOptions.self, from: Data(#"{"authMethods":[]}"#.utf8))
        XCTAssertEqual(emptyMethods, .default)
    }

    func test_signInFormPolicyHonorsOIDCOnlyAndPasswordlessLocalAuth() {
        let localOnly = ServerAuthOptions.default
        XCTAssertTrue(localOnly.canSubmitLocal(url: "books.example.com", username: "mjones", isSubmitting: false))
        XCTAssertFalse(localOnly.canSubmitLocal(url: "   ", username: "mjones", isSubmitting: false))
        XCTAssertFalse(localOnly.canSubmitLocal(url: "books.example.com", username: "   ", isSubmitting: false))
        XCTAssertFalse(localOnly.canSubmitLocal(url: "books.example.com", username: "mjones", isSubmitting: true))
        XCTAssertFalse(localOnly.canSubmitOpenID(url: "books.example.com", isSubmitting: false))

        let oidcOnly = ServerAuthOptions(allowsLocal: false, allowsOpenID: true, openIDButtonText: "SSO")
        XCTAssertFalse(oidcOnly.canSubmitLocal(url: "books.example.com", username: "mjones", isSubmitting: false))
        XCTAssertTrue(oidcOnly.canSubmitOpenID(url: "books.example.com", isSubmitting: false))
        XCTAssertFalse(oidcOnly.canSubmitOpenID(url: "   ", isSubmitting: false))
        XCTAssertFalse(oidcOnly.canSubmitOpenID(url: "books.example.com", isSubmitting: true))

        let both = ServerAuthOptions(allowsLocal: true, allowsOpenID: true)
        XCTAssertTrue(both.canSubmitLocal(url: "books.example.com", username: "mjones", isSubmitting: false))
        XCTAssertTrue(both.canSubmitOpenID(url: "books.example.com", isSubmitting: false))
    }
}
