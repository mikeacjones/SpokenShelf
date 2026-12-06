import XCTest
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

@MainActor
final class ServerAddressTests: XCTestCase {
    override func tearDown() async throws { OfflineURLProtocol.reset() }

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
        XCTAssertEqual(reason, "This iPhone is offline.")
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
}
