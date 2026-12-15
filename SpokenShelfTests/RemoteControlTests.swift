import AVFoundation
import NowPlaying
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// What a press on the lock screen, in Control Center or on headphones
/// does under each setting: the commands as the system delivers them, to
/// a player five minutes into the second of three twenty-minute chapters.
@MainActor
final class RemoteControlTests: XCTestCase {
    private let start = 1500.0
    private var engine: PlayerEngine!
    private var history: PositionHistory!

    override func setUp() async throws {
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        history = PositionHistory(database: try LibraryDatabase.temporary())
        engine.history = history
        let book = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: Data("""
        {"id": "book-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Book"}, "duration": 3600}}
        """.utf8))
        engine.restore(item: book, chapters: (0..<3).map { BookChapter(id: $0, start: Double($0) * 1200, end: Double($0 + 1) * 1200, title: "\($0)") })
        engine.seek(to: start, cause: .reload)
    }

    override func tearDown() async throws {
        engine.teardown()
        OfflineURLProtocol.reset()
    }

    func test_theProgressBarMovesNothingUnlessScrubbingIsOn() {
        let off = RemoteControlPolicy()
        XCTAssertFalse(off.allowsScrubbing, "no position command is offered, which is what makes the bar read-only")
        RemoteCommandActions.seek(engine, to: 3000, policy: off)
        XCTAssertEqual(engine.currentTime, start)

        let on = RemoteControlPolicy(scrubbing: true)
        XCTAssertTrue(on.allowsScrubbing)
        RemoteCommandActions.seek(engine, to: 3000, policy: on)
        XCTAssertEqual(engine.currentTime, 3000)
    }

    func test_chaptersModeOffersNextAndPreviousInPlaceOfSkipAndTheyGoToChapterStarts() {
        let policy = RemoteControlPolicy(buttons: .chapters)
        XCTAssertFalse(policy.allowsSkip)
        XCTAssertTrue(policy.allowsTrackCommands)

        RemoteCommandActions.skipForward(engine, policy: policy)
        XCTAssertEqual(engine.currentTime, start, "a skip that arrives all the same is not acted on")
        RemoteCommandActions.next(engine, policy: policy)
        XCTAssertEqual(engine.currentTime, 2400)
        RemoteCommandActions.previous(engine, policy: policy)
        XCTAssertEqual(engine.currentTime, 1200, "from a chapter's very start, to the one before")
    }

    /// Headphones send next and previous. With skip buttons on the lock
    /// screen, what those do is the headphone setting's to say.
    func test_headphonePressesSkipOrGoByChapterAsSetWhileTheLockScreenSkips() {
        let skipping = RemoteControlPolicy(buttons: .skip, headphonePresses: .skip)
        RemoteCommandActions.next(engine, policy: skipping)
        XCTAssertEqual(engine.currentTime, start + 30)
        RemoteCommandActions.previous(engine, policy: skipping)
        XCTAssertEqual(engine.currentTime, start + 15)

        let byChapter = RemoteControlPolicy(buttons: .skip, headphonePresses: .chapters)
        RemoteCommandActions.next(engine, policy: byChapter)
        XCTAssertEqual(engine.currentTime, 2400)
        XCTAssertTrue(byChapter.allowsSkip)
        RemoteCommandActions.skipBackward(engine, policy: byChapter)
        XCTAssertEqual(engine.currentTime, 2385, "the lock screen's own buttons still skip")
    }

    /// None takes the buttons off the lock screen, and the system offers
    /// headphones nothing that is not offered there too.
    func test_noneAndTheMasterSwitchOfferAndActOnNothingButPlayAndPause() {
        let none = RemoteControlPolicy(buttons: .none, headphonePresses: .chapters)
        let master = RemoteControlPolicy(scrubbing: true, buttons: .skip, headphonePresses: .chapters, playPauseOnly: true)
        for policy in [none, master] {
            XCTAssertFalse(policy.allowsSkip || policy.allowsTrackCommands || policy.allowsScrubbing)
            RemoteCommandActions.skipForward(engine, policy: policy)
            RemoteCommandActions.skipBackward(engine, policy: policy)
            RemoteCommandActions.next(engine, policy: policy)
            RemoteCommandActions.previous(engine, policy: policy)
            RemoteCommandActions.seek(engine, to: 3000, policy: policy)
            XCTAssertEqual(engine.currentTime, start)
        }
    }

    func test_aRemoteJumpIsKeptInTheHistoryUnderWhereItCameFrom() {
        RemoteCommandActions.seek(engine, to: 3000, policy: RemoteControlPolicy(scrubbing: true))
        XCTAssertEqual(history.undoOffer?.cause, .lockScreen)
        XCTAssertEqual(history.undoOffer?.from, start)

        RemoteCommandActions.previous(engine, policy: RemoteControlPolicy(headphonePresses: .chapters))
        XCTAssertEqual(history.undoOffer?.cause, .headphones)
        XCTAssertEqual(history.undoOffer?.from, 3000)
    }

    func test_jumpingAcrossAChapterRefreshesNowPlayingMetadataWhileSameChapterOnlyRefreshesElapsed() {
        @MainActor final class SpyNowPlaying: NowPlayingPublishing {
            weak var player: PlayerEngine?
            var metadataChapters: [Int?] = []
            var elapsedCount = 0
            func bind(to player: PlayerEngine) { self.player = player }
            func apply(_ policy: RemoteControlPolicy) {}
            func refreshMetadata() { metadataChapters.append(player?.currentChapterIndex) }
            func refreshElapsed() { elapsedCount += 1 }
            func clear() {}
        }

        let spy = SpyNowPlaying()
        engine.attach(nowPlaying: spy)

        // Stay inside chapter 2 (1200..<2400): only elapsed should refresh.
        engine.skipForward()
        XCTAssertEqual(spy.metadataChapters, [])
        XCTAssertEqual(spy.elapsedCount, 1)

        // Jump to chapter 3 via nextChapter: metadata must refresh.
        engine.nextChapter()
        XCTAssertEqual(spy.metadataChapters, [2])

        // Skip backward across the chapter 2/3 boundary (2400 -> 2385): metadata must refresh.
        engine.skipBackward()
        XCTAssertEqual(spy.metadataChapters, [2, 1])

        // Scrub directly to chapter 1: metadata must refresh.
        engine.seek(to: 100)
        XCTAssertEqual(spy.metadataChapters, [2, 1, 0])
    }

    func test_nowPlayingFrameworkPublisherUpdatesChapterOnJumpsAndElapsedRefreshes() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("NowPlaying framework requires iOS 27") }
        let publisher = NowPlayingFrameworkPublisher(artwork: NowPlayingArtworkLoader(cached: { _ in nil }, fetch: { _ in nil }))
        publisher.bind(to: engine)
        publisher.refreshMetadata()
        XCTAssertEqual((publisher.model.content as? BookContent)?.chapter?.current, 2)
        XCTAssertEqual((publisher.model.content as? BookContent)?.chapter?.total, 3)

        // Move the engine without attaching the publisher, then call refreshElapsed() directly:
        // NowPlayingFrameworkPublisher must still refresh BookContent.chapter when it changed.
        engine.seek(to: 2500)
        publisher.refreshElapsed()
        XCTAssertEqual((publisher.model.content as? BookContent)?.chapter?.current, 3)
        XCTAssertEqual((publisher.model.content as? BookContent)?.chapter?.total, 3)

        // End-to-end attached to the engine: jumping to chapter 1 updates BookContent.chapter.
        engine.attach(nowPlaying: publisher)
        engine.seek(to: 100)
        XCTAssertEqual((publisher.model.content as? BookContent)?.chapter?.current, 1)
        XCTAssertEqual((publisher.model.content as? BookContent)?.chapter?.total, 3)
    }

    func test_interruptionRecoveryInsideWindowArmsAutomaticSleepTimer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = try StubbedStream.engine(progress: dir)
        defer { player.teardown() }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var clock = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 21, minute: 55))!
        let timer = SleepTimer(now: { clock }, calendar: calendar)
        timer.autoStart = .init(enabled: true, startMinute: 22 * 60, endMinute: 6 * 60, minutes: 25)
        player.sleepTimer = timer

        await player.load(item: StubbedStream.book())
        RemoteCommandActions.play(player)
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(timer.isActive, "before the nightly window, playback starts without arming")

        // An audio interruption pauses playback; when it ends inside the
        // nightly window, resuming arms the automatic sleep timer.
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        for _ in 0..<40 where player.isPlaying { try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(player.state, .paused)

        clock = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 22, minute: 5))!
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )
        for _ in 0..<40 where !player.isPlaying { try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(timer.isActive, "interruption recovery inside the window arms the sleep timer")
        if case .duration(_, let minutes) = timer.mode {
            XCTAssertEqual(minutes, 25)
        } else {
            XCTFail("expected duration mode, got \(timer.mode)")
        }

        // Cancelling the timer while playing and receiving a redundant play
        // command does not unexpectedly re-arm it.
        timer.cancel()
        RemoteCommandActions.play(player)
        XCTAssertFalse(timer.isActive, "already playing: redundant play does not re-arm a cancelled timer")

        await player.waitForPendingServerCalls()
    }

    func test_switchingToAChapterlessBookClearsAnActiveChapterSleepTimer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = try StubbedStream.engine(progress: dir)
        defer { player.teardown() }

        let timer = SleepTimer()
        player.sleepTimer = timer

        let chaptered = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: Data("""
        {"id": "book-chapters", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Chaptered"}, "duration": 3600}}
        """.utf8))
        player.restore(item: chaptered, chapters: [
            BookChapter(id: 0, start: 0, end: 1200, title: "One"),
            BookChapter(id: 1, start: 1200, end: 2400, title: "Two"),
        ])
        timer.start(chapters: 2)
        XCTAssertEqual(timer.mode, .chapters(left: 2))

        // StubbedStream.book() has no chapters: switching to it must clear
        // the chapter timer instead of leaving it stuck armed with nil remaining.
        await player.load(item: StubbedStream.book())
        XCTAssertTrue(player.chapters.isEmpty)
        XCTAssertEqual(timer.mode, .off)
        XCTAssertFalse(timer.isActive)

        // Duration timers are unaffected when loading a chapterless book.
        timer.start(minutes: 15)
        let anotherChapterless = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: Data("""
        {"id": "book-2", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Other"}, "duration": 224}}
        """.utf8))
        await player.load(item: anotherChapterless)
        XCTAssertTrue(timer.isActive, "duration timers survive switching to a chapterless book")
        timer.cancel()

        await player.waitForPendingServerCalls()
    }
}
