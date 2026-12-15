import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The phone app and the watch's end of the link, joined in memory and run
/// against the demo library: what the watch sees of this phone, and what
/// its commands do to the phone's player.
@MainActor
final class WatchBridgeTests: XCTestCase {
    private var model: AppModel!
    private var bridge: WatchBridge!
    private var watch: WatchSideLink!

    override func setUp() async throws {
        model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        model.settings.autoDownload = false
        let (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
        bridge = WatchBridge(model: model, link: PhoneSideLink(transport: phoneWire))
        watch = WatchSideLink(transport: watchWire)
        bridge.start()
        watch.start()
    }

    override func tearDown() async throws {
        model.player.teardown()
        model.sleepTimer.cancel()
        model.queue.removeAll()
        model = nil
    }

    private func eventually(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what)
    }

    private func untouchedBooks(_ count: Int) throws -> [ShelfCore.LibraryItem] {
        let books = model.cache.books.filter { model.cache.progress(for: $0.id) == nil }
        try XCTSkipIf(books.count < count, "the demo library has too few untouched books")
        return Array(books.prefix(count))
    }

    /// Covers and rows mark nothing in the demo library, which a watch
    /// cannot sign in to, though the watch has the app and the book.
    func test_theDemoLibraryShowsNoWatchMarks() async throws {
        let book = try XCTUnwrap(untouchedBooks(1).first)
        model.watchStorage.send(book)
        XCTAssertTrue(model.watchStorage.hasWatchApp)
        XCTAssertEqual(model.watchStorage.state(of: book.id), .waiting)
        XCTAssertEqual(model.watchState(of: book.id), .notOnWatch)
    }

    /// A watch is paired and the app is not on it: the phone says so,
    /// where everything about the watch used to be hidden without a word.
    func test_aPairedWatchWithoutTheAppIsSaidToNeedIt() async throws {
        let (phoneWire, _) = InMemoryWatchLinkTransport.pair()
        phoneWire.hasCounterpartApp = false
        let other = AppModel(isDemo: true)
        let bridge = WatchBridge(model: other, link: PhoneSideLink(transport: phoneWire))
        bridge.start()
        XCTAssertTrue(other.watchStorage.hasPairedWatch)
        XCTAssertFalse(other.watchStorage.hasWatchApp)
        XCTAssertTrue(other.watchStorage.needsWatchApp)

        // Installed while the phone app is open: noticed when the
        // system says the watch's state changed.
        phoneWire.hasCounterpartApp = true
        phoneWire.onReachabilityChange?()
        XCTAssertTrue(other.watchStorage.hasWatchApp)
        XCTAssertFalse(other.watchStorage.needsWatchApp)

        // And without the system saying anything: coming back to the
        // front reads it again.
        phoneWire.hasCounterpartApp = false
        phoneWire.onReachabilityChange?()
        XCTAssertTrue(other.watchStorage.needsWatchApp)
        phoneWire.hasCounterpartApp = true
        await other.willEnterForeground()
        XCTAssertTrue(other.watchStorage.hasWatchApp, "read again on the way to the front")

        // No watch at all: nothing is offered and nothing is asked for.
        phoneWire.hasCounterpartApp = false
        phoneWire.isCounterpartPaired = false
        phoneWire.onReachabilityChange?()
        XCTAssertFalse(other.watchStorage.needsWatchApp)
        other.player.teardown()
    }

    // MARK: What the watch sees

    func test_theShelfListsTheLoadedBookThenUpNextThenBooksInProgress() async throws {
        let books = try untouchedBooks(2)
        model.queue.append(books[1].id)
        await model.player.load(item: books[0])

        await eventually("the watch has the loaded book first") { watch.shelf.books.first?.id == books[0].id }
        XCTAssertEqual(watch.shelf.books.first?.place, .current)
        XCTAssertEqual(watch.shelf.books.dropFirst().first?.id, books[1].id)
        XCTAssertEqual(watch.shelf.books.dropFirst().first?.place, .upNext)
        let rest = watch.shelf.books.dropFirst(2)
        let inProgress = model.homeSections().continueListening.map(\.id).filter { $0 != books[0].id && $0 != books[1].id }
        XCTAssertEqual(rest.map(\.id), Array(inProgress.prefix(WatchShelf.bookLimit - 2)), "then the books in progress, in Home's order")
        XCTAssertTrue(rest.allSatisfy { $0.place == .inProgress })
        XCTAssertEqual(Set(watch.shelf.books.map(\.id)).count, watch.shelf.books.count, "each book once")
        XCTAssertLessThanOrEqual(watch.shelf.books.count, WatchShelf.bookLimit)
        // Chapters arrive with the playback session, a moment after the book.
        await eventually("the loaded book carries its chapters") {
            !model.player.chapters.isEmpty && watch.shelf.books.first?.chapters == model.player.chapters
        }
    }

    func test_theShelfSaysTheSpeedABookIsPlayedAtOnThePhone() async throws {
        let book = try untouchedBooks(1)[0]
        model.player.speeds?.setSpeed(1.5, for: book.id)
        await model.player.load(item: book)
        await eventually("the watch has the book's speed") { watch.shelf.books.first { $0.id == book.id }?.speed == 1.5 }
    }

