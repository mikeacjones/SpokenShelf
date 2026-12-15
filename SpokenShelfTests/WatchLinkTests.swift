import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import ShelfCore

/// The phone-watch link through its two ends, joined by an in-memory
/// transport: what the watch ends up knowing, and what the phone is asked
/// to do.
@MainActor
final class WatchLinkTests: XCTestCase {
    private var phoneWire: InMemoryWatchLinkTransport!
    private var watchWire: InMemoryWatchLinkTransport!
    private var phone: PhoneSideLink!
    private var watch: WatchSideLink!
    private var commands: [WatchCommand] = []
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    override func setUp() async throws {
        (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
        phone = PhoneSideLink(transport: phoneWire)
        watch = WatchSideLink(transport: watchWire)
        commands = []
        phone.onCommand = { [unowned self] in self.commands.append($0) }
    }

    private func startBoth() {
        phone.start()
        watch.start()
    }

    private func book(_ id: String, place: WatchShelfBook.Place = .inProgress, chapters: Int = 2) -> WatchShelfBook {
        WatchShelfBook(id: id, title: "Book \(id)", author: "Author", duration: 3600, position: 120, isFinished: false, place: place,
                       chapters: (0..<chapters).map { BookChapter(id: $0, start: Double($0) * 100, end: Double($0 + 1) * 100, title: "Chapter \($0 + 1)") })
    }

    private func playing(_ position: Double, at date: Date, rate: Float = 1) -> PhonePlayerState {
        PhonePlayerState(bookID: "1", title: "Book 1", author: "Author", isPlaying: true, position: position, duration: 3600, rate: rate, asOf: date)
    }

    /// Lets the messages the phone sends from a task arrive.
    private func settle() async {
        for _ in 0..<5 { await Task.yield() }
    }

    // MARK: Shelf

    func test_theWatchReceivesTheShelfThePhonePublishes() {
        startBoth()
        let shelf = WatchShelf(books: [book("1", place: .current), book("2", place: .upNext)])
        phone.publish(shelf: shelf)
        XCTAssertEqual(watch.shelf, shelf)
    }

    func test_aWatchAppOpenedLaterStartsFromTheLatestShelfAndPlayerState() {
        phone.start()
        phone.publish(shelf: WatchShelf(books: [book("1")]))
        phone.publish(shelf: WatchShelf(books: [book("1"), book("2")]))
        phone.publish(player: PhonePlayerState(bookID: "1", title: "Book 1", isPlaying: false, position: 50, duration: 3600, asOf: t0))
        XCTAssertTrue(watch.shelf.books.isEmpty, "the watch app is not running yet")

        watch.start()
        XCTAssertEqual(watch.shelf.books.map(\.id), ["1", "2"], "only the latest shelf is delivered")
        XCTAssertEqual(watch.player?.position, 50)
    }

    func test_publishingTheSameShelfAgainSendsNothing() {
        startBoth()
        let shelf = WatchShelf(books: [book("1")])
        phone.publish(shelf: shelf)
        phone.publish(shelf: shelf)
        XCTAssertEqual(phoneWire.sentContexts.count, 1)
    }

    func test_aShelfTooBigForTheLinkLosesChaptersFromTheEndThenBooks() throws {
        let big = WatchShelf(books: (1...6).map { book("\($0)", place: $0 == 1 ? .current : .inProgress, chapters: 300) })
        XCTAssertGreaterThan(try JSONEncoder().encode(big).count, WatchShelf.byteBudget)

        let fitted = big.fitting()
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(fitted).count, WatchShelf.byteBudget)
        XCTAssertEqual(fitted.books.map(\.id), big.books.map(\.id), "chapters go before books do")
        XCTAssertEqual(fitted.books.first?.chapters.count, 300, "the current book keeps its chapters longest")
        XCTAssertTrue(fitted.books.last!.chapters.isEmpty)

        let tiny = big.fitting(bytes: 200)
        XCTAssertEqual(tiny.books.map(\.id), ["1"], "the first book is never dropped")
        XCTAssertEqual(WatchShelf(books: [book("1")]).fitting(), WatchShelf(books: [book("1")]), "a small shelf is untouched")
    }

    // MARK: Player state

