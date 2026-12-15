import AppIntents
import os
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The app's rules, run against the in-process demo server: no network.
@MainActor
final class AppModelTests: XCTestCase {
    private var model: AppModel!

    override func setUp() async throws {
        model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        XCTAssertFalse(model.cache.books.isEmpty, "demo library synced")
    }

    override func tearDown() async throws {
        model.player.teardown()
        model.queue.removeAll()
        model = nil
    }

    private func seriesWithThreeBooks() throws -> SeriesEntry {
        try XCTUnwrap(model.cache.series.first { $0.books.count >= 3 })
    }

    func test_upNextTakesPriorityOverSeriesContinuation() throws {
        let series = try seriesWithThreeBooks()
        let first = try XCTUnwrap(model.cache.book(id: series.books[0].bookID))
        let other = try XCTUnwrap(model.cache.books.first { !series.books.map(\.bookID).contains($0.id) })
        model.settings.continueToNextInSeries = true
        XCTAssertEqual(model.nextBook(after: first)?.id, series.books[1].bookID, "series continuation")
        model.queue.append(other.id)
        XCTAssertEqual(model.nextBook(after: first)?.id, other.id, "Up Next first")
        model.queue.removeAll()
        model.settings.continueToNextInSeries = false
        XCTAssertNil(model.nextBook(after: first), "continuation off and nothing queued")
    }

    func test_nextInSeriesSkipsFinishedBooksAndUsesSequenceOrder() throws {
        let series = try seriesWithThreeBooks()
        let first = try XCTUnwrap(model.cache.book(id: series.books[0].bookID))
        let second = try XCTUnwrap(model.cache.book(id: series.books[1].bookID))
        model.markFinished(second, true)
        XCTAssertEqual(model.cache.nextInSeries(after: first.id)?.id, series.books[2].bookID)
        model.markFinished(second, false)
    }

    func test_homeSectionsFromTheDemoLibrary() throws {
        let sections = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        XCTAssertFalse(sections.continueListening.isEmpty, "the demo has books in progress")
        XCTAssertFalse(sections.continueSeries.isEmpty, "a series with a finished book suggests its next")
        XCTAssertTrue(sections.downloaded.isEmpty)
        let shown = sections.continueListening.map(\.id) + sections.continueSeries.map(\.id)
        XCTAssertTrue(Set(sections.recentlyAdded.map(\.id)).isDisjoint(with: shown), "no book twice")
    }

    func test_theLoadedBookIsAnOrdinaryContinueItemInOrderOfLastPlayed() throws {
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let lastPlayed = idle.continueListening.map { model.cache.progress(for: $0.id)?.lastUpdate ?? 0 }
        XCTAssertEqual(lastPlayed, lastPlayed.sorted(by: >), "most recently played first")
        // A book with no progress, and one already in Continue but not first.
        let unstarted = try XCTUnwrap(idle.recentlyAdded.first)
        let later = try XCTUnwrap(idle.continueListening.last)

        let fresh = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: unstarted.id)
        XCTAssertEqual(fresh.continueListening.first?.id, unstarted.id, "loaded with no progress yet: listed, and first")
        XCTAssertEqual(fresh.continueListening.count, idle.continueListening.count + 1)
        XCTAssertFalse(fresh.recentlyAdded.contains { $0.id == unstarted.id }, "no book twice")

