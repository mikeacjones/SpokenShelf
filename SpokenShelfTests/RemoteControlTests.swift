import XCTest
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
        engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d")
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
}
