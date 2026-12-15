import Foundation
import ImageIO
import ShelfCore
import UIKit
import XCTest
import ShelfPhoneCore
@testable import SpokenShelf

@MainActor
final class WidgetSnapshotTests: XCTestCase {
    func test_olderSnapshotJSONWithoutNewFieldsDecodesWithBackwardCompatibleDefaults() throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container) }

        let legacyJSON = """
        {
          "itemID": "book-1",
          "title": "Treasure Island",
          "author": "Robert Louis Stevenson",
          "progress": 0.25,
          "timeLeft": 1800,
          "isPlaying": true,
          "updatedAt": 1000000
        }
        """
        let fileURL = try XCTUnwrap(WidgetSnapshot.fileURL(in: container))
        try Data(legacyJSON.utf8).write(to: fileURL)

        let loaded = WidgetSnapshot.load(from: container)
        XCTAssertEqual(loaded.itemID, "book-1")
        XCTAssertEqual(loaded.title, "Treasure Island")
        XCTAssertEqual(loaded.author, "Robert Louis Stevenson")
        XCTAssertEqual(loaded.progress, 0.25, accuracy: 0.0001)
        XCTAssertEqual(loaded.timeLeft, 1800, accuracy: 0.0001)
        XCTAssertTrue(loaded.isPlaying)
        XCTAssertNil(loaded.chapterTitle)
        XCTAssertTrue(loaded.canSkip)
        XCTAssertEqual(loaded.skipBackSeconds, 15)
        XCTAssertEqual(loaded.skipForwardSeconds, 30)
        XCTAssertNil(loaded.secondaryKind)
        XCTAssertEqual(loaded.secondaryBooks, [])
        XCTAssertEqual(loaded.upcomingChapters, [])
    }

    func test_expandedSnapshotRoundTripsAndManagesQueueAndPrimaryFilesInContainer() throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container) }

        let books = [
            WidgetSnapshot.SecondaryBook(
                id: "b1",
                title: "Emma",
                author: "Jane Austen",
                progress: 0.4,
                timeLeft: 3600,
                hasCover: true
            ),
            WidgetSnapshot.SecondaryBook(
                id: "b2",
                title: "Persuasion",
                author: "Jane Austen",
                progress: 0,
                timeLeft: 7200,
                hasCover: false
            ),
        ]
        let chapters = [
            WidgetSnapshot.UpcomingChapter(title: "Chapter 5", duration: 920),
            WidgetSnapshot.UpcomingChapter(title: "Chapter 6", duration: 1140),
        ]
        let snapshot = WidgetSnapshot(
            itemID: "b0",
            title: "Pride and Prejudice",
            author: "Jane Austen",
            progress: 0.5,
            timeLeft: 5400,
            isPlaying: false,
            updatedAt: Date(timeIntervalSinceReferenceDate: 2_000_000),
            chapterTitle: "Chapter 4",
            canSkip: false,
            skipBackSeconds: 10,
            skipForwardSeconds: 45,
            secondaryKind: .upNext,
            secondaryBooks: books,
            upcomingChapters: chapters
        )

        snapshot.save(to: container)
        XCTAssertEqual(WidgetSnapshot.load(from: container), snapshot)
        XCTAssertEqual(WidgetSnapshot.load(from: nil), .empty)

        XCTAssertNil(WidgetSnapshot.queueCoverURL(at: -1, in: container))
        XCTAssertNil(WidgetSnapshot.queueCoverURL(at: 4, in: container))
        for idx in 0..<WidgetSnapshot.maxSecondaryCount {
            let url = try XCTUnwrap(WidgetSnapshot.queueCoverURL(at: idx, in: container))
            XCTAssertEqual(url.lastPathComponent, "widget-queue-\(idx).jpg")
            try Data([0xFF, 0xD8, 0xFF]).write(to: url)
        }
        let primaryCover = try XCTUnwrap(WidgetSnapshot.coverURL(in: container))
        try Data([0xFF, 0xD8, 0xFF]).write(to: primaryCover)

        WidgetSnapshot.pruneQueueCovers(keeping: 2, in: container)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 0, in: container)!.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 1, in: container)!.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 2, in: container)!.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 3, in: container)!.path))

        WidgetSnapshot.removeAllFiles(in: container)
        XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.fileURL(in: container)!.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: primaryCover.path))
        for idx in 0..<WidgetSnapshot.maxSecondaryCount {
            XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: idx, in: container)!.path))
        }
        XCTAssertEqual(WidgetSnapshot.load(from: container), .empty)
    }

    func test_skipSymbolsAndDeepLinkURLsMatchWidgetContract() {
        for n in [5, 10, 15, 30, 45, 60, 75, 90] {
            XCTAssertEqual(WidgetSnapshot.skipSymbol(forward: false, seconds: n), "gobackward.\(n)")
            XCTAssertEqual(WidgetSnapshot.skipSymbol(forward: true, seconds: n), "goforward.\(n)")
        }
        XCTAssertEqual(WidgetSnapshot.skipSymbol(forward: false, seconds: 20), "gobackward")
        XCTAssertEqual(WidgetSnapshot.skipSymbol(forward: true, seconds: 120), "goforward")

        XCTAssertEqual(WidgetSnapshot.playerDeepLink.absoluteString, "spokenshelf://player")
        XCTAssertEqual(WidgetSnapshot.playerChaptersDeepLink.absoluteString, "spokenshelf://player/chapters")
        XCTAssertEqual(WidgetSnapshot.bookDeepLink(id: "li_abc123").absoluteString, "spokenshelf://book/li_abc123")
        XCTAssertEqual(WidgetSnapshot.bookDeepLink(id: "book with space").pathComponents, ["/", "book with space"])
        XCTAssertEqual(WidgetSnapshot.bookDeepLink(id: "book/with space").absoluteString, "spokenshelf://book/book%2Fwith%20space")

        // Display state & headings for active, idle Ready to resume, and Nothing playing
        XCTAssertTrue(WidgetSnapshot.empty.isNothingPlaying)
        XCTAssertFalse(WidgetSnapshot.empty.isReadyToResume)
        XCTAssertNil(WidgetSnapshot.empty.secondaryHeading)

        let idleWithBooks = WidgetSnapshot(
            itemID: nil,
            title: "",
            author: "",
            progress: 0,
            timeLeft: 0,
            isPlaying: false,
            updatedAt: .now,
            secondaryKind: .continueListening,
            secondaryBooks: [
                .init(id: "b1", title: "Emma", author: "Jane Austen", progress: 0.3, timeLeft: 4200, hasCover: true),
            ]
        )
        XCTAssertFalse(idleWithBooks.isNothingPlaying)
        XCTAssertTrue(idleWithBooks.isReadyToResume)
        XCTAssertEqual(idleWithBooks.secondaryHeading, "Ready to resume")

        var active = idleWithBooks
        active.itemID = "b0"
        active.secondaryKind = .upNext
        XCTAssertFalse(active.isReadyToResume)
        XCTAssertEqual(active.secondaryHeading, "Up Next")
        active.secondaryKind = .continueListening
        XCTAssertEqual(active.secondaryHeading, "Continue Listening")
        active.secondaryKind = .upcomingChapters
        active.secondaryBooks = []
        active.upcomingChapters = [.init(title: "Chapter 2", duration: 1500)]
        XCTAssertEqual(active.secondaryHeading, "Upcoming Chapters")
        XCTAssertEqual(active.secondaryItemCount, 1)

        XCTAssertEqual(WidgetSnapshot.leftText(5400), "1h 30m left")
        XCTAssertEqual(WidgetSnapshot.leftText(1500), "25m left")
        XCTAssertEqual(WidgetSnapshot.shortDurationText(5400), "1h 30m")
        XCTAssertEqual(WidgetSnapshot.shortDurationText(1500), "25m")
    }

    func test_publishWidgetSnapshotPrioritizesUpNextThenContinueListeningThenUpcomingChaptersAndIdleReadyToResume() async throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = try await makeSignedInDemoModel(widgetContainer: container)
        defer {
            model.player.teardown()
            model.queue.removeAll()
        }

        // 1. Idle state (no loaded book) with Continue Listening books -> Ready to resume
        let initialContinue = model.homeSections().continueListening
        XCTAssertGreaterThanOrEqual(initialContinue.count, 2, "demo library has multiple in-progress books")
        model.publishWidgetSnapshot(force: true)
        let idleContinue = WidgetSnapshot.load(from: container)
        XCTAssertNil(idleContinue.itemID)
        XCTAssertEqual(idleContinue.secondaryKind, .continueListening)
        XCTAssertEqual(idleContinue.secondaryBooks.map(\.id), Array(initialContinue.prefix(4).map(\.id)))
        XCTAssertEqual(idleContinue.upcomingChapters, [])

        // 2. Queuing books while idle switches secondary rows to Up Next automatically
        let unstarted = model.cache.books.filter { model.cache.progress(for: $0.id) == nil }
        XCTAssertGreaterThanOrEqual(unstarted.count, 5)
        for book in unstarted.prefix(5) {
            model.queue.append(book.id)
        }
        try await Task.sleep(for: .milliseconds(30))
        let idleQueued = WidgetSnapshot.load(from: container)
        XCTAssertNil(idleQueued.itemID)
        XCTAssertEqual(idleQueued.secondaryKind, .upNext)
        XCTAssertEqual(idleQueued.secondaryBooks.count, 4, "capped at 4 secondary books")
        XCTAssertEqual(idleQueued.secondaryBooks.map(\.id), Array(unstarted.prefix(4).map(\.id)))

        // 3. Load a multi-chapter book while Up Next is populated -> Up Next wins, excluding loaded book if queued
        let activeBook = try XCTUnwrap(initialContinue.first)
        model.queue.playNext(activeBook.id)
        await model.player.load(item: activeBook)
        XCTAssertGreaterThanOrEqual(model.player.chapters.count, 3, "loaded book has chapters")
        model.publishWidgetSnapshot(force: true)

        let activeWithQueue = WidgetSnapshot.load(from: container)
        XCTAssertEqual(activeWithQueue.itemID, activeBook.id)
        XCTAssertEqual(activeWithQueue.chapterTitle, model.player.currentChapter?.title)
        XCTAssertEqual(activeWithQueue.secondaryKind, .upNext)
        XCTAssertFalse(activeWithQueue.secondaryBooks.map(\.id).contains(activeBook.id), "loaded book excluded from Up Next")
        XCTAssertEqual(activeWithQueue.secondaryBooks.map(\.id), Array(unstarted.prefix(4).map(\.id)))
        XCTAssertEqual(activeWithQueue.upcomingChapters, [])

        // 4. Empty Up Next while other Continue Listening books exist -> Continue Listening excluding loaded book
        model.queue.removeAll()
        try await Task.sleep(for: .milliseconds(30))
        let activeWithContinue = WidgetSnapshot.load(from: container)
        let expectedContinue = model.homeSections().continueListening.filter { $0.id != activeBook.id }
        XCTAssertFalse(expectedContinue.isEmpty)
        XCTAssertEqual(activeWithContinue.secondaryKind, .continueListening)
        XCTAssertEqual(activeWithContinue.secondaryBooks.map(\.id), Array(expectedContinue.prefix(4).map(\.id)))
        XCTAssertFalse(activeWithContinue.secondaryBooks.map(\.id).contains(activeBook.id))
        XCTAssertEqual(activeWithContinue.upcomingChapters, [])

        // 5. Remove remaining Continue Listening books -> fallback to Upcoming Chapters after current chapter
        for other in expectedContinue {
            model.removeFromContinue(other)
        }
        model.player.seekToChapter(model.player.chapters[0])
        model.publishWidgetSnapshot(force: true)

        let activeWithChapters = WidgetSnapshot.load(from: container)
        let expectedChapters = Array(model.player.chapters.dropFirst(1).prefix(4))
        XCTAssertEqual(activeWithChapters.chapterTitle, model.player.chapters[0].title)
        XCTAssertEqual(activeWithChapters.secondaryKind, .upcomingChapters)
        XCTAssertEqual(activeWithChapters.secondaryBooks, [])
        XCTAssertEqual(activeWithChapters.upcomingChapters.map(\.title), expectedChapters.map(\.title))
        for (actual, expected) in zip(activeWithChapters.upcomingChapters, expectedChapters) {
            XCTAssertEqual(actual.duration, expected.duration, accuracy: 0.5)
        }
    }

    func test_canSkipIntervalsSpeedAdjustedTimeAndSyncTriggerImmediateSnapshotUpdates() async throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = try await makeSignedInDemoModel(widgetContainer: container)
        defer { model.player.teardown() }

        let books = model.homeSections().continueListening
        let active = try XCTUnwrap(books.first)
        for other in books.dropFirst() {
            model.removeFromContinue(other)
        }
        await model.player.load(item: active)
        model.player.seekToChapter(model.player.chapters[0])
        model.publishWidgetSnapshot(force: true)

        let baseline = WidgetSnapshot.load(from: container)
        XCTAssertTrue(baseline.canSkip)
        XCTAssertEqual(baseline.skipBackSeconds, 15)
        XCTAssertEqual(baseline.skipForwardSeconds, 30)

        // Player Lock hides skip controls
        model.isPlayerLocked = true
        XCTAssertFalse(WidgetSnapshot.load(from: container).canSkip)
        model.isPlayerLocked = false
        XCTAssertTrue(WidgetSnapshot.load(from: container).canSkip)

        // limitLockScreenControls hides skip controls
        model.settings.limitLockScreenControls = true
        XCTAssertFalse(WidgetSnapshot.load(from: container).canSkip)
        model.settings.limitLockScreenControls = false
        XCTAssertTrue(WidgetSnapshot.load(from: container).canSkip)

        // Skip intervals reflect configured seconds
        model.settings.skipBackInterval = 10
        model.settings.skipForwardInterval = 45
        let customSkip = WidgetSnapshot.load(from: container)
        XCTAssertEqual(customSkip.skipBackSeconds, 10)
        XCTAssertEqual(customSkip.skipForwardSeconds, 45)

        // speedAdjustedTime adjusts primary timeLeft and upcoming chapter durations
        let unadjustedTimeLeft = customSkip.timeLeft
        let unadjustedFirstChapter = try XCTUnwrap(customSkip.upcomingChapters.first?.duration)
        model.player.setRate(2.0)
        model.settings.speedAdjustedTime = true
        let adjusted = WidgetSnapshot.load(from: container)
        XCTAssertEqual(adjusted.timeLeft, unadjustedTimeLeft / 2.0, accuracy: 1.0)
        XCTAssertEqual(try XCTUnwrap(adjusted.upcomingChapters.first?.duration), unadjustedFirstChapter / 2.0, accuracy: 1.0)

        // syncNow republishes snapshot
        WidgetSnapshot.removeAllFiles(in: container)
        XCTAssertEqual(WidgetSnapshot.load(from: container), .empty)
        await model.syncNow()
        XCTAssertEqual(WidgetSnapshot.load(from: container).itemID, active.id)
    }

    func test_primary360pxAndQueue120pxJPEGsAreDownsampledPrunedAndDeletedOnSignOutAndAccountRemoval() async throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = try await makeSignedInDemoModel(widgetContainer: container)
        defer {
            model.player.teardown()
            model.queue.removeAll()
        }

        let books = Array(model.cache.books.filter { $0.coverToken != nil }.prefix(4))
        XCTAssertEqual(books.count, 4)
        let active = books[0]
        let queuedWithCovers = Array(books[1...2])
        let queuedUncached = books[3]

        // Load high-resolution covers into CoverImageCache for active + 2 queued books (leaving 3rd uncached)
        CoverImageCache.shared.removeAll()
        let activeCoverURL = try XCTUnwrap(LibraryService.coverURL(for: active))
        _ = await CoverImageCache.shared.load(activeCoverURL, maxPixel: 1200)
        for book in queuedWithCovers {
            let url = try XCTUnwrap(LibraryService.coverURL(for: book))
            _ = await CoverImageCache.shared.load(url, maxPixel: 1200)
        }

        await model.player.load(item: active)
        for book in queuedWithCovers + [queuedUncached] {
            model.queue.append(book.id)
        }
        model.publishWidgetSnapshot(force: true)

        let snapshot = WidgetSnapshot.load(from: container)
        XCTAssertEqual(snapshot.secondaryKind, .upNext)
        XCTAssertEqual(snapshot.secondaryBooks.map(\.id), (queuedWithCovers + [queuedUncached]).map(\.id))
        XCTAssertEqual(snapshot.secondaryBooks.map(\.hasCover), [true, true, false])

        // Primary JPEG is capped at <= 360px
        let primaryJPEG = try XCTUnwrap(WidgetSnapshot.coverURL(in: container))
        let primaryDims = try pixelDimensions(of: primaryJPEG)
        XCTAssertLessThanOrEqual(max(primaryDims.width, primaryDims.height), 360)
        XCTAssertGreaterThan(max(primaryDims.width, primaryDims.height), 120)

        // Queue JPEGs 0 & 1 are capped at <= 120px; index 2 (uncached) has no stale file
        for idx in 0..<2 {
            let queueJPEG = try XCTUnwrap(WidgetSnapshot.queueCoverURL(at: idx, in: container))
            let dims = try pixelDimensions(of: queueJPEG)
            XCTAssertLessThanOrEqual(max(dims.width, dims.height), 120)
            XCTAssertGreaterThan(max(dims.width, dims.height), 0)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 2, in: container)!.path))

        // Shrinking the queue prunes unused higher-index thumbnails
        model.queue.remove(queuedWithCovers[1].id)
        model.queue.remove(queuedUncached.id)
        model.publishWidgetSnapshot(force: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 0, in: container)!.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 1, in: container)!.path))

        // Sign-out deletes snapshot JSON + primary JPEG + all queue JPEGs (and stays clean across async ticks)
        model.signOut()
        try await Task.sleep(for: .milliseconds(40))
        assertContainerEmpty(container)

        // Account removal (prepareToBeReplaced(erasing: true)) also deletes all snapshot JSON + JPEGs
        let secondModel = try await makeSignedInDemoModel(widgetContainer: container)
        defer { secondModel.player.teardown() }
        await secondModel.player.load(item: active)
        secondModel.queue.append(queuedWithCovers[0].id)
        secondModel.publishWidgetSnapshot(force: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WidgetSnapshot.fileURL(in: container)!.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryJPEG.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: 0, in: container)!.path))

        secondModel.prepareToBeReplaced(erasing: true)
        try await Task.sleep(for: .milliseconds(40))
        assertContainerEmpty(container)
    }

    func test_projectedTimelineAndUnchangedPublishAvoidRedundantDiskWrites() async throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let playing = WidgetSnapshot(
            itemID: "b1",
            title: "Emma",
            author: "Jane Austen",
            progress: 0.25,
            timeLeft: 1800,
            isPlaying: true,
            updatedAt: t0,
            progressPerSecond: 1.0 / 2400.0,
            timeLeftPerSecond: 1.0
        )
        let later = playing.at(t0.addingTimeInterval(300))
        XCTAssertEqual(later.timeLeft, 1500, accuracy: 0.5)
        XCTAssertEqual(later.progress, 0.25 + 300.0 / 2400.0, accuracy: 0.0001)
        XCTAssertFalse(later.looksDifferent(from: playing), "steady playback matches projection")
        XCTAssertEqual(playing.moments(from: t0).count, 32)

        var jumped = later
        jumped.timeLeft -= 120
        XCTAssertTrue(jumped.looksDifferent(from: playing), "jump diverges from projection")

        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = try await makeSignedInDemoModel(widgetContainer: container)
        defer {
            model.player.teardown()
            model.queue.removeAll()
        }

        let books = Array(model.cache.books.filter { $0.coverToken != nil }.prefix(3))
        CoverImageCache.shared.removeAll()
        for book in books {
            if let url = LibraryService.coverURL(for: book) {
                _ = await CoverImageCache.shared.load(url, maxPixel: 1200)
            }
        }
        await model.player.load(item: books[0])
        model.queue.append(books[1].id)
        model.queue.append(books[2].id)
        model.publishWidgetSnapshot(force: true)

        let snapURL = try XCTUnwrap(WidgetSnapshot.fileURL(in: container))
        let queue0URL = try XCTUnwrap(WidgetSnapshot.queueCoverURL(at: 0, in: container))
        let snapInodeBefore = try FileManager.default.attributesOfItem(atPath: snapURL.path)[.systemFileNumber] as? UInt64
        let queueInodeBefore = try FileManager.default.attributesOfItem(atPath: queue0URL.path)[.systemFileNumber] as? UInt64

        for _ in 0..<5 {
            model.publishWidgetSnapshot()
        }
        let snapInodeAfter = try FileManager.default.attributesOfItem(atPath: snapURL.path)[.systemFileNumber] as? UInt64
        let queueInodeAfter = try FileManager.default.attributesOfItem(atPath: queue0URL.path)[.systemFileNumber] as? UInt64
        XCTAssertEqual(snapInodeBefore, snapInodeAfter, "unchanged snapshot must not atomically rewrite JSON")
        XCTAssertEqual(queueInodeBefore, queueInodeAfter, "unchanged queue cover must not atomically rewrite JPEG")
    }

    private func makeSignedInDemoModel(widgetContainer: URL) async throws -> AppModel {
        let model = AppModel(isDemo: true)
        model.widgetContainerURL = widgetContainer
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        return model
    }

    private func pixelDimensions(of url: URL) throws -> (width: Int, height: Int) {
        let data = try Data(contentsOf: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
        return (width, height)
    }

    private func assertContainerEmpty(_ container: URL, line: UInt = #line) {
        XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.fileURL(in: container)!.path), line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.coverURL(in: container)!.path), line: line)
        for idx in 0..<WidgetSnapshot.maxSecondaryCount {
            XCTAssertFalse(FileManager.default.fileExists(atPath: WidgetSnapshot.queueCoverURL(at: idx, in: container)!.path), line: line)
        }
    }

    private func makeTempContainer() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("widget-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