        let moved = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: later.id)
        XCTAssertEqual(moved.continueListening.map(\.id), idle.continueListening.map(\.id), "loading a book does not reorder Continue")

        model.removeFromContinue(later)
        let removed = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: later.id)
        XCTAssertFalse(removed.continueListening.contains { $0.id == later.id }, "Remove from Continue wins over being loaded")
    }

    /// Reported from use: a book marked as played stayed under Continue,
    /// because it was the one in the mini player, and the loaded book
    /// was listed there whatever its state.
    func test_aBookMarkedAsPlayedLeavesContinueEvenWhileItIsTheLoadedBook() throws {
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let playing = try XCTUnwrap(idle.continueListening.first)
        model.markFinished(playing, true)
        let after = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: playing.id)
        XCTAssertFalse(after.continueListening.contains { $0.id == playing.id }, "played is not to be continued")
        // Marked unplayed again, it is the loaded book with no progress: back, and first.
        model.markFinished(playing, false)
        let again = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: playing.id)
        XCTAssertEqual(again.continueListening.first?.id, playing.id)
    }

    /// What the player does about every seven seconds while a book plays.
    private func savePlace(of book: ShelfCore.LibraryItem, at seconds: Double, updatedAt: Int64 = PlaybackProgressStore.nowMillis()) {
        model.player.progressStore.save(itemId: book.id, duration: book.duration, currentTime: seconds, isFinished: false, pendingSync: true,
                                        updatedAt: updatedAt)
        model.cache.refreshLocalProgress()
    }

    /// The same array, not an equal one built again.
    private func isSame(_ a: [ShelfCore.LibraryItem], _ b: [ShelfCore.LibraryItem]) -> Bool {
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { $0.baseAddress == a.baseAddress } }
    }

    func test_aPositionSavedDoesNotBuildHomeAgain() throws {
        let book = try XCTUnwrap(model.homeSections().continueListening.first)
        // The first save makes it the book played last.
        savePlace(of: book, at: 60)
        let before = model.homeSections()
        savePlace(of: book, at: 67)
        XCTAssertEqual(model.cache.progress(for: book.id)?.currentTime, 67)
        XCTAssertTrue(isSame(model.homeSections().continueListening, before.continueListening), "not built again")

        model.markFinished(book, true)
        XCTAssertFalse(model.homeSections().continueListening.contains { $0.id == book.id }, "a book finished leaves Continue")
    }

    func test_aPositionSavedDoesNotSortTheLibraryAgain() throws {
        var options = LibraryOptions()
        options.sort = .recentlyListened
        options.filter = .inProgress
        let book = try XCTUnwrap(model.homeSections().continueListening.first)
        savePlace(of: book, at: 60)
        let before = model.libraryBooks(options)
        savePlace(of: book, at: 67)
        XCTAssertTrue(isSame(model.libraryBooks(options), before), "not sorted again")

        model.markFinished(book, true)
        XCTAssertFalse(model.libraryBooks(options).contains { $0.id == book.id }, "a book finished leaves In Progress")
    }

    /// Two books saved at the same moment are in title order; the one
    /// played after comes first, whichever of them it is.
    func test_aBookPlayedAfterOneSavedAtTheSameMomentComesFirst() throws {
        var options = LibraryOptions()
        options.sort = .recentlyListened
        let byTitle = LibraryQuery.sorted(model.cache.books, by: .title, progress: [:])
        let (first, second) = try XCTUnwrap(zip(byTitle, byTitle.dropFirst()).first { $0.id > $1.id })
        let moment = PlaybackProgressStore.nowMillis() + 60_000
        savePlace(of: first, at: 10, updatedAt: moment)
        savePlace(of: second, at: 10, updatedAt: moment)
        XCTAssertEqual(model.libraryBooks(options).prefix(2).map(\.id), [first.id, second.id])
        savePlace(of: second, at: 17, updatedAt: moment + 1000)
        XCTAssertEqual(model.libraryBooks(options).prefix(2).map(\.id), [second.id, first.id])
    }

    /// The same with the book really in the player and playing, which
    /// is how it is marked from the mini player's book: the player
    /// stops, and its next saves do not write the old place back as
    /// unfinished. That is what undid the mark, a moment after it.
    func test_markingThePlayingBookAsPlayedStopsItAndItStaysPlayed() async throws {
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let book = try XCTUnwrap(idle.continueListening.first)
        model.play(book)
        let loaded = NSPredicate { [model] _, _ in model!.player.loadedItem?.id == book.id && model!.player.duration > 0 }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: loaded, object: nil)], timeout: 10)

        model.markFinished(book, true)
        XCTAssertFalse(model.player.isPlaying, "played means it stops")
        // What the player does on a pause and every few seconds.
        model.player.saveNow()
        model.cache.refreshLocalProgress()
        XCTAssertEqual(model.cache.progress(for: book.id)?.isFinished, true, "still played after the player saves its place")
        let after = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: model.player.loadedItem?.id)
        XCTAssertFalse(after.continueListening.contains { $0.id == book.id })

        // Marked unplayed straight after: back at the start, and the
        // player's saves say unfinished, not finished at nought.
        model.markFinished(book, false)
        model.player.saveNow()
        model.cache.refreshLocalProgress()
        XCTAssertEqual(model.cache.progress(for: book.id)?.isFinished, false)
        model.markFinished(book, true)
        model.player.saveNow()

        // Played again by the listener, it is a book in progress again.
        model.player.play()
        model.player.saveNow()
        XCTAssertEqual(model.player.progressStore.pendingRecords.first { $0.itemId == book.id }?.isFinished, false,
                       "the player's own record says unfinished once more")
    }

    /// The server keeps a part-played book's fraction when the book is
    /// put back to its start; the book showed a third heard, at 0:00,
    /// and stayed in Continue.
    func test_aPartPlayedBookMarkedUnplayedShowsNothingHeardAndLeavesContinue() async throws {
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let book = try XCTUnwrap(idle.continueListening.first)
        XCTAssertGreaterThan(model.cache.progress(for: book.id)?.effectiveProgress ?? 0, 0)

        model.markFinished(book, false)
        await model.syncNow()
        let onServer = try await model.service.me().progressByItem[book.id]
        XCTAssertGreaterThan(onServer?.progress ?? 0, 0, "the case being tested: the server still has the old fraction")
        XCTAssertEqual(onServer?.currentTime, 0)
        XCTAssertEqual(model.cache.progress(for: book.id)?.effectiveProgress, 0)
        let after = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        XCTAssertFalse(after.continueListening.contains { $0.id == book.id })
    }

    func test_theFractionHeardComesFromThePlaceWhereTheLengthIsKnown() {
        func progress(time: Double, duration: Double, stored: Double, finished: Bool = false) -> Double {
            MediaProgress(id: "p", libraryItemId: "b", episodeId: nil, duration: duration, progress: stored, currentTime: time, isFinished: finished,
                          hideFromContinueListening: nil, lastUpdate: 1, startedAt: nil, finishedAt: nil).effectiveProgress
        }
        XCTAssertEqual(progress(time: 0, duration: 600, stored: 0.338), 0, "put back to its start")
        XCTAssertEqual(progress(time: 150, duration: 600, stored: 0), 0.25)
        XCTAssertEqual(progress(time: 150, duration: 0, stored: 0.4), 0.4, "with no length, the server's word")
        XCTAssertEqual(progress(time: 150, duration: 600, stored: 0.1, finished: true), 1)
    }

    /// The lock screen counts on from what it is given. Given the place
    /// again at every tick, twice a second, it learned nothing.
    func test_theLockScreenIsToldThePlaceWhenItChangesNotAtEveryTick() async throws {
        @MainActor final class Counting: NowPlayingPublishing {
            var elapsed = 0
            func bind(to player: PlayerEngine) {}
            func apply(_ policy: RemoteControlPolicy) {}
            func refreshMetadata() {}
            func refreshElapsed() { elapsed += 1 }
            func clear() {}
        }
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let book = try XCTUnwrap(idle.continueListening.first)
        model.play(book)
        for _ in 0..<100 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        let counting = Counting()
        model.player.attach(nowPlaying: counting)

        let from = model.player.currentTime
        try await Task.sleep(for: .seconds(4))
        XCTAssertGreaterThan(model.player.currentTime, from + 2, "the book played on, at about eight ticks")
        XCTAssertLessThanOrEqual(counting.elapsed, 2, "told once, and counting on by itself since")

        // A jump is news.
        let before = counting.elapsed
        model.player.seek(to: max(0, model.player.currentTime - 60))
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertGreaterThan(counting.elapsed, before)
        model.player.pause()
    }

    /// Marked played, moved about in, then played: it plays from where
    /// the listener left the player, not from the end of the book.
    func test_playAfterMarkingPlayedAndMovingAboutStartsWhereThePlayerStands() async throws {
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let book = try XCTUnwrap(idle.continueListening.first)
        model.play(book)
        for _ in 0..<100 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(model.player.isPlaying)
        let length = model.player.duration

        model.markFinished(book, true)
        model.player.seek(to: 30)
        try await Task.sleep(for: .milliseconds(400))
        model.player.skipForward()
        try await Task.sleep(for: .milliseconds(400))
        model.player.setRate(1.5)
        try await Task.sleep(for: .milliseconds(400))
        model.player.seek(to: 40)
        await model.player.waitForPendingServerCalls()
        await model.syncNow()
        await model.willEnterForeground()
        let stood = model.player.currentTime
        XCTAssertLessThan(stood, length - 5, "still where the listener put it, while it is marked played")

        model.player.play()
        for _ in 0..<50 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(model.player.currentTime, stood, accuracy: 5, "plays on from there")
        model.player.pause()
        await model.player.waitForPendingServerCalls()
        await model.syncNow()
        model.cache.refreshLocalProgress()
        XCTAssertEqual(model.cache.progress(for: book.id)?.isFinished, false)
        XCTAssertEqual(model.cache.progress(for: book.id)?.currentTime ?? 0, stood, accuracy: 6, "and Continue shows it there")
        XCTAssertEqual(model.player.currentTime, stood, accuracy: 6, "nor does a sync afterwards move it")
    }

    /// Storage's Delete: the chosen downloads go in one call, files and
    /// all, except the one playing from its files, which a single delete
    /// would also refuse.
    func test_deletingSeveralDownloadsFreesTheirSpaceAndSparesTheOnePlaying() async throws {
        let books = Array(model.cache.books.filter { model.downloads.record(for: $0.id) == nil }.prefix(3))
        XCTAssertEqual(books.count, 3)
        for book in books { model.download(book) }
        for _ in 0..<200 where !books.allSatisfy({ model.downloads.isComplete($0.id) }) { try await Task.sleep(for: .milliseconds(100)) }
        let playing = books[0], others = books.dropFirst()
        model.play(playing)
        for _ in 0..<100 where !(model.player.isPlaying && !model.player.isStreaming) { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(model.player.isPlaying && !model.player.isStreaming, "playing from its files")
        defer { model.player.pause(); model.removeDownload(playing) }

        let before = model.downloads.storageSummary()
        let freed = before.books.filter { others.map(\.id).contains($0.id) }.reduce(0) { $0 + $1.bytes }
        XCTAssertGreaterThan(freed, 0)

        model.removeDownloads(Set(books.map(\.id)))

        let after = model.downloads.storageSummary()
        XCTAssertEqual(Set(after.books.map(\.id)).intersection(books.map(\.id)), [playing.id], "the playing book stays, the rest go")
        XCTAssertEqual(after.totalBytes, before.totalBytes - freed, accuracy: 64 * 1024, "the total drops by what they took")
        XCTAssertEqual(model.toast, "Pause the book before removing its download")
    }

    private func playTheFirstBookInContinue() async throws -> ShelfCore.LibraryItem {
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let book = try XCTUnwrap(idle.continueListening.first)
        model.play(book)
        for _ in 0..<100 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(model.player.isPlaying)
        return book
    }

    private func finishedOnTheServer(_ book: ShelfCore.LibraryItem, at lastUpdate: Int64) -> MediaProgress {
        MediaProgress(id: "p", libraryItemId: book.id, episodeId: nil, duration: model.player.duration, progress: 1,
                      currentTime: model.player.duration, isFinished: true, hideFromContinueListening: nil,
                      lastUpdate: lastUpdate, startedAt: nil, finishedAt: lastUpdate)
    }

    /// The mark comes back from the server as "finished, at the end",
    /// later by the server's clock than what is saved here. The player
    /// was being dragged to the end by it.
    func test_theMarkComingBackFromTheServerDoesNotMoveThePlayerToTheEnd() async throws {
        let book = try await playTheFirstBookInContinue()
        model.markFinished(book, true)
        model.player.seek(to: 30)
        await model.player.waitForPendingServerCalls()
        let later = PlaybackProgressStore.nowMillis() + 60_000
        model.player.adopt(serverProgress: finishedOnTheServer(book, at: later))
        XCTAssertEqual(model.player.currentTime, 30, accuracy: 1)

        // And found newer than a save still waiting to be sent.
        model.player.progressStore.save(itemId: book.id, duration: model.player.duration, currentTime: model.player.duration,
                                        isFinished: true, pendingSync: true, updatedAt: 1000)
        await model.player.syncPendingProgress()
        XCTAssertEqual(model.player.currentTime, 30, accuracy: 1)
        XCTAssertEqual(model.player.progressStore.record(for: book.id)?.isFinished, true)
    }

    /// Finished on another device while it stands paused here: it stays
    /// where it stands, and what the player saves no longer says
    /// unfinished, which undid the other device's mark.
    func test_aBookFinishedElsewhereStaysWhereItStandsAndStaysFinished() async throws {
        let book = try await playTheFirstBookInContinue()
        model.player.pause()
        await model.player.waitForPendingServerCalls()
        let stood = model.player.currentTime
        model.player.adopt(serverProgress: finishedOnTheServer(book, at: PlaybackProgressStore.nowMillis() + 60_000))
        XCTAssertEqual(model.player.currentTime, stood, accuracy: 0.5)
        // What the app does on its way to the background.
        model.player.saveNow()
        XCTAssertEqual(model.player.progressStore.record(for: book.id)?.isFinished, true)
        // Played again, it is in progress again from there.
        model.player.play()
        model.player.pause()
        await model.player.waitForPendingServerCalls()
        XCTAssertEqual(model.player.progressStore.record(for: book.id)?.isFinished, false)
        XCTAssertEqual(model.player.currentTime, stood, accuracy: 2)
    }

    /// Finished elsewhere while it stands paused here, then taken up
    /// again elsewhere: this device follows, and following is not saved
    /// as "finished, at the end", which undid the other device.
    func test_aBookTakenUpAgainElsewhereAfterBeingFinishedIsFollowedAndStaysInProgress() async throws {
        let book = try await playTheFirstBookInContinue()
        model.player.pause()
        await model.player.waitForPendingServerCalls()
        let later = PlaybackProgressStore.nowMillis() + 60_000
        model.player.adopt(serverProgress: finishedOnTheServer(book, at: later))

        let target = min(120, model.player.duration - 30)
        model.player.adopt(serverProgress: MediaProgress(
            id: "p", libraryItemId: book.id, episodeId: nil, duration: model.player.duration, progress: target / model.player.duration,
            currentTime: target, isFinished: false, hideFromContinueListening: nil, lastUpdate: later + 60_000, startedAt: nil, finishedAt: nil))
        XCTAssertEqual(model.player.currentTime, target, accuracy: 0.5)
        await model.player.waitForPendingServerCalls()
        model.player.saveNow()
        let record = try XCTUnwrap(model.player.progressStore.record(for: book.id))
        XCTAssertFalse(record.isFinished)
        XCTAssertEqual(record.currentTime, target, accuracy: 0.5)
    }

    /// Marked played here, then taken up on another device: the same.
    func test_aBookMarkedPlayedHereAndTakenUpElsewhereIsFollowedAndStaysInProgress() async throws {
        let book = try await playTheFirstBookInContinue()
        model.markFinished(book, true)
        await model.player.waitForPendingServerCalls()
        let target = min(120, model.player.duration - 30)
        model.player.adopt(serverProgress: MediaProgress(
            id: "p", libraryItemId: book.id, episodeId: nil, duration: model.player.duration, progress: target / model.player.duration,
            currentTime: target, isFinished: false, hideFromContinueListening: nil, lastUpdate: PlaybackProgressStore.nowMillis() + 60_000,
            startedAt: nil, finishedAt: nil))
        XCTAssertEqual(model.player.currentTime, target, accuracy: 0.5)
        await model.player.waitForPendingServerCalls()
        XCTAssertEqual(model.player.progressStore.record(for: book.id)?.isFinished, false)
    }

    /// Marked played with the server out of reach, then listened to on:
    /// back in reach, the mark went up first, was stamped later than
    /// the listening, and the listening gave way to it.
    func test_aMarkMadeOfflineIsTakenBackWhenTheBookIsPlayedOn() async throws {
        let book = try await playTheFirstBookInContinue()
        await model.player.waitForPendingServerCalls()
        model.cache.noteConnectivity(online: false)
        model.markFinished(book, true)
        XCTAssertEqual(model.outbox.waiting.map(\.itemID), [book.id], "the mark waits for the server")

        model.player.seek(to: 45)
        model.player.play()
        XCTAssertTrue(model.outbox.waiting.isEmpty, "played on: the mark is taken back")
        let saved = try XCTUnwrap(model.player.progressStore.record(for: book.id))
        XCTAssertFalse(saved.isFinished)
        XCTAssertTrue(saved.pendingSync, "and the place is what is owed to the server")
        model.player.pause()

        model.cache.noteConnectivity(online: true)
        await model.player.waitForPendingServerCalls()
        await model.syncNow()
        let onServer = try await model.service.me().progressByItem[book.id]
        XCTAssertEqual(onServer?.isFinished, false)
        XCTAssertEqual(onServer?.currentTime ?? 0, 45, accuracy: 3)
        XCTAssertEqual(model.player.currentTime, 45, accuracy: 3)
    }

    /// Left paused here and listened to on another device since: it
    /// played on from the old place and put the server back, unless the
    /// server had told of the move while the app was open.
    func test_aPausedBookGoesWhereAnotherDeviceTookItAtTheNextSync() async throws {
        let book = try await playTheFirstBookInContinue()
        model.player.pause()
        await model.player.waitForPendingServerCalls()
        let target = min(model.player.currentTime + 90, model.player.duration - 5)
        try await Task.sleep(for: .milliseconds(20))
        try await model.service.updateProgress(
            itemId: book.id, update: MediaProgressUpdate(duration: model.player.duration, currentTime: target, progress: target / model.player.duration))
        await model.syncNow()
        XCTAssertEqual(model.player.currentTime, target, accuracy: 0.5)
    }

    func test_aPlaceInAnUnfinishedBookIsSentWithoutSayingNotFinished() {
        func update(at time: Double, finished: Bool) -> MediaProgressUpdate {
            PlaybackProgressRecord(itemId: "b", duration: 600, currentTime: time, progress: time / 600, isFinished: finished, updatedAt: 1, pendingSync: true).update
        }
        XCTAssertNil(update(at: 45, finished: false).isFinished, "said outright, the server starts a finished book over at nought")
        XCTAssertEqual(update(at: 0, finished: false).isFinished, false, "a book at its start says so")
        XCTAssertEqual(update(at: 600, finished: true).isFinished, true)
    }

    /// Leaving the app with a book standing paused saved its place
    /// again each time: a newer stamp on an old place, and a request
    /// to the server at the next sync.
    func test_savingAPlaceThatHasNotChangedSavesNothing() async throws {
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let book = try XCTUnwrap(idle.continueListening.first)
        await model.player.load(item: book)
        model.player.seek(to: 50)
        await model.player.waitForPendingServerCalls()
        let saved = try XCTUnwrap(model.player.progressStore.record(for: book.id))
        XCTAssertFalse(saved.pendingSync, "sent")

        try await Task.sleep(for: .milliseconds(20))
        model.player.saveNow()
        model.didEnterBackground()
        let after = try XCTUnwrap(model.player.progressStore.record(for: book.id))
        XCTAssertEqual(after.updatedAt, saved.updatedAt)
        XCTAssertFalse(after.pendingSync, "nothing is owed to the server")

        // Moved, it is saved.
        model.player.seek(to: 60)
        XCTAssertEqual(model.player.progressStore.record(for: book.id)?.currentTime ?? 0, 60, accuracy: 0.01)
        XCTAssertGreaterThan(model.player.progressStore.record(for: book.id)?.updatedAt ?? 0, saved.updatedAt)
        await model.player.waitForPendingServerCalls()
    }

    /// Paused, then moved: the pause reloaded the widget, and nothing
    /// reloaded it again, so it showed the old place until the book
    /// was next played.
    func test_theWidgetIsReloadedForABookMovedWhileItStandsPaused() async throws {
        WidgetReloads.pausedInterval = 0.3
        defer { WidgetReloads.pausedInterval = 3 }
        let idle = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let book = try XCTUnwrap(idle.continueListening.first)
        model.play(book)
        for _ in 0..<100 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        model.player.pause()
        model.publishWidgetSnapshot()
        let atPause = WidgetReloads.last

        // A scrub: several moves close together, too soon after the pause.
        for place in [40.0, 50, 60, 70] { model.player.seek(to: place) }
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertGreaterThan(WidgetReloads.last, atPause, "reloaded once the moves stopped")
        XCTAssertEqual(WidgetSnapshot.load().progress, model.player.progress, accuracy: 0.01, "with the place it stands at")

        // And on the way to the background, whatever happened before.
        let before = WidgetReloads.last
        try await Task.sleep(for: .milliseconds(20))
        model.didEnterBackground()
        XCTAssertGreaterThan(WidgetReloads.last, before)
        await model.player.waitForPendingServerCalls()
    }

    func test_finishedBooksLeaveRecentlyAddedUnlessTheSettingShowsThem() throws {
        let before = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let target = try XCTUnwrap(before.recentlyAdded.first)
        model.markFinished(target, true)

        let hidden = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        XCTAssertFalse(hidden.recentlyAdded.contains { $0.id == target.id }, "finished books are left out by default")
        let shown = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil, hidesFinished: false)
        XCTAssertTrue(shown.recentlyAdded.contains { $0.id == target.id }, "the setting brings them back")

        // Up Next is the listener's own queue: a finished book stays in it.
        model.queue.append(target.id)
        let queued = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        XCTAssertTrue(queued.upNext.contains { $0.id == target.id })
        model.queue.removeAll()
        model.markFinished(target, false)
        XCTAssertFalse(model.settings.homeShowsFinished, "off by default")
        XCTAssertFalse(model.settings.homeShowsList, "covers by default")
    }

    func test_removeFromContinueSeriesHidesTheSeriesTellsTheServerAndSurvivesASync() async throws {
        let before = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let target = try XCTUnwrap(before.continueSeries.first)
        let seriesID = try XCTUnwrap(before.continueSeriesIDs[target.id])

        model.removeFromContinueSeries(target)
        let after = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        XCTAssertFalse(after.continueSeries.contains { $0.id == target.id }, "gone at once")
        XCTAssertEqual(after.continueSeries.count, before.continueSeries.count - 1, "only that series")

        // The server heard, so a sync (which replaces the local list with
        // the server's) keeps it hidden.
        for _ in 0..<50 where !((try? await model.service.me())?.seriesHideFromContinueListening ?? []).contains(seriesID) {
            try await Task.sleep(for: .milliseconds(20))
        }
        await model.syncNow()
        XCTAssertTrue(model.cache.hiddenSeriesIDs.contains(seriesID))
        let synced = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        XCTAssertFalse(synced.continueSeries.contains { $0.id == target.id })
        model.cache.setHiddenSeries([])
    }

    func test_removeFromContinueSeriesOfflineIsQueuedAndNotUndoneByTheNextSync() async throws {
        let before = HomeSections(cache: model.cache, downloads: model.downloads, queue: model.queue, loadedID: nil)
        let target = try XCTUnwrap(before.continueSeries.first)
        let seriesID = try XCTUnwrap(before.continueSeriesIDs[target.id])
        model.cache.noteConnectivity(online: false)

        model.removeFromContinueSeries(target)
        XCTAssertEqual(model.outbox.waiting.last, .hideSeries(itemID: seriesID))
        XCTAssertTrue(model.cache.hiddenSeriesIDs.contains(seriesID))

        // A book that is not on the shelf does nothing.
        let other = try XCTUnwrap(model.cache.books.first { before.continueSeriesIDs[$0.id] == nil })
        let queued = model.outbox.waitingCount
        model.removeFromContinueSeries(other)
        XCTAssertEqual(model.outbox.waitingCount, queued)

        // Back online: the queue is sent before the server's list is read.
        await model.syncNow()
        XCTAssertEqual(model.outbox.waitingCount, 0)
        XCTAssertTrue(model.cache.hiddenSeriesIDs.contains(seriesID))
        model.cache.setHiddenSeries([])
    }

    func test_markFinishedOfflineIsQueued() throws {
        let book = try XCTUnwrap(model.cache.books.first)
        model.cache.noteConnectivity(online: false)
        model.markFinished(book, true)
        XCTAssertEqual(model.cache.progress(for: book.id)?.isFinished, true, "the UI updates immediately")
        XCTAssertEqual(model.outbox.waiting.last?.itemID, book.id, "queued for the server")
    }

    func test_lowStorageBlocksAutomaticDownloadWithAReason() throws {
        let book = try XCTUnwrap(model.cache.books.first)
        let huge = LibraryItem(id: book.id, libraryId: book.libraryId, mediaType: "book", addedAt: book.addedAt, updatedAt: book.updatedAt,
                               media: book.media, numFiles: book.numFiles, size: Int64.max / 4)
        model.automaticDownloads.request(huge)
        XCTAssertTrue(model.lowStorageBlocked.contains(book.id))
        XCTAssertNil(model.downloads.record(for: book.id))
    }

    func test_nextInSeriesDownloadsAtTheChosenPoint() async throws {
        let series = try seriesWithThreeBooks()
        let first = try XCTUnwrap(model.cache.book(id: series.books[0].bookID))
        let second = series.books[1].bookID
        model.settings.autoDownload = false
        defer {
            model.settings.nextInSeriesDownload = .off
            model.downloadManager.remove(id: second)
        }

        // 80%: nothing at the start of the book.
        model.settings.nextInSeriesDownload = .atEighty
        await model.player.load(item: first)
        model.checkNextInSeriesDownload()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.downloads.record(for: second), "not until 80% of the first book")

        // Off: nothing at all.
        model.settings.nextInSeriesDownload = .off
        model.checkNextInSeriesDownload()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.downloads.record(for: second))

        // Changed to "when I start" while the book is loaded: the next
        // check asks for the second book, once.
        model.settings.nextInSeriesDownload = .atStart
        model.checkNextInSeriesDownload()
        // The download is started from a task, so its record appears a moment later.
        let deadline = Date().addingTimeInterval(10)
        while model.downloads.record(for: second) == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(model.downloads.record(for: second), "the next book is requested as soon as this one is playing")
        XCTAssertNil(model.downloads.record(for: series.books[2].bookID), "only the next book, not the rest of the series")
    }

    func test_startingABookDownloadsItAutomaticallyAndSwitchesToTheFiles() async throws {
        let book = try XCTUnwrap(model.cache.books.first { model.cache.progress(for: $0.id) == nil })
        model.settings.autoDownload = true
        await model.player.load(item: book)
        XCTAssertTrue(model.player.isStreaming)
        let deadline = Date().addingTimeInterval(20)
        while !model.downloads.isComplete(book.id), Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(model.downloads.isComplete(book.id), "downloaded with no user action")
        let position = model.player.currentTime
        model.downloadsChanged()
        XCTAssertFalse(model.player.isStreaming)
        XCTAssertEqual(model.player.currentTime, position, accuracy: 1)
        XCTAssertEqual(model.history.entries(for: book.id).count, 0, "the switch is not a jump")
        model.downloadManager.remove(id: book.id)
    }

    func test_signingOutStopsWhatWasDownloadingAndSigningInAgainCarriesOn() async throws {
        let book = try XCTUnwrap(model.cache.books.first { model.cache.progress(for: $0.id) == nil })
        try await model.downloadManager.startDownload(item: book, auth: model.auth, allowsCellular: true)
        XCTAssertEqual(model.downloads.record(for: book.id)?.isActive, true)

        model.signOut()
        XCTAssertEqual(model.downloads.record(for: book.id)?.status, .paused, "nothing comes in for a signed-out account")
        XCTAssertEqual(model.downloadManager.activeTransferCount, 0)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(model.downloads.record(for: book.id)?.status, .paused, "and nothing that was under way lands later")

        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.resumeDownloadsPausedBySignOut()
        let deadline = Date().addingTimeInterval(20)
        while !model.downloads.isComplete(book.id), Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(model.downloads.isComplete(book.id), "the same listener signing in again gets it without asking")
        model.downloadManager.remove(id: book.id)
        await model.syncNow()
    }

    func test_aDownloadTheListenerPausedStaysPausedAcrossASignOut() async throws {
        let book = try XCTUnwrap(model.cache.books.first { model.cache.progress(for: $0.id) == nil })
        try await model.downloadManager.startDownload(item: book, auth: model.auth, allowsCellular: true)
        model.pauseDownload(id: book.id)
        model.signOut()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.resumeDownloadsPausedBySignOut()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(model.downloads.record(for: book.id)?.status, .paused, "only what the sign-out stopped is started again")
        model.downloadManager.remove(id: book.id)
        await model.syncNow()
    }

    func test_autoDownloadOffDoesNothing() async throws {
        let book = try XCTUnwrap(model.cache.books.last { model.cache.progress(for: $0.id) == nil })
        model.settings.autoDownload = false
        await model.player.load(item: book)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(model.downloads.record(for: book.id))
    }

    /// The app group holds the widget's snapshot and nothing else: an
    /// account's secrets and downloads stay in the app's own container,
    /// the downloads where the Files app shows them.
    func test_anAccountsDownloadsAreInDocumentsAndNotInTheAppGroup() {
        let account = AccountEnvironment.live(id: "test-" + UUID().uuidString.lowercased())
        XCTAssertTrue(account.downloadsDirectory.path.contains("/Documents/Downloads/"))
        XCTAssertFalse(account.downloadsDirectory.path.contains(WidgetSnapshot.appGroup))
    }

    /// Settings sync watches the settings' defaults, so what it is to
    /// carry must be written there: each book's speed, and how each
    /// library is sorted. They once went to the account's own defaults,
    /// where sync never looked.
    func test_speedsAndLibraryOptionsAreKeptWithTheSettings() {
        let environment = AccountEnvironment.live(id: "test-" + UUID().uuidString.lowercased())
        defer { environment.eraseEverything() }
        let model = AppModel(environment: environment)
        defer { model.player.teardown() }
        let book = "speed-test-" + UUID().uuidString
        model.player.speeds?.setSpeed(1.75, for: book)
        var saved = environment.settingsDefaults.dictionary(forKey: SpeedStore.speedKey) ?? [:]
        XCTAssertEqual((saved[book] as? NSNumber)?.doubleValue, 1.75, "where settings sync will find it")
        XCTAssertTrue(model.settingsDefaults === environment.settingsDefaults)
        saved[book] = nil
        environment.settingsDefaults.set(saved, forKey: SpeedStore.speedKey)
    }

    /// A downloaded book from a library not on screen shows its
    /// downloaded copy; saved tags show on that copy too.
    func test_savedTagsShowOnTheDownloadedCopyOfABookFromAnotherLibrary() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        let elsewhere = ShelfCore.LibraryItem(id: "elsewhere", libraryId: "other", mediaType: "book", addedAt: 1, updatedAt: nil,
                                    media: book.media, numFiles: nil, size: nil)
        model.downloads.upsert(DownloadRecord(id: elsewhere.id, title: "", author: "", duration: 600, fileName: "b.m4a", remoteURL: "",
                                              totalBytes: 1, downloadedBytes: 1, status: .completed, lastError: nil,
                                              startedAt: Date(), completedAt: Date(), cachedItem: elsewhere))
        defer { model.downloads.remove(id: elsewhere.id) }
        await model.showSaved(tags: ["Saved"], ofBook: elsewhere.id)
        XCTAssertEqual(model.downloads.cachedItem(for: elsewhere.id)?.shownTags, ["Saved"])
    }

    func test_remoteResumeArmsAndRearmsAutomaticSleepTimer() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: book)

        let parts = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        model.settings.sleepTimerMinutes = 20
        model.settings.autoSleepStart = (minute + 1430) % 1440
        model.settings.autoSleepEnd = (minute + 10) % 1440
        model.settings.autoSleepTimer = true

        RemoteCommandActions.play(model.player)
        XCTAssertTrue(model.player.isPlaying)
        XCTAssertTrue(model.sleepTimer.isActive, "Lock Screen / remote play inside the window arms the automatic sleep timer")

        // When the timer fires and pauses playback, hitting play again from
        // headphones or the Lock Screen re-arms it for another interval.
        model.sleepTimer.fire()
        XCTAssertFalse(model.player.isPlaying)
        XCTAssertFalse(model.sleepTimer.isActive)

        RemoteCommandActions.toggle(model.player)
        XCTAssertTrue(model.player.isPlaying)
        XCTAssertTrue(model.sleepTimer.isActive, "resuming remotely after the sleep timer fired re-arms it")
        if case .duration(_, let minutes) = model.sleepTimer.mode {
            XCTAssertEqual(minutes, 20)
        } else {
            XCTFail("expected duration sleep timer, got \(model.sleepTimer.mode)")
        }

        model.player.pause()
        model.sleepTimer.cancel()
        model.settings.autoSleepTimer = false
    }

    func test_unavailableBooksAreNotPlayableUnlessDownloadedAndExplainWhy() throws {
        let base = try XCTUnwrap(model.cache.books.first)
        let missing = ShelfCore.LibraryItem(
            id: "missing-book", libraryId: base.libraryId, mediaType: "book",
            addedAt: base.addedAt, updatedAt: base.updatedAt, media: base.media,
            numFiles: base.numFiles, size: base.size, isMissing: true, isInvalid: false
        )
        let invalid = ShelfCore.LibraryItem(
            id: "invalid-book", libraryId: base.libraryId, mediaType: "book",
            addedAt: base.addedAt, updatedAt: base.updatedAt, media: base.media,
            numFiles: base.numFiles, size: base.size, isMissing: false, isInvalid: true
        )

        XCTAssertFalse(model.isPlayable(missing))
        XCTAssertFalse(model.isPlayable(invalid))
        XCTAssertTrue(model.notPlayableNote(for: missing).localizedCaseInsensitiveContains("missing"))
        XCTAssertTrue(model.notPlayableNote(for: invalid).localizedCaseInsensitiveContains("invalid"))

        model.play(missing)
        XCTAssertEqual(model.toast, model.notPlayableNote(for: missing))
        XCTAssertNil(model.player.loadedItem)

        model.toast = nil
        model.download(invalid)
        XCTAssertEqual(model.toast, model.notPlayableNote(for: invalid))
        XCTAssertNil(model.downloads.record(for: invalid.id))

        let spokenUnavailable = BookAccessibility.label(missing, progress: nil, downloaded: false, download: nil,
                                                        watch: .notOnWatch, time: model.listeningTime)
        XCTAssertTrue(spokenUnavailable.localizedCaseInsensitiveContains("unavailable"))

        // If already downloaded locally, the book remains playable even if server files later go missing.
        let file = model.downloads.localURL(for: DownloadRecord(
            id: missing.id, title: missing.title, author: missing.authorName, duration: missing.duration,
            fileName: "missing-book.m4a", remoteURL: "", totalBytes: 1, downloadedBytes: 1,
            status: .completed, lastError: nil, startedAt: Date(), completedAt: Date(), cachedItem: missing
        ))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        model.downloads.upsert(DownloadRecord(
            id: missing.id, title: missing.title, author: missing.authorName, duration: missing.duration,
            fileName: "missing-book.m4a", remoteURL: "", totalBytes: 1, downloadedBytes: 1,
            status: .completed, lastError: nil, startedAt: Date(), completedAt: Date(), cachedItem: missing
        ))
        defer { model.downloads.remove(id: missing.id) }
        XCTAssertTrue(model.isPlayable(missing), "downloaded copy remains playable when server files are missing")
        let spokenDownloaded = BookAccessibility.label(missing, progress: nil, downloaded: true, download: model.downloads.record(for: missing.id),
                                                       watch: .notOnWatch, time: model.listeningTime)
        XCTAssertFalse(spokenDownloaded.localizedCaseInsensitiveContains("unavailable"))
    }

    func test_asyncPlaybackFailureSurfacesToastAndErrorStateAndClearsOnRetryAndNewBook() async throws {
        let books = model.cache.books
        XCTAssertGreaterThanOrEqual(books.count, 2)
        let book1 = books[0]
        let book2 = books[1]
        model.settings.autoDownload = false
        model.downloads.remove(id: book1.id)
        model.downloads.remove(id: book2.id)
        let originalResolver = model.player.localURLResolver

        // Point the track URL to a non-existent file so load() succeeds and playback fails asynchronously.
        model.player.localURLResolver = { _ in URL(fileURLWithPath: "/nowhere.m4a") }
        model.play(book1)

        let failDeadline = Date().addingTimeInterval(15)
        while Date() < failDeadline {
            if case .failed = model.player.state { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard case .failed(let message) = model.player.state else {
            return XCTFail("expected async failure state, got \(model.player.state)")
        }
        XCTAssertEqual(model.player.lastError, message)
        XCTAssertEqual(model.toast, message, "async playback failure must surface to the listener")

        // Retrying via togglePlayPause clears the error and plays once the file is available.
        model.player.localURLResolver = originalResolver
        model.togglePlayPause()
        let retryDeadline = Date().addingTimeInterval(15)
        while !model.player.isPlaying, Date() < retryDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(model.player.isPlaying)
        XCTAssertNil(model.player.lastError)

        // Switching to another book after a failure clears the previous error cleanly.
        model.player.localURLResolver = { _ in URL(fileURLWithPath: "/nowhere.m4a") }
        model.play(book2)
        let fail2Deadline = Date().addingTimeInterval(15)
        while Date() < fail2Deadline {
            if model.player.loadedItem?.id == book2.id, case .failed = model.player.state { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(model.player.lastError)

        model.player.localURLResolver = originalResolver
        model.play(book1)
        let switchDeadline = Date().addingTimeInterval(15)
        while !(model.player.loadedItem?.id == book1.id && model.player.isPlaying), Date() < switchDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(model.player.loadedItem?.id, book1.id)
        XCTAssertTrue(model.player.isPlaying)
        XCTAssertNil(model.player.lastError)
    }
}

/// A book downloaded to this phone and never played on it, which another
/// device has been heard on since.
@MainActor
final class FirstPlayOfADownloadedBookTests: XCTestCase {
    private let reach = DemoReach()
    private var model: AppModel!
    private var book: ShelfCore.LibraryItem!
    private var place = 0.0

    override func setUp() async throws {
        let demo = AccountEnvironment.demo
        model = AppModel(environment: AccountEnvironment(
            id: demo.id, kind: demo.kind, keychain: demo.keychain, defaults: demo.defaults, settingsDefaults: demo.settingsDefaults,
            databaseURL: demo.databaseURL, progressDirectory: demo.progressDirectory, downloadsDirectory: demo.downloadsDirectory,
            downloadSessionIdentifier: demo.downloadSessionIdentifier, clientFactory: reach.clientFactory, localMedia: demo.localMedia,
            coverSession: demo.coverSession))
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        book = try XCTUnwrap(model.cache.books.first { model.cache.progress(for: $0.id) == nil })
        model.download(book)
        await eventually("the book downloads") { model.downloads.isComplete(book.id) }
        place = (book.duration / 2).rounded(.down)
        try await model.service.updateProgress(
            itemId: book.id, update: MediaProgressUpdate(duration: book.duration, currentTime: place, progress: place / book.duration))
    }

    override func tearDown() async throws {
        model.removeDownload(book)
        model.player.teardown()
        model = nil
        DemoServer.reset()
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what)
    }

    /// Restored at launch with an older place sent from here, then
    /// played: it played from the old place, opened no session, and
    /// sent that place as the newer.
    func test_restoredAtLaunchItIsPlayedFromTheServersPlace() async {
        model.player.progressStore.save(itemId: book.id, duration: book.duration, currentTime: 20, isFinished: false, pendingSync: false,
                                        updatedAt: PlaybackProgressStore.nowMillis() - 3_600_000)
        model.player.restore(item: book, chapters: [])
        model.play(book)
        await eventually("it plays from its files") { model.player.isPlaying && !model.player.isStreaming }
        await model.player.waitForPendingServerCalls()
        XCTAssertEqual(model.player.currentTime, place, accuracy: 5)
    }

    func test_withTheServerOutOfReachItIsPlayedFromWhereTheLibraryLastHadIt() async {
        await model.syncNow()
        reach.isOffline = true
        model.play(book)
        await eventually("it plays from its files") { model.player.isPlaying && !model.player.isStreaming }
        await model.player.waitForPendingServerCalls()
        XCTAssertEqual(model.player.currentTime, place, accuracy: 5)
    }
}

/// A book played to its end and left in the player, with the account
/// switched away and back: each switch builds the app anew around it.
@MainActor
final class FinishedBookInThePlayerTests: XCTestCase {
    private var environment: AccountEnvironment!
    private var model: AppModel!

    override func setUp() async throws {
        let live = AccountEnvironment.live(id: "test-" + UUID().uuidString.lowercased())
        let demo = AccountEnvironment.demo
        environment = AccountEnvironment(
            id: live.id, kind: .live, keychain: live.keychain, defaults: live.defaults, settingsDefaults: live.defaults,
            databaseURL: live.databaseURL, progressDirectory: live.progressDirectory, downloadsDirectory: live.downloadsDirectory,
            downloadSessionIdentifier: live.downloadSessionIdentifier, clientFactory: demo.clientFactory, localMedia: demo.localMedia,
            coverSession: demo.coverSession)
        model = AppModel(environment: environment)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        model.settings.continueToNextInSeries = false
    }

    override func tearDown() async throws {
        model.player.teardown()
        model = nil
        environment.eraseEverything()
        DemoServer.reset()
    }

    func test_aBookPlayedToItsEndIsNotOnHomeHoweverOftenTheAccountComesBack() async throws {
        let book = try XCTUnwrap(model.homeSections().continueListening.first)
        model.play(book)
        for _ in 0..<100 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        model.player.seek(to: model.player.duration - 1)
        for _ in 0..<100 where model.player.progressStore.record(for: book.id)?.isFinished != true {
            try await Task.sleep(for: .milliseconds(100))
        }
        await model.player.waitForPendingServerCalls()
        for switchBack in 1...2 {
            model.prepareToBeReplaced()
            model = AppModel(environment: environment)
            model.launch()
            XCTAssertEqual(model.player.loadedItem?.id, book.id, "still in the player")
            XCTAssertFalse(model.homeSections().continueListening.contains { $0.id == book.id }, "switch back \(switchBack)")
            await model.syncNow()
        }
    }
}

/// What Siri, Shortcuts, the widget and Control Center run, each in an
/// app the system has just started for it.
@MainActor
final class PlaybackIntentTests: XCTestCase {
    private let reach = DemoReach()
    private var environment: AccountEnvironment!
    private var model: AppModel!

    override func setUp() async throws {
        let live = AccountEnvironment.live(id: "test-" + UUID().uuidString.lowercased())
        let demo = AccountEnvironment.demo
        environment = AccountEnvironment(
            id: live.id, kind: .live, keychain: live.keychain, defaults: live.defaults, settingsDefaults: live.defaults,
            databaseURL: live.databaseURL, progressDirectory: live.progressDirectory, downloadsDirectory: live.downloadsDirectory,
            downloadSessionIdentifier: live.downloadSessionIdentifier, clientFactory: reach.clientFactory, localMedia: demo.localMedia,
            coverSession: demo.coverSession)
        model = AppModel(environment: environment)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
    }

    override func tearDown() async throws {
        model.player.teardown()
        model = nil
        environment.eraseEverything()
        DemoServer.reset()
    }

    private func startedAgain() {
        model.prepareToBeReplaced()
        model = AppModel(environment: environment)
    }

    /// Siri and Shortcuts run Resume Listening, the widget and the
    /// play/pause control Play or Pause, the bedtime control Resume with
    /// Sleep Timer.
    func test_eachWayToResumePlaysTheLastBookFromAColdStart() async throws {
        let book = try XCTUnwrap(model.homeSections().continueListening.first)
        model.play(book)
        for _ in 0..<100 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        model.player.pause()
        let intents: [any AppIntent] = [ResumeListeningIntent(), TogglePlaybackIntent(), ResumeWithSleepTimerIntent()]
        for intent in intents {
            startedAgain()
            _ = try await intent.perform()
            for _ in 0..<200 where !model.player.isPlaying { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(model.player.isPlaying, "\(type(of: intent))")
            XCTAssertEqual(model.player.loadedItem?.id, book.id)
            model.player.pause()
        }
    }

    func test_playBookFindsBooksByTitleAndByAuthorFromTheCacheOffline() async throws {
        reach.isOffline = true
        startedAgain()
        let book = try XCTUnwrap(model.cache.books.first { !$0.authorName.isEmpty })
        let byTitle = try await BookQuery().entities(matching: book.title)
        XCTAssertTrue(byTitle.contains { $0.id == book.id }, "by title")
        let byAuthor = try await BookQuery().entities(matching: book.authorName)
        XCTAssertTrue(byAuthor.contains { $0.id == book.id }, "by author")
    }
}

@MainActor
final class PlayerRestoreAndHistoryTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        OfflineURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func book(_ id: String = "book-1") -> ShelfCore.LibraryItem {
        let json: [String: Any] = ["id": id, "libraryId": "l", "mediaType": "book", "addedAt": 1,
                                   "media": ["id": "m", "duration": 3600, "metadata": ["title": "T", "authorName": "A"]]]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func engine() -> PlayerEngine {
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        let engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))
        engine.downloadStore = DownloadStore(directory: tempDir.appendingPathComponent("downloads"))
        return engine
    }

    func test_restoreADownloadedBookIsReadyWithNoNetwork() throws {
        let engine = engine()
        let item = book()
        let store = try XCTUnwrap(engine.downloadStore)
        let record = DownloadRecord(id: item.id, title: "T", author: "A", duration: 3600, fileName: "b.m4a", remoteURL: "x",
                                    totalBytes: 1, downloadedBytes: 1, status: .completed, lastError: nil, startedAt: .now, completedAt: .now)
        try Data([0]).write(to: store.localURL(for: record))
        store.upsert(record)
        engine.progressStore.save(itemId: item.id, duration: 3600, currentTime: 1234, isFinished: false, pendingSync: true)

        engine.restore(item: item, chapters: [])
        XCTAssertEqual(engine.loadedItem?.id, item.id)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(engine.currentTime, 1234)
        XCTAssertFalse(engine.isStreaming)
        XCTAssertTrue(OfflineURLProtocol.receivedRequests.isEmpty)
        engine.teardown()
    }

    func test_restoreAStreamedBookDefersTheSessionToFirstPlay() {
        let engine = engine()
        engine.progressStore.save(itemId: "book-1", duration: 3600, currentTime: 900, isFinished: false, pendingSync: false)
        let chapters = [BookChapter(id: 0, start: 0, end: 1800, title: "One")]
        engine.restore(item: book(), chapters: chapters)
        XCTAssertEqual(engine.state, .paused, "the mini player and lock screen have a book")
        XCTAssertEqual(engine.currentTime, 900)
        XCTAssertEqual(engine.chapters, chapters)
        XCTAssertTrue(engine.isStreaming)
        XCTAssertTrue(OfflineURLProtocol.receivedRequests.isEmpty, "no network until play")
        engine.teardown()
    }

    func test_seeksRecordHistoryByCauseAndUndoRestoresTheExactPosition() throws {
        let engine = engine()
        let history = PositionHistory(database: try LibraryDatabase.temporary())
        engine.history = history
        engine.restore(item: book(), chapters: [])
        engine.seek(to: 100, cause: .reload)
        engine.skipForward(seconds: 30)
        XCTAssertTrue(history.entries(for: "book-1").isEmpty, "a short skip isn't a jump")
        engine.seek(to: 2000.25, cause: .lockScreen)
        let jump = try XCTUnwrap(history.undoOffer)
        XCTAssertEqual(jump.cause, .lockScreen)
        engine.undo(jump)
        XCTAssertEqual(engine.currentTime, 130)
        XCTAssertEqual(history.entries(for: "book-1").first?.cause, .undo, "undo is itself recorded")
        engine.teardown()
    }

    func test_smartRewindIsNotAJumpAndRespectsTheSetting() throws {
        let engine = engine()
        let history = PositionHistory(database: try LibraryDatabase.temporary())
        engine.history = history
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        engine.pauseMarker = PauseMarker(defaults: defaults)
        engine.restore(item: book(), chapters: [BookChapter(id: 0, start: 0, end: 3600, title: "One")])
        engine.seek(to: 600, cause: .reload)
        engine.pauseMarker.set(itemID: "book-1", at: Date().addingTimeInterval(-7200))
        engine.smartRewindEnabled = false
        engine.play(applyingSmartRewind: true)
        XCTAssertEqual(engine.currentTime, 600, "setting off: no rewind")
        engine.teardown()
    }

    /// Each restore is a launch: the speed is set before any audio plays.
    func test_eachBookKeepsItsOwnSpeedAcrossLaunchesAndANewBookStartsAtTheDefault() {
        let speeds = SpeedStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        func launch(_ id: String) -> PlayerEngine {
            let engine = engine()
            engine.speeds = speeds
            engine.defaultSpeed = 1.25
            engine.restore(item: book(id), chapters: [])
            return engine
        }
        let first = launch("a")
        first.setRate(1.5)
        first.teardown()
        let second = launch("b")
        XCTAssertEqual(second.rate, 1.25, "a book not heard before starts at the default")
        second.setRate(2)
        second.teardown()
        let again = launch("a")
        XCTAssertEqual(again.rate, 1.5)
        again.teardown()
    }

    func test_timeLeftAtOneAndAHalfTimesSpeedIsTwoThirdsOfTheBooksOwn() {
        let engine = engine()
        engine.restore(item: book(), chapters: [])
        engine.setRate(1.5)
        XCTAssertEqual(engine.timeLeftInBook, 2400, accuracy: 0.001)
        engine.teardown()
    }
}

final class QuickActionTests: XCTestCase {
    /// The types here must be the ones Info.plist declares, or the system
    /// hands the app an action it does not recognise.
    func test_everyActionMatchesAnInfoPlistItem() throws {
        let plist = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UIApplicationShortcutItems") as? [[String: Any]])
        let declared = plist.compactMap { $0["UIApplicationShortcutItemType"] as? String }
        XCTAssertEqual(declared, QuickAction.allCases.map(\.type), "same actions, same order")
        XCTAssertLessThanOrEqual(declared.count, 4, "the system shows at most four")
        for type in declared { XCTAssertNotNil(QuickAction(type: type)) }
        XCTAssertNil(QuickAction(type: "com.example.other"))
    }
}

final class ResumeOnConnectTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    private func shouldPlay(enabled: Bool = true, book: Bool = true, playable: Bool = true, playing: Bool = false,
                            otherAudio: Bool = false, paused: TimeInterval? = nil) -> Bool {
        ResumeOnConnect.shouldPlay(enabled: enabled, hasUnfinishedBook: book, playableNow: playable, alreadyPlaying: playing,
                                   otherAudioPlaying: otherAudio, pausedByListenerAt: paused.map { now.addingTimeInterval(-$0) }, now: now)
    }

    func test_playsOnlyWhenAskedForAndNothingArguesAgainstIt() {
        XCTAssertTrue(shouldPlay())
        XCTAssertFalse(shouldPlay(enabled: false), "off by default: audio that starts by itself must be asked for")
        XCTAssertFalse(shouldPlay(book: false), "nothing to resume, or the book is finished")
        XCTAssertFalse(shouldPlay(playable: false), "not downloaded and the server is out of reach")
        XCTAssertFalse(shouldPlay(playing: true))
        XCTAssertFalse(shouldPlay(otherAudio: true), "never over music, a call or directions")
    }

    func test_aPauseTheListenerJustMadeIsRespected() {
        XCTAssertFalse(shouldPlay(paused: 30), "a connection that drops and returns does not restart it")
        XCTAssertFalse(shouldPlay(paused: 299))
        XCTAssertTrue(shouldPlay(paused: 301))
        XCTAssertTrue(shouldPlay(paused: 12 * 3600), "last night's pause does not stop this morning's drive")
    }

    @MainActor
    func test_theAppDoesNothingUntilTheSettingIsOn() async {
        let model = AppModel(isDemo: true)
        XCTAssertFalse(model.settings.resumeOnCarPlay)
        let played = await model.resumeForCarPlay(otherAudioPlaying: false)
        XCTAssertFalse(played)
        XCTAssertFalse(model.player.isPlaying)
    }
}

