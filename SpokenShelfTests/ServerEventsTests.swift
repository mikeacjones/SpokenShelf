import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import ShelfCore

/// A socket that says what the test tells it to and records what it is
/// sent. The frames are the ones captured from Audiobookshelf 2.38.0.
final class ScriptedSocket: WebSocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var sentFrames: [String] = []
    private var closed = false
    private let incoming: AsyncStream<String>
    private let feed: AsyncStream<String>.Continuation

    init() { (incoming, feed) = AsyncStream.makeStream() }

    var sent: [String] { lock.withLock { sentFrames } }
    var isClosed: Bool { lock.withLock { closed } }

    func serverSays(_ frame: String) { feed.yield(frame) }
    func serverCloses() { feed.finish() }

    func send(_ text: String) async throws {
        lock.withLock { sentFrames.append(text) }
    }

    /// Like the real socket, waiting here does not end when the waiting
    /// task is cancelled: only a frame, or `close`, ends it.
    func receive() async throws -> String {
        let incoming = self.incoming
        let frame: String? = await Task.detached {
            for await frame in incoming { return frame }
            return nil
        }.value
        guard let frame else { throw URLError(.networkConnectionLost) }
        return frame
    }

    func close() {
        lock.withLock { closed = true }
        feed.finish()
    }
}

final class ScriptedConnector: WebSocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [ScriptedSocket] = []
    private(set) var urls: [URL] = []
    private(set) var headers: [[String: String]] = []

    var sockets: [ScriptedSocket] { lock.withLock { made } }

    func connect(to url: URL, headers: [String: String]) -> WebSocketConnection {
        let socket = ScriptedSocket()
        lock.withLock {
            made.append(socket)
            urls.append(url)
            self.headers.append(headers)
        }
        return socket
    }
}

final class ServerEventsTests: XCTestCase {
    private static let open = #"0{"sid":"a","upgrades":[],"pingInterval":25000,"pingTimeout":20000,"maxPayload":1000000}"#
    private static let namespace = #"40{"sid":"b"}"#
    private static let signedIn = #"42["init",{"userId":"u","username":"root","usersOnline":[]}]"#

    private let pauses = Pauses()

    /// Records the pauses between attempts and makes them instant.
    final class Pauses: @unchecked Sendable {
        private let lock = NSLock()
        private var taken: [Duration] = []
        var all: [Duration] { lock.withLock { taken } }
        func take(_ duration: Duration) { lock.withLock { taken.append(duration) } }
    }

    private func make(silence: Duration = .seconds(60)) -> (ServerEvents, ScriptedConnector) {
        let connector = ScriptedConnector()
        let pauses = self.pauses
        let events = ServerEvents(connector: connector, silenceLimit: silence, pause: { duration in
            pauses.take(duration)
            try await Task.sleep(for: .milliseconds(5))
        })
        return (events, connector)
    }

    private func eventually(_ what: String, _ condition: @escaping () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never happened: \(what)")
    }

    private func next(_ events: ServerEvents) async -> ServerEvent? {
        for await event in events.events { return event }
        return nil
    }

    private func signIn(_ socket: ScriptedSocket) {
        socket.serverSays(Self.open)
        socket.serverSays(Self.namespace)
        socket.serverSays(Self.signedIn)
    }

