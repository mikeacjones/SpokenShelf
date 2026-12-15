import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// What Home's downloading indicator shows.
final class DownloadsInProgressTests: XCTestCase {
    private func record(_ id: String, _ status: DownloadRecord.Status, done: Int64 = 0, of total: Int64? = 100, error: String? = nil,
                        started: TimeInterval = 0) -> DownloadRecord {
        DownloadRecord(id: id, title: "Book \(id)", author: "A", duration: 10, fileName: "\(id).mp3", remoteURL: "https://example.com/\(id)",
                       totalBytes: total, downloadedBytes: done, status: status, lastError: error,
                       startedAt: Date(timeIntervalSince1970: started), completedAt: status == .completed ? .now : nil)
    }

    func test_onlyWhatIsNotFinishedCountsOldestFirst() {
        let all = [record("done", .completed, done: 100), record("b", .queued, started: 2), record("a", .downloading, done: 40, started: 1)]
        let inProgress = DownloadsInProgress(all)
        XCTAssertEqual(inProgress.records.map(\.id), ["a", "b"])
        XCTAssertFalse(inProgress.isEmpty)
        XCTAssertTrue(DownloadsInProgress([record("done", .completed, done: 100)]).isEmpty, "with every download in, there is nothing to show")
        XCTAssertTrue(DownloadsInProgress([]).isEmpty)
    }

    func test_theStateIsDownloadingWhileAnyMovesElseFailedElsePaused() {
        XCTAssertEqual(DownloadsInProgress([record("a", .paused), record("b", .queued)]).state, .downloading, "one waiting its turn is still under way")
        XCTAssertEqual(DownloadsInProgress([record("a", .failed), record("b", .downloading)]).state, .downloading)
        XCTAssertEqual(DownloadsInProgress([record("a", .paused), record("b", .failed)]).state, .failed)
        XCTAssertEqual(DownloadsInProgress([record("a", .paused)]).state, .paused)
    }

    func test_progressIsBySizeWhenEverySizeIsKnown() {
        // A large book a quarter in and a small one finished but for a little.
        let bySize = DownloadsInProgress([record("big", .downloading, done: 250, of: 1000), record("small", .downloading, done: 90, of: 100)])
        XCTAssertEqual(bySize.progress, 340.0 / 1100.0, accuracy: 0.001)
        // One size unknown: the average of each one's own progress.
        let mixed = DownloadsInProgress([record("big", .downloading, done: 250, of: 1000), record("unknown", .queued, done: 0, of: nil)])
        XCTAssertEqual(mixed.progress, (mixed.records[0].progress + mixed.records[1].progress) / 2, accuracy: 0.001)
        XCTAssertEqual(DownloadsInProgress([]).progress, 0)
        // More reported than the size (a retry that restarted): never past the end.
        XCTAssertLessThanOrEqual(DownloadsInProgress([record("odd", .downloading, done: 500, of: 100)]).progress, 1)
    }

    func test_eachLineSaysWhatIsHappeningToThatBook() {
        XCTAssertEqual(DownloadsInProgress.detail(record("a", .queued)), "Waiting")
        XCTAssertTrue(DownloadsInProgress.detail(record("a", .downloading, done: 40_000_000, of: 100_000_000)).contains("of"))
        XCTAssertTrue(DownloadsInProgress.detail(record("a", .paused, done: 40_000_000, of: 100_000_000)).hasPrefix("Paused"))
        XCTAssertEqual(DownloadsInProgress.detail(record("a", .failed, error: "No connection")), "Failed: No connection")
        XCTAssertEqual(DownloadsInProgress.detail(record("a", .failed)), "Failed")
        // Waiting to try again says why; a transfer bringing nothing in says so.
        XCTAssertEqual(DownloadsInProgress.detail(record("a", .queued, error: "Server returned HTTP 503; retrying")), "Trying again · Server returned HTTP 503; retrying")
        XCTAssertEqual(DownloadsInProgress.detail(record("a", .downloading, done: 0, of: 100_000_000, error: "Server returned HTTP 503; retrying")), "Trying again · Server returned HTTP 503; retrying")
        XCTAssertEqual(DownloadsInProgress.detail(record("a", .downloading, done: 40_000_000, of: 100_000_000, error: "Received 40 of 100 bytes; retrying"), quietFor: 30), "Trying again · Received 40 of 100 bytes; retrying")
        XCTAssertTrue(DownloadsInProgress.detail(record("a", .downloading, done: 40_000_000, of: 100_000_000), quietFor: 30).hasPrefix("Nothing coming in"))
        XCTAssertFalse(DownloadsInProgress.detail(record("a", .downloading, done: 40_000_000, of: 100_000_000), quietFor: 5).hasPrefix("Nothing"))
    }

    func test_whatVoiceOverSays() {
        XCTAssertEqual(DownloadsInProgress([record("a", .downloading, done: 50), record("b", .queued)]).spoken, "2 downloading, 25 percent")
        XCTAssertEqual(DownloadsInProgress([record("a", .paused)]).spoken, "1 download paused")
        XCTAssertEqual(DownloadsInProgress([record("a", .failed)]).spoken, "1 download failed")
    }
}