@MainActor
final class ShortcutActionTests: XCTestCase {
    func test_actionsOnNothingLoadedSayNothingIsLoaded() async {
        let model = AppModel(isDemo: true)
        let summary = await model.intentNowPlaying()
        XCTAssertNil(summary)
        do {
            try await model.intentAddBookmark(note: nil)
            XCTFail("adding a bookmark with no book loaded should fail")
        } catch {
            XCTAssertEqual(error as? PlaybackIntentError, .nothingLoaded)
        }
        // Chapter moves say so too, rather than succeeding at nothing.
        for next in [true, false] {
            do {
                try await model.intentChapter(next: next)
                XCTFail("a chapter move with no book loaded should fail")
            } catch {
                XCTAssertEqual(error as? PlaybackIntentError, .nothingLoaded)
            }
        }
    }
}

/// What the server pushes is applied by the same rules as a sync.
@MainActor
final class LiveUpdatesTests: XCTestCase {
    private var model: AppModel!
    private var live: LiveUpdates!

    override func setUp() async throws {
        model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        live = LiveUpdates(model: model, debounce: .milliseconds(40))
        live.isApplyingForTests = true
    }

    override func tearDown() async throws {
        model.player.teardown()
        live = nil
        model = nil
    }

    private func progress(_ itemID: String, at time: Double) -> MediaProgress {
        MediaProgress(id: "p-\(itemID)", libraryItemId: itemID, episodeId: nil, duration: 1000, progress: time / 1000,
                      currentTime: time, isFinished: false, lastUpdate: PlaybackProgressStore.nowMillis() + 60_000)
    }

