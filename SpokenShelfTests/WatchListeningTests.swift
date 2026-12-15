import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Listening on the watch itself, through `WatchListening`: its own
/// session, its own downloads, its own player. Run against the in-process
/// demo server; the live version is `LiveWatchListeningTests`.
@MainActor
final class WatchListeningTests: XCTestCase {
    private var tempDir: URL!
    private var keychain: Keychain!
    private var auth: AuthStore!
    private var listening: WatchListening!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-listening-\(UUID().uuidString)")
        keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)")
        auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain), clientFactory: reach.clientFactory)
        await auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        listening = WatchListening(
            auth: auth, directory: tempDir, deviceID: "test-watch",
            sessionIdentifier: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)",
            localSourceProvider: { DemoServer.localFileURL(for: $0) },
            defaults: defaults
        )
    }

    private let defaults = UserDefaults(suiteName: "watch-listening-tests-\(UUID().uuidString)")!
    private let reach = DemoReach()

    // MARK: Storage

    func test_aDownloadOverTheLimitIsRefusedAndSaysWhy() async throws {
        let id = try await firstBookID()
        listening.storagePolicy.limitBytes = 1   // one byte: nothing fits
        await listening.download(bookID: id)
        XCTAssertEqual(listening.state(of: id), .notDownloaded)
        XCTAssertTrue(listening.lastError?.contains("limit") == true, listening.lastError ?? "no error")
        XCTAssertTrue(logContains("over the limit"))

        listening.storagePolicy.limitBytes = nil
        await listening.download(bookID: id)
        await eventually("with no limit it downloads") { listening.state(of: id) == .downloaded }
        let report = listening.storageReport
        XCTAssertEqual(report.books.map(\.id), [id])
        XCTAssertGreaterThan(report.usedBytes, 0)
        XCTAssertTrue(report.books[0].isComplete)
    }

    private func record(_ id: String, _ status: DownloadRecord.Status, lastError: String? = nil) -> DownloadRecord {
        DownloadRecord(id: id, title: id, author: "", duration: 60, fileName: "a.m4a", remoteURL: "https://x/a", totalBytes: 100,
                       downloadedBytes: 37, status: status, lastError: lastError, startedAt: Date(), completedAt: nil)
    }

    /// The phone shows a figure as a download moving: one that failed has
    /// none to show.
    func test_onlyARunningDownloadReportsHowFarItHasGot() {
        listening.downloads.upsert(record("running", .downloading))
        listening.downloads.upsert(record("failed", .failed))
        let progress = Dictionary(uniqueKeysWithValues: listening.storageReport.books.map { ($0.id, $0.progress) })
        XCTAssertEqual(progress["running"], 0.37)
        XCTAssertEqual(progress["failed"], .some(nil))
    }

    /// A download the phone asked for that fails here: the phone is told
    /// why, against the asking it was, which also makes the report news
    /// to send; asked anew, the watch resumes it.
    func test_aFailedDownloadIsAnsweredAsARefusalAndResumedWhenAskedAnew() async throws {
        let id = try await firstBookID()
        listening.downloads.upsert(record(id, .downloading))
        await listening.carryOut(WatchRequests(wanted: [book(id, asked: 1)], revision: 1))
        let running = listening.storageReport
        XCTAssertNil(running.refused[id])

        listening.downloads.upsert(record(id, .failed, lastError: "The network connection was lost."))
        XCTAssertEqual(listening.storageReport.refused[id], .init(asked: 1, reason: "The network connection was lost."))
        XCTAssertNotEqual(listening.storageReport.withoutFigures, running.withoutFigures, "a report the watch sends by itself")

        await listening.carryOut(WatchRequests(wanted: [book(id, asked: 2)], revision: 2))
        XCTAssertTrue(logContains("Download resumed"), "the phone's Retry")
        XCTAssertNil(listening.storageReport.refused[id])
    }

    func test_aFailedDownloadStartedOnTheWatchIsAnsweredAsARefusalOfNoAsking() {
        listening.downloads.upsert(record("mine", .failed, lastError: "The network connection was lost."))
        XCTAssertEqual(listening.storageReport.refused["mine"], .init(asked: 0, reason: "The network connection was lost."))
    }

    /// Turned down when the phone asked, then started on the watch itself:
    /// the old turn-down no longer stands for it, running or failed.
    func test_aBookStartedOnTheWatchAfterATurnDownIsReportedByItsDownload() async throws {
        let id = try await firstBookID()
        listening.storagePolicy.limitBytes = 1
        await listening.carryOut(WatchRequests(wanted: [book(id, asked: 1)], revision: 1))
        XCTAssertNotNil(listening.storageReport.refused[id])
        listening.downloads.upsert(record(id, .downloading))
        XCTAssertNil(listening.storageReport.refused[id], "downloading")
        listening.downloads.upsert(record(id, .failed, lastError: "The network connection was lost."))
        XCTAssertEqual(listening.storageReport.refused[id], .init(asked: 1, reason: "The network connection was lost."))
    }

    // MARK: What the phone asked for

    private func book(_ id: String, asked: Int = 1) -> WatchRequests.Book { .init(id: id, title: "Asked \(id)", author: "Author", asked: asked) }

    private func asks() -> Int { listening.log.entries.filter { $0.text.contains("Asked for by the phone") }.count }

    func test_aBookThePhoneAsksForIsDownloadedAndOneItWantsOffIsRemoved() async throws {
        let id = try await firstBookID()
        await listening.carryOut(WatchRequests(wanted: [book(id)], revision: 1))
        await eventually("the book the phone asked for downloads") { listening.state(of: id) == .downloaded }
        XCTAssertTrue(listening.refused.isEmpty)
        XCTAssertEqual(listening.storageReport.carriedOut, 1, "and the phone is told which requests were acted on")
        // Asked again, nothing more happens.
        await listening.carryOut(WatchRequests(wanted: [book(id)], revision: 1))
        XCTAssertEqual(listening.storageReport.books.map(\.id), [id])
        XCTAssertEqual(asks(), 1)

        await listening.carryOut(WatchRequests(wanted: [], unwanted: [id], revision: 2))
        XCTAssertEqual(listening.state(of: id), .notDownloaded)
        XCTAssertTrue(listening.dropped.isEmpty, "the phone asked for it to go: nothing to tell the phone")
        XCTAssertEqual(listening.storageReport.carriedOut, 2)
    }

    func test_aBookThatDoesNotFitIsRefusedWithTheReasonAndTriedAgainWhenTheLimitIsRaised() async throws {
        let id = try await firstBookID()
        listening.storagePolicy.limitBytes = 1
        await listening.carryOut(WatchRequests(wanted: [book(id)], revision: 1))
        XCTAssertEqual(listening.state(of: id), .notDownloaded)
        XCTAssertTrue(listening.refused[id]?.reason.contains("limit") == true, listening.refused[id]?.reason ?? "no reason")
        XCTAssertEqual(listening.storageReport.refused[id]?.asked, 1, "and the phone is told, against the asking it was")
        await listening.carryOut(WatchRequests(wanted: [book(id)], revision: 1))
        XCTAssertEqual(asks(), 1, "not tried again while nothing has changed")

        // Raised on the phone: the policy arrives with the requests.
        await listening.carryOut(WatchRequests(wanted: [book(id)], policy: WatchStoragePolicy(limitBytes: nil, removesFinished: true), policySetAt: 2, revision: 2))
        await eventually("with room it downloads") { listening.state(of: id) == .downloaded }
        XCTAssertNil(listening.refused[id])
        XCTAssertNil(listening.storagePolicy.limitBytes)
    }

    /// "Try Sending Again" on the phone: the same book, asked anew.
    func test_aRefusedBookAskedForAgainIsTriedAgain() async throws {
        let id = "no-such-book"
        await listening.carryOut(WatchRequests(wanted: [book(id, asked: 1)], revision: 1))
        XCTAssertEqual(listening.refused[id]?.asked, 1)
        await listening.carryOut(WatchRequests(wanted: [book(id, asked: 2)], revision: 2))
        XCTAssertEqual(asks(), 2, "a new asking is a new try")
        XCTAssertEqual(listening.refused[id]?.asked, 2, "and its answer is about the new asking")
    }

    func test_aBookRemovedOnTheWatchIsNotFetchedAgainUntilThePhoneAsksAnew() async throws {
        let id = try await firstBookID()
        let requests = WatchRequests(wanted: [book(id, asked: 1)], revision: 1)
        await listening.carryOut(requests)
        await eventually("downloaded") { listening.state(of: id) == .downloaded }
        listening.removeDownload(bookID: id)          // by hand, on the watch
        XCTAssertEqual(listening.dropped, [id: 1])
        XCTAssertEqual(listening.storageReport.dropped, [id: 1])
        await listening.carryOut(requests)
        XCTAssertEqual(listening.state(of: id), .notDownloaded, "the phone still asks as before, and the watch does not fetch it again")

        // Sent again from the phone: a new asking, and it comes back.
        await listening.carryOut(WatchRequests(wanted: [book(id, asked: 2)], revision: 2))
        await eventually("asked anew, it downloads") { listening.state(of: id) == .downloaded }
    }

    /// The watch app is closed and opened: a book the phone asked for is
    /// removed here before the requests have been looked at again.
    func test_aBookRemovedJustAfterALaunchIsStillKnownToHaveBeenAskedFor() async throws {
        let id = try await firstBookID()
        await listening.carryOut(WatchRequests(wanted: [book(id, asked: 1)], revision: 1))
        await eventually("downloaded") { listening.state(of: id) == .downloaded }
        listening.player.teardown()
        listening = WatchListening(
            auth: auth, directory: tempDir, deviceID: "test-watch",
            sessionIdentifier: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)",
            localSourceProvider: { DemoServer.localFileURL(for: $0) }, defaults: defaults
        )
        listening.removeDownload(bookID: id)
        XCTAssertEqual(listening.dropped, [id: 1], "what the phone wanted was remembered across the launch")
    }

    /// The phone moves to another account, which asks for other things;
    /// a book the first account sent is taken off here; the phone comes
    /// back to the first account, still asking as before.
    func test_aBookRemovedHereWhileThePhoneIsOnAnotherAccountDoesNotComeBack() async throws {
        let id = try await firstBookID()
        let first = WatchRequests(wanted: [book(id, asked: 1)], revision: 1)
        await listening.carryOut(first)
        await eventually("downloaded") { listening.state(of: id) == .downloaded }
        await listening.carryOut(WatchRequests(wanted: [], revision: 2))      // the other account
        XCTAssertEqual(listening.state(of: id), .downloaded, "not asked off: it stays")
        listening.removeDownload(bookID: id)
        XCTAssertEqual(listening.dropped, [id: 1], "known as the first account's asking")
        await listening.carryOut(first)
        XCTAssertEqual(listening.state(of: id), .notDownloaded, "and not fetched again")
        XCTAssertEqual(listening.storageReport.dropped, [id: 1], "the phone is told, and stops asking")
    }

    func test_requestsThatArriveWhileOthersAreBeingCarriedOutAreNotLost() async throws {
        let service = LibraryService(client: auth.client)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let ids = try await service.itemsPage(libraryId: library.id, limit: 5, page: 0).results.map(\.id)
        try XCTSkipIf(ids.count < 3, "needs three books")
        let listening = self.listening!
        let first = WatchRequests(wanted: [book(ids[0])], revision: 1)
        let second = WatchRequests(wanted: [book(ids[0]), book(ids[1], asked: 2)], revision: 2)
        let third = WatchRequests(wanted: [book(ids[0]), book(ids[1], asked: 2), book(ids[2], asked: 3)], revision: 3)
        let tasks = [first, second, third].map { requests in Task { @MainActor in await listening.carryOut(requests) } }
        for task in tasks { await task.value }
        await eventually("all three are fetched") { ids.prefix(3).allSatisfy { listening.downloads.record(for: $0) != nil } }
        XCTAssertEqual(listening.carriedOutRevision, 3)
    }

    func test_aPolicyFromThePhoneIsTakenOnceAndAChoiceMadeOnTheWatchThenStands() async {
        let fromPhone = WatchStoragePolicy(limitBytes: 4 * WatchStoragePolicy.gigabyte, removesFinished: false)
        await listening.carryOut(WatchRequests(policy: fromPhone, policySetAt: 1, revision: 1))
        XCTAssertEqual(listening.storagePolicy, fromPhone)
        listening.storagePolicy.limitBytes = WatchStoragePolicy.gigabyte      // changed on the watch
        await listening.carryOut(WatchRequests(policy: fromPhone, policySetAt: 1, revision: 1))   // the same one arrives again
        XCTAssertEqual(listening.storagePolicy.limitBytes, WatchStoragePolicy.gigabyte, "not undone by what the phone said before")
        // Chosen again on the phone, the very same value: it is a new choice.
        await listening.carryOut(WatchRequests(policy: fromPhone, policySetAt: 2, revision: 2))
        XCTAssertEqual(listening.storagePolicy, fromPhone, "the phone's choice, made anew, is taken")
    }

    /// Two downloads started together each checked the limit before
    /// either had a record, and both were let through.
    func test_twoDownloadsStartedTogetherDoNotBothPassTheLimit() async throws {
        let service = LibraryService(client: auth.client)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let page = try await service.itemsPage(libraryId: library.id, limit: 5, page: 0)
        try XCTSkipIf(page.results.count < 2, "needs two books")
        var sized: [(id: String, size: Int64)] = []
        for book in page.results.prefix(2) {
            let item = try await service.item(id: book.id, expanded: true)
            sized.append((book.id, item.size ?? item.media.size ?? 0))
        }
        try XCTSkipIf(sized.contains { $0.size <= 0 }, "needs books with a size")
        // Room for the larger one and a little more, not for both.
        listening.storagePolicy.limitBytes = sized.map(\.size).max()! + 10
        let listening = self.listening!
        let (one, two) = (sized[0].id, sized[1].id)
        let first = Task { @MainActor in await listening.download(bookID: one) }
        let second = Task { @MainActor in await listening.download(bookID: two) }
        await first.value
        await second.value
        await eventually("one of them downloads") { sized.contains { listening.state(of: $0.id) == .downloaded } }
        let started = sized.filter { listening.state(of: $0.id) != .notDownloaded }
        XCTAssertEqual(started.count, 1, "only one was let through")
        XCTAssertLessThanOrEqual(listening.storageReport.usedBytes, listening.storagePolicy.limitBytes ?? .max)
    }

    /// A book already finished when it was put on the watch is there to
    /// be heard again, not to be cleared away the moment it arrives.
    func test_aBookAlreadyFinishedWhenItWasPutOnTheWatchIsKept() async throws {
        let id = try await downloadedBook()
        listening.removeFinished([id])
        listening.removeFinished([id])
        XCTAssertEqual(listening.state(of: id), .downloaded, "finished before it ever arrived: kept, however often it is looked at")

        // Started again, so no longer finished; then finished here.
        listening.removeFinished([])
        listening.removeFinished([id])
        XCTAssertEqual(listening.state(of: id), .notDownloaded, "finished since it has been on the watch: removed")
    }

    func test_finishedBooksLeaveTheWatchWhenThePolicySaysSo() async throws {
        let id = try await downloadedBook()

        listening.storagePolicy.removesFinished = false
        listening.removeFinished([id])
        XCTAssertEqual(listening.state(of: id), .downloaded, "kept when the policy keeps finished books")

        listening.storagePolicy.removesFinished = true
        let started = await listening.play(bookID: id)
        XCTAssertTrue(started)
        listening.removeFinished([id])
        XCTAssertEqual(listening.state(of: id), .downloaded, "not pulled out from under the player")
        listening.pause()
        listening.player.teardown()

        listening.removeFinished(["some-other-book"])
        XCTAssertEqual(listening.state(of: id), .downloaded)
        listening.removeFinished([id])
        XCTAssertEqual(listening.state(of: id), .notDownloaded)
        XCTAssertTrue(logContains("Removed, finished"))
    }

    func test_thePolicyIsKeptAcrossLaunches() {
        XCTAssertEqual(WatchStoragePolicy.saved(in: defaults), WatchStoragePolicy(), "two gigabytes and remove finished, to begin with")
        listening.storagePolicy = WatchStoragePolicy(limitBytes: nil, removesFinished: false)
        XCTAssertEqual(WatchStoragePolicy.saved(in: defaults), WatchStoragePolicy(limitBytes: nil, removesFinished: false))
    }

    /// A watch updating from 1.1.2 has one store for every account, in
    /// the folder itself: the account it is signed in to takes it, and
    /// another account it moves to has none of it.
    func test_theOneStoreFrom112IsTheSignedInAccountsAlone() async throws {
        let dir = tempDir.appendingPathComponent("from-1.1.2", isDirectory: true)
        PlaybackProgressStore(directory: dir.appendingPathComponent("PlaybackProgress", isDirectory: true))
            .save(itemId: "b", duration: 600, currentTime: 77, isFinished: false, pendingSync: true)
        ProgressJournal(database: try LibraryDatabase(url: dir.appendingPathComponent("library.sqlite")))
            .append(itemID: "b", position: 77, duration: 600, listened: 60, sessionID: nil, sessionOpen: false)
        listening.player.teardown()
        listening = WatchListening(
            auth: auth, directory: dir, deviceID: "test-watch",
            sessionIdentifier: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)",
            localSourceProvider: { DemoServer.localFileURL(for: $0) }, defaults: defaults
        )
        let unsent = { (self.listening.player.progressStore.pendingRecords.count, self.listening.player.journal?.unsynced().count ?? 0) }
        XCTAssertTrue(unsent() == (1, 1), "the signed-in account has it")

        try auth.serverStore.save(url: "https://other.example.com", username: "other")
        auth.signOut()
        await eventually("another account has none of it") { unsent() == (0, 0) }
        await auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await eventually("and the first still has it") { unsent() == (1, 1) }
    }

    /// A sign-in to another account that fails leaves the watch on the
    /// one it was on, with that account's token: its stores stay too.
    func test_aFailedSignInToAnotherAccountKeepsTheStoresOfTheOneSignedIn() async {
        listening.player.progressStore.save(itemId: "b", duration: 600, currentTime: 77, isFinished: false, pendingSync: true)
        await auth.signIn(url: DemoMode.baseURLString, username: "reader", password: "wrong")
        XCTAssertEqual(listening.player.progressStore.pendingRecords.map(\.itemId), ["b"])
    }

    /// The phone lends another account's session, and the player's own
    /// timed sync runs straight after: nothing of the account before
    /// goes out with the lent token.
    func test_aSyncRightAfterALendSendsNothingOfTheAccountBefore() async throws {
        let id = try await firstBookID()
        let before = listening.player.progressStore
        before.save(itemId: id, duration: 600, currentTime: 77, isFinished: false, pendingSync: true)
        await auth.adoptLentSession(url: DemoMode.baseURLString, username: "reader", token: "lent")
        await listening.player.syncPendingProgress()
        XCTAssertEqual(before.pendingRecords.map(\.itemId), [id])
    }

    /// A sign-in to another server fails, and the watch app is opened
    /// again: it is still on the account it was signed in to.
    func test_afterAFailedSignInARelaunchIsStillOnTheAccountSignedIn() async {
        listening.player.progressStore.save(itemId: "b", duration: 600, currentTime: 77, isFinished: false, pendingSync: true)
        await auth.signIn(url: "https://other.invalid", username: "reader", password: "wrong")
        listening.player.teardown()
        listening = WatchListening(
            auth: AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain), clientFactory: reach.clientFactory),
            directory: tempDir, deviceID: "test-watch", sessionIdentifier: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)",
            localSourceProvider: { DemoServer.localFileURL(for: $0) }, defaults: defaults
        )
        XCTAssertEqual(listening.player.progressStore.pendingRecords.map(\.itemId), ["b"])
    }

    /// The same account, its address or name written another way, is
    /// the same account.
    func test_anAccountWrittenAnotherWayKeepsItsStores() async {
        listening.player.progressStore.save(itemId: "b", duration: 600, currentTime: 77, isFinished: false, pendingSync: true)
        await auth.signIn(url: " \(DemoMode.baseURLString.uppercased())/", username: DemoMode.username.uppercased(), password: DemoMode.password)
        XCTAssertNil(auth.lastError, "signed in again")
        XCTAssertEqual(listening.player.progressStore.pendingRecords.map(\.itemId), ["b"])
    }

    override func tearDown() async throws {
        listening.player.teardown()
        for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                    Keychain.Key.username, Keychain.Key.password] { keychain.delete(key) }
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func firstBookID() async throws -> String {
        let service = LibraryService(client: auth.client)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let page = try await service.itemsPage(libraryId: library.id, limit: 5, page: 0)
        return try XCTUnwrap(page.results.first).id
    }

    private func eventually(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what)
    }

    private func logContains(_ text: String) -> Bool {
        listening.log.entries.contains { $0.text.contains(text) }
    }

    func test_aBookKnownOnlyByItsIDDownloadsAndPlaysOnTheWatch() async throws {
        let id = try await firstBookID()
        XCTAssertEqual(listening.state(of: id), .notDownloaded)

        await listening.download(bookID: id)
        XCTAssertNil(listening.lastError)
        await eventually("the book downloads") { listening.state(of: id) == .downloaded }
        listening.downloadsChanged()
        let kept = try XCTUnwrap(listening.downloads.cachedItem(for: id), "the book's details are kept for playing offline")
        XCTAssertGreaterThan(kept.duration, 0, "with its length, without which no progress is ever reported")

        let started = await listening.play(bookID: id)
        XCTAssertTrue(started)
        XCTAssertTrue(listening.player.isPlaying)
        XCTAssertFalse(listening.player.isStreaming, "it plays from its files")
        XCTAssertEqual(listening.player.loadedItem?.id, id)

        listening.pause()
        XCTAssertFalse(listening.player.isPlaying)
        XCTAssertTrue(logContains("Download started"))
        XCTAssertTrue(logContains("Download finished"))
        XCTAssertTrue(logContains("Playing"))
        XCTAssertTrue(logContains("Paused"))
    }

    func test_theLogGivesADownloadsSizeAsStorageDoes() async throws {
        let id = try await downloadedBook()
        listening.downloadsChanged()
        XCTAssertTrue(logContains("\(WatchStorageReport.size(listening.storageReport.usedBytes)) in "),
                      listening.log.entries.map(\.text).joined(separator: "\n"))
    }

    func test_aBookThatIsNotOnTheWatchDoesNotPlay() async throws {
        let id = try await firstBookID()
        let started = await listening.play(bookID: id)
        XCTAssertFalse(started)
        XCTAssertEqual(listening.lastError, "This book isn't on the watch")
        XCTAssertNil(listening.player.loadedItem)
    }

    private func downloadedBook() async throws -> String {
        let id = try await firstBookID()
        await listening.download(bookID: id)
        await eventually("the book downloads") { listening.state(of: id) == .downloaded }
        return id
    }

    func test_aBookStartsAtTheSpeedThePhonePlaysItAt() async throws {
        let id = try await downloadedBook()
        _ = await listening.play(bookID: id, speed: 1.5)
        XCTAssertEqual(listening.player.rate, 1.5)
    }

    func test_aSpeedChosenOnTheWatchIsKeptForTheBookOverThePhones() async throws {
        let id = try await downloadedBook()
        _ = await listening.play(bookID: id, speed: 1.5)
        listening.player.cycleRate()
        listening.player.teardown()
        _ = await listening.play(bookID: id, speed: 1.5)
        XCTAssertEqual(listening.player.rate, 1.75)
    }

    func test_theSleepTimerStopsTheWatchsOwnPlayer() async throws {
        let id = try await downloadedBook()
        _ = await listening.play(bookID: id)
        listening.sleepTimer.start(minutes: 15)
        listening.sleepTimer.fire()
        XCTAssertFalse(listening.player.isPlaying)
    }

    /// Puts the first book on the watch, which has never played it, with
    /// the server holding the place another device reached in it.
    private func bookHeardElsewhere(at place: (Double) -> Double = { ($0 / 2).rounded(.down) }) async throws -> (id: String, place: Double) {
        addTeardownBlock { DemoServer.reset() }
        let id = try await downloadedBook()
        let length = try XCTUnwrap(listening.downloads.cachedItem(for: id)).duration
        let place = place(length)
        try await LibraryService(client: auth.client).updateProgress(
            itemId: id, update: MediaProgressUpdate(duration: length, currentTime: place, progress: place / length))
        // A rewind after a long pause is not what is being looked at.
        listening.player.smartRewindEnabled = false
        return (id, place)
    }

    /// The shelf's place for a book is to the minute and may be older
    /// than the server's.
    func test_theServersPlaceIsTakenOverTheOneTheWatchWasTold() async throws {
        let (id, place) = try await bookHeardElsewhere()
        listening.player.knownPlace = { _ in place - 40 }
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, place, accuracy: 5)
    }

    /// The phone left behind and no network: all the watch has is what
    /// the shelf said.
    func test_withTheServerOutOfReachTheBookIsPlayedFromWhereTheWatchWasToldItStands() async throws {
        let (id, place) = try await bookHeardElsewhere()
        listening.player.knownPlace = { _ in place - 40 }
        reach.isOffline = true
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, place - 40, accuracy: 5)
    }

    private func serverPlace(_ id: String) async throws -> Double {
        let progress = try await LibraryService(client: auth.client).me().progressByItem[id]
        return try XCTUnwrap(progress).currentTime
    }

    /// Played here before, to a place that was sent; another device has
    /// moved the book on since. It started at the old place, and that
    /// went back to the server as the newer one.
    func test_aBookWithAnOlderPlaceSentFromHereStartsAtTheServersAndDoesNotPutItBack() async throws {
        let (id, place) = try await bookHeardElsewhere()
        try sentFromHere(20, of: id, stampedAgo: 3_600_000)
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, place, accuracy: 5)
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        let onServer = try await serverPlace(id)
        XCTAssertGreaterThanOrEqual(onServer, place)
    }

    /// A place this device sent, saved by a clock running ten minutes
    /// fast: its stamp is later than the other device's newer place.
    func test_aBookWithAnOlderPlaceSentFromHereStartsAtTheServersWhateverThisDevicesClockSays() async throws {
        let (id, place) = try await bookHeardElsewhere()
        try sentFromHere(20, of: id, stampedAgo: -480_000)
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, place, accuracy: 5)
    }

    /// The same, streamed: it opens its session before it plays.
    func test_aStreamedBookStartsAtTheServersPlaceWhateverThisDevicesClockSays() async throws {
        addTeardownBlock { DemoServer.reset() }
        let id = try await firstBookID()
        let svc = LibraryService(client: auth.client)
        let item = try await svc.item(id: id, expanded: true)
        let place = (item.duration / 2).rounded(.down)
        try await svc.updateProgress(itemId: id, update: MediaProgressUpdate(duration: item.duration, currentTime: place, progress: place / item.duration))
        listening.player.progressStore.save(itemId: id, duration: item.duration, currentTime: 20, isFinished: false, pendingSync: false,
                                            updatedAt: PlaybackProgressStore.nowMillis() + 480_000)
        await listening.player.load(item: item)
        XCTAssertEqual(listening.player.currentTime, place, accuracy: 1)
    }

    /// Paused here, moved on by another device, played here again: it
    /// played on from where it was paused and sent that.
    func test_aPausedBookPlayedAgainGoesWhereAnotherDeviceTookIt() async throws {
        let (id, place) = try await bookHeardElsewhere()
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        try await Task.sleep(for: .milliseconds(20))
        let length = try XCTUnwrap(listening.downloads.cachedItem(for: id)).duration
        try await LibraryService(client: auth.client).updateProgress(
            itemId: id, update: MediaProgressUpdate(duration: length, currentTime: place + 50, progress: (place + 50) / length))
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, place + 50, accuracy: 2)
    }

    /// Taken up again after a long pause, with no other device in
    /// between: the server's copy of the place it was paused at undid
    /// the rewind.
    func test_aPausedBookTakenUpAgainKeepsTheRewindForThePause() async throws {
        let (id, _) = try await bookHeardElsewhere()
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        let paused = listening.player.currentTime
        listening.player.smartRewindEnabled = true
        listening.player.pauseMarker = PauseMarker(defaults: defaults)
        listening.player.pauseMarker.set(itemID: id, at: Date().addingTimeInterval(-7200))
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        let rewound = SmartRewind.resumePosition(from: paused, pausedFor: 7200, chapters: listening.player.chapters)
        XCTAssertEqual(listening.player.currentTime, rewound, accuracy: 2)
    }

    private func sentFromHere(_ place: Double, of id: String, stampedAgo age: Int64) throws {
        let length = try XCTUnwrap(listening.downloads.cachedItem(for: id)).duration
        listening.player.progressStore.save(itemId: id, duration: length, currentTime: place, isFinished: false, pendingSync: false,
                                            updatedAt: PlaybackProgressStore.nowMillis() - age)
    }

    /// The server slow to open the session: a skip and a pause before it
    /// had said where the book stands sent the place played from 0:00.
    /// The skip is the listener's, and counts from where the book stands,
    /// back past the 0:00 it was made at.
    func test_aSkipBeforeTheServerSaysWhereTheBookStandsIsMeasuredFromThere() async throws {
        let (id, place) = try await bookHeardElsewhere()
        LatePlayURLProtocol.delay = 0.5
        defer { LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        listening.player.skipBackward(seconds: 30)
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, place - 30, accuracy: 2)
        let onServer = try await serverPlace(id)
        XCTAssertEqual(onServer, place - 30, accuracy: 2)
    }

    /// Made again from where the book stands, a skip back past 0:00 went
    /// below it, and the chapter after that was the first.
    func test_movesMadeBeforeTheServerSaysWhereTheBookStandsStayWithinTheBook() async throws {
        let (id, _) = try await bookHeardElsewhere(at: { _ in 20 })
        LatePlayURLProtocol.delay = 0.5
        defer { LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        let second = try XCTUnwrap(listening.player.chapters.dropFirst().first)
        listening.player.skipBackward(seconds: 30)
        listening.player.nextChapter()
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, second.start, accuracy: 1)
    }

    /// Made again near the end, skips past it took the book to its end,
    /// and finished it.
    func test_movesMadeBeforeTheServerSaysWhereTheBookStandsDoNotFinishIt() async throws {
        let (id, place) = try await bookHeardElsewhere(at: { $0 - 60 })
        let length = try XCTUnwrap(listening.downloads.cachedItem(for: id)).duration
        LatePlayURLProtocol.delay = 0.5
        defer { LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        for _ in 0..<3 { listening.player.skipForward(seconds: 30) }
        listening.player.skipBackward(seconds: 10)
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, min(place + 90, length) - 10, accuracy: 2)
    }

    /// A report held up on its way: syncing waited for it.
    func test_aReportOnItsWayHoldsUpNothingElse() async throws {
        let id = try await downloadedBook()
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        LatePlayURLProtocol.paths = ["sync"]
        LatePlayURLProtocol.delay = 3
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        let answered = LatePlayURLProtocol.answered
        listening.pause()
        await listening.syncListening()
        XCTAssertEqual(LatePlayURLProtocol.answered, answered, "done before the report was answered")
        await listening.player.waitForPendingServerCalls()
    }

    /// The place reported on its own, no session open, and the report
    /// waiting on the server when the phone lends another account's
    /// session: the place is not then sent with the lent token.
    func test_aReportOnItsWayWhenAnotherAccountIsLentSendsNothingAsIt() async throws {
        let id = try await downloadedBook()
        reach.isOffline = true
        _ = await listening.play(bookID: id)
        reach.isOffline = false
        listening.player.journal?.append(itemID: id, position: 10, duration: 600, listened: 10, sessionID: nil, sessionOpen: false)
        LatePlayURLProtocol.paths = ["progress", id]
        LatePlayURLProtocol.delay = 1
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        listening.player.seek(to: 40)
        try await Task.sleep(for: .milliseconds(300))
        await auth.adoptLentSession(url: DemoMode.baseURLString, username: "reader", token: "lent")
        LatePlayURLProtocol.bodies[id] = nil
        try await Task.sleep(for: .seconds(3))
        XCTAssertNil(LatePlayURLProtocol.bodies[id])
    }

    /// Played again with the server slow to say where the book stands,
    /// paused, and played after half a day: the reopen saved the place
    /// heard meanwhile as the newest and sent it over another device's.
    func test_aStreamReopenedWhileThePlaceIsHeldGoesWhereAnotherDeviceTookIt() async throws {
        addTeardownBlock { DemoServer.reset() }
        let svc = LibraryService(client: auth.client)
        let item = try await svc.item(id: try await firstBookID(), expanded: true)
        listening.player.smartRewindEnabled = false
        await listening.player.load(item: item)
        listening.player.play()
        await listening.player.waitForPendingServerCalls()
        listening.player.pause()
        await listening.player.waitForPendingServerCalls()
        try await Task.sleep(for: .milliseconds(20))
        let moved = listening.player.currentTime + 60
        try await svc.updateProgress(itemId: item.id, update: MediaProgressUpdate(duration: item.duration, currentTime: moved, progress: moved / item.duration))
        LatePlayURLProtocol.paths = ["me"]
        LatePlayURLProtocol.delay = 2
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        listening.player.play()
        try await Task.sleep(for: .milliseconds(300))
        listening.player.pause()
        listening.player.sessionOpenedAt = Date().addingTimeInterval(-13 * 3600)
        listening.player.play()
        await eventually("it plays again") { listening.player.state == .playing }
        XCTAssertEqual(listening.player.currentTime, moved, accuracy: 2)
        await listening.player.waitForPendingServerCalls()
    }

    /// Another book chosen while one plays with its place held: what was
    /// heard of the first went into the journal as the second's.
    func test_listeningHeardWhileThePlaceIsHeldIsNotCountedForTheNextBook() async throws {
        addTeardownBlock { DemoServer.reset() }
        let svc = LibraryService(client: auth.client)
        let libraries = try await svc.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let books = try await svc.itemsPage(libraryId: library.id, limit: 5, page: 0).results
        XCTAssertGreaterThan(books.count, 1)
        let first = try await svc.item(id: books[0].id, expanded: true)
        let second = try await svc.item(id: books[1].id, expanded: true)
        listening.player.smartRewindEnabled = false
        await listening.player.load(item: first)
        listening.player.play()
        await listening.player.waitForPendingServerCalls()
        listening.player.pause()
        await listening.player.waitForPendingServerCalls()
        LatePlayURLProtocol.paths = ["me"]
        LatePlayURLProtocol.delay = 4
        listening.player.play()
        try await Task.sleep(for: .milliseconds(1500))
        LatePlayURLProtocol.paths = ["play"]
        LatePlayURLProtocol.delay = 0
        await listening.player.load(item: second)
        listening.player.saveNow()
        let counted = listening.player.journal?.unsynced(itemID: second.id).reduce(0) { $0 + $1.listened } ?? 0
        XCTAssertLessThan(counted, 0.5)
        await listening.player.waitForPendingServerCalls()
    }

    /// Made again from where the server says the book stands, Previous
    /// Chapter and a long skip reach the end, reached first under the
    /// hold from 0:00: the end was swallowed, and nothing was finished.
    func test_movesMadeAgainToTheEndFinishTheBook() async throws {
        let (id, _) = try await bookHeardElsewhere(at: { $0 - 2 })
        LatePlayURLProtocol.delay = 0.5
        defer { LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        listening.player.previousChapter()
        listening.player.skipForward(seconds: 300)
        await listening.player.waitForPendingServerCalls()
        let copy = try await LibraryService(client: auth.client).me().progressByItem[id]
        XCTAssertEqual(copy?.isFinished, true)
    }

    /// Settled within the last second of the book, the place was pulled
    /// back to a second short of the end.
    func test_aPlaceSettledNearTheEndIsTheServersOwn() async throws {
        let (id, place) = try await bookHeardElsewhere(at: { $0 - 0.5 })
        LatePlayURLProtocol.delay = 0.5
        defer { LatePlayURLProtocol.delay = 0 }
        await listening.player.load(item: try XCTUnwrap(listening.downloads.cachedItem(for: id)))
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.progressStore.record(for: id)?.currentTime ?? 0, place, accuracy: 0.05)
    }

    /// Opened again at the end it was finished at, a book was finished
    /// again once the server answered, spending an end-of-book timer.
    func test_aFinishedBookOpenedAgainIsNotFinishedAgain() async throws {
        let (id, end) = try await bookHeardElsewhere(at: { $0 })
        listening.player.progressStore.save(itemId: id, duration: end, currentTime: end, isFinished: true, pendingSync: false)
        listening.sleepTimer.startEndOfBook()
        await listening.player.load(item: try XCTUnwrap(listening.downloads.cachedItem(for: id)))
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.sleepTimer.mode, .endOfBook)
    }

    /// Reopened after half a day while the server was asked where a book
    /// played again stands: it went back to where it had been paused.
    func test_aStreamReopenedDuringACheckCarriesOnFromWhereTheListenerWas() async throws {
        addTeardownBlock { DemoServer.reset() }
        let item = try await LibraryService(client: auth.client).item(id: try await firstBookID(), expanded: true)
        listening.player.smartRewindEnabled = false
        await listening.player.load(item: item)
        listening.player.play()
        await listening.player.waitForPendingServerCalls()
        listening.player.pause()
        await listening.player.waitForPendingServerCalls()
        LatePlayURLProtocol.paths = ["me"]
        LatePlayURLProtocol.delay = 3
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        listening.player.play()
        try await Task.sleep(for: .seconds(1.5))
        listening.player.pause()
        let heard = listening.player.currentTime
        listening.player.sessionOpenedAt = Date().addingTimeInterval(-13 * 3600)
        listening.player.play()
        await eventually("it plays again") { listening.player.state == .playing }
        XCTAssertGreaterThanOrEqual(listening.player.currentTime, heard - 0.3)
        await listening.player.waitForPendingServerCalls()
    }

    /// Left (an account switch) while the server was asked where a book
    /// played again stands: what was heard meanwhile was never reported.
    func test_whatIsHeardDuringACheckGoesWithTheClose() async throws {
        let id = try await downloadedBook()
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        LatePlayURLProtocol.paths = ["me", "close"]
        LatePlayURLProtocol.delay = 2
        LatePlayURLProtocol.bodies = [:]
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        try await Task.sleep(for: .seconds(1.5))
        listening.player.saveNow()
        listening.player.teardown()
        await listening.player.waitForPendingServerCalls()
        let close = try XCTUnwrap(LatePlayURLProtocol.bodies["close"].flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertGreaterThan(close["timeListened"] as? Double ?? 0, 1)
    }

    /// Finished here and on the server, opened again at its end: once its
    /// session opened, its place was sent again.
    func test_aFinishedBookOpenedAgainAtItsEndSendsNothing() async throws {
        let id = try await downloadedBook()
        let item = try XCTUnwrap(listening.downloads.cachedItem(for: id))
        try await LibraryService(client: auth.client).updateProgress(
            itemId: id, update: MediaProgressUpdate(duration: item.duration, currentTime: item.duration, progress: 1, isFinished: true))
        listening.player.progressStore.save(itemId: id, duration: item.duration, currentTime: item.duration, isFinished: true, pendingSync: false)
        LatePlayURLProtocol.paths = ["play", "sync"]
        LatePlayURLProtocol.delay = 0.5
        LatePlayURLProtocol.bodies = [:]
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        await listening.player.load(item: item)
        await listening.player.waitForPendingServerCalls()
        XCTAssertNil(LatePlayURLProtocol.bodies["sync"])
    }

    /// The end reached playing while the server was asked where a book
    /// played again stands: finished, but what follows the end of a book
    /// (a finished download removed, the next book) never ran.
    func test_theEndReachedDuringACheckIsTheEndOfTheBook() async throws {
        let id = try await downloadedBook()
        let end = try XCTUnwrap(listening.downloads.cachedItem(for: id)).duration
        var finished = 0
        listening.player.onBookFinished = { _ in finished += 1 }
        listening.player.smartRewindEnabled = false
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        listening.player.seek(to: end - 12)
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        LatePlayURLProtocol.paths = ["me"]
        LatePlayURLProtocol.delay = 2
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        listening.player.play()
        listening.player.skipForward(seconds: 300)
        await eventually("the end of the book is reached") { finished > 0 }
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(finished, 1)
    }

    /// The watch signed out (the phone signed out, or lent another
    /// account) while a close made during a check waited on the server:
    /// the close went on, kept its place for no account and sent it with
    /// whatever token came next.
    func test_aCloseDuringACheckIsDroppedWhenTheWatchSignsOut() async throws {
        let id = try await downloadedBook()
        _ = await listening.play(bookID: id)
        await listening.player.waitForPendingServerCalls()
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        let service = LibraryService(client: auth.client)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let page = try await service.itemsPage(libraryId: library.id, limit: 5, page: 0)
        let other = try await service.item(id: page.results[1].id)
        LatePlayURLProtocol.paths = ["me"]
        LatePlayURLProtocol.delay = 3
        defer { LatePlayURLProtocol.paths = ["play"]; LatePlayURLProtocol.delay = 0 }
        listening.player.play()
        try await Task.sleep(for: .seconds(1))
        await listening.player.load(item: other)
        auth.signOut()
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.progressStore.record(for: id)?.pendingSync, false)
    }

    /// Previous and next chapter step from where the book stands, not
    /// from the 0:00 it was loaded at. The place is three quarters in so
    /// it falls well inside a chapter: on a chapter's first 3 s, previous
    /// chapter goes back a chapter rather than restarting this one.
    func test_aChapterStepBeforeTheServerSaysWhereTheBookStandsCountsFromThere() async throws {
        let (id, place) = try await bookHeardElsewhere(at: { ($0 * 0.75).rounded(.down) })
        LatePlayURLProtocol.delay = 0.5
        defer { LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        let chapters = listening.player.chapters
        let current = try XCTUnwrap(chapters.last { $0.start <= place })
        listening.player.previousChapter()
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, current.start, accuracy: 1)
    }

    /// The server says it has no such book (removed, or no longer this
    /// listener's): nothing of it was saved, however long it played.
    func test_aBookTheServerRefusesIsSavedAsAnyBookPlayedOffline() async throws {
        let id = try await downloadedBook()
        LatePlayURLProtocol.refusal = 404
        defer { LatePlayURLProtocol.refusal = nil }
        _ = await listening.play(bookID: id)
        try await Task.sleep(for: .seconds(1))
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        XCTAssertGreaterThan(listening.player.progressStore.record(for: id)?.currentTime ?? 0, 0.5)
    }

    /// The session never opens (the answer comes after the time-out), on
    /// a book with no place here: what played was counted from 0:00 and
    /// went to the server over the place it had.
    func test_aPlaceCountedFromNothingIsNotSentWhenTheServerCannotSayWhereTheBookStands() async throws {
        let (id, place) = try await bookHeardElsewhere()
        LatePlayURLProtocol.delay = 15
        defer { LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        try await Task.sleep(for: .seconds(2))
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        await listening.syncListening()
        let onServer = try await serverPlace(id)
        XCTAssertEqual(onServer, place, accuracy: 1)
    }

    /// A place chosen then (a chapter, a bookmark) is where the listener
    /// wants to be.
    func test_aPlaceChosenBeforeTheServerSaysWhereTheBookStandsStands() async throws {
        let (id, place) = try await bookHeardElsewhere()
        LatePlayURLProtocol.delay = 0.5
        defer { LatePlayURLProtocol.delay = 0 }
        _ = await listening.play(bookID: id)
        listening.player.seek(to: place + 60, cause: .chapter)
        listening.pause()
        await listening.player.waitForPendingServerCalls()
        XCTAssertEqual(listening.player.currentTime, place + 60, accuracy: 1)
        let onServer = try await serverPlace(id)
        XCTAssertEqual(onServer, place + 60, accuracy: 1)
    }

    func test_removingADownloadStopsItAndTakesTheFilesAway() async throws {
        let id = try await downloadedBook()
        _ = await listening.play(bookID: id)

        listening.removeDownload(bookID: id)
        XCTAssertEqual(listening.state(of: id), .notDownloaded)
        XCTAssertFalse(listening.player.isPlaying)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: listening.downloads.directory.path)) ?? []
        XCTAssertFalse(files.contains { $0.hasSuffix(".mp3") || $0.hasSuffix(".m4a") || $0.hasSuffix(".m4b") }, "no audio left: \(files)")
    }

    func test_aBookTheServerDoesNotHaveReportsWhy() async {
        await listening.download(bookID: "no-such-book")
        XCTAssertNotNil(listening.lastError)
        XCTAssertEqual(listening.state(of: "no-such-book"), .notDownloaded)
        XCTAssertTrue(logContains("Download could not start"))
    }

    func test_downloadingTwiceDoesNotStartASecondTransfer() async throws {
        let id = try await firstBookID()
        await listening.download(bookID: id)
        await listening.download(bookID: id)
        await eventually("the book downloads") { listening.state(of: id) == .downloaded }
        XCTAssertEqual(listening.log.entries.filter { $0.text.contains("Download started") }.count, 1)
    }
}

