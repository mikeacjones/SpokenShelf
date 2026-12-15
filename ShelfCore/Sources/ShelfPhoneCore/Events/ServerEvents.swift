import Foundation
import ShelfCore

/// What the server says has changed, as the app needs to hear it. The
/// server's many event names are folded into these few.
public enum ServerEvent: Sendable {
    /// Signed in on the socket; events will follow.
    case connected
    /// The connection is gone. It is retried; nothing needs doing.
    case disconnected
    /// A playback session moved this progress. `sessionID` is the session
    /// that did it, so a device can ignore the echo of its own.
    case progressChanged(MediaProgress, sessionID: String?)
    /// The user's own data changed: progress, bookmarks, hidden series.
    /// The whole user comes with it, so no fetch is needed.
    case userChanged(MeResponse)
    /// These books were added or changed, by their ids: an edit, a
    /// match, a new cover, or a scan that found them altered.
    case booksChanged([String])
    /// Something else changed in a library: a book removed, a series
    /// or an author renamed.
    case libraryChanged
    /// A playlist or a collection changed.
    case listsChanged
}

/// One open socket. The seam between the protocol the server speaks and
/// the network: `URLSessionWebSocketConnector` in the app, a scripted one
/// in tests.
public protocol WebSocketConnection: Sendable {
    func send(_ text: String) async throws
    /// The next text message; throws when the socket closes or fails.
    func receive() async throws -> String
    func close()
}

public protocol WebSocketConnecting: Sendable {
    func connect(to url: URL, headers: [String: String]) -> WebSocketConnection
}