    func test_pushedProgressShowsAtOnce() throws {
        let book = try XCTUnwrap(model.cache.books.first { model.cache.progress(for: $0.id) == nil })
        live.handle(.progressChanged(progress(book.id, at: 250), sessionID: "another-device"))
        XCTAssertEqual(model.cache.progress(for: book.id)?.currentTime, 250)
    }

    func test_pushedProgressNeverReplacesUnsentLocalListening() throws {
        let book = try XCTUnwrap(model.cache.books.first)
        model.cache.localProgress.save(itemId: book.id, duration: 1000, currentTime: 700, isFinished: false, pendingSync: true)
        model.cache.refreshLocalProgress()
        live.handle(.progressChanged(progress(book.id, at: 10), sessionID: "another-device"))
        XCTAssertEqual(model.cache.progress(for: book.id)?.currentTime, 700, "what was heard here and not yet sent wins")
    }

    func test_theEchoOfThisDevicesOwnSessionIsIgnored() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: book)
        let session = try XCTUnwrap(model.player.session?.id, "the demo server opens a session")
        let before = model.cache.progress(for: book.id)?.currentTime
        live.handle(.progressChanged(progress(book.id, at: 999), sessionID: session))
        XCTAssertEqual(model.cache.progress(for: book.id)?.currentTime, before)
    }

    func test_aPausedLoadedBookFollowsAnotherDeviceAndCanGoBack() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: book)
        let start = model.player.currentTime
        let target = min(start + 90, model.player.duration - 5)
        live.handle(.progressChanged(progress(book.id, at: target), sessionID: "another-device"))
        XCTAssertEqual(model.player.currentTime, target, accuracy: 0.5)
        XCTAssertEqual(model.history.undoOffer?.from ?? -1, start, accuracy: 0.5, "the move is offered back")
    }

    func test_theUserEventBringsBookmarks() throws {
        let book = try XCTUnwrap(model.cache.books.first)
        let json = #"{"id":"u","username":"demo","mediaProgress":[],"bookmarks":[{"libraryItemId":"\#(book.id)","title":"From another device","time":42,"createdAt":5}]}"#
        let user = try JSONDecoder().decode(MeResponse.self, from: Data(json.utf8))
        live.handle(.userChanged(user))
        XCTAssertEqual(model.bookmarks.bookmarks(for: book.id).map(\.title), ["From another device"])
    }

    func test_aBurstOfLibraryEventsBecomesOneRefresh() async throws {
        var refreshes = 0
        live.refreshLibrary = { _ in refreshes += 1 }
        for _ in 0..<25 { live.handle(.libraryChanged) }
        live.handle(.listsChanged)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(refreshes, 1)
    }

    func test_changedBooksAreReadAgainByThemselvesInOneRefresh() async throws {
        var asked: [LiveUpdates.Refresh] = []
        live.refreshLibrary = { asked.append($0) }
        live.handle(.booksChanged(["a"]))
        live.handle(.libraryChanged)
        live.handle(.booksChanged(["b", "a"]))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, [.books(["a", "b"])])

        // Nothing named: as before, a look for what is new.
        live.handle(.listsChanged)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked.last, .quick, "the books of the last refresh are not asked for again")
    }

    /// One edit a second for half a minute held every change back
    /// until the last: each announcement began the quiet wait again.
    func test_aSteadyRunOfChangesIsNotHeldBackUntilItEnds() async throws {
        live = LiveUpdates(model: model, debounce: .milliseconds(80), longestWait: .milliseconds(250))
        live.isApplyingForTests = true
        var asked: [LiveUpdates.Refresh] = []
        live.refreshLibrary = { asked.append($0) }
        for step in 0..<30 {
            live.handle(.booksChanged(["book-\(step)"]))
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertGreaterThanOrEqual(asked.count, 2, "acted on while the run went on")
        try await Task.sleep(for: .milliseconds(300))
        let named = asked.reduce(into: Set<String>()) { all, refresh in
            if case .books(let ids) = refresh { all.formUnion(ids) }
        }
        XCTAssertEqual(named.count, 30, "and every book named was asked for, once the run ended")
    }

    /// The book in the player is a copy made when it was loaded.
    func test_theBookInThePlayerIsShownAsTheLibraryNowHasIt() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        let other = try XCTUnwrap(model.cache.books.last)
        await model.player.load(item: book)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(book)) as? [String: Any])
        var media = try XCTUnwrap(json["media"] as? [String: Any])
        var metadata = try XCTUnwrap(media["metadata"] as? [String: Any])
        metadata["title"] = "Renamed"
        media["metadata"] = metadata
        json["media"] = media
        let renamed = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))

        model.player.loadedBookChanged(renamed)
        XCTAssertEqual(model.player.loadedItem?.title, "Renamed")
        XCTAssertEqual(model.player.state, .ready, "nothing about playback changes")
        model.player.loadedBookChanged(other)
        XCTAssertEqual(model.player.loadedItem?.id, book.id, "another book's change is not this one's")

        // After the library is read, the player's copy is the library's.
        model.showLoadedBookAsTheLibraryHasIt()
        XCTAssertEqual(model.player.loadedItem?.title, book.title)
    }

    func test_playerCoverURLSuppressesCoverlessBooksAndUpdatesWhenCoverChanges() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: book)
        let originalCover = try XCTUnwrap(model.player.coverURL)
        XCTAssertEqual(originalCover, model.service.coverURL(for: book))

        // Server updates the book's metadata/cover (e.g., offline or during a bulk scan).
        var updated = try JSONSerialization.jsonObject(with: JSONEncoder().encode(book)) as! [String: Any]
        updated["updatedAt"] = (book.updatedAt ?? 0) + 60_000
        let refreshedBook = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: updated))
        model.player.loadedBookChanged(refreshedBook)
        let refreshedCover = try XCTUnwrap(model.player.coverURL)
        XCTAssertNotEqual(refreshedCover, originalCover, "player coverURL must update when book cover metadata changes")

        // Server removes the book's cover.
        var media = try XCTUnwrap(updated["media"] as? [String: Any])
        media.removeValue(forKey: "coverPath")
        updated["media"] = media
        let coverless = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: updated))
        model.player.loadedBookChanged(coverless)
        XCTAssertNil(model.player.coverURL, "player coverURL must be nil when cover is removed")

        // Restoring a coverless book produces nil coverURL.
        model.player.teardown()
        model.player.restore(item: coverless, chapters: [])
        XCTAssertNil(model.player.coverURL, "restored coverless book must not build a cover URL")
    }

    func test_aScanReadsEveryBookOnceAndNotAgainWhileItGoesOn() async throws {
        live = LiveUpdates(model: model, debounce: .milliseconds(40), everythingGap: .milliseconds(600))
        live.isApplyingForTests = true
        var asked: [LiveUpdates.Refresh] = []
        live.refreshLibrary = { asked.append($0) }
        live.handle(.booksChanged((0...LiveUpdates.manyBooks).map { "first-\($0)" }))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, [.everything], "too many to read one by one")

        // The scan goes on: the next read of everything waits its turn.
        live.handle(.booksChanged((0...LiveUpdates.manyBooks).map { "second-\($0)" }))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked.count, 1)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(asked, [.everything, .everything])
    }

    func test_reconnectingAfterAGapCatchesUpButTheFirstConnectionDoesNot() async throws {
        var catchUps = 0
        live.catchUp = { catchUps += 1 }
        live.handle(.connected)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(catchUps, 0, "the first connection follows a sync already")
        live.handle(.disconnected)
        live.handle(.connected)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(catchUps, 1)
    }

    func test_anEventArrivingAfterItWasStoppedIsNotApplied() throws {
        let book = try XCTUnwrap(model.cache.books.first { model.cache.progress(for: $0.id) == nil })
        live.isApplyingForTests = false     // as in the app: stopped means stopped
        live.handle(.progressChanged(progress(book.id, at: 250), sessionID: "another-account"))
        XCTAssertNil(model.cache.progress(for: book.id), "nothing from a connection the app has left")
    }

    func test_theDemoAndASignedOutAppNeverConnect() {
        model.liveUpdates.start()
        XCTAssertFalse(model.liveUpdates.isRunning, "the demo has no server to listen to")
    }
}

