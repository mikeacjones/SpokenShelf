import AVFoundation
import AudioToolbox
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

final class PlaybackSessionDecodingTests: XCTestCase {
    func test_decodes_real_session_payload() throws {
        let json = """
        {
          "id": "sess1",
          "userId": "u1",
          "libraryId": "lib1",
          "libraryItemId": "i1",
          "bookId": "b1",
          "mediaType": "book",
          "displayTitle": "What If?",
          "displayAuthor": "Randall Munroe",
          "coverPath": "/metadata/items/i1/cover.jpg",
          "duration": 23813.69,
          "playMethod": 0,
          "chapters": [{"id": 0, "start": 0, "end": 120, "title": "Intro"}],
          "currentTime": 42.5,
          "startTime": 0,
          "startedAt": 1,
          "audioTracks": [{
            "index": 1,
            "ino": "12345",
            "duration": 23813.69,
            "contentUrl": "/api/items/i1/file/12345",
            "mimeType": "audio/mp4",
            "title": null,
            "startOffset": 0
          }]
        }
        """.data(using: .utf8)!
        let sess = try JSONDecoder().decode(PlaybackSession.self, from: json)
        XCTAssertEqual(sess.id, "sess1")
        XCTAssertEqual(sess.audioTracks.first?.contentUrl, "/api/items/i1/file/12345")
        XCTAssertEqual(sess.duration, 23813.69, accuracy: 0.001)
        XCTAssertEqual(sess.chapters?.count, 1)
        XCTAssertEqual(sess.currentTime, 42.5)
    }

    func test_session_missing_optional_fields_decodes() throws {
        let json = """
        {
          "id": "sess1",
          "libraryItemId": "i1",
          "displayTitle": "Title",
          "duration": 100,
          "playMethod": 0,
          "audioTracks": []
        }
        """.data(using: .utf8)!
        let sess = try JSONDecoder().decode(PlaybackSession.self, from: json)
        XCTAssertEqual(sess.audioTracks.count, 0)
        XCTAssertNil(sess.chapters)
    }
}

final class BookChapterTests: XCTestCase {
    func test_duration_computed() {
        let chapter = BookChapter(id: 0, start: 10, end: 70, title: "Intro")
        XCTAssertEqual(chapter.duration, 60)
    }
}

final class StartSessionRequestTests: XCTestCase {
    override func tearDown() {
        OfflineURLProtocol.reset()
    }

    func test_encodes_expected_fields() throws {
        let req = StartSessionRequest.ios(deviceId: "dev-123", deviceModel: "iPhone")
        let data = try JSONEncoder().encode(req)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let device = try XCTUnwrap(obj?["deviceInfo"] as? [String: Any])
        XCTAssertEqual(Set(device.keys), ["deviceId", "clientName", "clientVersion", "manufacturer", "model"])
        XCTAssertEqual(device["deviceId"] as? String, "dev-123")
        XCTAssertEqual(device["clientName"] as? String, "SpokenShelf")
        XCTAssertEqual(device["manufacturer"] as? String, "Apple")
        XCTAssertEqual(device["model"] as? String, "iPhone")
        XCTAssertEqual(obj?["mediaPlayer"] as? String, "avfoundation")
        XCTAssertEqual(obj?["forceTranscode"] as? Bool, false)
        let mimes = obj?["supportedMimeTypes"] as? [String] ?? []
        XCTAssertTrue(mimes.contains("audio/mp4"))
    }