/// Hears about changes on the server as they happen, over the socket the
/// server offers its own clients. `start` it and read `events`; everything
/// about the socket stays in here: the framing, signing in, answering
/// pings, noticing a dead connection, reconnecting with growing pauses and
/// getting a fresh token when the server says the old one has expired.
///
/// It is an accelerator, never a dependency: the app still syncs on launch,
/// on returning to the foreground and when the network comes back, so a
/// server or proxy that refuses the socket costs nothing but immediacy.
/// No frame is ever logged: one of them carries a token.
public actor ServerEvents {
    /// The current token, or with a token the server rejected, a
    /// replacement for it (nil when there is none to be had).
    public typealias TokenSource = @Sendable (_ rejected: String?) async -> String?

    public nonisolated let events: AsyncStream<ServerEvent>
    private let continuation: AsyncStream<ServerEvent>.Continuation
    private let connector: WebSocketConnecting
    private let pause: @Sendable (Duration) async throws -> Void
    /// How long the socket may be silent before it is taken for dead. The
    /// server pings every 25 seconds and allows 20 for the answer.
    private let silenceLimit: Duration
    private var run: Task<Void, Never>?
    /// The socket open now, so `stop` can close it. Waiting on a socket
    /// does not end when its task is cancelled; only closing it does.
    private var socket: WebSocketConnection?
    /// Goes up on every `start` and `stop`. A connection made under an
    /// earlier number is finished with: nothing it still delivers is
    /// passed on, so no event from a server or account the app has left
    /// can arrive afterwards.
    private var generation = 0
    /// True between signing in on the socket and losing it.
    private var isConnected = false

    public init(
        connector: WebSocketConnecting = URLSessionWebSocketConnector(),
        silenceLimit: Duration = .seconds(50),
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.connector = connector
        self.silenceLimit = silenceLimit
        self.pause = pause
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    /// Connects and stays connected until `stop`. Calling it again starts
    /// afresh with the new address, headers and token source.
    public func start(address: URL, headers: [String: String] = [:], token: @escaping TokenSource) {
        stop()
        let url = Self.socketURL(for: address)
        let mine = generation
        run = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                let outcome = await self.connectOnce(url: url, headers: headers, token: token, generation: mine)
                if Task.isCancelled { return }
                switch outcome {
                case .wasConnected: failures = 0
                case .failed: failures += 1
                case .refused: failures = max(failures + 1, Self.refusedFailures)
                }
                do { try await self.pause(Self.backoff(afterFailures: failures)) } catch { return }
            }
        }
    }

    /// Stops for good: the socket is closed now, and anything it had
    /// still to deliver is dropped.
    public func stop() {
        generation += 1
        run?.cancel()
        run = nil
        socket?.close()
        socket = nil
        isConnected = false
    }

    /// The network may be back: if the connection is down and waiting out
    /// a pause before its next attempt, try now instead. Does nothing
    /// while connected or stopped.
    public func retryNow(address: URL, headers: [String: String] = [:], token: @escaping TokenSource) {
        guard run != nil, !isConnected else { return }
        start(address: address, headers: headers, token: token)
    }

    private func isCurrent(_ number: Int) -> Bool { number == generation }

    // MARK: One connection

    private enum Outcome {
        /// Signed in at some point: retry soon.
        case wasConnected
        /// Never got as far as signing in.
        case failed
        /// The server would not have this account's token: retry rarely.
        case refused
    }

    private func connectOnce(url: URL, headers: [String: String], token: TokenSource, generation mine: Int) async -> Outcome {
        guard isCurrent(mine) else { return .failed }
        let socket = connector.connect(to: url, headers: headers)
        self.socket = socket
        var watchdog: Task<Void, Never>?
        defer {
            watchdog?.cancel()
            socket.close()
            if isCurrent(mine) {
                self.socket = nil
                isConnected = false
            }
        }
        var signedIn = false
        var sentToken: String?
        var askedForFreshToken = false
        let limit = silenceLimit
        func feedWatchdog() {
            watchdog?.cancel()
            watchdog = Task {
                try? await Task.sleep(for: limit)
                if !Task.isCancelled { socket.close() }
            }
        }
        feedWatchdog()
        do {
            while !Task.isCancelled {
                let frame = try await socket.receive()
                // Stopped or restarted while waiting: this frame is from a
                // connection the app has finished with.
                guard isCurrent(mine) else { return .failed }
                feedWatchdog()
                switch SocketFrame(frame) {
                case .open:
                    try await socket.send("40")
                case .namespaceConnected:
                    guard let current = await token(nil), isCurrent(mine) else { return .refused }
                    sentToken = current
                    try await socket.send(SocketFrame.event("auth", current))
                case .ping:
                    try await socket.send("3")
                case .event("init", _):
                    signedIn = true
                    isConnected = true
                    askedForFreshToken = false
                    continuation.yield(.connected)
                case .event("auth_failed", _):
                    // The socket stays open: sign in again on it, once,
                    // with a fresh token.
                    guard !askedForFreshToken, let fresh = await token(sentToken), fresh != sentToken, isCurrent(mine) else {
                        return signedIn ? .wasConnected : .refused
                    }
                    askedForFreshToken = true
                    sentToken = fresh
                    try await socket.send(SocketFrame.event("auth", fresh))
                case .event(let name, let payload):
                    if signedIn, let event = Self.event(named: name, payload: payload) { continuation.yield(event) }
                case .namespaceClosed:
                    throw CancellationError()
                case .other:
                    break
                }
            }
        } catch {
            // Closed, failed, timed out or cancelled: all the same here.
        }
        if signedIn {
            if isCurrent(mine) { continuation.yield(.disconnected) }
            return .wasConnected
        }
        return .failed
    }

    // MARK: Rules, pure so they are tested directly

    /// The server's socket for an address, keeping any path the server is
    /// installed under.
    static func socketURL(for address: URL) -> URL {
        var parts = URLComponents(url: address, resolvingAgainstBaseURL: false) ?? URLComponents()
        parts.scheme = parts.scheme?.lowercased() == "https" ? "wss" : "ws"
        let base = parts.path.hasSuffix("/") ? String(parts.path.dropLast()) : parts.path
        parts.path = base + "/socket.io/"
        parts.queryItems = [URLQueryItem(name: "EIO", value: "4"), URLQueryItem(name: "transport", value: "websocket")]
        return parts.url ?? address
    }

    /// A refusal counts as this many failures, so it waits minutes.
    static let refusedFailures = 8

    /// 1, 2, 4, 8 … seconds, at most five minutes, with a little
    /// randomness so many devices do not return in step.
    static func backoff(afterFailures failures: Int, jitter: Double = Double.random(in: 0...0.25)) -> Duration {
        let base = min(pow(2, Double(max(failures - 1, 0))), 300)
        return .seconds(max(base, 1) * (1 + jitter))
    }

    /// The server's event names folded into `ServerEvent`; nil for the
    /// ones the app has no use for.
    static func event(named name: String, payload: Data?) -> ServerEvent? {
        switch name {
        case "user_item_progress_updated":
            guard let payload, let change = try? JSONDecoder().decode(ProgressPayload.self, from: payload) else { return nil }
            return .progressChanged(change.data, sessionID: change.sessionId)
        case "user_updated":
            guard let payload, let user = try? JSONDecoder().decode(MeResponse.self, from: payload) else { return nil }
            return .userChanged(user)
        case "item_updated", "item_added", "items_updated", "items_added":
            // One book, or a list of them, each in full; only which
            // they are is taken from it.
            let ids = itemIDs(in: payload)
            return ids.isEmpty ? .libraryChanged : .booksChanged(ids)
        case let name where name.hasPrefix("item_") || name.hasPrefix("items_") || name.hasPrefix("series_")
            || name.hasPrefix("author_") || name.hasPrefix("authors_") || name.hasPrefix("library_"):
            return .libraryChanged
        case let name where name.hasPrefix("playlist_") || name.hasPrefix("collection_"):
            return .listsChanged
        default:
            return nil
        }
    }

    private struct IDOnly: Decodable {
        let id: String?
    }

    private static func itemIDs(in payload: Data?) -> [String] {
        guard let payload else { return [] }
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(IDOnly.self, from: payload) {
            return single.id.map { [$0] } ?? []
        }
        if let many = try? decoder.decode([Lenient<IDOnly>].self, from: payload) {
            return many.compactMap { $0.value?.id }
        }
        return []
    }

    private struct ProgressPayload: Decodable {
        let sessionId: String?
        let data: MediaProgress
    }
}