@MainActor
final class BookmarkActionTests: XCTestCase {
    private var model: AppModel!

    override func setUp() async throws {
        model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
    }

    override func tearDown() async throws {
        model.player.teardown()
        model = nil
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    /// Mark as Unplayed on the book that is playing: it goes back to the
    /// start and stops there. It used to play on, and save its old place
    /// again a moment later.
    func test_markingThePlayingBookUnplayedStopsItAtTheStart() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: book)
        model.player.seek(to: 20)
        model.player.play()
        for _ in 0..<40 where !model.player.isPlaying { try? await Task.sleep(for: .milliseconds(100)) }
        try XCTSkipIf(!model.player.isPlaying, "audio did not start in this environment")
        model.markFinished(book, false)
        XCTAssertFalse(model.player.isPlaying)
        XCTAssertEqual(model.player.currentTime, 0, accuracy: 0.5)
        try? await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(model.cache.progress(for: book.id)?.currentTime ?? 0, 0, accuracy: 0.5, "and its place stays at the start")
        XCTAssertNotEqual(model.cache.progress(for: book.id)?.isFinished, true)
    }

    /// On the real player: jumping chapter by chapter while a chapter
    /// timer runs counts nothing off and does not stop playback. (The
    /// player's time observer can report the old position after a seek.)
    func test_chapterJumpsOnTheRealPlayerDoNotCountChaptersOff() async throws {
        let book = try XCTUnwrap(model.cache.books.first { (model.cache.details(for: $0.id)?.chapters.count ?? 0) >= 3 } ?? model.cache.books.first)
        await model.player.load(item: book)
        try XCTSkipIf(model.player.chapters.count < 3, "needs a book with three chapters")
        model.player.seek(to: 0)
        model.player.play()
        for _ in 0..<40 where model.player.currentTime < 1 { try? await Task.sleep(for: .milliseconds(250)) }
        try XCTSkipIf(model.player.currentTime < 1, "audio did not start in this environment")
        model.sleepTimer.start(chapters: 2)
        for _ in 0..<2 {
            try? await Task.sleep(for: .milliseconds(1200))
            model.player.nextChapter()
            try? await Task.sleep(for: .milliseconds(1500))
        }
        XCTAssertEqual(model.sleepTimer.chaptersLeft, 2, "jumps count nothing off")
        XCTAssertTrue(model.player.isPlaying, "and playback goes on")
        XCTAssertEqual(model.player.currentChapterIndex, 2)
        model.player.pause()
        model.sleepTimer.cancel()
    }

    func test_addingWhereOneAlreadyIsKeepsItsNote() async throws {
        let book = try XCTUnwrap(model.cache.books.first { model.bookmarks.bookmarks(for: $0.id).isEmpty })
        await model.player.load(item: book)
        XCTAssertTrue(model.addBookmarkHere())
        await settle()
        let added = try XCTUnwrap(model.bookmarks.bookmarks(for: book.id).first)
        await model.bookmarks.rename(added, to: "My precious note")

        XCTAssertTrue(model.addBookmarkHere(), "the same second again")
        await settle()
        XCTAssertEqual(model.bookmarks.bookmarks(for: book.id).map(\.title), ["My precious note"], "the note someone wrote is kept")
        XCTAssertEqual(model.toast, "Already bookmarked here")

        XCTAssertTrue(model.addBookmarkHere(note: "A new note, asked for"))
        await settle()
        XCTAssertEqual(model.bookmarks.bookmarks(for: book.id).map(\.title), ["A new note, asked for"], "a note given on purpose replaces it")
    }

    // MARK: Transcribing a bookmark

    /// A recogniser that does as the test says.
    private struct Recogniser: SpeechEngine {
        let script: @Sendable (AsyncStream<Double>.Continuation?) async throws -> String

        func transcribe(file: URL, from start: Double, to end: Double, locale: Locale,
                        installing: AsyncStream<Double>.Continuation?) async throws -> String {
            try await script(installing)
        }
    }

    /// A bookmark in a book whose audio is on the device as far as the
    /// transcriber is told; `engine` is what hears it.
    private func bookmark(heardBy engine: any SpeechEngine, at time: Double = 40) async throws -> Bookmark {
        let book = try XCTUnwrap(model.cache.books.first)
        let file = PassageTranscriber.Track(url: URL(fileURLWithPath: "/books/one.m4b"), startOffset: 0, duration: 600)
        model.transcriber = PassageTranscriber(tracks: { _ in [file] }, language: { _ in "en" }, engine: engine)
        return await model.bookmarks.add(itemID: book.id, time: time, title: TimeFormat.clock(time))
    }

    /// The download of a bookmark's book as the store has it, and the
    /// model told, as the app tells it.
    private func download(of bookmark: Bookmark, is status: DownloadRecord.Status, chapters: [BookChapter]? = nil) {
        model.downloads.upsert(DownloadRecord(
            id: bookmark.libraryItemId, title: "", author: "", duration: 600, fileName: "book.m4a", remoteURL: "",
            totalBytes: 1000, downloadedBytes: 400, status: status, lastError: nil, startedAt: Date(), completedAt: nil, chapters: chapters))
        model.downloadsChanged()
    }

    private func state(of bookmark: Bookmark) -> TranscriptionState? { model.transcriptions[bookmark.id]?.state }

    private func wait(for what: String, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    /// The system's last figure need not be 1, nor even inside 0 to 1.
    /// The bar used to stay for the whole of the listening unless it was.
    func test_theSpeechModelsBarGoesWhenTheFetchReturns() async throws {
        let (steps, step) = AsyncStream<Void>.makeStream()
        let bookmark = try await bookmark(heardBy: Recogniser { installing in
            var steps = steps.makeAsyncIterator()
            installing?.yield(-0.5)
            await steps.next()
            installing?.finish()
            await steps.next()
            return "Heard."
        })
        model.transcribe(bookmark)
        await wait(for: "the fetch shows, inside 0 to 1") { state(of: bookmark) == .running(model: 0) }
        step.yield()
        await wait(for: "then it listens, with no bar") { state(of: bookmark) == .running() }
        step.yield()
        await wait(for: "and the note is written") { state(of: bookmark) == nil }
    }

    func test_aFigureFromARunThatFailedDoesNotReachItsRetry() async throws {
        let (fetches, fetch) = AsyncStream<AsyncStream<Double>.Continuation>.makeStream()
        let (answers, answer) = AsyncStream<Bool>.makeStream()
        let bookmark = try await bookmark(heardBy: Recogniser { installing in
            if let installing { fetch.yield(installing) }
            var answers = answers.makeAsyncIterator()
            guard await answers.next() == true else { throw TranscriptionFailure.modelUnavailable }
            return "Heard."
        })
        var runs = fetches.makeAsyncIterator()
        answer.yield(false)
        model.transcribe(bookmark)
        let failed = await runs.next()
        await wait(for: "the first run fails") { state(of: bookmark) == .failed(TranscriptionFailure.modelUnavailable.message) }
        model.transcribe(bookmark)
        _ = await runs.next()
        failed?.yield(0.4)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(state(of: bookmark), .running(), "the retry has no figure of its own yet")
        answer.yield(true)
        await wait(for: "the retry ends") { state(of: bookmark) == nil }
    }

    func test_ofBookmarksWaitingForTheirBookOnlyThoseStillThereAreTranscribed() async throws {
        let engine = PassageTranscriberTests.ScriptedEngine()
        let kept = try await bookmark(heardBy: engine)
        let deleted = try await bookmark(heardBy: engine, at: 90)
        download(of: kept, is: .downloading)
        model.transcribeWhenDownloaded(kept)
        model.transcribeWhenDownloaded(deleted)
        await model.bookmarks.delete(deleted)
        download(of: kept, is: .completed)
        await wait(for: "the one still there is heard") { !engine.calls.isEmpty && model.transcriptions.isEmpty }
        XCTAssertEqual(engine.calls.count, 1, "the deleted bookmark's passage was listened to all the same")
    }

    /// The wait used to outlast the download it was for, so that a later
    /// download of the book, for any reason, transcribed unasked.
    /// Cancelling leaves the download paused.
    func test_aPausedOrCancelledDownloadEndsTheWaitForGood() async throws {
        let engine = PassageTranscriberTests.ScriptedEngine()
        let bookmark = try await bookmark(heardBy: engine)
        download(of: bookmark, is: .downloading)
        model.transcribeWhenDownloaded(bookmark)
        download(of: bookmark, is: .paused)
        XCTAssertNil(state(of: bookmark), "the row still says the book is coming")
        download(of: bookmark, is: .completed)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(engine.calls.isEmpty, "the book arriving later was taken for the one asked for")
    }

    /// A wait belongs to no screen: no list is showing here. Each
    /// bookmark is transcribed when its own book has arrived.
    func test_aBookmarkAskedForIsTranscribedWhenItsBookArrivesWhateverIsShowing() async throws {
        let first = try await bookmark(heardBy: PassageTranscriberTests.ScriptedEngine())
        let other = try XCTUnwrap(model.cache.books.dropFirst().first)
        let second = await model.bookmarks.add(itemID: other.id, time: 40, title: "mine")
        download(of: first, is: .downloading)
        download(of: second, is: .queued)
        model.transcribeWhenDownloaded(first)
        model.transcribeWhenDownloaded(second)
        download(of: first, is: .completed)
        await wait(for: "the first book's bookmark has its passage") { state(of: first) == nil }
        XCTAssertEqual(state(of: second), .awaitingDownload(underWay: true), "the other book has not come")
        download(of: second, is: .completed)
        await wait(for: "then the other's has") { model.transcriptions.isEmpty }
        XCTAssertEqual(model.bookmarks.bookmarks(for: other.id).first { $0.time == 40 }?.title, "mine\n“It is a truth universally acknowledged.”")
    }

    /// They used to run in the order of a dictionary's keys, and then,
    /// sorted, still raced one another to the transcriber: several
    /// rounds, as an order that holds by chance holds for one.
    func test_bookmarksWaitingForOneBookAreTranscribedInTimeOrder() async throws {
        let engine = PassageTranscriberTests.ScriptedEngine()
        for round in 0..<5 {
            var waiting: [Bookmark] = []
            for time in [300.0, 100, 450, 50, 250, 500, 150, 400, 200, 350] {
                waiting.append(try await bookmark(heardBy: engine, at: time + Double(round)))
            }
            download(of: waiting[0], is: .downloading)
            waiting.forEach { model.transcribeWhenDownloaded($0) }
            download(of: waiting[0], is: .completed)
            await wait(for: "every passage is heard") { engine.calls.count == (round + 1) * waiting.count && model.transcriptions.isEmpty }
            let starts = engine.calls.suffix(waiting.count).map(\.start)
            XCTAssertEqual(starts, starts.sorted(), "round \(round)")
        }
    }

    /// Asked for again while its run was going, after the book's
    /// download had been removed and queued again, a bookmark went back
    /// to waiting, and the book's arrival started a second run.
    func test_aBookmarkAskedForAgainWhileItIsTranscribedIsListenedToOnce() async throws {
        let (steps, step) = AsyncStream<Void>.makeStream()
        let (runs, run) = AsyncStream<Void>.makeStream()
        let bookmark = try await bookmark(heardBy: Recogniser { _ in
            run.yield()
            var steps = steps.makeAsyncIterator()
            await steps.next()
            return "Heard."
        })
        download(of: bookmark, is: .downloading)
        model.transcribeWhenDownloaded(bookmark)
        download(of: bookmark, is: .completed)
        download(of: bookmark, is: .queued)
        model.transcribeWhenDownloaded(bookmark)
        download(of: bookmark, is: .completed)
        step.yield()
        await wait(for: "the note is written") { state(of: bookmark) == nil }
        try await Task.sleep(for: .milliseconds(300))
        run.finish()
        step.finish()
        var count = 0
        for await _ in runs { count += 1 }
        XCTAssertEqual(count, 1, "the passage was listened to twice")
    }

    func test_aDownloadThatFailsSaysSoOnTheWaitingRow() async throws {
        let bookmark = try await bookmark(heardBy: PassageTranscriberTests.ScriptedEngine())
        download(of: bookmark, is: .downloading)
        model.transcribeWhenDownloaded(bookmark)
        download(of: bookmark, is: .failed)
        XCTAssertEqual(state(of: bookmark), .failed("The book couldn't be downloaded."))
    }

    /// The line stayed on the row after a retry had brought the book.
    func test_theLineAboutAFailedDownloadGoesWhenTheBookArrives() async throws {
        let bookmark = try await bookmark(heardBy: PassageTranscriberTests.ScriptedEngine())
        download(of: bookmark, is: .downloading)
        model.transcribeWhenDownloaded(bookmark)
        download(of: bookmark, is: .failed)
        download(of: bookmark, is: .completed)
        XCTAssertNil(state(of: bookmark))
    }

    func test_aBookmarkOfABookNoLongerInTheLibrarySaysSoOnItsRow() async {
        let bookmark = await model.bookmarks.add(itemID: "a-book-in-another-library", time: 5, title: "elsewhere")
        model.transcribeWhenDownloaded(bookmark)
        XCTAssertEqual(state(of: bookmark), .failed("That book is no longer in your library."))
    }

    /// A note used to be taken for the app's own, and replaced, whenever
    /// it ended with the bookmark's time. The app's own here was made
    /// just after chapter 2 began at 0:40.5, so is stored at 0:40, in
    /// chapter 1.
    func test_onlyTheNoteTheAppWritesIsReplacedByTheTranscript() async throws {
        let engine = PassageTranscriberTests.ScriptedEngine()
        let book = try await bookmark(heardBy: engine).libraryItemId
        let apps = await model.bookmarks.add(itemID: book, time: 40, title: "Chapter 2 · 0:40")
        let listeners = await model.bookmarks.add(itemID: book, time: 90, title: "Call Bob · 1:30")
        download(of: apps, is: .completed, chapters: [BookChapter(id: 0, start: 0, end: 40.5, title: "Chapter 1"),
                                                     BookChapter(id: 1, start: 40.5, end: 600, title: "Chapter 2")])
        model.transcribe(apps)
        model.transcribe(listeners)
        await wait(for: "both are heard") { engine.calls.count == 2 && model.transcriptions.isEmpty }
        func note(at time: Double) -> String? { model.bookmarks.bookmarks(for: book).first { $0.time == time }?.title }
        XCTAssertEqual(note(at: 40), "“It is a truth universally acknowledged.”")
        XCTAssertEqual(note(at: 90), "Call Bob · 1:30\n“It is a truth universally acknowledged.”", "the listener's own words were thrown away")
    }

    /// A download that cannot begin said so only in a toast.
    func test_aDownloadThatCannotStartSaysSoOnTheWaitingRow() async throws {
        let bookmark = try await bookmark(heardBy: PassageTranscriberTests.ScriptedEngine())
        // With this set no request leaves the device, as with no network.
        try model.environment.keychain.set("1", for: Keychain.Key.sessionEnded)
        defer { _ = model.environment.keychain.delete(Keychain.Key.sessionEnded) }
        model.transcribeWhenDownloaded(bookmark)
        model.downloadsChanged()
        XCTAssertEqual(state(of: bookmark), .awaitingDownload(underWay: false), "a download yet to begin was taken for one removed")
        await wait(for: "the row says the book did not come") { state(of: bookmark) == .failed("The book couldn't be downloaded.") }
    }

    /// A failure line used to stay until the bookmark was transcribed
    /// again, whatever became of the bookmark.
    func test_aFailureLineGoesWhenItsBookmarkIsEdited() async throws {
        let engine = PassageTranscriberTests.ScriptedEngine()
        engine.failure = .noSpeech
        let bookmark = try await bookmark(heardBy: engine)
        model.transcribe(bookmark)
        await wait(for: "the row says why") { state(of: bookmark) == .failed(TranscriptionFailure.noSpeech.message) }
        await model.bookmarks.rename(bookmark, to: "A note written since")
        model.settleTranscriptions()    // as the app does on any bookmark change
        XCTAssertNil(state(of: bookmark), "the line is about a note that is no longer there")
    }

    func test_aRunThatFailsAfterItsBookmarkWasDeletedLeavesNothing() async throws {
        let (steps, step) = AsyncStream<Void>.makeStream()
        let bookmark = try await bookmark(heardBy: Recogniser { _ in
            var steps = steps.makeAsyncIterator()
            await steps.next()
            throw TranscriptionFailure.noSpeech
        })
        model.transcribe(bookmark)
        await model.bookmarks.delete(bookmark)
        model.settleTranscriptions()
        step.yield()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(state(of: bookmark), "a failure was kept for a bookmark that is gone")
    }

    func test_signingOutForgetsEveryTranscription() async throws {
        let engine = PassageTranscriberTests.ScriptedEngine()
        engine.failure = .noSpeech
        let bookmark = try await bookmark(heardBy: engine)
        model.transcribe(bookmark)
        await wait(for: "the row says why") { state(of: bookmark) == .failed(TranscriptionFailure.noSpeech.message) }
        model.signOut()
        XCTAssertTrue(model.transcriptions.isEmpty)
    }

    func test_playingADeletedBookmarkSaysSoAndPlaysNothing() async throws {
        let book = try XCTUnwrap(model.cache.books.first)
        let bookmark = await model.bookmarks.add(itemID: book.id, time: 40, title: "soon gone")
        await model.bookmarks.delete(bookmark)
        XCTAssertFalse(model.play(bookmark: bookmark))
        XCTAssertEqual(model.toast, "That bookmark was removed")
        XCTAssertNil(model.player.loadedItem)
    }

    func test_playingABookmarkOfABookThisDeviceDoesNotHaveSaysSo() async {
        let bookmark = await model.bookmarks.add(itemID: "a-book-in-another-library", time: 5, title: "elsewhere")
        XCTAssertFalse(model.play(bookmark: bookmark))
        XCTAssertEqual(model.toast, "That book is no longer in your library")
    }
}