    func test_forceTranscode_encodesTrue_andServiceForwardsIt() async throws {
        let req = StartSessionRequest.ios(deviceId: "dev-123", deviceModel: "iPad", forceTranscode: true)
        let data = try JSONEncoder().encode(req)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(obj?["forceTranscode"] as? Bool, true)
        XCTAssertEqual(obj?["forceDirectPlay"] as? Bool, false)

        OfflineURLProtocol.handler = { _ in
            (200, Data(#"{"id":"s1","libraryItemId":"book-1","duration":100,"playMethod":2,"audioTracks":[]}"#.utf8))
        }
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        let service = LibraryService(client: client)
        let session = try await service.startPlaybackSession(itemId: "book-1", deviceId: "dev-123", deviceModel: "iPad", forceTranscode: true)
        XCTAssertEqual(session.playMethod, 2)

        let body = try XCTUnwrap(OfflineURLProtocol.receivedRequests.last?.capturedBody)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(sent["forceTranscode"] as? Bool, true)
        XCTAssertEqual((sent["deviceInfo"] as? [String: Any])?["model"] as? String, "iPad")
    }

    @MainActor
    func test_liveAndOfflineSessionsCarryExplicitPhonePadAndWatchDeviceModels() async throws {
        let entry = JournalEntry(
            seq: 1, itemID: "book-1", position: 60, duration: 600, wallTime: 60_000,
            listened: 60, sessionID: nil, sessionOpen: false, isFinished: false, synced: false
        )
        for expectedModel in ["iPhone", "iPad", "Watch"] {
            let liveData = try JSONEncoder().encode(StartSessionRequest.ios(deviceId: "dev-123", deviceModel: expectedModel))
            let liveObj = try XCTUnwrap(JSONSerialization.jsonObject(with: liveData) as? [String: Any])
            let liveDevice = try XCTUnwrap(liveObj["deviceInfo"] as? [String: Any])
            XCTAssertEqual(Set(liveDevice.keys), ["deviceId", "clientName", "clientVersion", "manufacturer", "model"])
            XCTAssertEqual(liveDevice["manufacturer"] as? String, "Apple")
            XCTAssertEqual(liveDevice["model"] as? String, expectedModel)

            let localPayload = try XCTUnwrap(ProgressJournal.payload(for: [entry], item: nil, deviceID: "dev-123", deviceModel: expectedModel))
            let localData = try JSONEncoder().encode(localPayload)
            let localObj = try XCTUnwrap(JSONSerialization.jsonObject(with: localData) as? [String: Any])
            let localDevice = try XCTUnwrap(localObj["deviceInfo"] as? [String: Any])
            XCTAssertEqual(Set(localDevice.keys), ["deviceId", "clientName", "clientVersion", "manufacturer", "model"])
            XCTAssertEqual(localDevice["manufacturer"] as? String, "Apple")
            XCTAssertEqual(localDevice["model"] as? String, expectedModel)
        }

        let itemData = Data(#"{"id":"book-1","libraryId":"lib","mediaType":"book","addedAt":0,"media":{"id":"m1","metadata":{"title":"Book","authorName":"Author"},"duration":600}}"#.utf8)
        let book = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: itemData)

        nonisolated(unsafe) var liveModels: [String] = []
        nonisolated(unsafe) var localModels: [String] = []
        OfflineURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if path == "/api/items/book-1/play" {
                if let model = (body?["deviceInfo"] as? [String: Any])?["model"] as? String {
                    liveModels.append(model)
                }
                return (200, Data(#"{"id":"s-\#(UUID().uuidString)","libraryItemId":"book-1","duration":600,"playMethod":0,"audioTracks":[]}"#.utf8))
            }
            if path == "/api/session/local-all" {
                let sessions = body?["sessions"] as? [[String: Any]] ?? []
                for session in sessions {
                    if let model = (session["deviceInfo"] as? [String: Any])?["model"] as? String {
                        localModels.append(model)
                    }
                }
                let results = sessions.compactMap { ($0["id"] as? String).map { ["id": $0, "success": true] as [String: Any] } }
                return (200, (try? JSONSerialization.data(withJSONObject: ["results": results])) ?? Data())
            }
            if path == "/api/me" || path == "/api/me/progress" {
                return (200, Data(#"{"id":"u","username":"u","mediaProgress":[]}"#.utf8))
            }
            if path.hasPrefix("/api/items/book-1") {
                return (200, Data(#"{"id":"book-1","libraryId":"lib","mediaType":"book","addedAt":0,"media":{"id":"m1","metadata":{"title":"Book","authorName":"Author"},"duration":600,"chapters":[]}}"#.utf8))
            }
            return (200, Data("{}".utf8))
        }

        func makeTestEnvironment(id: String) throws -> AccountEnvironment {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("env-\(id)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let suite = "suite-\(id)-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(id).\(UUID().uuidString)")
            try keychain.set("https://offline.example.com", for: Keychain.Key.serverURL)
            try keychain.set("u", for: Keychain.Key.username)
            try keychain.set("token-123", for: Keychain.Key.accessToken)
            return AccountEnvironment(
                id: id,
                kind: .live,
                keychain: keychain,
                defaults: defaults,
                settingsDefaults: defaults,
                databaseURL: root.appendingPathComponent("library.sqlite"),
                progressDirectory: root.appendingPathComponent("progress", isDirectory: true),
                downloadsDirectory: root.appendingPathComponent("downloads", isDirectory: true),
                downloadSessionIdentifier: "tv.cruzjones.spokenshelf.tests.dl.\(id).\(UUID().uuidString)",
                clientFactory: { config, token in offlineClient(config: config, token: token) },
                localMedia: nil,
                coverSession: nil
            )
        }

        // 1. Active AppModel on .pad and .phone
        for (idiom, expected) in [(UIUserInterfaceIdiom.pad, "iPad"), (.phone, "iPhone")] {
            let env = try makeTestEnvironment(id: "active-\(expected)")
            let auth = env.auth()
            await auth.restore()
            let appModel = AppModel(environment: env, device: AppDevice(idiom: idiom))
            await appModel.player.load(item: book)
            appModel.journal.append(itemID: "book-1", position: 45, duration: 600, listened: 45, sessionID: nil, sessionOpen: false, wallTime: 1_000)
            await appModel.player.uploadOfflineListening()
            appModel.player.teardown()
            env.eraseEverything()
        }
        XCTAssertEqual(liveModels, ["iPad", "iPhone"])
        XCTAssertEqual(localModels, ["iPad", "iPhone"])

        // 2. InactiveAccountUpload on .pad
        let inactiveEnv = try makeTestEnvironment(id: "inactive-pad")
        let inactiveAuth = inactiveEnv.auth()
        await inactiveAuth.restore()
        let inactiveDB = try LibraryDatabase(url: inactiveEnv.databaseURL)
        ProgressJournal(database: inactiveDB).append(
            itemID: "book-1", position: 90, duration: 600, listened: 30,
            sessionID: nil, sessionOpen: false, wallTime: 1_000
        )
        let sentInactive = await InactiveAccountUpload.send(inactiveEnv, restored: inactiveAuth, device: AppDevice(idiom: .pad))
        XCTAssertTrue(sentInactive)
        XCTAssertEqual(localModels.last, "iPad")
        inactiveEnv.eraseEverything()

        // 3. Standalone WatchListening ("Watch")
        let watchDir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString)", isDirectory: true)
        let watchKeychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.watchmodel.\(UUID().uuidString)")
        try watchKeychain.set("https://offline.example.com", for: Keychain.Key.serverURL)
        try watchKeychain.set("u", for: Keychain.Key.username)
        try watchKeychain.set("token-123", for: Keychain.Key.accessToken)
        let watchAuth = AuthStore(
            keychain: watchKeychain,
            serverStore: ServerConfigStore(keychain: watchKeychain),
            clientFactory: { config, token in offlineClient(config: config, token: token) }
        )
        await watchAuth.restore()
        let watchSuite = "watch-suite-\(UUID().uuidString)"
        let watchListening = WatchListening(
            auth: watchAuth,
            directory: watchDir,
            deviceID: "watch-dev-1",
            sessionIdentifier: "tv.cruzjones.spokenshelf.tests.watchdl.\(UUID().uuidString)",
            defaults: UserDefaults(suiteName: watchSuite)!
        )
        await watchListening.player.load(item: book)
        watchListening.player.journal?.append(
            itemID: "book-1", position: 120, duration: 600, listened: 30,
            sessionID: nil, sessionOpen: false, wallTime: 1_000
        )
        await watchListening.syncListening()
        watchListening.player.teardown()
        try? FileManager.default.removeItem(at: watchDir)
        UserDefaults().removePersistentDomain(forName: watchSuite)

        XCTAssertEqual(liveModels, ["iPad", "iPhone", "Watch"])
        XCTAssertEqual(localModels, ["iPad", "iPhone", "iPad", "Watch"])
    }
}

@MainActor
final class PlayerEngineSyncMathTests: XCTestCase {
    func test_rate_cycle_wraps() {
        let engine = PlayerEngine(
            service: { LibraryService(client: APIClient.default(config: ServerConfig(url: "x", username: "y"), token: nil)) },
            tokenProvider: { nil },
            deviceID: "test",
            deviceModel: "iPhone"
        )
        let initial = engine.rate
        var observed: [Float] = [initial]
        for _ in 0..<5 {
            engine.cycleRate()
            observed.append(engine.rate)
        }
        XCTAssertEqual(observed.sorted().first!, 0.75, accuracy: 0.001)
        XCTAssertEqual(Set(observed).sorted().count, PlayerEngine.rateOptions.count)
    }

    func test_seek_clamps_to_range() {
        let engine = PlayerEngine(
            service: { LibraryService(client: APIClient.default(config: ServerConfig(url: "x", username: "y"), token: nil)) },
            tokenProvider: { nil },
            deviceID: "test",
            deviceModel: "iPhone"
        )
        engine.seek(to: -10)
        XCTAssertEqual(engine.currentTime, 0)
    }

    func test_current_chapter_identifies_position() {
        let chapters = [
            BookChapter(id: 0, start: 0, end: 100, title: "A"),
            BookChapter(id: 1, start: 100, end: 200, title: "B"),
            BookChapter(id: 2, start: 200, end: 300, title: "C"),
        ]
        XCTAssertEqual(PlayerEngine.chapter(at: 0, in: chapters), chapters[0])
        XCTAssertEqual(PlayerEngine.chapter(at: 150, in: chapters), chapters[1])
        XCTAssertEqual(PlayerEngine.chapter(at: 300, in: chapters), chapters[2])
        XCTAssertNil(PlayerEngine.chapter(at: 10, in: []))
    }
}

/// URLProtocol stub whose `/play` responses can be held open on demand
/// while other endpoints (chapters, progress sync) answer immediately.
private final class GatedLoadingServer: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var serverPosition: [String: Double] = [:]
    nonisolated(unsafe) static var gatePlayForID: String?
    nonisolated(unsafe) static var pendingPlayRelease: (@Sendable () -> Void)?
    nonisolated(unsafe) static var onPlayGated: (@Sendable () -> Void)?
    nonisolated(unsafe) static var requests: [(method: String, path: String)] = []

    static func reset() {
        lock.withLock {
            serverPosition = [:]
            gatePlayForID = nil
            pendingPlayRelease = nil
            onPlayGated = nil
            requests = []
        }
    }

    static func releasePlay() {
        let release: (@Sendable () -> Void)? = lock.withLock {
            let r = pendingPlayRelease
            pendingPlayRelease = nil
            gatePlayForID = nil
            return r
        }
        release?()
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedLoadingServer.self]
        return URLSession(configuration: config)
    }()

    static func book(_ id: String, duration: Double = 3600) -> ShelfCore.LibraryItem {
        try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: bookJSON(id, duration: duration))
    }

    private static func bookJSON(_ id: String, duration: Double = 3600) -> Data {
        Data(#"{"id": "\#(id)", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-\#(id)", "metadata": {"title": "Book \#(id)"}, "duration": \#(duration), "chapters": [{"id": 0, "start": 0, "end": 1200, "title": "Ch 1"}, {"id": 1, "start": 1200, "end": 2400, "title": "Ch 2"}, {"id": 2, "start": 2400, "end": 3600, "title": "Ch 3"}]}}"#.utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let parts = request.url?.pathComponents ?? []
        let method = request.httpMethod ?? "GET"
        var shouldGate = false
        var response: (Int, Data) = (200, Data("{}".utf8))

        Self.lock.withLock {
            Self.requests.append((method, path))
            if parts.count > 4, parts[2] == "items", parts.last == "play" {
                let id = parts[3]
                let position = Self.serverPosition[id] ?? 0
                shouldGate = (Self.gatePlayForID == id)
                response = (200, Data("""
                {"id": "sess-\(id)", "libraryItemId": "\(id)", "displayTitle": "Book \(id)", "duration": 3600, "playMethod": 0,
                 "serverVersion": "2.38.0", "currentTime": \(position), "startedAt": \(PlaybackProgressStore.nowMillis()),
                 "chapters": [{"id": 0, "start": 0, "end": 1200, "title": "Ch 1"},
                              {"id": 1, "start": 1200, "end": 2400, "title": "Ch 2"},
                              {"id": 2, "start": 2400, "end": 3600, "title": "Ch 3"}],
                 "audioTracks": [{"index": 1, "duration": 3600, "contentUrl": "/api/items/\(id)/file/1", "startOffset": 0}]}
                """.utf8))
            } else if parts.count > 3, parts[2] == "items" {
                response = (200, Self.bookJSON(parts[3]))
            }
        }

        let (status, data) = response
        nonisolated(unsafe) let runLoop = CFRunLoopGetCurrent()
        nonisolated(unsafe) let proto = self
        let deliver: @Sendable () -> Void = {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
                guard let url = proto.request.url,
                      let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
                proto.client?.urlProtocol(proto, didReceive: http, cacheStoragePolicy: .notAllowed)
                proto.client?.urlProtocol(proto, didLoad: data)
                proto.client?.urlProtocolDidFinishLoading(proto)
            }
            CFRunLoopWakeUp(runLoop)
        }

        if shouldGate {
            let notify: (@Sendable () -> Void)? = Self.lock.withLock {
                Self.pendingPlayRelease = deliver
                return Self.onPlayGated
            }
            notify?()
        } else {
            deliver()
        }
    }

    override func stopLoading() {}
}

@MainActor
final class PlayerLoadingAndSeekGuardTests: XCTestCase {
    private var tempDir: URL!
    private var engine: PlayerEngine!

    override func setUp() async throws {
        GatedLoadingServer.reset()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        let client = APIClient(
            baseURL: URL(string: "https://gated.example.com")!,
            token: "t",
            session: GatedLoadingServer.session,
            decoder: JSONDecoder(),
            encoder: JSONEncoder()
        )
        engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.smartRewindEnabled = false
        engine.localURLResolver = { _ in clip }
    }

    override func tearDown() async throws {
        GatedLoadingServer.releasePlay()
        engine.teardown()
        await engine.waitForPendingServerCalls()
        engine = nil
        GatedLoadingServer.reset()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func waitForGatedPlay() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyGated: Bool = GatedLoadingServer.lock.withLock {
                if GatedLoadingServer.pendingPlayRelease != nil { return true }
                GatedLoadingServer.onPlayGated = { continuation.resume() }
                return false
            }
            if alreadyGated { continuation.resume() }
        }
    }

    func test_skipsDuringLoadingDoNotMovePositionOrPersistProgress() async throws {
        GatedLoadingServer.lock.withLock {
            GatedLoadingServer.serverPosition["book-2"] = 1800
            GatedLoadingServer.gatePlayForID = "book-2"
        }

        let loadTask = Task { await engine.load(item: GatedLoadingServer.book("book-2")) }
        await waitForGatedPlay()
        XCTAssertEqual(engine.state, .loading)
        XCTAssertEqual(engine.currentTime, 0)

        // Trigger skips and seeks from in-app, lock screen, and headphones while loading.
        engine.skipForward()
        engine.skipBackward()
        engine.nextChapter()
        engine.previousChapter()
        engine.seek(to: 500)
        RemoteCommandActions.skipForward(engine, policy: RemoteControlPolicy(buttons: .skip))
        RemoteCommandActions.skipBackward(engine, policy: RemoteControlPolicy(buttons: .skip))
        RemoteCommandActions.next(engine, policy: RemoteControlPolicy(headphonePresses: .skip))
        RemoteCommandActions.previous(engine, policy: RemoteControlPolicy(headphonePresses: .skip))
        RemoteCommandActions.seek(engine, to: 600, policy: RemoteControlPolicy(scrubbing: true))

        // Allow any erroneously queued sync tasks a chance to run before assertions.
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(engine.currentTime, 0, "skips during load must not move position to 0 + skipInterval")
        XCTAssertNil(engine.progressStore.record(for: "book-2"), "skips during load must not save progress locally")
        let progressWrites = GatedLoadingServer.lock.withLock {
            GatedLoadingServer.requests.filter { $0.path.contains("/progress/") || $0.path.hasSuffix("/sync") }
        }
        XCTAssertTrue(progressWrites.isEmpty, "skips during load must not sync progress to the server: \(progressWrites)")

        GatedLoadingServer.releasePlay()
        await loadTask.value

        XCTAssertEqual(engine.state, .ready)
        XCTAssertEqual(engine.currentTime, 1800, accuracy: 0.5, "server's real progress must load intact")
    }

    func test_playPauseDuringLoadingDoesNotResumePreviousBookOrPersistProgress() async throws {
        GatedLoadingServer.lock.withLock {
            GatedLoadingServer.serverPosition["book-1"] = 50
            GatedLoadingServer.serverPosition["book-2"] = 1800
        }

        // Load and pause book-1 so a real AVPlayer exists for it before switching.
        await engine.load(item: GatedLoadingServer.book("book-1"))
        engine.play()
        engine.pause()
        await engine.waitForPendingServerCalls()

        GatedLoadingServer.lock.withLock {
            GatedLoadingServer.requests.removeAll()
            GatedLoadingServer.gatePlayForID = "book-2"
        }

        var playedIDs: [String] = []
        engine.onPlay = { playedIDs.append($0) }

        let loadTask = Task { await engine.load(item: GatedLoadingServer.book("book-2")) }
        await waitForGatedPlay()
        XCTAssertEqual(engine.state, .loading)
        XCTAssertEqual(engine.loadedItem?.id, "book-2")

        // Tap play, toggle, and pause from in-app and remote surfaces while book-2 is still loading.
        engine.play()
        engine.togglePlay()
        RemoteCommandActions.play(engine)
        RemoteCommandActions.toggle(engine)
        engine.pause()
        RemoteCommandActions.pause(engine)

        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(engine.state, .loading, "play/pause while loading must keep state .loading")
        XCTAssertFalse(engine.isPlaying, "play/pause while loading must not resume the previous book's AVPlayer")
        XCTAssertTrue(playedIDs.isEmpty, "onPlay must not fire while loading: \(playedIDs)")
        XCTAssertEqual(engine.currentTime, 0, "previous book's ticks must not bleed into the loading book")
        XCTAssertNil(engine.progressStore.record(for: "book-2"), "pause while loading must not persist 0:00 locally")
        let book2Writes = GatedLoadingServer.lock.withLock {
            GatedLoadingServer.requests.filter { $0.path.contains("/progress/book-2") }
        }
        XCTAssertTrue(book2Writes.isEmpty, "pause while loading must not sync 0:00 to the server: \(book2Writes)")

        GatedLoadingServer.releasePlay()
        await loadTask.value

        XCTAssertEqual(engine.state, .ready)
        XCTAssertEqual(engine.loadedItem?.id, "book-2")
        XCTAssertEqual(engine.currentTime, 1800, accuracy: 0.5)
    }

    func test_slowStreamingSeekPastTwoSecondsIgnoresZeroTicksUntilComplete() async throws {
        GatedLoadingServer.lock.withLock {
            GatedLoadingServer.serverPosition["book-1"] = 10
        }
        await engine.load(item: GatedLoadingServer.book("book-1"))

        var completions: [@Sendable (Bool) -> Void] = []
        engine.performSeek = { _, _, completion in
            completions.append(completion)
        }

        engine.seek(to: 1800)
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(engine.currentTime, 1800)

        // Hold the seek open past the old 2-second expiry and inject a pre-seek 0.0 tick.
        try await Task.sleep(for: .milliseconds(2150))
        engine.tick(itemTime: 0.0)
        engine.saveNow()

        XCTAssertEqual(engine.currentTime, 1800, "pre-seek 0.0 tick past 2 s must not overwrite currentTime")
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.currentTime ?? -1, 1800, accuracy: 0.5,
                       "pre-seek 0.0 tick must not be persisted over the real position")

        // A newer seek supersedes the first; cancelling the first must not lift the guard.
        engine.seek(to: 2100)
        XCTAssertEqual(completions.count, 2)
        completions[0](false)
        await Task.yield()
        engine.tick(itemTime: 0.0)
        XCTAssertEqual(engine.currentTime, 2100, "cancelled earlier seek must not lift guard for the active seek")

        // Once the active seek finishes, ticks resume updating currentTime.
        completions[1](true)
        await Task.yield()
        engine.tick(itemTime: 2100.5)
        XCTAssertEqual(engine.currentTime, 2100.5, accuracy: 0.01)
    }
}

final class TranscodeFallbackClassifierTests: XCTestCase {
    func test_formatParseAndCodecAVErrorsTriggerTranscodeFallback() {
        let codes: [AVError.Code] = [
            .fileFormatNotRecognized,
            .fileFailedToParse,
            .failedToParse,
            .decodeFailed,
            .decoderNotFound,
            .formatUnsupported,
            .undecodableMediaData,
            .invalidSourceMedia,
        ]
        for code in codes {
            let error = NSError(domain: AVFoundationErrorDomain, code: code.rawValue)
            XCTAssertTrue(PlayerEngine.shouldFallbackToTranscode(for: error), "Expected fallback for AVError.\(code)")
        }
    }

    func test_unknownAVErrorWrappingAudioFormatOSStatusTriggersTranscodeFallback() {
        let osStatuses: [Int] = [
            Int(kAudioFileUnsupportedFileTypeError),
            Int(kAudioFileUnsupportedDataFormatError),
            Int(kAudioFileInvalidFileError),
            Int(kAudioFileInvalidChunkError),
            -12848,
            -12847,
            -12873,
        ]
        for status in osStatuses {
            let underlying = NSError(domain: NSOSStatusErrorDomain, code: status)
            let wrapped = NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue,
                                  userInfo: [NSUnderlyingErrorKey: underlying])
            XCTAssertTrue(PlayerEngine.shouldFallbackToTranscode(for: wrapped), "Expected fallback for OSStatus \(status)")
        }
        let oggError = NSError(domain: AVFoundationErrorDomain, code: AVError.failedToLoadMediaData.rawValue,
                               userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12873)])
        XCTAssertTrue(PlayerEngine.shouldFallbackToTranscode(for: oggError))
    }

    func test_missingFileHttpAndNetworkErrorsDoNotTriggerTranscodeFallback() {
        let nonCodecErrors: [Error?] = [
            nil,
            URLError(.fileDoesNotExist),
            URLError(.resourceUnavailable),
            URLError(.badServerResponse),
            URLError(.timedOut),
            URLError(.notConnectedToInternet),
            NSError(domain: AVFoundationErrorDomain, code: AVError.contentIsUnavailable.rawValue),
            NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue),
            NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: "CoreMediaErrorDomain", code: -12938)]),
            NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12938)]),
            NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: URLError(.fileDoesNotExist)]),
            NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)]),
            NSError(domain: AVFoundationErrorDomain, code: AVError.fileFormatNotRecognized.rawValue,
                    userInfo: [NSUnderlyingErrorKey: URLError(.fileDoesNotExist)]),
        ]
        for error in nonCodecErrors {
            XCTAssertFalse(PlayerEngine.shouldFallbackToTranscode(for: error), "Did not expect fallback for \(String(describing: error))")
        }
    }
}