    func test_playAndPauseReachTheWatch() async {
        startBoth()
        phone.publish(player: playing(100, at: t0))
        await settle()
        XCTAssertEqual(watch.player?.isPlaying, true)

        var paused = playing(130, at: t0.addingTimeInterval(30))
        paused.isPlaying = false
        phone.publish(player: paused)
        await settle()
        XCTAssertEqual(watch.player?.isPlaying, false)
        XCTAssertEqual(watch.player?.position, 130)
        XCTAssertEqual(phoneWire.sentMessages.count, 2, "each change is also sent live")
    }

    func test_thePhoneStaysQuietWhileABookSimplyPlays() async {
        startBoth()
        phone.publish(player: playing(100, at: t0))
        // Ten seconds on, the phone is where the watch has counted to.
        phone.publish(player: playing(110, at: t0.addingTimeInterval(10)))
        phone.publish(player: playing(125, at: t0.addingTimeInterval(25)))
        await settle()
        XCTAssertEqual(phoneWire.sentContexts.count, 1)
        XCTAssertEqual(watch.player?.position(at: t0.addingTimeInterval(25)), 125)
    }

    func test_aSeekOrASpeedChangeIsSent() async {
        startBoth()
        phone.publish(player: playing(100, at: t0))
        phone.publish(player: playing(900, at: t0.addingTimeInterval(1)))
        await settle()
        XCTAssertEqual(watch.player?.position, 900, "a jump is not what the watch would have counted to")

        phone.publish(player: playing(901, at: t0.addingTimeInterval(2), rate: 1.5))
        await settle()
        XCTAssertEqual(watch.player?.rate, 1.5)
    }

    func test_theWatchCountsForwardAtThePlaybackRateAndStopsAtTheEnd() {
        let state = playing(100, at: t0, rate: 2)
        XCTAssertEqual(state.position(at: t0.addingTimeInterval(10)), 120)
        XCTAssertEqual(state.position(at: t0.addingTimeInterval(-5)), 100, "a clock behind the phone's does not rewind")
        XCTAssertEqual(state.position(at: t0.addingTimeInterval(100_000)), 3600)
        var paused = state
        paused.isPlaying = false
        XCTAssertEqual(paused.position(at: t0.addingTimeInterval(10)), 100)
    }

    func test_anOlderStateArrivingLateDoesNotReplaceANewerOne() async {
        startBoth()
        phone.publish(player: playing(500, at: t0.addingTimeInterval(60)))
        await settle()
        // The context delivered late still holds an earlier state.
        let stale = try! JSONEncoder().encode(playing(100, at: t0))
        try! phoneWire.updateContext(["player": stale])
        XCTAssertEqual(watch.player?.position, 500)
    }

    func test_outOfReachTheStateStillArrivesThroughTheContext() async {
        startBoth()
        phoneWire.setReachable(false)
        XCTAssertFalse(watch.isPhoneReachable)
        phone.publish(player: playing(100, at: t0))
        await settle()
        XCTAssertTrue(phoneWire.sentMessages.isEmpty, "no live message without reach")
        XCTAssertEqual(watch.player?.position, 100)
    }

    func test_comingBackIntoReachSendsTheCurrentState() async {
        startBoth()
        phone.publish(player: playing(100, at: t0))
        await settle()
        phoneWire.setReachable(false)
        let before = phoneWire.sentMessages.count
        phoneWire.setReachable(true)
        await settle()
        XCTAssertEqual(phoneWire.sentMessages.count, before + 1)
        XCTAssertTrue(watch.isPhoneReachable)
    }

    // MARK: Commands

    func test_commandsFromTheWatchReachThePhoneInOrder() async throws {
        startBoth()
        let sent: [WatchCommand] = [.play, .skipForward, .seek(to: 300), .startSleepTimer(minutes: 20), .sleepAtEndOfChapter,
                                    .cancelSleepTimer, .undoJump, .playBook(id: "2"), .skipBackward, .pause]
        for command in sent { try await watch.send(command) }
        XCTAssertEqual(commands, sent)
    }

    func test_aCommandSentOutOfReachFailsAndIsNotDeliveredLater() async {
        startBoth()
        watchWire.setReachable(false)
        do {
            try await watch.send(.pause)
            XCTFail("sending out of reach must throw")
        } catch {
            XCTAssertEqual(error as? WatchLinkError, .notReachable)
        }
        watchWire.setReachable(true)
        await settle()
        XCTAssertTrue(commands.isEmpty, "a pause that arrives late is worse than none")
    }