/// One message of the server's socket protocol (Engine.IO 4 carrying
/// Socket.IO): a digit or two of type, then JSON.
enum SocketFrame {
    case open
    case namespaceConnected
    case namespaceClosed
    case ping
    /// An event's name and its first argument as JSON.
    case event(String, Data?)
    case other

    init(_ text: String) {
        if text == "2" { self = .ping; return }
        if text.hasPrefix("42") {
            if let parsed = Self.parseEventFrame(text) {
                self = .event(parsed.name, parsed.payload)
                return
            }
            self = .other
            return
        }
        if text.hasPrefix("40") { self = .namespaceConnected; return }
        if text.hasPrefix("41") || text.hasPrefix("44") { self = .namespaceClosed; return }
        if text.hasPrefix("0") { self = .open; return }
        self = .other
    }

    /// Single-pass UTF-8 scanner for Socket.IO `42["event", payload]` frames,
    /// slicing the raw JSON payload bytes without ObjC `JSONSerialization`
    /// round-trips.
    private static func parseEventFrame(_ text: String) -> (name: String, payload: Data?)? {
        var copy = text
        return copy.withUTF8 { bytes in
            var i = 2 // skip "42"
            let count = bytes.count
            func skipSpace() {
                while i < count, bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0A || bytes[i] == 0x0D { i += 1 }
            }
            func scanString() -> (start: Int, end: Int, hasEscape: Bool)? {
                guard i < count, bytes[i] == 0x22 else { return nil }
                let start = i
                i += 1
                var hasEscape = false
                while i < count {
                    let b = bytes[i]
                    if b == 0x22 {
                        let end = i
                        i += 1
                        return (start, end, hasEscape)
                    }
                    if b == 0x5C {
                        hasEscape = true
                        i += 2
                        continue
                    }
                    if b < 0x20 { return nil }
                    i += 1
                }
                return nil
            }

            skipSpace()
            guard i < count, bytes[i] == 0x5B else { return nil }
            i += 1
            skipSpace()
            guard let nameSpan = scanString() else { return nil }
            let name: String
            if nameSpan.hasEscape {
                let slice = Data(bytes[nameSpan.start...nameSpan.end])
                guard let decoded = try? JSONDecoder().decode(String.self, from: slice) else { return nil }
                name = decoded
            } else {
                name = String(decoding: bytes[(nameSpan.start + 1)..<nameSpan.end], as: UTF8.self)
            }

            skipSpace()
            guard i < count else { return nil }
            if bytes[i] == 0x5D {
                i += 1
                skipSpace()
                return i == count ? (name, nil) : nil
            }
            guard bytes[i] == 0x2C else { return nil }
            i += 1
            skipSpace()
            guard i < count else { return nil }

            let payloadStart = i
            let first = bytes[i]
            if first == 0x7B || first == 0x5B {
                var depth = 0
                while i < count {
                    let b = bytes[i]
                    if b == 0x22 {
                        guard scanString() != nil else { return nil }
                        continue
                    }
                    if b == 0x7B || b == 0x5B {
                        depth += 1
                    } else if b == 0x7D || b == 0x5D {
                        depth -= 1
                        if depth == 0 {
                            i += 1
                            break
                        }
                    }
                    i += 1
                }
                guard depth == 0 else { return nil }
            } else if first == 0x22 {
                guard scanString() != nil else { return nil }
            } else {
                while i < count {
                    let b = bytes[i]
                    if b == 0x2C || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { break }
                    i += 1
                }
                guard i > payloadStart else { return nil }
            }
            let payloadEnd = i
            skipSpace()
            guard i < count else { return nil }
            if bytes[i] == 0x5D {
                i += 1
                skipSpace()
                guard i == count else { return nil }
            } else if bytes[i] != 0x2C {
                return nil
            }
            return (name, Data(bytes[payloadStart..<payloadEnd]))
        }
    }

    /// An event with one string argument, as the client sends it.
    static func event(_ name: String, _ argument: String) -> String {
        let body = (try? JSONEncoder().encode([name, argument])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return "42" + body
    }
}

/// The app's sockets: `URLSessionWebSocketTask`, with the server's custom
/// headers on the opening request.
public struct URLSessionWebSocketConnector: WebSocketConnecting {
    public init() {}

    public func connect(to url: URL, headers: [String: String]) -> WebSocketConnection {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let task = URLSession.shared.webSocketTask(with: request)
        // The user event carries every progress entry and bookmark.
        task.maximumMessageSize = 8 * 1024 * 1024
        task.resume()
        return Connection(task: task)
    }

    private struct Connection: WebSocketConnection {
        let task: URLSessionWebSocketTask

        func send(_ text: String) async throws { try await task.send(.string(text)) }

        func receive() async throws -> String {
            while true {
                if case .string(let text) = try await task.receive() { return text }
            }
        }

        func close() { task.cancel(with: .goingAway, reason: nil) }
    }
}