/// Preserving unsynced offline data across sign-out and server address changes,
/// while clearing everything when a different account signs in.
@MainActor
final class AddressChangePreservationTests: XCTestCase {
    private var environments: [AccountEnvironment] = []
    private var models: [AppModel] = []

    override func setUp() async throws {
        OfflineURLProtocol.reset()
    }

    override func tearDown() async throws {
        for model in models {
            model.prepareToBeReplaced(erasing: true)
        }
        models = []
        for env in environments {
            env.eraseEverything()
        }
        environments = []
        OfflineURLProtocol.reset()
    }

    private func makeEnvironment(id: String = "addr-test-\(UUID().uuidString.lowercased())") -> AccountEnvironment {
        let base = AccountEnvironment.live(id: id)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineURLProtocol.self]
        let session = URLSession(configuration: config)
        let env = AccountEnvironment(
            id: id,
            kind: .live,
            keychain: base.keychain,
            defaults: base.defaults,
            settingsDefaults: base.defaults,
            databaseURL: base.databaseURL,
            progressDirectory: base.progressDirectory,
            downloadsDirectory: base.downloadsDirectory,
            downloadSessionIdentifier: base.downloadSessionIdentifier,
            clientFactory: { serverConfig, token in
                APIClient(
                    baseURL: serverConfig.baseURL ?? URL(string: "https://invalid.local")!,
                    token: token,
                    session: session,
                    decoder: JSONDecoder(),
                    encoder: JSONEncoder(),
                    extraHeaders: serverConfig.customHeaders
                )
            },
            localMedia: nil,
            coverSession: session
        )
        environments.append(env)
        return env
    }

    private func makeModel(environment: AccountEnvironment) -> AppModel {
        let model = AppModel(environment: environment)
        model.launch()
        models.append(model)
        return model
    }

    private nonisolated static func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private nonisolated static func itemsJSON() -> Data {
        json([
            "results": [
                [
                    "id": "book-1", "libraryId": "lib-1", "mediaType": "book", "addedAt": 1_000,
                    "media": ["id": "m-1", "metadata": ["title": "First Book", "authorName": "Author"], "duration": 600],
                ],
                [
                    "id": "book-2", "libraryId": "lib-1", "mediaType": "book", "addedAt": 2_000,
                    "media": ["id": "m-2", "metadata": ["title": "Second Book", "authorName": "Author"], "duration": 900],
                ],
            ],
            "total": 2,
            "limit": 100,
            "page": 0,
        ])
    }

    private final class ServerState: @unchecked Sendable {
        private let lock = NSLock()
        var online = true
        var userID = "user-alice"
        var username = "alice"
        var bookmarks: [[String: Any]] = []
        var requests: [(method: String, url: String, body: Data?)] = []

        func record(_ request: URLRequest) {
            lock.withLock {
                requests.append((request.httpMethod ?? "GET", request.url?.absoluteString ?? "", request.capturedBody))
            }
        }

        func snapshot() -> (online: Bool, userID: String, username: String, bookmarks: [[String: Any]]) {
            lock.withLock { (online, userID, username, bookmarks) }
        }

        func addBookmark(itemID: String, body: Data?) {
            guard let body,
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let time = obj["time"] as? Double,
                  let title = obj["title"] as? String
            else { return }
            lock.withLock {
                bookmarks.append(["libraryItemId": itemID, "time": time, "title": title, "createdAt": 1_700_000_000_000])
            }
        }

        func resetRequests() {
            lock.withLock { requests.removeAll() }
        }

        func recordedRequests() -> [(method: String, url: String, body: Data?)] {
            lock.withLock { requests }
        }
    }

    private func installServer(_ state: ServerState) {
        OfflineURLProtocol.handler = { request in
            state.record(request)
            let snap = state.snapshot()
            guard snap.online else { return (0, Data()) }
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"

            if path.hasSuffix("/login") && method == "POST" {
                return (200, Self.json([
                    "user": [
                        "id": snap.userID,
                        "username": snap.username,
                        "accessToken": "tok-\(snap.userID)-\(request.url?.host ?? "")",
                        "refreshToken": "ref-\(snap.userID)",
                    ],
                ]))
            }
            if path.hasSuffix("/logout") {
                return (200, Data("{}".utf8))
            }
            if path.hasSuffix("/api/me") && method == "GET" {
                return (200, Self.json([
                    "id": snap.userID,
                    "username": snap.username,
                    "mediaProgress": [],
                    "bookmarks": snap.bookmarks,
                ]))
            }
            if path.hasSuffix("/api/libraries") {
                return (200, Self.json([
                    "libraries": [["id": "lib-1", "name": "Books", "mediaType": "book", "displayOrder": 0]],
                ]))
            }
            if path.hasSuffix("/api/libraries/lib-1/items") {
                return (200, Self.itemsJSON())
            }
            if path.hasSuffix("/api/libraries/lib-1/filterdata") {
                return (200, Self.json([
                    "authors": [], "genres": [], "tags": [], "series": [], "narrators": [],
                ]))
            }
            if path.hasSuffix("/api/libraries/lib-1/collections") || path.hasSuffix("/api/libraries/lib-1/playlists") {
                return (200, Self.json(["results": []]))
            }
            if path.hasSuffix("/api/me/progress") && method == "GET" {
                return (200, Self.json(["mediaProgress": []]))
            }
            if path.contains("/api/me/item/") && path.hasSuffix("/bookmark") && method == "POST" {
                let parts = path.split(separator: "/")
                if let idx = parts.firstIndex(of: "item"), idx + 1 < parts.count {
                    state.addBookmark(itemID: String(parts[idx + 1]), body: request.capturedBody)
                }
                return (200, Data("{}".utf8))
            }
            if path.hasSuffix("/api/playlists") && method == "POST" {
                return (200, Self.json([
                    "id": "srv-pl-1", "libraryId": "lib-1", "name": "Road Trip",
                    "items": [["libraryItemId": "book-1"]],
                ]))
            }
            if path.hasSuffix("/api/session/local-all") && method == "POST" {
                var results: [[String: Any]] = []
                if let body = request.capturedBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let sessions = obj["sessions"] as? [[String: Any]] {
                    results = sessions.compactMap { ($0["id"] as? String).map { ["id": $0, "success": true] } }
                }
                return (200, Self.json(["results": results]))
            }
            if path.hasSuffix("/api/me/progress/batch/update") || path.contains("/api/me/progress/") {
                return (200, Data("{}".utf8))
            }
            return (200, Data("{}".utf8))
        }
    }

    func test_changingServerAddressPreservesAndUploadsOfflineSessionsBookmarksAndQueuedOps() async throws {
        let server = ServerState()
        installServer(server)
        let env = makeEnvironment()
        let model = makeModel(environment: env)

        await model.auth.signIn(url: "https://old.example.com", username: "alice", password: "pw")
        await model.didSignIn()
        XCTAssertEqual(model.cache.books.count, 2)
        let book2 = try XCTUnwrap(model.cache.book(id: "book-2"))

        // Go offline and accumulate unsynced listening, bookmark, progress mark, and playlist.
        server.online = false
        model.cache.noteConnectivity(online: false)
        model.journal.append(itemID: "book-1", position: 180, duration: 600, listened: 120, sessionID: nil, sessionOpen: false)
        model.player.progressStore.save(itemId: "book-1", duration: 600, currentTime: 180, isFinished: false, pendingSync: true)
        _ = await model.bookmarks.add(itemID: "book-1", time: 180, title: "Remember this")
        model.markFinished(book2, true)
        let playlist = model.bookLists.create(kind: .playlist, name: "Road Trip", libraryID: "lib-1", bookIDs: ["book-1"])
        XCTAssertNotNil(playlist)
        XCTAssertEqual(model.journal.unsynced().count, 1)
        XCTAssertEqual(model.outbox.waitingCount, 3)

        // Sign out (as "Sign Out" and "Change Address… -> Sign Out and Change" both do).
        model.signOut()
        XCTAssertTrue(model.cache.books.isEmpty, "cached server library is cleared on sign-out")
        XCTAssertEqual(model.journal.unsynced().count, 1, "unsynced listening session is preserved across sign-out")
        XCTAssertEqual(model.bookmarks.bookmarks(for: "book-1").map(\.title), ["Remember this"], "offline bookmark is preserved")
        XCTAssertEqual(model.outbox.waitingCount, 3, "queued offline operations are preserved")

        // Reconnect as the same account at a new server address (with a subdirectory prefix).
        server.resetRequests()
        server.online = true
        await model.auth.signIn(url: "https://new.example.com/abs", username: "alice", password: "pw")
        await model.didSignIn()

        let requests = server.recordedRequests()
        XCTAssertTrue(requests.contains { $0.method == "POST" && $0.url == "https://new.example.com/abs/api/session/local-all" },
                      "unsynced listening session uploaded to new server address")
        XCTAssertTrue(requests.contains { $0.method == "POST" && $0.url == "https://new.example.com/abs/api/me/item/book-1/bookmark" },
                      "offline bookmark uploaded to new server address")
        XCTAssertTrue(requests.contains { $0.method == "PATCH" && $0.url == "https://new.example.com/abs/api/me/progress/book-2" },
                      "queued finished mark uploaded to new server address")
        XCTAssertTrue(requests.contains { $0.method == "POST" && $0.url == "https://new.example.com/abs/api/playlists" },
                      "queued offline playlist uploaded to new server address")
        XCTAssertTrue(model.journal.unsynced().isEmpty, "unsynced listening marked synced after upload")
        XCTAssertEqual(model.outbox.waitingCount, 0, "all queued operations flushed")
        XCTAssertTrue(model.player.progressStore.pendingRecords.isEmpty, "pending progress synced")
        XCTAssertEqual(model.bookmarks.bookmarks(for: "book-1").map(\.title), ["Remember this"])
        XCTAssertEqual(model.downloadManager.serverBaseURL()?.absoluteString, "https://new.example.com/abs")
    }

    func test_signingInAsDifferentAccountAfterSignOutClearsPreservedOfflineDataWithoutLeaking() async throws {
        let server = ServerState()
        installServer(server)
        let env = makeEnvironment()
        let model = makeModel(environment: env)

        await model.auth.signIn(url: "https://old.example.com", username: "alice", password: "pw")
        await model.didSignIn()
        let book2 = try XCTUnwrap(model.cache.book(id: "book-2"))

        // Accumulate offline changes for Alice, then sign out.
        server.online = false
        model.cache.noteConnectivity(online: false)
        model.journal.append(itemID: "book-1", position: 180, duration: 600, listened: 120, sessionID: nil, sessionOpen: false)
        model.player.progressStore.save(itemId: "book-1", duration: 600, currentTime: 180, isFinished: false, pendingSync: true)
        _ = await model.bookmarks.add(itemID: "book-1", time: 180, title: "Alice's note")
        model.markFinished(book2, true)
        model.signOut()

        // A genuinely different user signs in.
        server.resetRequests()
        server.online = true
        server.userID = "user-bob"
        server.username = "bob"
        await model.auth.signIn(url: "https://new.example.com", username: "bob", password: "pw")
        await model.didSignIn()

        let requests = server.recordedRequests()
        XCTAssertFalse(requests.contains { $0.url.contains("/api/session/local-all") }, "Alice's offline sessions must not leak to Bob")
        XCTAssertFalse(requests.contains { $0.url.contains("/bookmark") }, "Alice's offline bookmarks must not leak to Bob")
        XCTAssertFalse(requests.contains { $0.method == "PATCH" && $0.url.contains("/api/me/progress/") }, "Alice's progress must not leak to Bob")
        XCTAssertTrue(model.journal.all().isEmpty)
        XCTAssertTrue(model.bookmarks.all().isEmpty)
        XCTAssertEqual(model.outbox.waitingCount, 0)
        XCTAssertTrue(model.player.progressStore.records.isEmpty)
    }

    func test_offlineSignOutThenSameAccountAtNewAddressPreservesUnsyncedData() async throws {
        let server = ServerState()
        installServer(server)
        let env = makeEnvironment()
        let firstModel = makeModel(environment: env)

        await firstModel.auth.signIn(url: "https://old.example.com", username: "alice", password: "pw")
        await firstModel.didSignIn()
        firstModel.prepareToBeReplaced()

        // Relaunch offline: auth restores with the offline placeholder user.
        server.online = false
        let model = makeModel(environment: env)
        await model.auth.restore()
        model.cache.noteConnectivity(online: false)

        model.journal.append(itemID: "book-1", position: 90, duration: 600, listened: 60, sessionID: nil, sessionOpen: false)
        model.player.progressStore.save(itemId: "book-1", duration: 600, currentTime: 90, isFinished: false, pendingSync: true)
        _ = await model.bookmarks.add(itemID: "book-1", time: 90, title: "Offline launch note")

        // Change address while offline.
        model.signOut()

        // Sign in as the same account on the moved server.
        server.resetRequests()
        server.online = true
        await model.auth.signIn(url: "https://moved.example.com", username: "alice", password: "pw")
        await model.didSignIn()

        let requests = server.recordedRequests()
        XCTAssertTrue(requests.contains { $0.method == "POST" && $0.url == "https://moved.example.com/api/session/local-all" })
        XCTAssertTrue(requests.contains { $0.method == "POST" && $0.url == "https://moved.example.com/api/me/item/book-1/bookmark" })
        XCTAssertTrue(model.journal.unsynced().isEmpty)
        XCTAssertEqual(model.outbox.waitingCount, 0)
    }
}