    func test_garbageOnTheWireIsIgnored() {
        startBoth()
        phone.publish(shelf: WatchShelf(books: [book("1")]))
        try! phoneWire.updateContext(["shelf": Data("not json".utf8), "player": Data([0, 1, 2])])
        watchWire.onMessage?(Data("nope".utf8))
        phoneWire.onMessage?(Data("nope".utf8))
        XCTAssertEqual(watch.shelf.books.map(\.id), ["1"], "the last good shelf stays")
        XCTAssertNil(watch.player)
        XCTAssertTrue(commands.isEmpty)
    }

    // MARK: Covers

    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("watch-link-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func test_aCoverSentByThePhoneIsKeptByTheWatchUnderItsBook() throws {
        let covers = tempDir()
        watch = WatchSideLink(transport: watchWire, coverDirectory: covers)
        startBoth()
        phone.publish(shelf: WatchShelf(books: [book("1")]))
        XCTAssertNil(watch.coverURL(for: "1"))

        let revision = watch.coverRevision
        phone.publish(cover: Data("jpeg-one".utf8), for: "1")
        let url = try XCTUnwrap(watch.coverURL(for: "1"))
        XCTAssertEqual(try Data(contentsOf: url), Data("jpeg-one".utf8))
        XCTAssertGreaterThan(watch.coverRevision, revision, "views that show covers are told")

        phone.publish(cover: Data("jpeg-one".utf8), for: "1")
        XCTAssertEqual(phoneWire.sentFileNames.count, 1, "the same cover goes once")
        phone.publish(cover: Data("jpeg-two".utf8), for: "1")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(watch.coverURL(for: "1"))), Data("jpeg-two".utf8), "a changed cover replaces it")
    }

    func test_coversSentBeforeTheWatchAppRunsArriveWhenItStarts() throws {
        watch = WatchSideLink(transport: watchWire, coverDirectory: tempDir())
        phone.start()
        phone.publish(shelf: WatchShelf(books: [book("1")]))
        phone.publish(cover: Data("jpeg".utf8), for: "1")
        XCTAssertNil(watch.coverURL(for: "1"))
        watch.start()
        XCTAssertNotNil(watch.coverURL(for: "1"))
    }

    func test_aBookIDCannotPlaceACoverOutsideTheCoverFolder() throws {
        let covers = tempDir()
        watch = WatchSideLink(transport: watchWire, coverDirectory: covers)
        startBoth()
        phone.publish(cover: Data("jpeg".utf8), for: "../../escape")
        let url = try XCTUnwrap(watch.coverURL(for: "../../escape"))
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL.path, covers.standardizedFileURL.path)
    }

    func test_coversOfBooksLongGoneFromTheShelfAreRemovedButRecentOnesStay() throws {
        let covers = tempDir()
        watch = WatchSideLink(transport: watchWire, coverDirectory: covers)
        startBoth()
        phone.publish(shelf: WatchShelf(books: [book("1"), book("2"), book("3")]))
        for id in ["1", "2", "3"] { phone.publish(cover: Data("jpeg-\(id)".utf8), for: id) }
        // Book 2's cover is old; book 3's arrived just now.
        let old = try XCTUnwrap(watch.coverURL(for: "2"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 24 * 3600)], ofItemAtPath: old.path)

        phone.publish(shelf: WatchShelf(books: [book("1")]))
        XCTAssertNotNil(watch.coverURL(for: "1"), "still on the shelf")
        XCTAssertNil(watch.coverURL(for: "2"), "off the shelf for days")
        XCTAssertNotNil(watch.coverURL(for: "3"), "a cover can arrive before the shelf that lists its book")
    }

    // MARK: Now Playing readings

    private func nowPlaying(position: Double, playing: Bool = false, chapters: Int = 3, sleep: PhonePlayerState.SleepTimer = .off,
                            undo: PhonePlayerState.Undo? = nil) -> RemoteNowPlaying {
        let state = PhonePlayerState(bookID: "1", title: "Book 1", author: "Author", isPlaying: playing, position: position, duration: 300,
                                     asOf: t0, sleepTimer: sleep, undo: undo)
        return RemoteNowPlaying(player: state, shelf: WatchShelf(books: [book("1", place: .current, chapters: chapters)]))!
    }

    func test_nowPlayingIsNilUntilThePhoneHasABookLoaded() {
        XCTAssertNil(RemoteNowPlaying(player: nil, shelf: WatchShelf()))
        XCTAssertNil(RemoteNowPlaying(player: PhonePlayerState(asOf: t0), shelf: WatchShelf(books: [book("1")])))
    }

    func test_progressAndTimesAreWithinTheCurrentChapter() {
        // Chapters are 100 seconds each; 130 is 30 seconds into the second.
        let playing = nowPlaying(position: 130)
        XCTAssertEqual(playing.chapter(at: t0)?.title, "Chapter 2")
        XCTAssertEqual(playing.progress(at: t0), 0.3, accuracy: 0.001)
        XCTAssertEqual(playing.elapsed(at: t0), 30)
        XCTAssertEqual(playing.remaining(at: t0), 70)
    }

    func test_withoutChaptersTheWholeBookIsTheSpan() {
        let playing = nowPlaying(position: 150, chapters: 0)
        XCTAssertNil(playing.chapter(at: t0))
        XCTAssertEqual(playing.progress(at: t0), 0.5, accuracy: 0.001)
        XCTAssertEqual(playing.remaining(at: t0), 150)
    }

    func test_theReadingsMoveWithTheClockWhilePlaying() {
        let playing = nowPlaying(position: 90, playing: true)
        XCTAssertEqual(playing.chapter(at: t0)?.title, "Chapter 1")
        XCTAssertEqual(playing.chapter(at: t0.addingTimeInterval(20))?.title, "Chapter 2", "the chapter changes as the watch counts forward")
        XCTAssertEqual(playing.elapsed(at: t0.addingTimeInterval(20)), 10)
    }

    func test_sleepTimerLabels() {
        XCTAssertNil(nowPlaying(position: 0).sleepTimerLabel(at: t0))
        XCTAssertFalse(nowPlaying(position: 0).isSleepTimerOn)
        let timed = nowPlaying(position: 0, sleep: .until(t0.addingTimeInterval(29 * 60 + 30)))
        XCTAssertEqual(timed.sleepTimerLabel(at: t0), "Sleep in 30 min")
        XCTAssertEqual(timed.sleepTimerLabel(at: t0.addingTimeInterval(29 * 60)), "Sleep in under a minute")
        XCTAssertNil(timed.sleepTimerLabel(at: t0.addingTimeInterval(3600)), "a deadline that has passed says nothing")
        XCTAssertEqual(nowPlaying(position: 0, sleep: .endOfChapter).sleepTimerLabel(at: t0), "Sleep at end of chapter")
        XCTAssertEqual(nowPlaying(position: 0, sleep: .endOfBook).sleepTimerLabel(at: t0), "Sleep at end of book")
        XCTAssertTrue(timed.isSleepTimerOn)
    }

    func test_progressCoversTheWholeBookWhenThatIsThePhonesSetting() {
        var state = PhonePlayerState(bookID: "1", title: "Book 1", author: "Author", position: 110, duration: 300, asOf: t0)
        let shelf = WatchShelf(books: [book("1", place: .current, chapters: 3)])
        let byDefault = RemoteNowPlaying(player: state, shelf: shelf)!
        XCTAssertTrue(byDefault.coversChapter(at: t0), "a phone that says nothing means the chapter, as before")
        XCTAssertEqual(byDefault.elapsed(at: t0), 10)

        state.progressScope = .book
        let wholeBook = RemoteNowPlaying(player: state, shelf: shelf)!
        XCTAssertFalse(wholeBook.coversChapter(at: t0))
        XCTAssertEqual(wholeBook.elapsed(at: t0), 110)
        XCTAssertEqual(wholeBook.progress(at: t0), 110.0 / 300, accuracy: 0.001)

        state.progressScope = .chapter
        XCTAssertTrue(RemoteNowPlaying(player: state, shelf: shelf)!.coversChapter(at: t0))
    }

    func test_progressScopeCrossesTheLink() throws {
        let state = PhonePlayerState(bookID: "1", title: "Book 1", author: "Author", position: 110, duration: 300, asOf: t0, progressScope: .book)
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(PhonePlayerState.self, from: data).progressScope, .book)
    }

    func test_theWatchRemembersThePhonesScopeForItsOwnPlayer() {
        let suite = "watch-scope-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        XCTAssertEqual(RemoteNowPlaying.RememberedScope.current(defaults: defaults), .chapter, "until the phone has said")
        RemoteNowPlaying.RememberedScope.remember(.book, defaults: defaults)
        XCTAssertEqual(RemoteNowPlaying.RememberedScope.current(defaults: defaults), .book)
        RemoteNowPlaying.RememberedScope.remember(nil, defaults: defaults)
        XCTAssertEqual(RemoteNowPlaying.RememberedScope.current(defaults: defaults), .book, "a phone that says nothing changes nothing")
    }

    func test_sleepAfterSeveralChaptersIsLabelled() {
        var state = PhonePlayerState(bookID: "1", title: "Book 1", author: "Author", duration: 300, asOf: t0,
                                     sleepTimer: .endOfChapter, sleepChaptersLeft: 3)
        let shelf = WatchShelf(books: [book("1", place: .current, chapters: 3)])
        XCTAssertEqual(RemoteNowPlaying(player: state, shelf: shelf)?.sleepTimerLabel(at: t0), "Sleep after 3 chapters")
        state.sleepChaptersLeft = 1
        XCTAssertEqual(RemoteNowPlaying(player: state, shelf: shelf)?.sleepTimerLabel(at: t0), "Sleep at end of chapter")
    }

    /// Version 1.1.2's phone app sends a shelf book without its speed.
    func test_aShelfBookSentWithoutASpeedIsStillRead() throws {
        let sent = #"{"id":"1","title":"T","author":"A","duration":10,"position":1,"isFinished":false,"place":"inProgress","chapters":[]}"#
        XCTAssertNil(try JSONDecoder().decode(WatchShelfBook.self, from: Data(sent.utf8)).speed)
    }

    /// The phone decides whether time left is shown at the playback speed
    /// and sends the speed to use; the watch only divides.
    func test_timeLeftFollowsTheRateThePhoneGives() {
        var state = PhonePlayerState(bookID: "1", title: "Book 1", author: "Author", position: 100, duration: 300, asOf: t0,
                                     progressScope: .book, timeRate: 2)
        let shelf = WatchShelf(books: [book("1", place: .current, chapters: 3)])
        XCTAssertEqual(RemoteNowPlaying(player: state, shelf: shelf)?.timeLeft(at: t0) ?? 0, 100, accuracy: 0.01, "200 s of book at 2x")
        XCTAssertEqual(RemoteNowPlaying(player: state, shelf: shelf)?.remaining(at: t0) ?? 0, 200, accuracy: 0.01, "the bar itself stays in book time")
        state.timeRate = nil
        XCTAssertEqual(RemoteNowPlaying(player: state, shelf: shelf)?.timeLeft(at: t0) ?? 0, 200, accuracy: 0.01)
        state.timeRate = 0
        XCTAssertEqual(RemoteNowPlaying(player: state, shelf: shelf)?.timeLeft(at: t0) ?? 0, 200, accuracy: 0.01, "a rate that is no speed is ignored")

        var onShelf = WatchShelfBook(id: "2", title: "B", author: "A", duration: 3600, position: 600, isFinished: false, place: .inProgress, chapters: [], timeRate: 1.5)
        XCTAssertEqual(onShelf.timeLeft, 2000, accuracy: 0.01)
        onShelf.timeRate = nil
        XCTAssertEqual(onShelf.timeLeft, 3000, accuracy: 0.01)

        state.timeRate = 2
        XCTAssertFalse(state.tellsTheSame(as: PhonePlayerState(bookID: "1", title: "Book 1", author: "Author", position: 100, duration: 300, asOf: t0, progressScope: .book)),
                       "a change of rate is news to the watch")
    }

    // MARK: Storage

    func test_theLimitRule() {
        let policy = WatchStoragePolicy(limitBytes: 1000, removesFinished: true)
        XCTAssertFalse(policy.refuses(adding: 400, used: 600), "exactly full is allowed")
        XCTAssertTrue(policy.refuses(adding: 401, used: 600))
        XCTAssertFalse(WatchStoragePolicy(limitBytes: nil).refuses(adding: .max / 2, used: 0))
        XCTAssertEqual(policy.booksToRemove(finished: ["a", "b", "x"], downloaded: ["a", "b", "c"], loaded: "b"), ["a"])
        XCTAssertEqual(WatchStoragePolicy(removesFinished: false).booksToRemove(finished: ["a"], downloaded: ["a"], loaded: nil), [])
        let report = WatchStorageReport(books: [.init(id: "s", title: "Small", bytes: 10, isComplete: true),
                                                .init(id: "l", title: "Large", bytes: 500, isComplete: false)], policy: policy)
        XCTAssertEqual(report.books.map(\.id), ["l", "s"], "largest first")
        XCTAssertEqual(report.usedBytes, 510)
        XCTAssertEqual(WatchStorageReport.limitName(nil), "No Limit")
        XCTAssertEqual(WatchStorageReport.limitName(2 * WatchStoragePolicy.gigabyte), "2 GB")
    }

    /// In decimal units, as Apple states storage, and so are the limits.
    func test_whatIsUsedIsStatedInTheUnitsTheLimitIsNamedIn() {
        let report = WatchStorageReport(books: [.init(id: "a", title: "a", bytes: 1_500_000_000, isComplete: true)],
                                        policy: WatchStoragePolicy(limitBytes: 2_000_000_000))
        XCTAssertEqual(report.summary, "1.5 GB of 2 GB")
        XCTAssertTrue(WatchStoragePolicy.limitChoices.contains(2_000_000_000))
    }

    /// 1.1.2 kept and sent its limits in binary gigabytes: one it wrote
    /// is the same tier here, and goes back to it in its own units.
    func test_aLimitWrittenBy112IsTheSameTier() throws {
        let from112 = Data(#"{"limitBytes":2147483648,"removesFinished":true}"#.utf8)
        let policy = try JSONDecoder().decode(WatchStoragePolicy.self, from: from112)
        XCTAssertEqual(policy.limitBytes, 2_000_000_000)
        XCTAssertEqual(WatchStorageReport.limitName(policy.limitBytes), "2 GB")
        let back = try JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as? [String: Any]
        XCTAssertEqual(back?["limitBytes"] as? Int64, 2_147_483_648)
    }

    func test_thePhoneHearsWhatIsOnTheWatchAndCanAskForABookToGo() async {
        startBoth()
        var heard: [WatchStorageReport] = []
        var asked = 0
        var removed: [String] = []
        let report = WatchStorageReport(books: [.init(id: "1", title: "Book 1", bytes: 100, isComplete: true),
                                                .init(id: "2", title: "Book 2", bytes: 300, isComplete: false, progress: 0.4)],
                                        policy: WatchStoragePolicy())
        phone.onStorage = { heard.append($0) }
        watch.onStorageRequest = { [unowned self] in asked += 1; self.watch.send(storage: report) }
        watch.onRemoveDownload = { removed.append($0) }

        phone.requestStorage()
        await settle()
        await settle()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(heard, [report])
        phone.removeWatchDownload(id: "1")
        await settle()
        XCTAssertEqual(removed, ["1"])
    }

    /// A download's figure and, while its total is unknown, its size
    /// change with every byte: neither makes a report news by itself.
    func test_aDownloadMovingOnIsNotNewsButOneFinishingIs() {
        func report(_ bytes: Int64, progress: Double?, complete: Bool = false) -> WatchStorageReport {
            WatchStorageReport(books: [.init(id: "1", title: "T", bytes: bytes, isComplete: complete, progress: progress)], policy: WatchStoragePolicy())
        }
        XCTAssertEqual(report(100, progress: 0.1).withoutFigures, report(900, progress: 0.9).withoutFigures)
        XCTAssertNotEqual(report(900, progress: 0.9).withoutFigures, report(900, progress: nil, complete: true).withoutFigures)
    }

    /// Version 1.1.2's watch app says nothing of how far a download has
    /// got: its books are still read, with no figure.
    func test_aReportFromAWatchThatSendsNoProgressIsStillRead() throws {
        let sent = #"{"id":"1","title":"T","bytes":300,"isComplete":false}"#
        XCTAssertNil(try JSONDecoder().decode(WatchStorageReport.Book.self, from: Data(sent.utf8)).progress)
    }

    func test_whatThePhoneAsksForReachesAWatchThatWasAway() async throws {
        phone.start()
        let asked = WatchRequests(wanted: [.init(id: "b1", title: "Book 1", author: "A", asked: 3)], unwanted: ["b9"],
                                  policy: WatchStoragePolicy(limitBytes: nil, removesFinished: false), policySetAt: 2, revision: 3)
        phone.publish(requests: asked)          // the watch app is not running
        XCTAssertTrue(watch.requests.isEmpty)
        watch.start()
        await settle()
        XCTAssertEqual(watch.requests, asked, "it is in the context, and there when the watch app starts")
    }

    func test_anUndoIsOfferedOnlyUntilItExpires() {
        let playing = nowPlaying(position: 200, undo: .init(position: 20, expires: t0.addingTimeInterval(15)))
        XCTAssertEqual(playing.undo(at: t0.addingTimeInterval(14))?.position, 20)
        XCTAssertNil(playing.undo(at: t0.addingTimeInterval(15)))
        XCTAssertNil(nowPlaying(position: 200).undo(at: t0))
    }
}