@MainActor
final class DeviceLogTests: XCTestCase {
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("device-log-\(UUID().uuidString).txt")
    }

    func test_linesSurviveARelaunchInOrderWithTheirTimes() {
        let file = tempFile()
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let log = DeviceLog(file: file, now: { clock })
        log.record("first")
        clock = clock.addingTimeInterval(60)
        log.record("second line\nwith a break")

        let reopened = DeviceLog(file: file)
        XCTAssertEqual(reopened.entries.map(\.text), ["first", "second line with a break"])
        XCTAssertEqual(reopened.entries.last?.date, Date(timeIntervalSince1970: 1_000_060))
    }

    func test_addressesAndTokensNeverReachTheLog() {
        let log = DeviceLog()
        var forwarded: [String] = []
        log.onLine = { forwarded.append($0) }
        log.record("Reached http://192.168.1.20:13378/status with Bearer abc.def.ghi for me@example.com")
        let text = log.entries[0].text
        XCTAssertFalse(text.contains("192.168.1.20"))
        XCTAssertFalse(text.contains("abc.def.ghi"))
        XCTAssertFalse(text.contains("me@example.com"))
        XCTAssertEqual(forwarded, [text], "what is forwarded is the redacted line")
    }

    func test_onlyTheNewestLinesAreKept() {
        let file = tempFile()
        let log = DeviceLog(file: file, capacity: 3)
        (1...5).forEach { log.record("line \($0)") }
        XCTAssertEqual(log.entries.map(\.text), ["line 3", "line 4", "line 5"])
        XCTAssertEqual(DeviceLog(file: file, capacity: 3).entries.map(\.text), ["line 3", "line 4", "line 5"])
        (6...10).forEach { log.record("line \($0)") }
        let diskLines = (try? String(contentsOf: file, encoding: .utf8).split(separator: "\n").count) ?? 0
        XCTAssertLessThanOrEqual(diskLines, 6, "disk log compacts once lines exceed capacity * 2")
        XCTAssertEqual(DeviceLog(file: file, capacity: 3).entries.map(\.text), ["line 8", "line 9", "line 10"])
        log.clear()
        XCTAssertTrue(log.entries.isEmpty)
        XCTAssertTrue(DeviceLog(file: file).entries.isEmpty)
    }
}