    func test_theWatchSeesPlayPauseAndAJumpOnThePhone() async throws {
        let book = try untouchedBooks(1)[0]
        await model.player.load(item: book)
        await eventually("the watch knows the book") { watch.player?.bookID == book.id }
        XCTAssertEqual(watch.player?.title, book.title)
        XCTAssertEqual(watch.player?.isPlaying, false)

        model.player.play()
        await eventually("the watch sees playback start") { watch.player?.isPlaying == true }

        model.player.seek(to: 40, cause: .scrub)
        await eventually("the watch sees the jump") { abs((watch.player?.position(at: .now) ?? 0) - model.player.currentTime) < 3 && (watch.player?.position ?? 0) >= 39 }

        model.player.pause()
        await eventually("the watch sees the pause") { watch.player?.isPlaying == false }
    }

    func test_withNoBookLoadedThePlayerStateSaysSo() async {
        await eventually("the watch has heard from the phone") { watch.player != nil }
        XCTAssertNil(watch.player?.bookID)
        XCTAssertEqual(watch.player?.isPlaying, false)
    }

    // MARK: What the watch can do

    func test_playPauseAndSkipsFromTheWatchDriveThePhone() async throws {
        let book = try untouchedBooks(1)[0]
        await model.player.load(item: book)

        try await watch.send(.play)
        await eventually("play from the watch starts the phone") { model.player.isPlaying }

        let before = model.player.currentTime
        try await watch.send(.skipForward)
        await eventually("skip forward moved the phone") { model.player.currentTime >= before + model.player.skipForwardInterval - 2 }

        try await watch.send(.seek(to: 5))
        await eventually("seek from the watch landed") { model.player.currentTime < 20 }

        try await watch.send(.pause)
        await eventually("pause from the watch stops the phone") { !model.player.isPlaying }
    }

    func test_sleepTimerFromTheWatchStartsAndCancelsOnThePhone() async throws {
        let book = try untouchedBooks(1)[0]
        await model.player.load(item: book)

        try await watch.send(.startSleepTimer(minutes: 20))
        await eventually("the phone's timer runs") { model.sleepTimer.isActive }
        await eventually("the watch sees the deadline") { if case .until = watch.player?.sleepTimer { true } else { false } }

        try await watch.send(.sleepAtEndOfChapter)
        await eventually("the watch sees end of chapter") { watch.player?.sleepTimer == .endOfChapter }

        try await watch.send(.cancelSleepTimer)
        await eventually("the phone's timer is off") { !model.sleepTimer.isActive }
        await eventually("the watch sees it off") { watch.player?.sleepTimer == .off }

        try await watch.send(.startSleepTimer(minutes: 0))
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.sleepTimer.isActive, "a zero-minute timer is ignored")
    }

    func test_aJumpIsOfferedToTheWatchAndUndoneFromIt() async throws {
        // A jump is only recorded past a minute, so this needs a book long
        // enough to make one in.
        let book = try XCTUnwrap(model.cache.books.filter { model.cache.progress(for: $0.id) == nil }.max { $0.duration < $1.duration })
        try XCTSkipIf(book.duration < 120, "no demo book long enough for a recorded jump")
        await model.player.load(item: book)
        let target = model.player.duration - 20
        model.player.seek(to: 5, cause: .scrub)
        model.player.seek(to: target, cause: .watch)
        await eventually("the watch is offered the undo") { watch.player?.undo != nil }
        XCTAssertEqual(watch.player?.undo?.position ?? -1, 5, accuracy: 2)
        XCTAssertEqual(model.history.entries(for: book.id).first?.cause, .watch)

        try await watch.send(.undoJump)
        await eventually("the phone went back") { model.player.currentTime < 30 }
    }

    func test_playingABookFromTheShelfLoadsItOnThePhone() async throws {
        let books = try untouchedBooks(2)
        await model.player.load(item: books[0])
        try await watch.send(.playBook(id: books[1].id))
        await eventually("the phone switched books") { model.player.loadedItem?.id == books[1].id }
        await eventually("the watch shows the new book as current") { watch.shelf.books.first?.id == books[1].id && watch.player?.bookID == books[1].id }

        try await watch.send(.playBook(id: "no-such-book"))
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.player.loadedItem?.id, books[1].id, "an unknown book changes nothing")
    }

    func test_unpairedPhonePushesNoContextsUntilWatchAppAppearsAndSmoothTicksSkipPositionRevision() async throws {
        let book = try untouchedBooks(1)[0]
        await model.player.load(item: book)
        model.player.play()
        XCTAssertEqual(model.player.state, .playing)
        let revBefore = model.player.positionRevision
        model.player.tick(itemTime: model.player.currentTime + 0.5)
        XCTAssertEqual(model.player.positionRevision, revBefore, "smooth playback tick within 1.5s must not bump positionRevision")

        model.player.seek(to: 45, cause: .scrub)
        XCTAssertEqual(model.player.positionRevision, revBefore + 1, "explicit seek must bump positionRevision")
        model.player.pause()

        let (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
        phoneWire.hasCounterpartApp = false
        phoneWire.isCounterpartPaired = false
        let other = AppModel(isDemo: true)
        defer { other.player.teardown() }
        let bridge = WatchBridge(model: other, link: PhoneSideLink(transport: phoneWire))
        let watch = WatchSideLink(transport: watchWire)
        bridge.start()
        watch.start()
        XCTAssertTrue(phoneWire.sentContexts.isEmpty, "unpaired phone must not push WatchConnectivity contexts")

        phoneWire.isCounterpartPaired = true
        phoneWire.hasCounterpartApp = true
        phoneWire.onReachabilityChange?()
        await eventually("installing watch app arms publishing") { !phoneWire.sentContexts.isEmpty }
    }
}
