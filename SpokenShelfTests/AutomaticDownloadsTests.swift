import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import ShelfCore

/// The automatic download rules through `AutomaticDownloads` alone: a
/// download store in a temporary folder, a library cache over a temporary
/// database, and a list of what the rules asked to start. No app model,
/// no server.
@MainActor
final class AutomaticDownloadsTests: XCTestCase {
    private var tempDir: URL!
    private var database: LibraryDatabase!
    private var store: DownloadStore!
    private var freeSpace: Int64? = 100_000_000_000
    private var started: [String] = []

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try LibraryDatabase.temporary()
        store = DownloadStore(directory: tempDir.appendingPathComponent("Downloads"), freeSpaceProvider: { [unowned self] in self.freeSpace })
        started = []
        freeSpace = 100_000_000_000
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Fixtures

    private func book(_ id: String, size: Int64? = 1_000_000) -> ShelfCore.LibraryItem {
        var json: [String: Any] = ["id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0,
                                   "media": ["id": "m\(id)", "duration": 3600, "metadata": ["title": "Book \(id)", "authorName": "A"]]]
        if let size { json["size"] = size }
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func finished(_ id: String, at date: Date) -> MediaProgress {
        MediaProgress(id: id, libraryItemId: id, episodeId: nil, duration: 3600, progress: 1, currentTime: 3600, isFinished: true,
                      hideFromContinueListening: nil, lastUpdate: 1, startedAt: nil, finishedAt: Int64(date.timeIntervalSince1970 * 1000))
    }

    /// The rules over a library of `ids`, in one series in that order.
    private func makeRules(
        books ids: [String] = ["1", "2", "3"],
        progress: [MediaProgress] = [],
        _ rules: AutomaticDownloads.Rules = .init(onPlay: false, nextInSeries: .off, removeFinished: .never)
    ) throws -> AutomaticDownloads {
        try database.replaceLibraries([Library(id: "lib", name: "Books", mediaType: "book", displayOrder: 1)])
        try database.upsertBooks(ids.map { book($0) })
        try database.replaceSeries(libraryID: "lib", [
            SeriesEntry(id: "s", libraryId: "lib", name: "S", nameIgnorePrefix: nil, addedAt: nil,
                        books: ids.enumerated().map { SeriesBook(bookID: $1, sequence: "\($0 + 1)") }),
        ])
        try database.upsertProgress(progress, replacingAll: true)
        let defaults = UserDefaults(suiteName: "automatic-downloads-\(UUID().uuidString)")!
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir.appendingPathComponent("Progress")), defaults: defaults)
        let automatic = AutomaticDownloads(store: store, cache: cache)
        automatic.rules = rules
        automatic.start = { [unowned self] in self.started.append($0.id) }
        return automatic
    }

    /// A completed download of `id` with one small file on disk.
    private func seedDownload(_ id: String, at downloaded: Date = Date(timeIntervalSince1970: 0),
                              status: DownloadRecord.Status = .completed) throws {
        let part = DownloadPart(index: 1, fileName: "\(id).mp3", startOffset: 0, duration: 10, totalBytes: 100, downloadedBytes: 100,
                                state: .complete, remoteURL: "https://example.com/\(id)", expectedBytes: 100)
        var record = DownloadRecord(id: id, title: "Book \(id)", author: "A", duration: 10, fileName: part.fileName,
                                    remoteURL: part.remoteURL ?? "", totalBytes: nil, downloadedBytes: 0, status: status,
                                    lastError: nil, startedAt: downloaded, completedAt: .now, parts: [part])
        record.recomputeBytes()
        store.upsert(record)
        try Data(repeating: 0x5A, count: 100).write(to: store.localURL(for: part))
    }

    // MARK: Download on play

    func test_aBookThatStartsStreamingIsDownloadedWhenTheRuleIsOn() throws {
        let rules = try makeRules(.init(onPlay: true))
        rules.bookStartedStreaming(book("1"))
        XCTAssertEqual(started, ["1"])
    }

    func test_nothingIsDownloadedOnPlayWhenTheRuleIsOff() throws {
        let rules = try makeRules(.init(onPlay: false))
        rules.bookStartedStreaming(book("1"))
        XCTAssertEqual(started, [])
    }

    func test_aBookThatAlreadyHasADownloadIsNotStartedAgain() throws {
        let rules = try makeRules(.init(onPlay: true))
        try seedDownload("1")
        rules.bookStartedStreaming(book("1"))
        XCTAssertEqual(started, [])
    }

    // MARK: Next in series

    func test_nextInSeriesWaitsForTheChosenPointAndIsAskedOnce() throws {
        let rules = try makeRules(.init(onPlay: false, nextInSeries: .atEighty))
        rules.playbackAdvanced(in: book("1"), progress: 0.79)
        XCTAssertEqual(started, [], "not before 80%")
        rules.playbackAdvanced(in: book("1"), progress: 0.8)
        XCTAssertEqual(started, ["2"], "only the next book, not the rest of the series")
        rules.playbackAdvanced(in: book("1"), progress: 0.95)
        XCTAssertEqual(started, ["2"], "once per book, however often playback reports in")
    }

    func test_eachSettingHasItsOwnThreshold() throws {
        for (setting, before, at) in [(NextInSeriesDownload.atStart, nil, 0.0), (.atHalf, 0.49, 0.5), (.atEighty, 0.79, 0.8)] as [(NextInSeriesDownload, Double?, Double)] {
            started = []
            let rules = try makeRules(.init(onPlay: false, nextInSeries: setting))
            if let before {
                rules.playbackAdvanced(in: book("1"), progress: before)
                XCTAssertEqual(started, [], "\(setting) at \(before)")
            }
            rules.playbackAdvanced(in: book("1"), progress: at)
            XCTAssertEqual(started, ["2"], "\(setting) at \(at)")
        }
    }

    func test_offNeverAsksAndAChangeTakesEffectInTheBookThatIsPlaying() throws {
        let rules = try makeRules(.init(onPlay: false, nextInSeries: .off))
        rules.playbackAdvanced(in: book("1"), progress: 0.99)
        XCTAssertEqual(started, [])
        rules.rules.nextInSeries = .atStart
        rules.playbackAdvanced(in: book("1"), progress: 0.99)
        XCTAssertEqual(started, ["2"])
    }

    func test_nothingIsAskedForTheLastBookOrOneAlreadyDownloaded() throws {
        let rules = try makeRules(.init(onPlay: false, nextInSeries: .atStart))
        rules.playbackAdvanced(in: book("3"), progress: 0.5)
        XCTAssertEqual(started, [], "the last book of the series has no next")
        try seedDownload("2")
        rules.playbackAdvanced(in: book("1"), progress: 0.5)
        XCTAssertEqual(started, [], "the next book is already on the device")
    }

    func test_progressThatIsNotANumberNeverTriggers() throws {
        let rules = try makeRules(.init(onPlay: false, nextInSeries: .atStart))
        rules.playbackAdvanced(in: book("1"), progress: .nan)
        XCTAssertEqual(started, [])
    }

    // MARK: Low storage

    func test_anAutomaticDownloadThatWouldLeaveTooLittleSpaceIsBlockedWithAReason() throws {
        let rules = try makeRules(.init(onPlay: true))
        freeSpace = 1_500_000_000
        rules.bookStartedStreaming(book("1", size: 600_000_000))
        XCTAssertEqual(started, [], "600 MB would leave less than 1 GB free")
        XCTAssertEqual(rules.blockedByLowStorage, ["1"])

        // Room again: the next automatic request goes through and clears it.
        freeSpace = 10_000_000_000
        rules.request(book("1", size: 600_000_000))
        XCTAssertEqual(started, ["1"])
        XCTAssertEqual(rules.blockedByLowStorage, [])
    }

    func test_theListenerStartingTheDownloadThemselvesClearsTheBlock() throws {
        let rules = try makeRules(.init(onPlay: true))
        freeSpace = 1_500_000_000
        rules.request(book("1", size: 600_000_000))
        XCTAssertEqual(rules.blockedByLowStorage, ["1"])
        rules.listenerRequested("1")
        XCTAssertEqual(rules.blockedByLowStorage, [])
        XCTAssertEqual(started, [], "the rules do not start it; the listener's own download does")
    }

    func test_unknownSizeOrUnknownFreeSpaceDoesNotBlock() throws {
        let rules = try makeRules(.init(onPlay: true))
        freeSpace = 1
        rules.request(book("1", size: nil))
        freeSpace = nil
        rules.request(book("2", size: 600_000_000))
        XCTAssertEqual(started, ["1", "2"])
        XCTAssertEqual(rules.blockedByLowStorage, [])
    }

    func test_theNextInSeriesIsBlockedByLowStorageToo() throws {
        let rules = try makeRules(.init(onPlay: false, nextInSeries: .atStart))
        freeSpace = 1_000_500_000
        rules.playbackAdvanced(in: book("1"), progress: 0.1)
        XCTAssertEqual(started, [])
        XCTAssertEqual(rules.blockedByLowStorage, ["2"])
    }

    // MARK: Removing finished books

    func test_finishedDownloadsAreRemovedAfterTheDelayButNeverTheLoadedBook() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let twoDaysAgo = now.addingTimeInterval(-2 * 24 * 3600)
        let anHourAgo = now.addingTimeInterval(-3600)
        let rules = try makeRules(
            progress: [finished("1", at: twoDaysAgo), finished("2", at: anHourAgo), finished("3", at: twoDaysAgo)],
            .init(onPlay: false, nextInSeries: .off, removeFinished: .afterOneDay)
        )
        try seedDownload("1"); try seedDownload("2"); try seedDownload("3")

        XCTAssertEqual(rules.removeFinished(loadedItemID: "3", now: now), ["1"], "past the delay and not loaded")
        XCTAssertNil(store.record(for: "1"))
        XCTAssertNotNil(store.record(for: "2"), "finished an hour ago: kept for a day")
        XCTAssertNotNil(store.record(for: "3"), "the loaded book is never removed")
    }

    func test_neverKeepsFinishedDownloadsAndImmediatelyRemovesThemAtOnce() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let rules = try makeRules(progress: [finished("1", at: now)], .init(onPlay: false, nextInSeries: .off, removeFinished: .never))
        try seedDownload("1")
        XCTAssertEqual(rules.removeFinished(loadedItemID: nil, now: now.addingTimeInterval(365 * 24 * 3600)), [])
        rules.rules.removeFinished = .immediately
        XCTAssertEqual(rules.removeFinished(loadedItemID: nil, now: now), ["1"])
    }

    func test_anUnfinishedBookIsNeverRemoved() throws {
        let rules = try makeRules(.init(onPlay: false, nextInSeries: .off, removeFinished: .immediately))
        try seedDownload("1")
        XCTAssertEqual(rules.removeFinished(loadedItemID: nil), [])
        XCTAssertNotNil(store.record(for: "1"))
    }

    func test_sevenDaysMeansSevenDays() throws {
        let finishedAt = Date(timeIntervalSince1970: 2_000_000)
        let rules = try makeRules(progress: [finished("1", at: finishedAt)], .init(onPlay: false, nextInSeries: .off, removeFinished: .afterSevenDays))
        try seedDownload("1")
        XCTAssertEqual(rules.removeFinished(loadedItemID: nil, now: finishedAt.addingTimeInterval(6 * 86400)), [])
        XCTAssertEqual(rules.removeFinished(loadedItemID: nil, now: finishedAt.addingTimeInterval(7 * 86400)), ["1"])
    }

    /// A whole series downloaded to hear again: its books were finished
    /// long ago, and must not be cleared away at the next sweep.
    func test_aBookAlreadyFinishedWhenItWasDownloadedIsKept() throws {
        let finishedAt = Date(timeIntervalSince1970: 1_000_000)
        let downloaded = finishedAt.addingTimeInterval(90 * 24 * 3600)
        let rules = try makeRules(progress: [finished("1", at: finishedAt)], .init(onPlay: false, nextInSeries: .off, removeFinished: .immediately))
        try seedDownload("1", at: downloaded)
        XCTAssertEqual(rules.removeFinished(loadedItemID: nil, now: downloaded.addingTimeInterval(30 * 24 * 3600)), [])
        XCTAssertNotNil(store.record(for: "1"))
    }

    func test_aDownloadStillTransferringIsLeftToTheManager() throws {
        let rules = try makeRules(progress: [finished("1", at: .distantPast)], .init(onPlay: false, nextInSeries: .off, removeFinished: .immediately))
        try seedDownload("1", status: .downloading)
        XCTAssertEqual(rules.removeFinished(loadedItemID: nil), [])
        XCTAssertEqual(rules.removeAllFinished(loadedItemID: nil), [])
        XCTAssertNotNil(store.record(for: "1"))
    }

    /// Making room is the listener's own asking: it takes every finished
    /// book, longest finished first, whenever it was downloaded and
    /// whatever the delay, but never the loaded book or an unfinished one.
    func test_makingRoomTakesEveryFinishedBookButTheLoadedOne() throws {
        let rules = try makeRules(books: ["old", "newer", "again", "loaded", "unfinished"], progress: [
            finished("old", at: Date(timeIntervalSince1970: 100)), finished("newer", at: Date(timeIntervalSince1970: 200)),
            finished("again", at: Date(timeIntervalSince1970: 300)), finished("loaded", at: Date(timeIntervalSince1970: 50)),
        ])
        for id in ["old", "newer", "loaded", "unfinished"] { try seedDownload(id) }
        try seedDownload("again", at: Date(timeIntervalSince1970: 1000))
        let finishedBytes = try ["old", "newer", "again"].reduce(Int64(0)) { try $0 + store.bytesOnDisk(for: XCTUnwrap(store.record(for: $1))) }
        XCTAssertEqual(rules.reclaimableBytes(loadedItemID: "loaded"), finishedBytes)
        XCTAssertEqual(rules.removeAllFinished(loadedItemID: "loaded"), ["old", "newer", "again"])
        XCTAssertNotNil(store.record(for: "loaded"))
        XCTAssertNotNil(store.record(for: "unfinished"))
        XCTAssertEqual(rules.reclaimableBytes(loadedItemID: "loaded"), 0)
    }
}