/// The same against a real server: the watch's session downloads a book,
/// plays it from its files, and its listening reaches the server. Gated
/// like the other live suites.
@MainActor
final class LiveWatchListeningTests: XCTestCase {
    /// Listening heard on the watch as one user and not yet sent, then
    /// the phone moves to another user and the watch follows: none of it
    /// goes into the other user's account, and all of it reaches the
    /// first user's when the watch is back on it.
    func test_listeningHeardAsOneAccountIsNeverSentAsAnother() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"], let user = env["SPOKENSHELF_LIVE_USER"], let pass = env["SPOKENSHELF_LIVE_PASS"],
              let reader = env["SPOKENSHELF_LIVE_USER2"], let readerPass = env["SPOKENSHELF_LIVE_PASS2"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_URL/USER/PASS/USER2/PASS2 to run live server tests")
        }
        let keychains = (0..<2).map { _ in Keychain(service: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)") }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-live-\(UUID().uuidString)")
        defer {
            for keychain in keychains {
                for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                            Keychain.Key.username, Keychain.Key.password] { keychain.delete(key) }
            }
            try? FileManager.default.removeItem(at: tempDir)
        }
        let auth = AuthStore(keychain: keychains[0], serverStore: ServerConfigStore(keychain: keychains[0]))
        let readerAuth = AuthStore(keychain: keychains[1], serverStore: ServerConfigStore(keychain: keychains[1]))
        await auth.signIn(url: url, username: user, password: pass)
        await readerAuth.signIn(url: url, username: reader, password: readerPass)
        guard case .signedIn = auth.state, case .signedIn = readerAuth.state else { throw XCTSkip("Could not sign in") }
        let root = LibraryService(client: auth.client)
        let readers = LibraryService(client: readerAuth.client)
        let touched = Set(try await root.allProgress().map(\.libraryItemId)).union(try await readers.allProgress().map(\.libraryItemId))
        var candidate: ShelfCore.LibraryItem?
        for library in try await root.libraries() where !library.isPodcast {
            let page = try await root.itemsPage(libraryId: library.id, limit: 200, page: 0)
            if let book = page.results.first(where: { !touched.contains($0.id) && $0.duration > 100 }) { candidate = book; break }
        }
        let book = try XCTUnwrap(candidate, "a book neither user has started")

        let listening = WatchListening(auth: auth, directory: tempDir, deviceID: "live-test-watch",
                                       sessionIdentifier: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)")
        defer { listening.player.teardown() }
        // Heard as root with the server out of reach.
        listening.player.progressStore.save(itemId: book.id, duration: book.duration, currentTime: 77, isFinished: false, pendingSync: true)
        listening.player.journal?.append(itemID: book.id, position: 77, duration: book.duration, listened: 60, sessionID: nil, sessionOpen: false)

        await auth.signIn(url: url, username: reader, password: readerPass)
        await listening.syncListening()
        let readersCopy = try await readers.me().progressByItem[book.id]

        await auth.signIn(url: url, username: user, password: pass)
        await listening.syncListening()
        let rootsCopy = try await root.me().progressByItem[book.id]

        // Put both accounts back as they were.
        if let copy = readersCopy { try? await readerAuth.client.delete("/api/me/progress/\(copy.id)") }
        if let copy = rootsCopy { try? await auth.client.delete("/api/me/progress/\(copy.id)") }
        struct Sessions: Decodable {
            struct Session: Decodable { let id: String; let libraryItemId: String? }
            let sessions: [Session]
        }
        for client in [auth.client, readerAuth.client] {
            if let made: Sessions = try? await client.get("/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "50")]) {
                for session in made.sessions where session.libraryItemId == book.id { try? await client.delete("/api/sessions/\(session.id)") }
            }
        }
        auth.signOut()
        readerAuth.signOut()

        XCTAssertNil(readersCopy, "root's listening went into reader's account")
        XCTAssertEqual(rootsCopy?.currentTime ?? 0, 77, accuracy: 1, "root's listening reaches root")
    }

    func test_aBookDownloadsPlaysAndItsListeningReachesTheServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"], let user = env["SPOKENSHELF_LIVE_USER"], let pass = env["SPOKENSHELF_LIVE_PASS"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_URL/USER/PASS to run live server tests")
        }
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-live-\(UUID().uuidString)")
        defer {
            for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                        Keychain.Key.username, Keychain.Key.password] { keychain.delete(key) }
            try? FileManager.default.removeItem(at: tempDir)
        }
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain))
        await auth.signIn(url: url, username: user, password: pass)
        guard case .signedIn = auth.state else { throw XCTSkip("Could not sign in: \(auth.lastError ?? "unknown")") }
        let service = LibraryService(client: auth.client)

        // The smallest book nobody has started, so the progress this
        // creates can be removed again.
        let touched = Set(try await service.allProgress().map(\.libraryItemId))
        var candidate: ShelfCore.LibraryItem?
        for library in try await service.libraries() where !library.isPodcast {
            let page = try await service.itemsPage(libraryId: library.id, limit: 200, page: 0, sort: "size", desc: false)
            if let book = page.results.first(where: { !touched.contains($0.id) && $0.duration > 60 }) { candidate = book; break }
        }
        guard let book = candidate else { throw XCTSkip("No untouched book to listen to") }

        let listening = WatchListening(auth: auth, directory: tempDir, deviceID: "live-test-watch",
                                       sessionIdentifier: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)")
        defer { listening.player.teardown() }

        await listening.download(bookID: book.id)
        XCTAssertNil(listening.lastError)
        let downloadDeadline = Date().addingTimeInterval(120)
        while listening.state(of: book.id) != .downloaded, Date() < downloadDeadline { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertEqual(listening.state(of: book.id), .downloaded)
        listening.downloadsChanged()
        XCTAssertTrue(listening.log.entries.contains { $0.text.contains("B/s") }, "the finish is logged with its speed")

        let started = await listening.play(bookID: book.id)
        XCTAssertTrue(started)
        XCTAssertFalse(listening.player.isStreaming)
        XCTAssertGreaterThan(listening.player.duration, 0)
        let playDeadline = Date().addingTimeInterval(30)
        while listening.player.currentTime < 4, Date() < playDeadline { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertGreaterThanOrEqual(listening.player.currentTime, 4, "audio advanced from the downloaded files")
        listening.pause()
        listening.player.saveNow()
        await listening.player.waitForPendingServerCalls()
        await listening.syncListening()

        // The sync that carries the position may still be on its way.
        var progress: MediaProgress?
        let syncDeadline = Date().addingTimeInterval(15)
        while Date() < syncDeadline {
            progress = try await service.me().progressByItem[book.id]
            if (progress?.currentTime ?? 0) >= 3 { break }
            try await Task.sleep(for: .milliseconds(300))
        }
        XCTAssertGreaterThanOrEqual(progress?.currentTime ?? 0, 3, "the server has the position reached on the watch, before the session is closed")

        // Put the account back as it was. The player first: closing its
        // session sends the place once more, and arriving after the
        // progress had been removed that made it again, so every run
        // left a record and its sessions behind, and later runs found
        // no untouched book and were skipped.
        listening.player.teardown()
        await listening.player.waitForPendingServerCalls()
        listening.removeDownload(bookID: book.id)
        if let left = try? await service.me().progressByItem[book.id] { try? await auth.client.delete("/api/me/progress/\(left.id)") }
        struct Sessions: Decodable {
            struct Session: Decodable { let id: String; let libraryItemId: String? }
            let sessions: [Session]
        }
        if let made: Sessions = try? await auth.client.get("/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "50")]) {
            for session in made.sessions where session.libraryItemId == book.id { try? await auth.client.delete("/api/sessions/\(session.id)") }
        }
        let after = try await service.me().progressByItem[book.id]
        XCTAssertNil(after, "nothing of this run is left on the server")
        auth.signOut()
    }
}
