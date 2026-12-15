import AVFoundation
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// A server made of stubs that streams any book in two files, its playback
/// sessions named in the order they were opened ("s1", "s2"). The audio of
/// either file is the bundled demo clip, so the player really plays.
enum StubbedStream {
    private static func bookJSON(_ id: String) -> Data {
        Data(#"{"id": "\#(id)", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Book"}, "duration": 224}}"#.utf8)
    }

    static func book() -> ShelfCore.LibraryItem {
        try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: bookJSON("book-1"))
    }

    @MainActor
    static func engine(progress: URL, address: String = "https://offline.example.com") throws -> PlayerEngine {
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        OfflineURLProtocol.handler = { request in
            let path = request.url?.pathComponents ?? []
            guard path.count > 3, path[2] == "items" else { return (200, Data("{}".utf8)) }
            guard path.last == "play" else { return (200, bookJSON(path[3])) }
            let opened = OfflineURLProtocol.receivedRequests.filter { $0.url?.lastPathComponent == "play" }.count
            return (200, Data("""
            {"id": "s\(opened)", "libraryItemId": "\(path[3])", "displayTitle": "Book", "duration": 224, "playMethod": 0,
             "serverVersion": "2.38.0", "currentTime": 10,
             "audioTracks": [{"index": 1, "duration": 112, "contentUrl": "/api/items/\(path[3])/file/1", "startOffset": 0},
                             {"index": 2, "duration": 112, "contentUrl": "/api/items/\(path[3])/file/2", "startOffset": 112}]}
            """.utf8))
        }
        let client = offlineClient(config: ServerConfig(url: address, username: "u"), token: "access-token-value")
        let engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "access-token-value" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: progress)
        // Its own, or a pause left by another test would be rewound from.
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { _ in clip }
        return engine
    }
}

@MainActor
private final class CountingNowPlaying: NowPlayingPublishing {
    weak var player: PlayerEngine?
    var metadata = 0
    var metadataChapters: [Int?] = []
    func bind(to player: PlayerEngine) { self.player = player }
    func apply(_ policy: RemoteControlPolicy) {}
    func refreshMetadata() {
        metadata += 1
        metadataChapters.append(player?.currentChapterIndex)
    }
    func refreshElapsed() {}
    func clear() {}
}