/// End-of-book auto-advance in background vs foreground and book-switch race
/// safety at the `AppModel` seam.
@MainActor
final class EndOfBookAutoAdvanceTests: XCTestCase {
    private var environment: AccountEnvironment!
    private var model: AppModel!
    private let failPlayItemID = OSAllocatedUnfairLock<String?>(initialState: nil)

    private func makeModel() async throws -> AppModel {
        HoldSyncURLProtocol.reset()
        failPlayItemID.withLock { $0 = nil }
        let failPlay = failPlayItemID
        HoldSyncURLProtocol.lock.withLock {
            HoldSyncURLProtocol.responder = { request in
                let path = request.url?.path ?? ""
                let parts = request.url?.pathComponents ?? []
                if path == "/login" {
                    return (200, Data(#"{"user":{"id":"u1","username":"alice","type":"user","token":"tok","mediaProgress":[],"bookmarks":[],"permissions":{"download":true,"update":true,"delete":false,"upload":false,"accessAllLibraries":true,"accessAllTags":true,"accessExplicitContent":true}},"userDefaultLibraryId":"lib-1"}"#.utf8))
                }
                if path == "/api/me" {
                    return (200, Data(#"{"id":"u1","username":"alice","type":"user","mediaProgress":[],"bookmarks":[]}"#.utf8))
                }
                if path == "/api/libraries" {
                    return (200, Data(#"{"libraries":[{"id":"lib-1","name":"Books","mediaType":"book","displayOrder":1}]}"#.utf8))
                }
                if path == "/api/libraries/lib-1/items" {
                    return (200, Data("""
                    {"results":[
                        {"id":"book-1","libraryId":"lib-1","mediaType":"book","addedAt":1000,"updatedAt":1000,"media":{"id":"m-1","metadata":{"title":"First Book","authorName":"Author"},"duration":2.2}},
                        {"id":"book-2","libraryId":"lib-1","mediaType":"book","addedAt":2000,"updatedAt":2000,"media":{"id":"m-2","metadata":{"title":"Queued Book","authorName":"Author"},"duration":224}},
                        {"id":"book-3","libraryId":"lib-1","mediaType":"book","addedAt":3000,"updatedAt":3000,"media":{"id":"m-3","metadata":{"title":"Manual Book","authorName":"Author"},"duration":224}}
                    ],"total":3,"limit":100,"page":0}
                    """.utf8))
                }
                if path == "/api/libraries/lib-1/series" || path == "/api/libraries/lib-1/authors" {
                    return (200, Data(#"{"results":[],"total":0}"#.utf8))
                }
                if path == "/api/libraries/lib-1/collections" {
                    return (200, Data(#"{"results":[]}"#.utf8))
                }
                if path == "/api/libraries/lib-1/playlists" {
                    return (200, Data(#"{"playlists":[]}"#.utf8))
                }
                if parts.count > 3, parts[2] == "items" {
                    let id = parts[3]
                    let duration = id == "book-1" ? 2.2 : 224.0
                    if parts.last == "play" {
                        if failPlay.withLock({ $0 }) == id {
                            return (500, Data(#"{"error":"Server unavailable"}"#.utf8))
                        }
                        return (200, Data("""
                        {"id":"s-\(id)","libraryItemId":"\(id)","displayTitle":"\(id)","duration":\(duration),"playMethod":0,
                         "serverVersion":"2.38.0","currentTime":0,
                         "audioTracks":[{"index":1,"duration":\(duration),"contentUrl":"/api/items/\(id)/file/1","startOffset":0}]}
                        """.utf8))
                    }
                    return (200, Data(#"{"id":"\#(id)","libraryId":"lib-1","mediaType":"book","addedAt":1000,"media":{"id":"m-\#(id)","metadata":{"title":"\#(id)"},"duration":\#(duration)}}"#.utf8))
                }
                return (200, Data("{}".utf8))
            }
        }
        let shortClip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sleep-chime", withExtension: "m4a"))
        let longClip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        let session = HoldSyncURLProtocol.session()
        let id = "test-auto-advance-\(UUID().uuidString.lowercased())"
        let live = AccountEnvironment.live(id: id)
        environment = AccountEnvironment(
            id: live.id, kind: .live, keychain: live.keychain, defaults: live.defaults, settingsDefaults: live.defaults,
            databaseURL: live.databaseURL, progressDirectory: live.progressDirectory, downloadsDirectory: live.downloadsDirectory,
            downloadSessionIdentifier: live.downloadSessionIdentifier,
            clientFactory: { cfg, token in
                APIClient(
                    baseURL: cfg.baseURL ?? URL(string: "https://stub.example.com")!,
                    token: token,
                    session: session,
                    decoder: JSONDecoder(),
                    encoder: JSONEncoder()
                )
            },
            localMedia: { url in url.path.contains("/s-book-1/") ? shortClip : longClip },
            coverSession: session
        )
        let created = AppModel(environment: environment)
        created.launch()
        await created.auth.signIn(url: "https://stub.example.com", username: "alice", password: "pw")
        await created.syncNow()
        model = created
        return created
    }

    override func tearDown() async throws {
        HoldSyncURLProtocol.releaseHeld()
        if let model {
            model.cancelUpNextCountdown()
            model.player.teardown()
            await model.player.waitForPendingServerCalls()
        }
        model = nil
        environment?.eraseEverything()
        environment = nil
        HoldSyncURLProtocol.reset()
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    func test_backgroundEndOfBookStartsQueuedNextBookImmediatelyUnderBackgroundTask() async throws {
        let model = try await makeModel()
        let first = try XCTUnwrap(model.cache.book(id: "book-1"))
        let queued = try XCTUnwrap(model.cache.book(id: "book-2"))
        model.queue.append(queued.id)
        model.isInBackground = { true }

        var activeTasks = 0
        var endedTasks = 0
        var backgroundTaskActiveWhenNextPlayed = false
        model.player.beginBackgroundTask = { _ in
            activeTasks += 1
            var ended = false
            return {
                guard !ended else { return }
                ended = true
                activeTasks -= 1
                endedTasks += 1
            }
        }
        let originalOnPlay = model.player.onPlay
        model.player.onPlay = { id in
            originalOnPlay?(id)
            if id == queued.id { backgroundTaskActiveWhenNextPlayed = activeTasks == 1 }
        }

        model.play(first)
        await eventually("first book plays") { model.player.loadedItem?.id == first.id && model.player.isPlaying }
        model.player.seek(to: 1.8)

        await eventually("queued book starts playing immediately in background") {
            model.player.loadedItem?.id == queued.id && model.player.isPlaying && endedTasks == 1
        }

        XCTAssertNil(model.upNextCountdown, "background auto-advance must not wait on a 10-second countdown")
        XCTAssertTrue(backgroundTaskActiveWhenNextPlayed, "background task assertion must stay held until next book starts playing")
        XCTAssertEqual(activeTasks, 0, "background task assertion must end cleanly once transition finishes")
        XCTAssertFalse(model.queue.itemIDs.contains(queued.id), "auto-advanced book is popped from Up Next")
        XCTAssertEqual(model.cache.progress(for: first.id)?.isFinished, true)
    }

    func test_foregroundEndOfBookStillUsesUpNextCountdown() async throws {
        let model = try await makeModel()
        let first = try XCTUnwrap(model.cache.book(id: "book-1"))
        let queued = try XCTUnwrap(model.cache.book(id: "book-2"))
        model.queue.append(queued.id)
        model.isInBackground = { false }

        model.play(first)
        await eventually("first book plays") { model.player.loadedItem?.id == first.id && model.player.isPlaying }
        model.player.seek(to: 1.8)

        await eventually("foreground shows Up Next countdown") { model.upNextCountdown?.item.id == queued.id }

        XCTAssertEqual(model.player.loadedItem?.id, first.id)
        XCTAssertFalse(model.player.isPlaying)
        XCTAssertEqual(model.cache.progress(for: first.id)?.isFinished, true)
    }

    func test_startingAnotherBookDuringEndOfBookSyncDoesNotMarkItFinishedOrHijackWithUpNext() async throws {
        let model = try await makeModel()
        let first = try XCTUnwrap(model.cache.book(id: "book-1"))
        let queued = try XCTUnwrap(model.cache.book(id: "book-2"))
        let manual = try XCTUnwrap(model.cache.book(id: "book-3"))
        model.queue.append(queued.id)
        model.isInBackground = { true }

        var endedTasks = 0
        model.player.beginBackgroundTask = { _ in
            var ended = false
            return {
                guard !ended else { return }
                ended = true
                endedTasks += 1
            }
        }

        model.play(first)
        await eventually("first book plays") { model.player.loadedItem?.id == first.id && model.player.isPlaying }

        // Hold the next sync request open so book-1's end-of-book sync pauses in flight.
        HoldSyncURLProtocol.lock.withLock { HoldSyncURLProtocol.holdNextSync = true }
        model.player.seek(to: 1.8)
        await eventually("book-1 finishes while its sync is in flight") {
            HoldSyncURLProtocol.lock.withLock { HoldSyncURLProtocol.heldInFlight }
                && model.player.state == .paused && model.player.currentTime >= 2.1
        }

        // Listener manually starts book-3 while book-1's end-of-book sync is still awaiting the server.
        model.play(manual)
        await eventually("manual book starts playing") {
            model.player.loadedItem?.id == manual.id && model.player.isPlaying
        }

        // Release book-1's sync and wait for its end-of-book handler to complete.
        HoldSyncURLProtocol.releaseHeld()
        await eventually("book-1 end-of-book transition finishes") { endedTasks == 1 }
        await model.player.waitForPendingServerCalls()

        XCTAssertEqual(model.cache.progress(for: first.id)?.isFinished, true, "book-1 is marked finished")
        XCTAssertNotEqual(model.cache.progress(for: manual.id)?.isFinished, true, "newly started book-3 must never be marked finished")
        XCTAssertEqual(model.player.loadedItem?.id, manual.id, "Up Next must not hijack book-3")
        XCTAssertTrue(model.player.isPlaying, "book-3 playback must continue uninterrupted")
        XCTAssertNil(model.upNextCountdown, "no countdown may appear over book-3")
        XCTAssertEqual(model.queue.itemIDs, [queued.id], "Up Next queue must remain untouched")
    }

    func test_failedBackgroundAutoAdvanceToastsOnce() async throws {
        let model = try await makeModel()
        let first = try XCTUnwrap(model.cache.book(id: "book-1"))
        let queued = try XCTUnwrap(model.cache.book(id: "book-2"))
        model.queue.append(queued.id)
        model.isInBackground = { true }

        var endedTasks = 0
        model.player.beginBackgroundTask = { _ in
            var ended = false
            return {
                guard !ended else { return }
                ended = true
                endedTasks += 1
            }
        }

        let originalOnError = model.player.onPlaybackError
        var errorCallbacks = 0
        var toastedAfterError: String?
        model.player.onPlaybackError = { message in
            errorCallbacks += 1
            originalOnError?(message)
            toastedAfterError = model.toast
            // Clear the toast triggered by `onPlaybackError`; if `bookFinished`
            // calls `showToast` a second time after `load()` fails, `model.toast`
            // will become non-nil again.
            model.toast = nil
        }

        failPlayItemID.withLock { $0 = queued.id }

        model.play(first)
        await eventually("first book plays") { model.player.loadedItem?.id == first.id && model.player.isPlaying }
        model.player.seek(to: 1.8)

        await eventually("end-of-book transition finishes after failed auto-advance") { endedTasks == 1 }
        XCTAssertEqual(errorCallbacks, 1)
        XCTAssertNotNil(toastedAfterError, "onPlaybackError should show the failure toast")
        XCTAssertNil(model.toast, "bookFinished must not show a duplicate toast after onPlaybackError already toasted")
    }
}