    func test_handshakeSignsInAndAnswersPings() async {
        let (events, connector) = make()
        await events.start(address: URL(string: "http://127.0.0.1:13401")!, headers: ["CF-Access-Client-Id": "x"], token: { _ in "token-1" })
        await eventually("a socket is opened") { connector.sockets.count == 1 }
        let socket = connector.sockets[0]
        XCTAssertEqual(connector.urls[0].absoluteString, "ws://127.0.0.1:13401/socket.io/?EIO=4&transport=websocket")
        XCTAssertEqual(connector.headers[0], ["CF-Access-Client-Id": "x"], "the server's custom headers go on the opening request")

        socket.serverSays(Self.open)
        await eventually("joins the namespace") { socket.sent == ["40"] }
        socket.serverSays(Self.namespace)
        await eventually("signs in") { socket.sent.count == 2 }
        XCTAssertEqual(socket.sent[1], #"42["auth","token-1"]"#)
        socket.serverSays(Self.signedIn)
        guard case .connected = await next(events) else { return XCTFail("expected connected") }

        socket.serverSays("2")
        await eventually("answers the ping") { socket.sent.last == "3" }
        await events.stop()
    }

    func test_eventsAreFoldedIntoTheFewTheAppNeeds() async {
        let (events, connector) = make()
        await events.start(address: URL(string: "https://books.example.com/abs/")!, token: { _ in "t" })
        await eventually("a socket is opened") { connector.sockets.count == 1 }
        XCTAssertEqual(connector.urls[0].absoluteString, "wss://books.example.com/abs/socket.io/?EIO=4&transport=websocket",
                       "a server installed under a path keeps it")
        let socket = connector.sockets[0]
        signIn(socket)
        guard case .connected = await next(events) else { return XCTFail("expected connected") }

        socket.serverSays(#"42["user_online",{"id":"u"}]"#)
        socket.serverSays(#"42["user_item_progress_updated",{"id":"p","sessionId":"s1","deviceDescription":"x","data":{"id":"p","libraryItemId":"book","episodeId":null,"duration":224,"progress":0.25,"currentTime":56,"isFinished":false,"lastUpdate":1795962000000}}]"#)
        guard case .progressChanged(let progress, let session) = await next(events) else { return XCTFail("expected progress") }
        XCTAssertEqual(progress.libraryItemId, "book")
        XCTAssertEqual(progress.currentTime, 56)
        XCTAssertEqual(session, "s1")

        socket.serverSays(#"42["user_updated",{"id":"u","username":"root","type":"root","token":"secret","mediaProgress":[],"bookmarks":[{"libraryItemId":"book","title":"note","time":30,"createdAt":1}],"seriesHideFromContinueListening":["s"]}]"#)
        guard case .userChanged(let user) = await next(events) else { return XCTFail("expected the user") }
        XCTAssertEqual(user.bookmarks?.first?.title, "note")
        XCTAssertEqual(user.seriesHideFromContinueListening, ["s"])

        socket.serverSays(#"42["item_updated",{"id":"book"}]"#)
        guard case .booksChanged(["book"]) = await next(events) else { return XCTFail("expected the changed book") }
        socket.serverSays(#"42["item_removed",{"id":"book"}]"#)
        guard case .libraryChanged = await next(events) else { return XCTFail("expected a library change") }
        socket.serverSays(#"42["playlist_added",{"id":"pl"}]"#)
        guard case .listsChanged = await next(events) else { return XCTFail("expected a lists change") }
        socket.serverSays(#"42["collection_removed",{"id":"c"}]"#)
        guard case .listsChanged = await next(events) else { return XCTFail("expected a lists change") }
        await events.stop()
    }

    func test_anExpiredTokenIsReplacedOnceOnTheSameSocket() async {
        let (events, connector) = make()
        let asked = Pauses()
        await events.start(address: URL(string: "http://h")!, token: { rejected in
            asked.take(.seconds(rejected == nil ? 0 : 1))
            return rejected == nil ? "old" : "fresh"
        })
        await eventually("a socket is opened") { connector.sockets.count == 1 }
        let socket = connector.sockets[0]
        socket.serverSays(Self.open)
        socket.serverSays(Self.namespace)
        await eventually("signs in") { socket.sent.contains(#"42["auth","old"]"#) }
        socket.serverSays(#"42["auth_failed",{"message":"Token expired"}]"#)
        await eventually("signs in again with the fresh token") { socket.sent.last == #"42["auth","fresh"]"# }
        XCTAssertFalse(socket.isClosed, "on the same connection")
        socket.serverSays(Self.signedIn)
        guard case .connected = await next(events) else { return XCTFail("expected connected") }
        XCTAssertEqual(asked.all, [.seconds(0), .seconds(1)], "the current token, then one replacement")
        await events.stop()
    }

    func test_aRefusedTokenWaitsMinutesAndDoesNotLoop() async {
        let (events, connector) = make()
        await events.start(address: URL(string: "http://h")!, token: { rejected in rejected == nil ? "bad" : nil })
        await eventually("a socket is opened") { connector.sockets.count >= 1 }
        let socket = connector.sockets[0]
        socket.serverSays(Self.open)
        socket.serverSays(Self.namespace)
        await eventually("signs in") { socket.sent.count == 2 }
        socket.serverSays(#"42["auth_failed",{"message":"Invalid token"}]"#)
        await eventually("gives the socket up") { socket.isClosed }
        await eventually("waits before trying again") { !self.pauses.all.isEmpty }
        XCTAssertGreaterThanOrEqual(pauses.all[0], .seconds(120), "minutes, not a tight loop")
        await events.stop()
    }

    func test_aDroppedConnectionIsRetriedWithGrowingPauses() async {
        let (events, connector) = make()
        await events.start(address: URL(string: "http://h")!, token: { _ in "t" })
        for attempt in 0..<4 {
            await eventually("attempt \(attempt + 1)") { connector.sockets.count == attempt + 1 }
            connector.sockets[attempt].serverCloses()
        }
        await eventually("four pauses") { self.pauses.all.count >= 4 }
        let taken = pauses.all.prefix(4).map { Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 }
        XCTAssertEqual(taken[0], 1, accuracy: 0.26)
        XCTAssertEqual(taken[1], 2, accuracy: 0.51)
        XCTAssertEqual(taken[2], 4, accuracy: 1.01)
        XCTAssertEqual(taken[3], 8, accuracy: 2.01)

        // Signing in resets the count, and losing it says so.
        await eventually("a fifth attempt") { connector.sockets.count == 5 }
        signIn(connector.sockets[4])
        guard case .connected = await next(events) else { return XCTFail("expected connected") }
        connector.sockets[4].serverCloses()
        guard case .disconnected = await next(events) else { return XCTFail("expected disconnected") }
        await eventually("pauses again") { self.pauses.all.count >= 5 }
        XCTAssertLessThan(pauses.all[4], .seconds(2), "back to a short pause after a good connection")
        await events.stop()
    }

    func test_aSilentConnectionIsTakenForDead() async {
        let (events, connector) = make(silence: .milliseconds(80))
        await events.start(address: URL(string: "http://h")!, token: { _ in "t" })
        await eventually("a socket is opened") { connector.sockets.count == 1 }
        signIn(connector.sockets[0])
        guard case .connected = await next(events) else { return XCTFail("expected connected") }
        // No ping arrives.
        await eventually("the silent socket is closed") { connector.sockets[0].isClosed }
        await eventually("and another is tried") { connector.sockets.count == 2 }
        await events.stop()
    }

    func test_stopClosesTheSocketAndStopsRetrying() async {
        let (events, connector) = make()
        await events.start(address: URL(string: "http://h")!, token: { _ in "t" })
        await eventually("a socket is opened") { connector.sockets.count == 1 }
        await events.stop()
        await eventually("the socket is closed") { connector.sockets[0].isClosed }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(connector.sockets.count, 1, "nothing more is tried")
    }

    /// Stopping closes the socket at once, and a frame the old connection
    /// still delivers is dropped: nothing from a server the app has left
    /// can arrive afterwards.
    func test_stopClosesAtOnceAndDropsWhatTheOldConnectionStillDelivers() async {
        let (events, connector) = make()
        await events.start(address: URL(string: "http://a")!, token: { _ in "t" })
        await eventually("a socket is opened") { connector.sockets.count == 1 }
        let old = connector.sockets[0]
        signIn(old)
        guard case .connected = await next(events) else { return XCTFail("expected connected") }

        await events.stop()
        XCTAssertTrue(old.isClosed, "closed by stop itself, not by the next frame")

        // Starting again for another server: only its events arrive.
        await events.start(address: URL(string: "http://b")!, token: { _ in "t" })
        await eventually("a second socket") { connector.sockets.count == 2 }
        signIn(connector.sockets[1])
        guard case .connected = await next(events) else { return XCTFail("expected connected") }
        connector.sockets[1].serverSays(#"42["item_updated",{"id":"from-b"}]"#)
        guard case .booksChanged(["from-b"]) = await next(events) else { return XCTFail("the new server's event, and no stale disconnect before it") }
        await events.stop()
    }

    func test_aReturningNetworkRetriesAtOnceInsteadOfWaitingOutThePause() async {
        let connector = ScriptedConnector()
        // A pause that does not end by itself.
        let events = ServerEvents(connector: connector, silenceLimit: .seconds(60), pause: { _ in try await Task.sleep(for: .seconds(600)) })
        await events.start(address: URL(string: "http://h")!, token: { _ in "t" })
        await eventually("first attempt") { connector.sockets.count == 1 }
        connector.sockets[0].serverCloses()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(connector.sockets.count, 1, "waiting out its pause")
        await events.retryNow(address: URL(string: "http://h")!, token: { _ in "t" })
        await eventually("tries again now") { connector.sockets.count == 2 }

        // Connected, a retry changes nothing.
        signIn(connector.sockets[1])
        guard case .connected = await next(events) else { return XCTFail("expected connected") }
        await events.retryNow(address: URL(string: "http://h")!, token: { _ in "t" })
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(connector.sockets.count, 2)
        XCTAssertFalse(connector.sockets[1].isClosed)
        await events.stop()
    }

    func test_framesAndRulesOnTheirOwn() {
        if case .event(let name, let payload) = SocketFrame(#"42["auth_failed",{"message":"Invalid token"}]"#) {
            XCTAssertEqual(name, "auth_failed")
            XCTAssertNotNil(payload)
        } else { XCTFail("an event frame") }
        if case .event("user_session_closed", _) = SocketFrame(#"42["user_session_closed","abc"]"#) {} else { XCTFail("a string payload is still an event") }
        if case .other = SocketFrame("42not json") {} else { XCTFail("rubbish is ignored") }
        if case .other = SocketFrame("") {} else { XCTFail("an empty frame is ignored") }
        XCTAssertEqual(SocketFrame.event("auth", "a\"b"), #"42["auth","a\"b"]"#, "the token is JSON-escaped")
        XCTAssertNil(ServerEvents.event(named: "user_stream_update", payload: nil))
        func ids(_ name: String, _ json: String?) -> [String]? {
            if case .booksChanged(let ids) = ServerEvents.event(named: name, payload: json.map { Data($0.utf8) }) { return ids }
            return nil
        }
        XCTAssertEqual(ids("items_updated", #"[{"id":"a","media":{}},{"id":"b"},{"no":"id"}]"#), ["a", "b"], "a scan names several at once")
        XCTAssertEqual(ids("item_added", #"{"id":"new"}"#), ["new"])
        XCTAssertNil(ids("item_updated", nil), "with nothing to say which, it is only a change")
        XCTAssertNil(ids("item_removed", #"{"id":"gone"}"#), "a book removed is not one to read again")
        XCTAssertNil(ids("series_updated", #"{"id":"s"}"#))
        if case .libraryChanged = ServerEvents.event(named: "item_updated", payload: Data("[]".utf8)) {} else { XCTFail("still a change") }
        XCTAssertNil(ServerEvents.event(named: "user_item_progress_updated", payload: Data("{}".utf8)), "a payload that does not decode is dropped")
        XCTAssertEqual(ServerEvents.backoff(afterFailures: 30, jitter: 0), .seconds(300), "never more than five minutes")
        XCTAssertEqual(ServerEvents.backoff(afterFailures: 0, jitter: 0), .seconds(1))

        if case .event(let name, let payload) = SocketFrame(#"42["item_updated",{"id":"b","note":"braces } ] \"escaped\""}]"#) {
            XCTAssertEqual(name, "item_updated")
            if case .booksChanged(let parsedIDs) = ServerEvents.event(named: name, payload: payload) {
                XCTAssertEqual(parsedIDs, ["b"])
            } else { XCTFail("expected .booksChanged") }
        } else { XCTFail("nested braces/brackets in strings must slice cleanly") }
        if case .event("ping_only", nil) = SocketFrame(#"42["ping_only"]"#) {} else { XCTFail("1-element event frame") }
        if case .other = SocketFrame(#"42["unclosed",{"id":1"#) {} else { XCTFail("unclosed JSON frame is ignored") }
    }
}