/// What keeps a book in the player through the things the system and the
/// server do to it: headphones going away, the media server restarting,
/// a session gone stale or dropped.
@MainActor
final class PlayerKeepAliveTests: XCTestCase {
    private var tempDir: URL!
    private var engine: PlayerEngine!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        engine = try StubbedStream.engine(progress: tempDir)
    }

    override func tearDown() async throws {
        engine.teardown()
        await engine.waitForPendingServerCalls()
        engine = nil
        OfflineURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    /// The book streaming and heard, well away from the server's place.
    private func play() async {
        await engine.load(item: StubbedStream.book())
        engine.seek(to: 40)
        engine.play()
        await eventually("the book is heard") { engine.isPlaying && engine.currentTime > 41 }
    }

    func test_headphonesGoingAwayPausesAndSavesThePlaceReached() async {
        await play()
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                                        userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        await eventually("playback stops") { engine.state == .paused }
        await engine.waitForPendingServerCalls()

        let saved = engine.progressStore.record(for: "book-1")?.currentTime ?? 0
        XCTAssertGreaterThan(saved, 41, "the place playback had reached, not the one it started from")
        XCTAssertEqual(saved, engine.currentTime, accuracy: 1)
    }

    func test_afterTheMediaServerRestartsTheBookPlaysOnFromWhereItWas() async {
        await play()
        let lockScreen = CountingNowPlaying()
        engine.attach(nowPlaying: lockScreen)
        let place = engine.currentTime

        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        await eventually("the lock screen is given the book again") { lockScreen.metadata > 0 }
        XCTAssertTrue(engine.isPlaying)
        await eventually("it plays on") { engine.currentTime > place + 1 }
        XCTAssertLessThan(engine.currentTime, place + 15, "from the same place")
    }

    /// The server closes a session nobody has used for a day and a half,
    /// and the address the audio came from dies with it.
    func test_aStreamLeftForHalfADayOpensANewSessionOnPlayAndCarriesOnFromTheSamePlace() async {
        await play()
        engine.pause()
        await engine.waitForPendingServerCalls()
        let place = engine.currentTime
        engine.sessionOpenedAt = Date().addingTimeInterval(-13 * 3600)

        engine.play()
        await eventually("it is heard again") { engine.isPlaying && engine.currentTime > place + 1 }
        XCTAssertEqual(engine.session?.id, "s2")
        XCTAssertLessThan(engine.currentTime, place + 15, "from where it was left, not from the server's place")
        XCTAssertNil(engine.lastError)
    }

    /// Left for half a day, in which another device moved the book on:
    /// the place saved here before went up again as the newer one.
    func test_aStreamLeftForHalfADayGoesWhereAnotherDeviceTookItMeanwhile() async throws {
        let server = OneBookServer(stub: OfflineURLProtocol.handler)
        OfflineURLProtocol.handler = { server.respond($0) }
        await play()
        engine.pause()
        await engine.waitForPendingServerCalls()
        engine.sessionOpenedAt = Date().addingTimeInterval(-13 * 3600)
        try await Task.sleep(for: .milliseconds(20))
        server.place = 150

        engine.play()
        await eventually("it plays in a new session") { engine.isPlaying && engine.session?.id == "s2" }
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(engine.currentTime, 150, accuracy: 3)
    }

    /// A server that has let a session go (it restarted, say) refuses
    /// the next file asked of it.
    private func refuseTheSecondFileOfTheFirstSession() {
        engine.localURLResolver = { [resolve = engine.localURLResolver] url in
            url.path.hasSuffix("/s1/track/2") ? URL(fileURLWithPath: "/nowhere.m4a") : resolve?(url)
        }
    }

    func test_aFileRefusedWhilePlayingOpensANewSessionAndPlaysOn() async {
        refuseTheSecondFileOfTheFirstSession()
        await play()

        engine.seek(to: 150)
        await eventually("the second file is heard, in a new session") { engine.session?.id == "s2" && engine.currentTime > 151 }
        XCTAssertTrue(engine.isPlaying)
        XCTAssertLessThan(engine.currentTime, 165)
        XCTAssertNil(engine.lastError)
    }

    /// Streaming from the local address and leaving home: the network
    /// change puts the primary address back, and the next file, asked of
    /// the local address that no longer answers, fails once.
    func test_aStreamCutOffByANetworkChangePlaysOnFromThePrimaryAddressAfterOneRetry() async {
        let addresses = ServerConfigStore(keychain: Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)"))
        addresses.config = ServerConfig(url: "https://audiobooks.example.com", username: "u", localURL: "http://192.168.1.10:13378", useLocal: true)
        let resolve = engine.localURLResolver
        engine.teardown()
        engine = PlayerEngine(service: { LibraryService(client: offlineClient(config: addresses.config, token: "t")) },
                              tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir)
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { url in
            url.host == "192.168.1.10" && url.path.hasSuffix("/track/2") ? URL(fileURLWithPath: "/nowhere.m4a") : resolve?(url)
        }
        await play()

        addresses.setUseLocal(false)
        engine.seek(to: 150)
        await eventually("the second file is heard, in a new session") { engine.session?.id == "s2" && engine.currentTime > 151 }
        let opened = OfflineURLProtocol.receivedRequests.filter { $0.url?.lastPathComponent == "play" }.compactMap(\.url?.host)
        XCTAssertEqual(opened, ["192.168.1.10", "audiobooks.example.com"])
        XCTAssertNil(engine.lastError)
    }

    func test_aFileRefusedWhilePausedIsOpenedAgainOnPlay() async throws {
        refuseTheSecondFileOfTheFirstSession()
        await engine.load(item: StubbedStream.book())
        engine.seek(to: 150)
        // Long enough for the player to have found the file missing.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(engine.session?.id, "s1", "nothing is done about it while it stands paused")

        engine.play()
        await eventually("the second file is heard, in a new session") { engine.session?.id == "s2" && engine.currentTime > 151 }
        XCTAssertLessThan(engine.currentTime, 165)
        XCTAssertNil(engine.lastError)
    }

    /// Played on, a failed file stood silent as "playing".
    func test_aDownloadedFileThatCannotPlayFailsOnEveryPress() async throws {
        let store = DownloadStore(directory: tempDir.appendingPathComponent("downloads"))
        let record = store.upsert(DownloadRecord(id: "book-1", title: "Book", author: "", duration: 224, fileName: "b.m4a", remoteURL: "",
                                                 totalBytes: 1, downloadedBytes: 1, status: .completed, lastError: nil,
                                                 startedAt: .now, completedAt: .now))
        try Data([0]).write(to: store.localURL(for: record))
        engine.downloadStore = store
        await engine.load(item: StubbedStream.book())

        for press in 1...2 {
            engine.play()
            await eventually("press \(press) is told failed") { engine.state == .failed("Playback stopped unexpectedly") }
        }
    }

    /// Starting another book while the previous book's end-of-book sync is
    /// still in flight must never mark the newly started book finished or
    /// fire `onBookFinished` with the new book.
    func test_switchingBooksDuringEndOfBookSyncOnlyFinishesTheBookThatEnded() async throws {
        let stateLock = NSLock()
        nonisolated(unsafe) var finishedProgressPosts: [String] = []
        nonisolated(unsafe) var syncedSessionIDs: [String] = []

        HoldSyncURLProtocol.reset()
        HoldSyncURLProtocol.lock.withLock {
            HoldSyncURLProtocol.holdNextSync = true
            HoldSyncURLProtocol.responder = { request in
                let path = request.url?.path ?? ""
                let parts = request.url?.pathComponents ?? []
                let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let isFinishedPost = body?["isFinished"] as? Bool == true
                if path.hasSuffix("/sync"), parts.count > 3 {
                    stateLock.withLock { syncedSessionIDs.append(parts[3]) }
                    return (200, Data("{}".utf8))
                }
                if path.hasPrefix("/api/me/progress/"), isFinishedPost {
                    stateLock.withLock { finishedProgressPosts.append(parts.last ?? "") }
                    return (200, Data("{}".utf8))
                }
                guard parts.count > 3, parts[2] == "items" else { return (200, Data("{}".utf8)) }
                let id = parts[3]
                let duration = id == "book-1" ? 2.2 : 224.0
                if parts.last == "play" {
                    return (200, Data("""
                    {"id": "s-\(id)", "libraryItemId": "\(id)", "displayTitle": "\(id)", "duration": \(duration), "playMethod": 0,
                     "serverVersion": "2.38.0", "currentTime": 0,
                     "audioTracks": [{"index": 1, "duration": \(duration), "contentUrl": "/api/items/\(id)/file/1", "startOffset": 0}]}
                    """.utf8))
                }
                return (200, Data(#"{"id": "\#(id)", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-\#(id)", "metadata": {"title": "\#(id)"}, "duration": \#(duration)}}"#.utf8))
            }
        }
        defer { HoldSyncURLProtocol.releaseHeld(); HoldSyncURLProtocol.reset() }

        let shortClip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sleep-chime", withExtension: "m4a"))
        let longClip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        let client = APIClient(baseURL: URL(string: "https://race.example.com")!, token: "t", session: HoldSyncURLProtocol.session(),
                               decoder: JSONDecoder(), encoder: JSONEncoder())

        engine.teardown()
        engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir)
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { url in url.path.contains("/s-book-1/") ? shortClip : longClip }

        let book1 = try JSONDecoder().decode(
            ShelfCore.LibraryItem.self,
            from: Data(#"{"id": "book-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-1", "metadata": {"title": "Book 1"}, "duration": 2.2}}"#.utf8)
        )
        let book2 = try JSONDecoder().decode(
            ShelfCore.LibraryItem.self,
            from: Data(#"{"id": "book-2", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-2", "metadata": {"title": "Book 2"}, "duration": 224}}"#.utf8)
        )

        var finishedIDs: [String] = []
        engine.onBookFinished = { item in finishedIDs.append(item.id) }

        await engine.load(item: book1)
        // Seeking starts an in-flight sync for book-1 that the server holds open.
        engine.seek(to: 1.8)
        engine.play()
        await eventually("book-1 finishes playing while its sync is held") {
            HoldSyncURLProtocol.lock.withLock { HoldSyncURLProtocol.heldInFlight }
                && self.engine.state == .paused && self.engine.currentTime >= 2.1
        }

        // Listener starts book-2 before book-1's end-of-book sync completes.
        await engine.load(item: book2)
        engine.play()
        XCTAssertEqual(engine.loadedItem?.id, "book-2")
        XCTAssertTrue(engine.isPlaying)

        // Now let book-1's sync finish.
        HoldSyncURLProtocol.releaseHeld()
        await eventually("onBookFinished fires") { !finishedIDs.isEmpty }
        await engine.waitForPendingServerCalls()

        XCTAssertEqual(finishedIDs, ["book-1"], "only the book that actually ended may fire onBookFinished")
        XCTAssertEqual(engine.loadedItem?.id, "book-2")
        XCTAssertTrue(engine.isPlaying, "book-2 playback must stay active")
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.isFinished, true)
        XCTAssertNotEqual(engine.progressStore.record(for: "book-2")?.isFinished, true, "book-2 must never be marked finished")
        XCTAssertFalse(stateLock.withLock { finishedProgressPosts.contains("book-2") },
                       "server must never receive isFinished=true for book-2")
        XCTAssertFalse(stateLock.withLock { syncedSessionIDs.contains("s-book-2") },
                       "book-1's end-of-book sync must never post into book-2's session")
    }

    /// A multi-file book whose chapters align with the file boundaries:
    /// finishing track 1 enters chapter 2 on track 2 and must refresh Now Playing metadata.
    func test_crossingIntoTheNextAudioFileAtAChapterBoundaryRefreshesNowPlayingMetadata() async throws {
        OfflineURLProtocol.handler = { request in
            let path = request.url?.pathComponents ?? []
            guard path.count > 3, path[2] == "items" else { return (200, Data("{}".utf8)) }
            let bookJSON = Data(#"{"id": "book-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Book"}, "duration": 240, "chapters": [{"id": 0, "start": 0, "end": 120, "title": "Ch 1"}, {"id": 1, "start": 120, "end": 240, "title": "Ch 2"}]}}"#.utf8)
            guard path.last == "play" else { return (200, bookJSON) }
            return (200, Data("""
            {"id": "s1", "libraryItemId": "book-1", "displayTitle": "Book", "duration": 240, "playMethod": 0,
             "serverVersion": "2.38.0", "currentTime": 118.8,
             "chapters": [{"id": 0, "start": 0, "end": 120, "title": "Ch 1"},
                          {"id": 1, "start": 120, "end": 240, "title": "Ch 2"}],
             "audioTracks": [{"index": 1, "duration": 120, "contentUrl": "/api/items/book-1/file/1", "startOffset": 0},
                             {"index": 2, "duration": 120, "contentUrl": "/api/items/book-1/file/2", "startOffset": 120}]}
            """.utf8))
        }

        await engine.load(item: StubbedStream.book())
        engine.seek(to: 118.8)
        XCTAssertEqual(engine.currentChapterIndex, 0)

        let lockScreen = CountingNowPlaying()
        engine.attach(nowPlaying: lockScreen)
        engine.play()

        await eventually("playback advances into track 2 / chapter 2") { engine.currentTime >= 120.5 }
        XCTAssertEqual(engine.currentChapterIndex, 1)
        XCTAssertEqual(lockScreen.metadataChapters, [0, 1], "crossing the track boundary into chapter 2 must refresh Now Playing metadata")
    }

    private func playRequestsForceTranscode() -> [Bool] {
        OfflineURLProtocol.receivedRequests
            .filter { $0.url?.lastPathComponent == "play" }
            .map { request in
                let obj = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                return (obj?["forceTranscode"] as? Bool) ?? false
            }
    }

    private func stubTranscodeCapableServer(initialPlayMethod: Int = 0, transcodePlayMethod: Int = 2, transcodeStatus: Int = 200) {
        OfflineURLProtocol.handler = { request in
            let path = request.url?.pathComponents ?? []
            guard path.count > 3, path[2] == "items" else { return (200, Data("{}".utf8)) }
            guard path.last == "play" else {
                return (200, Data(#"{"id": "\#(path[3])", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Book"}, "duration": 224}}"#.utf8))
            }
            let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let forceTranscode = (body?["forceTranscode"] as? Bool) ?? false
            if forceTranscode && transcodeStatus != 200 {
                return (transcodeStatus, Data(#"{"error":"Transcoding failed"}"#.utf8))
            }
            let opened = OfflineURLProtocol.receivedRequests.filter { $0.url?.lastPathComponent == "play" }.count
            let playMethod = forceTranscode ? transcodePlayMethod : initialPlayMethod
            let contentUrl = playMethod != PlaybackSession.directPlay ? "/api/items/\(path[3])/hls/output.m3u8" : "/api/items/\(path[3])/file/1"
            return (200, Data("""
            {"id": "s\(opened)", "libraryItemId": "\(path[3])", "displayTitle": "Book", "duration": 224, "playMethod": \(playMethod),
             "serverVersion": "2.38.0", "currentTime": 10,
             "audioTracks": [{"index": 1, "duration": 224, "contentUrl": "\(contentUrl)", "startOffset": 0}]}
            """.utf8))
        }
    }

    func test_directPlayUnsupportedFormatAutomaticallyRetriesWithTranscodeAndPlays() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let badFile = tempDir.appendingPathComponent("unsupported.ogg")
        try Data("OggS\0\u{02}\0\0\0\0\0\0\0\0".utf8).write(to: badFile)
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))

        stubTranscodeCapableServer()
        engine.localURLResolver = { url in
            url.pathExtension == "m3u8" ? clip : badFile
        }

        await engine.load(item: StubbedStream.book())
        engine.play()

        await eventually("playback falls back to transcode and plays") {
            engine.isPlaying && engine.session?.playMethod == 2 && engine.currentTime > 11
        }
        XCTAssertEqual(playRequestsForceTranscode(), [false, true])
        XCTAssertNil(engine.lastError)
    }

    func test_whenTranscodeFallbackAlsoFailsPlaybackStopsInFailedStateWithoutLooping() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let badFile = tempDir.appendingPathComponent("unsupported.ogg")
        try Data("OggS\0\u{02}\0\0\0\0\0\0\0\0".utf8).write(to: badFile)

        stubTranscodeCapableServer()
        engine.localURLResolver = { _ in badFile }

        await engine.load(item: StubbedStream.book())
        engine.play()

        await eventually("playback stops in failed state") {
            if case .failed = engine.state { return true }
            return false
        }
        // Brief settle to confirm no retry loop fires after entering `.failed`.
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(playRequestsForceTranscode(), [false, true])
        XCTAssertFalse(engine.isPlaying)
        XCTAssertNotNil(engine.lastError)
    }

    func test_whenTranscodeSessionStartFailsPlaybackStopsInFailedStateWithoutLooping() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let badFile = tempDir.appendingPathComponent("unsupported.ogg")
        try Data("OggS\0\u{02}\0\0\0\0\0\0\0\0".utf8).write(to: badFile)

        stubTranscodeCapableServer(transcodeStatus: 500)
        engine.localURLResolver = { _ in badFile }

        await engine.load(item: StubbedStream.book())
        engine.play()

        await eventually("playback reports failure when transcode session fails") {
            if case .failed = engine.state { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(playRequestsForceTranscode(), [false, true])
        XCTAssertFalse(engine.isPlaying)
        XCTAssertNotNil(engine.lastError)
    }

    func test_missingFileErrorNeverTriggersTranscodeRetry() async throws {
        stubTranscodeCapableServer()
        engine.localURLResolver = { _ in URL(fileURLWithPath: "/nowhere.m4a") }

        await engine.load(item: StubbedStream.book())
        engine.play()

        await eventually("missing file eventually stops in failed state") {
            if case .failed = engine.state { return true }
            return false
        }
        let flags = playRequestsForceTranscode()
        XCTAssertFalse(flags.isEmpty)
        XCTAssertTrue(flags.allSatisfy { !$0 }, "missing file must never request forceTranscode, got \(flags)")
        XCTAssertNotNil(engine.lastError)
    }

    func test_prePlayMissingFileOnlyRetriesOnceBeforeFailing() async throws {
        stubTranscodeCapableServer()
        engine.localURLResolver = { _ in URL(fileURLWithPath: "/nowhere.m4a") }

        await engine.load(item: StubbedStream.book())
        // Wait for AVPlayerItem to enter `.failed` while still paused/ready before play().
        try await Task.sleep(for: .milliseconds(500))
        engine.play()

        await eventually("pre-play missing file stops in failed state") {
            if case .failed = engine.state { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(playRequestsForceTranscode(), [false, false], "initial load + single recovery attempt, no extra wasted reload")
        XCTAssertNotNil(engine.lastError)
    }

    func test_switchingBooksMidPlayReloadDoesNotAutoPlayNewBook() async throws {
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        HoldSyncURLProtocol.reset()
        HoldSyncURLProtocol.lock.withLock {
            HoldSyncURLProtocol.holdPredicate = { $0.url?.path == "/api/items/book-1/play" }
            HoldSyncURLProtocol.responder = { request in
                let parts = request.url?.pathComponents ?? []
                guard parts.count > 3, parts[2] == "items" else { return (200, Data("{}".utf8)) }
                let id = parts[3]
                if parts.last == "play" {
                    return (200, Data("""
                    {"id": "s-\(id)", "libraryItemId": "\(id)", "displayTitle": "\(id)", "duration": 224, "playMethod": 0,
                     "serverVersion": "2.38.0", "currentTime": 10,
                     "audioTracks": [{"index": 1, "duration": 224, "contentUrl": "/api/items/\(id)/file/1", "startOffset": 0}]}
                    """.utf8))
                }
                return (200, Data(#"{"id": "\#(id)", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-\#(id)", "metadata": {"title": "\#(id)"}, "duration": 224}}"#.utf8))
            }
        }
        defer { HoldSyncURLProtocol.releaseHeld(); HoldSyncURLProtocol.reset() }

        let client = APIClient(baseURL: URL(string: "https://switch.example.com")!, token: "t",
                               session: HoldSyncURLProtocol.session(), decoder: JSONDecoder(), encoder: JSONEncoder())
        engine.teardown()
        engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir)
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { _ in clip }

        let book1 = StubbedStream.book()
        let book2 = try JSONDecoder().decode(
            ShelfCore.LibraryItem.self,
            from: Data(#"{"id": "book-2", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m2", "metadata": {"title": "Book 2"}, "duration": 224}}"#.utf8)
        )

        // Restore book-1 (needsLoadOnPlay = true) and start play(), which spawns a reload Task.
        engine.restore(item: book1, chapters: [])
        engine.play()
        await eventually("book-1 reload is in flight") {
            HoldSyncURLProtocol.lock.withLock { HoldSyncURLProtocol.heldInFlight }
        }

        // While book-1's reload is in flight, load book-2 (paused/ready, not playing).
        await engine.load(item: book2)
        XCTAssertEqual(engine.loadedItem?.id, "book-2")
        XCTAssertEqual(engine.state, .ready)

        // Now let book-1's reload finish; its Task must NOT auto-play book-2.
        HoldSyncURLProtocol.releaseHeld()
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(engine.loadedItem?.id, "book-2")
        XCTAssertEqual(engine.state, .ready, "stale reload Task for book-1 must not auto-play book-2")
        XCTAssertFalse(engine.isPlaying)
    }

    func test_alreadyTranscodedSessionFormatFailureStopsWithoutRetrying() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let badFile = tempDir.appendingPathComponent("unsupported.ogg")
        try Data("OggS\0\u{02}\0\0\0\0\0\0\0\0".utf8).write(to: badFile)

        stubTranscodeCapableServer(initialPlayMethod: 2)
        engine.localURLResolver = { _ in badFile }

        await engine.load(item: StubbedStream.book())
        engine.play()

        await eventually("already-transcoded format failure stops cleanly") {
            if case .failed = engine.state { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(playRequestsForceTranscode(), [false])
        XCTAssertNotNil(engine.lastError)
    }

    func test_asyncPlaybackFailureSurfacesErrorCallbackAndClearsOnRetryAndNewBook() async throws {
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        var reportedErrors: [String] = []
        engine.onPlaybackError = { reportedErrors.append($0) }

        stubTranscodeCapableServer()
        engine.localURLResolver = { _ in URL(fileURLWithPath: "/nowhere.m4a") }

        await engine.load(item: StubbedStream.book())
        engine.play()

        await eventually("missing track fails asynchronously") {
            if case .failed = engine.state { return true }
            return false
        }
        let firstError = try XCTUnwrap(engine.lastError)
        XCTAssertEqual(engine.state, .failed(firstError))
        XCTAssertEqual(reportedErrors, [firstError])
        XCTAssertTrue(firstError.localizedCaseInsensitiveContains("found"), "clear missing-file message, got: \(firstError)")

        // Retrying after the server fixes the file clears the error and plays.
        engine.localURLResolver = { _ in clip }
        engine.play()
        XCTAssertNil(engine.lastError, "retry clears previous error immediately")
        await eventually("retry recovers and plays") {
            engine.isPlaying && engine.currentTime > 11
        }
        XCTAssertNil(engine.lastError)

        // Loading a different book clears an error state cleanly.
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let badFile = tempDir.appendingPathComponent("unsupported.ogg")
        try Data("OggS\0\u{02}\0\0\0\0\0\0\0\0".utf8).write(to: badFile)
        engine.localURLResolver = { _ in badFile }
        let book2 = try JSONDecoder().decode(
            ShelfCore.LibraryItem.self,
            from: Data(#"{"id": "book-2", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m2", "metadata": {"title": "Book 2"}, "duration": 224}}"#.utf8)
        )
        await engine.load(item: book2)
        engine.play()
        await eventually("exhausted transcode fallback fails asynchronously") {
            if case .failed = engine.state { return true }
            return false
        }
        let secondError = try XCTUnwrap(engine.lastError)
        XCTAssertEqual(reportedErrors.last, secondError)

        engine.localURLResolver = { _ in clip }
        await engine.load(item: StubbedStream.book())
        XCTAssertEqual(engine.state, .ready)
        XCTAssertNil(engine.lastError, "loading another book clears error")

        // Teardown clears any lingering error state as well.
        engine.localURLResolver = { _ in badFile }
        await engine.load(item: book2)
        engine.play()
        await eventually("book 2 fails before teardown") {
            if case .failed = engine.state { return true }
            return false
        }
        engine.teardown()
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.lastError, "teardown clears error")
    }

    func test_explicitRetryAfterFailedInitialLoadClearsErrorAndPlays() async throws {
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        var reportedErrors: [String] = []
        engine.onPlaybackError = { reportedErrors.append($0) }

        nonisolated(unsafe) var shouldFail = true
        OfflineURLProtocol.handler = { request in
            let path = request.url?.pathComponents ?? []
            guard path.count > 3, path[2] == "items" else { return (200, Data("{}".utf8)) }
            guard path.last == "play" else {
                return (200, Data(#"{"id": "\#(path[3])", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Book"}, "duration": 224}}"#.utf8))
            }
            if shouldFail { return (500, Data(#"{"error":"Server busy"}"#.utf8)) }
            return (200, Data("""
            {"id": "s1", "libraryItemId": "\(path[3])", "displayTitle": "Book", "duration": 224, "playMethod": 0,
             "serverVersion": "2.38.0", "currentTime": 10,
             "audioTracks": [{"index": 1, "duration": 224, "contentUrl": "/api/items/\(path[3])/file/1", "startOffset": 0}]}
            """.utf8))
        }
        engine.localURLResolver = { _ in clip }

        await engine.load(item: StubbedStream.book())
        guard case .failed = engine.state else { return XCTFail("expected .failed after 500") }
        XCTAssertNotNil(engine.lastError)
        XCTAssertEqual(reportedErrors.count, 1)

        shouldFail = false
        engine.play()
        XCTAssertNil(engine.lastError)
        await eventually("direct retry via player.play() recovers and plays") {
            engine.isPlaying && engine.currentTime > 11
        }
        XCTAssertNil(engine.lastError)
    }

    func test_failureMessageDistinguishes404CodecAndNetworkErrors() {
        let http404 = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.unknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12938)]
        )
        XCTAssertEqual(PlayerEngine.failureMessage(for: http404, isStreaming: true), "Audio file couldn't be found on the server")
        XCTAssertEqual(PlayerEngine.failureMessage(for: http404, isStreaming: false), "Downloaded audio file couldn't be found")
        XCTAssertEqual(PlayerEngine.failureMessage(for: nil, isStreaming: true, isCodecError: true), "Couldn't play this audio format")
        XCTAssertEqual(PlayerEngine.failureMessage(for: URLError(.notConnectedToInternet), isStreaming: true), "Lost connection to the server")
        XCTAssertEqual(PlayerEngine.failureMessage(for: nil, isStreaming: true), "Playback stopped unexpectedly")
    }
}

/// Shared async `URLProtocol` stub that can hold matching requests (by
/// default the next `/sync`) open until a test releases them, for driving
/// end-of-book and mid-reload switch races without blocking a `URLProtocol` thread.
final class HoldSyncURLProtocol: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var holdNextSync = false
    nonisolated(unsafe) static var holdPredicate: (@Sendable (URLRequest) -> Bool)?
    nonisolated(unsafe) static var heldInFlight = false
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private static var heldContinuations: [@Sendable () -> Void] = []

    static func reset() {
        lock.withLock {
            holdNextSync = false
            holdPredicate = nil
            heldInFlight = false
            responder = nil
            heldContinuations.removeAll()
        }
    }

    static func releaseHeld() {
        let pending = lock.withLock { () -> [@Sendable () -> Void] in
            let copy = heldContinuations
            heldContinuations.removeAll()
            return copy
        }
        for resume in pending { resume() }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HoldSyncURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        nonisolated(unsafe) let proto = self
        let req = request
        let path = req.url?.path ?? ""
        let finish: @Sendable () -> Void = {
            guard let url = req.url else { return }
            let responder = Self.lock.withLock { Self.responder }
            let (status, data) = responder?(req) ?? (200, Data("{}".utf8))
            guard let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
            proto.client?.urlProtocol(proto, didReceive: http, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: data)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }

        let shouldHold = Self.lock.withLock { () -> Bool in
            if let predicate = Self.holdPredicate, predicate(req) {
                Self.holdPredicate = nil
                Self.heldInFlight = true
                Self.heldContinuations.append(finish)
                return true
            }
            if Self.holdNextSync, path.hasSuffix("/sync") {
                Self.holdNextSync = false
                Self.heldInFlight = true
                Self.heldContinuations.append(finish)
                return true
            }
            return false
        }
        if shouldHold { return }

        DispatchQueue.global().async { finish() }
    }

    override func stopLoading() {}
}

/// The stubbed stream with one place for the book, which a report sets
/// and a session starts at, stamped when it is set.
private final class OneBookServer: @unchecked Sendable {
    private let lock = NSLock()
    private let stub: (@Sendable (URLRequest) -> (Int, Data))?
    private var _place = 10.0, stamp = PlaybackProgressStore.nowMillis()

    init(stub: (@Sendable (URLRequest) -> (Int, Data))?) { self.stub = stub }

    var place: Double {
        get { lock.withLock { _place } }
        set { lock.withLock { (_place, stamp) = (newValue, PlaybackProgressStore.nowMillis()) } }
    }

    func respond(_ request: URLRequest) -> (Int, Data) {
        let path = request.url?.path ?? ""
        if path == "/api/me" {
            let (place, stamp) = lock.withLock { (_place, stamp) }
            return (200, Data(#"{"id":"u","username":"u","mediaProgress":[{"id":"p","libraryItemId":"book-1","duration":224,"progress":0,"currentTime":\#(place),"isFinished":false,"lastUpdate":\#(stamp)}]}"#.utf8))
        }
        if path.hasSuffix("/sync") || path == "/api/me/progress/book-1",
           let body = request.capturedBody.flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
           let time = body["currentTime"] as? Double {
            place = time
        }
        let (status, data) = stub?(request) ?? (404, Data())
        guard path.hasSuffix("/play") else { return (status, data) }
        return (status, Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: #""currentTime": 10,"#, with: #""currentTime": \#(place),"#).utf8))
    }
}

/// A server streaming books of 224 s in two files, sessions "s1", "s2"...
/// opened at the book's one place, which a report or a close sets; with
/// one-shot delays for `/api/me`, `/play` and a sync.
private final class HeldPlaceServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var place: [String: Double] = [:]
    nonisolated(unsafe) static var stamp: [String: Int64] = [:]
    nonisolated(unsafe) static var delays: [String: TimeInterval] = [:]
    nonisolated(unsafe) static var opened = 0
    nonisolated(unsafe) static var sessionBook: [String: String] = [:]
    /// A close answered 500, not taken.
    nonisolated(unsafe) static var closeFails = false
    /// The next sync taken and its answer lost.
    nonisolated(unsafe) static var syncUnanswered = false
    /// The token the device's Keychain holds for the account's slot.
    nonisolated(unsafe) static var keychain: String?
    /// Tokens the server no longer takes, judged as it answers: 401.
    nonisolated(unsafe) static var refused: Set<String> = []
    /// Each request's server and bearer token.
    nonisolated(unsafe) static var requests: [(host: String, path: String, auth: String?)] = []
    static let lock = NSLock()

    static func reset() {
        lock.withLock {
            place = ["book-1": 10, "book-2": 10]
            stamp = ["book-1": PlaybackProgressStore.nowMillis(), "book-2": PlaybackProgressStore.nowMillis()]
            delays = [:]; opened = 0; sessionBook = [:]; closeFails = false; syncUnanswered = false
            keychain = "t"; requests = []; refused = []
        }
    }

    static func move(_ id: String, to time: Double) { lock.withLock { place[id] = time; stamp[id] = PlaybackProgressStore.nowMillis() } }
    static func delay(_ kind: String, by seconds: TimeInterval) { lock.withLock { delays[kind] = seconds } }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldPlaceServer.self]
        return URLSession(configuration: config)
    }()

    static func item(_ id: String) -> ShelfCore.LibraryItem {
        try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: book(id))
    }

    private static func book(_ id: String) -> Data {
        Data(#"{"id": "\#(id)", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-\#(id)", "metadata": {"title": "Book"}, "duration": 224}}"#.utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let parts = request.url?.pathComponents ?? []
        let time = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["currentTime"] as? Double
        var delay: TimeInterval = 0
        var answer: @Sendable () -> (Int, Data) = { (200, Data("{}".utf8)) }
        Self.lock.withLock {
            Self.requests.append((request.url?.host ?? "", path, request.value(forHTTPHeaderField: "Authorization")))
            let kind = path == "/api/me" ? "me" : parts.last ?? ""
            delay = Self.delays.removeValue(forKey: kind) ?? 0
            if path == "/api/me" {
                answer = {
                    let (p, s) = Self.lock.withLock { (Self.place["book-1"] ?? 0, Self.stamp["book-1"] ?? 0) }
                    return (200, Data(#"{"id":"u","username":"u","mediaProgress":[{"id":"p","libraryItemId":"book-1","duration":224,"progress":0,"currentTime":\#(p),"isFinished":false,"lastUpdate":\#(s)}]}"#.utf8))
                }
            } else if kind == "play" {
                Self.opened += 1
                let id = parts[3], n = Self.opened
                Self.sessionBook["s\(n)"] = id
                answer = {
                    let (p, s) = Self.lock.withLock { (Self.place[id] ?? 0, Self.stamp[id] ?? 0) }
                    return (200, Data("""
                    {"id": "s\(n)", "libraryItemId": "\(id)", "displayTitle": "Book", "duration": 224, "playMethod": 0,
                     "serverVersion": "2.38.0", "currentTime": \(p), "startedAt": \(s),
                     "audioTracks": [{"index": 1, "duration": 112, "contentUrl": "/api/items/\(id)/file/1", "startOffset": 0},
                                     {"index": 2, "duration": 112, "contentUrl": "/api/items/\(id)/file/2", "startOffset": 112}]}
                    """.utf8))
                }
            } else if parts.count > 3, parts[2] == "items" {
                let id = parts[3]
                answer = { (200, Self.book(id)) }
            } else if kind == "close", Self.closeFails {
                answer = { (500, Data()) }
            } else if kind == "sync" || kind == "close" {
                let sid = parts[3]
                let lost = kind == "sync" && Self.syncUnanswered
                if lost { Self.syncUnanswered = false }
                answer = {
                    Self.lock.withLock { if let time, let id = Self.sessionBook[sid] { Self.place[id] = time; Self.stamp[id] = PlaybackProgressStore.nowMillis() } }
                    return (lost ? 0 : 200, Data("{}".utf8))
                }
            } else if path.hasPrefix("/api/me/progress"), let time {
                Self.place[parts.last ?? ""] = time
                Self.stamp[parts.last ?? ""] = PlaybackProgressStore.nowMillis()
            } else if path.hasSuffix("/local-all") {
                answer = { (200, Data(#"{"results":[]}"#.utf8)) }
            } else if parts.count > 3, parts[2] == "session" {
                answer = { (404, Data()) }
            }
        }
        let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let answered = answer
        let respond: @Sendable () -> (Int, Data) = { Self.lock.withLock { Self.refused.contains(token) } ? (401, Data()) : answered() }
        nonisolated(unsafe) let runLoop = CFRunLoopGetCurrent()
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            let (status, data) = respond()
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
                guard status != 0 else { return self.client?.urlProtocol(self, didFailWithError: URLError(.timedOut)) ?? () }
                guard let url = self.request.url, let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
                self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    override func stopLoading() {}
}

/// A streamed book played again while the server is slow to say where it
/// stands, and what is done meanwhile.
@MainActor
final class HeldPlaceTests: XCTestCase {
    private var tempDir: URL!
    private var engine: PlayerEngine!
    private var client: APIClient!

    /// A client for a server that reads the token from the slot's
    /// Keychain, as an account's does.
    private func clientFor(_ host: String) -> APIClient {
        APIClient(baseURL: URL(string: "https://\(host)")!, token: nil, session: HeldPlaceServer.session, decoder: JSONDecoder(),
                  encoder: JSONEncoder(), currentToken: { HeldPlaceServer.lock.withLock { HeldPlaceServer.keychain } },
                  // As an account's: a refused token is retried with the one now held.
                  authRecovery: { refused in HeldPlaceServer.lock.withLock { HeldPlaceServer.keychain.flatMap { $0 == refused ? nil : $0 } } })
    }

    private func signIn(_ token: String?) { HeldPlaceServer.lock.withLock { HeldPlaceServer.keychain = token } }

    override func setUp() async throws {
        HeldPlaceServer.reset()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        client = clientFor("held-a.example.com")
        engine = PlayerEngine(service: { [unowned self] in LibraryService(client: self.client) },
                              tokenProvider: { HeldPlaceServer.lock.withLock { HeldPlaceServer.keychain } }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.smartRewindEnabled = false
        engine.journal = ProgressJournal(database: try LibraryDatabase(url: tempDir.appendingPathComponent("db.sqlite")))
        engine.localURLResolver = { _ in clip }
    }

    override func tearDown() async throws {
        engine.teardown()
        await engine.waitForPendingServerCalls()
        engine = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func until(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Played from 40 and paused; then played again with the server's
    /// answer to where the book stands 8 s away.
    private func playedAgainWhileTheServerIsSlow() async {
        await engine.load(item: HeldPlaceServer.item("book-1"))
        engine.seek(to: 40)
        engine.play()
        await until { engine.isPlaying && engine.currentTime > 41.5 }
        engine.pause()
        await engine.waitForPendingServerCalls()
        HeldPlaceServer.delay("me", by: 8)
        engine.play()
    }

    /// Reopened after half a day with the new session answering after
    /// the old one's close: the skip was made again from the close's own
    /// place, taken for news.
    func test_aSkipMadeWhileTheServerIsAskedIsMadeOnceWhenTheStreamIsReopened() async throws {
        await playedAgainWhileTheServerIsSlow()
        engine.skipForward(seconds: 30)
        engine.pause()
        let skippedTo = engine.currentTime
        HeldPlaceServer.delay("play", by: 1.5)
        engine.sessionOpenedAt = Date().addingTimeInterval(-13 * 3600)
        engine.play()
        await until { engine.isPlaying && engine.session?.id == "s2" }
        XCTAssertEqual(engine.currentTime, skippedTo, accuracy: 1)
    }

    /// Another book chosen: the close gave the other device's place
    /// without the skip made since.
    func test_anotherBookChosenWhileTheServerIsAskedLeavesTheBookWhereItsMovesTakeIt() async throws {
        await playedAgainWhileTheServerIsSlow()
        try await Task.sleep(for: .seconds(1))
        HeldPlaceServer.move("book-1", to: 150)
        engine.skipForward(seconds: 30)
        await engine.load(item: HeldPlaceServer.item("book-2"))
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(HeldPlaceServer.lock.withLock { HeldPlaceServer.place["book-1"] ?? 0 }, 180, accuracy: 1)
    }

    /// A skip while the server is asked, another book, and back: the
    /// close had sent the skip's place but kept none here, so the book
    /// opened where it stood before the skip, and sent that.
    func test_aBookLeftDuringACheckOpensAgainWhereItsCloseLeftIt() async throws {
        await playedAgainWhileTheServerIsSlow()
        engine.skipForward(seconds: 30)
        let skippedTo = engine.currentTime
        await engine.load(item: HeldPlaceServer.item("book-2"))
        await engine.waitForPendingServerCalls()
        await engine.load(item: HeldPlaceServer.item("book-1"))
        XCTAssertEqual(engine.currentTime, skippedTo, accuracy: 1)
    }

    /// The same with the close refused: the place and what was heard
    /// under the check were lost.
    func test_aCloseThatFailsDuringACheckKeepsThePlaceAndTheListening() async throws {
        await playedAgainWhileTheServerIsSlow()
        try await Task.sleep(for: .seconds(1))
        engine.skipForward(seconds: 30)
        let skippedTo = engine.currentTime
        HeldPlaceServer.lock.withLock { HeldPlaceServer.closeFails = true }
        await engine.load(item: HeldPlaceServer.item("book-2"))
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.currentTime ?? 0, skippedTo, accuracy: 1)
        XCTAssertGreaterThan(engine.journal?.unsynced(itemID: "book-1").reduce(0) { $0 + $1.listened } ?? 0, 0.5)
    }

    /// Signed out during the check: the close, finishing after the
    /// account was erased, saved its place and listening again, which
    /// the next account to sign in sent.
    func test_aCloseDuringACheckKeepsNothingOnceSignedOut() async throws {
        await playedAgainWhileTheServerIsSlow()
        try await Task.sleep(for: .seconds(1))
        engine.teardown(signingOut: true)
        signIn(nil)
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.pendingSync, false)
    }

    /// The same with another account signed in on the slot (after a sign-
    /// out, or with the last account removed) while the close waited on
    /// the server: it took that account for its own, kept the erased
    /// account's place, and sent its close with the new account's token.
    func test_aCloseDuringACheckSendsNothingToTheNextAccountAfterSignOut() async throws {
        await playedAgainWhileTheServerIsSlow()
        try await Task.sleep(for: .seconds(1))
        HeldPlaceServer.delay("me", by: 3)
        engine.teardown(signingOut: true)
        signIn(nil)
        let progress = tempDir.appendingPathComponent("progress")
        try FileManager.default.removeItem(at: progress)
        try await Task.sleep(for: .seconds(1))
        signIn("t2")
        client = clientFor("held-b.example.com")
        await engine.waitForPendingServerCalls()
        XCTAssertFalse(FileManager.default.fileExists(atPath: progress.path), "nothing kept of the erased account")
        let requests = HeldPlaceServer.lock.withLock { HeldPlaceServer.requests }
        XCTAssertFalse(requests.contains { $0.host == "held-b.example.com" || $0.auth == "Bearer t2" }, "\(requests)")
    }

    /// Another book's session opened after the close began, and then the
    /// sign-out: only the newest close was dropped, and the first went on
    /// under the account signed in next.
    func test_everyCloseStillOnItsWayIsDroppedOnSignOut() async throws {
        await playedAgainWhileTheServerIsSlow()
        try await Task.sleep(for: .seconds(1))
        HeldPlaceServer.delay("me", by: 3)
        await engine.load(item: HeldPlaceServer.item("book-2"))
        engine.teardown(signingOut: true)
        signIn(nil)
        let progress = tempDir.appendingPathComponent("progress")
        try FileManager.default.removeItem(at: progress)
        try await Task.sleep(for: .seconds(1))
        signIn("t2")
        client = clientFor("held-b.example.com")
        await engine.waitForPendingServerCalls()
        // Past the first close's read of the server, had it gone on.
        try await Task.sleep(for: .seconds(3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: progress.path), "nothing kept of the erased account")
        let requests = HeldPlaceServer.lock.withLock { HeldPlaceServer.requests }
        XCTAssertFalse(requests.contains { $0.host == "held-b.example.com" || $0.auth == "Bearer t2" }, "\(requests)")
    }

    /// Signed out while a book played again was being checked, and another
    /// account signed in on the slot before the server answered: the
    /// check, refused the old token, tried again with the new account's,
    /// at the old server.
    func test_aCheckStillOnItsWayIsDroppedOnSignOut() async throws {
        await engine.load(item: HeldPlaceServer.item("book-1"))
        engine.seek(to: 40)
        engine.play()
        await until { engine.isPlaying && engine.currentTime > 41.5 }
        engine.pause()
        await engine.waitForPendingServerCalls()
        HeldPlaceServer.delay("me", by: 3)
        engine.play()
        try await Task.sleep(for: .seconds(1))
        engine.teardown(signingOut: true)
        HeldPlaceServer.lock.withLock { HeldPlaceServer.refused = ["t"] }
        signIn("t2")
        try await Task.sleep(for: .seconds(4))
        let requests = HeldPlaceServer.lock.withLock { HeldPlaceServer.requests }
        XCTAssertFalse(requests.contains { $0.auth == "Bearer t2" }, "\(requests)")
    }

    /// The account's token renewed while the close waited on the server:
    /// the same account, whose close was dropped, its place and what was
    /// heard lost.
    func test_aCloseDuringACheckGoesOnWhenTheTokenIsRenewed() async throws {
        await playedAgainWhileTheServerIsSlow()
        try await Task.sleep(for: .seconds(1))
        engine.skipForward(seconds: 30)
        let skippedTo = engine.currentTime
        HeldPlaceServer.delay("me", by: 3)
        await engine.load(item: HeldPlaceServer.item("book-2"))
        signIn("t-renewed")
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.currentTime ?? 0, skippedTo, accuracy: 1)
        let closes = HeldPlaceServer.lock.withLock { HeldPlaceServer.requests.filter { $0.path.hasSuffix("/close") } }
        XCTAssertEqual(closes.map(\.auth), ["Bearer t-renewed"])
    }

    /// Home and the book page follow the place a close during a check
    /// saved, as they follow any saved place.
    func test_aCloseDuringACheckTellsTheLibraryItsPlace() async throws {
        var saved: [String] = []
        engine.onPositionSaved = { saved.append($0) }
        await playedAgainWhileTheServerIsSlow()
        engine.skipForward(seconds: 30)
        saved = []
        await engine.load(item: HeldPlaceServer.item("book-2"))
        await engine.waitForPendingServerCalls()
        XCTAssertTrue(saved.contains("book-1"), "\(saved)")
    }

    /// The same after a report that got no answer, when the server says
    /// the old session is gone: the close stopped there, having kept
    /// nothing.
    func test_aCloseAfterAnUnansweredReportKeepsThePlace() async throws {
        await engine.load(item: HeldPlaceServer.item("book-1"))
        engine.seek(to: 40)
        engine.play()
        await until { engine.isPlaying && engine.currentTime > 41.5 }
        HeldPlaceServer.lock.withLock { HeldPlaceServer.syncUnanswered = true }
        engine.pause()
        await engine.waitForPendingServerCalls()
        HeldPlaceServer.delay("me", by: 8)
        engine.play()
        engine.skipForward(seconds: 30)
        let skippedTo = engine.currentTime
        await engine.load(item: HeldPlaceServer.item("book-2"))
        await engine.waitForPendingServerCalls()
        XCTAssertEqual(engine.progressStore.record(for: "book-1")?.currentTime ?? 0, skippedTo, accuracy: 1)
    }
}
