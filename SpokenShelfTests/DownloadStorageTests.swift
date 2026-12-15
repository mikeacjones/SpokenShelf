import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class DownloadStorageTests: XCTestCase {
    private var tempDir: URL!
    private var store: DownloadStore!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = DownloadStore(directory: tempDir.appendingPathComponent("Downloads"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Adds a completed book whose files are `sizes` bytes long.
    @discardableResult
    private func seedBook(_ id: String, sizes: [Int], status: DownloadRecord.Status = .completed, writeFiles: Bool = true) throws -> DownloadRecord {
        let parts = sizes.enumerated().map { n, size in
            DownloadPart(
                index: n + 1,
                fileName: "\(id) - \(n + 1).mp3",
                startOffset: Double(n) * 10,
                duration: 10,
                totalBytes: Int64(size),
                downloadedBytes: status == .completed ? Int64(size) : 0,
                state: status == .completed ? .complete : .queued,
                remoteURL: "https://example.com/\(id)/\(n + 1)",
                expectedBytes: Int64(size)
            )
        }
        var record = DownloadRecord(
            id: id,
            title: "Title \(id)",
            author: "Author",
            duration: Double(sizes.count) * 10,
            fileName: parts[0].fileName,
            remoteURL: parts[0].remoteURL ?? "",
            totalBytes: nil,
            downloadedBytes: 0,
            status: status,
            lastError: nil,
            startedAt: Date(timeIntervalSince1970: 0),
            completedAt: status == .completed ? .now : nil,
            parts: parts
        )
        record.recomputeBytes()
        store.upsert(record)
        if writeFiles {
            for (part, size) in zip(parts, sizes) {
                try Data(repeating: 0x5A, count: size).write(to: store.localURL(for: part))
            }
        }
        return record
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(name).path)
    }

    func test_theSpaceUsedIsMeasuredAgainWhenADownloadComesOrGoes() throws {
        let partial = try seedBook("partial", sizes: [2_000_000], status: .paused)
        try seedBook("done", sizes: [200_000])
        let both = store.totalBytesOnDisk
        try Data(repeating: 1, count: 3_000_000).write(to: store.localURL(for: partial.resolvedParts[0]))
        XCTAssertEqual(store.totalBytesOnDisk, both, "not walked again for bytes arriving")
        store.remove(id: "partial")
        XCTAssertLessThan(store.totalBytesOnDisk, 1_000_000, "a partial download deleted no longer counts")
    }

    /// One record that cannot be read used to cost every download its
    /// record, and then, at the sweep for unclaimed files, its audio.
    func test_oneUnreadableRecordDoesNotLoseTheOthersOrTheirFiles() throws {
        try seedBook("good", sizes: [1000])
        try seedBook("other", sizes: [2000])
        let file = store.directory.appendingPathComponent(DownloadStore.metadataFileName)
        var list = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        list.append(["id": "broken", "title": 7])       // not a record
        try JSONSerialization.data(withJSONObject: list).write(to: file)
        try Data("audio".utf8).write(to: store.directory.appendingPathComponent("broken - 1.mp3"))

        let reopened = DownloadStore(directory: store.directory)
        XCTAssertEqual(Set(reopened.records.keys), ["good", "other"], "the readable records are kept")
        XCTAssertTrue(reopened.couldNotReadRecords)
        reopened.sweepOrphans()
        XCTAssertTrue(exists("good - 1.mp3"))
        XCTAssertTrue(exists("broken - 1.mp3"), "a file that may belong to the unreadable record is left alone")
    }

    func test_aFileThatIsNotAListOfRecordsLeavesTheAudioAlone() throws {
        try seedBook("good", sizes: [1000])
        try Data("not json".utf8).write(to: store.directory.appendingPathComponent(DownloadStore.metadataFileName))
        let reopened = DownloadStore(directory: store.directory)
        XCTAssertTrue(reopened.records.isEmpty)
        reopened.sweepOrphans()
        XCTAssertTrue(exists("good - 1.mp3"), "nothing is deleted on the evidence of a file that could not be read")
    }

    func test_aFailedOrPausedDownloadIsNotCountedAsHereOrComing() throws {
        try seedBook("done", sizes: [10])
        try seedBook("failed", sizes: [10], status: .failed)
        try seedBook("paused", sizes: [10], status: .paused)
        try seedBook("going", sizes: [10], status: .downloading)
        XCTAssertEqual(store.record(for: "done")?.isHereOrComing, true)
        XCTAssertEqual(store.record(for: "going")?.isHereOrComing, true)
        XCTAssertEqual(store.record(for: "failed")?.isHereOrComing, false, "so a series menu offers it again")
        XCTAssertEqual(store.record(for: "paused")?.isHereOrComing, false)
    }

    // MARK: Orphans

    func test_orphanSweepRemovesUnreferencedFilesAndDanglingRecords() throws {
        try seedBook("good", sizes: [100, 100])
        let broken = try seedBook("broken", sizes: [100, 100])
        try FileManager.default.removeItem(at: store.localURL(for: broken.resolvedParts[1]))
        try seedBook("partial", sizes: [100, 100], status: .paused, writeFiles: false)
        try Data("x".utf8).write(to: store.localURL(for: try XCTUnwrap(store.record(for: "partial")).resolvedParts[0]))
        store.saveResumeData(Data("r".utf8), recordID: "partial", partIndex: 2)
        store.saveResumeData(Data("r".utf8), recordID: "gone", partIndex: 1)
        let resumeKept = store.resumeDataURL(recordID: "partial", partIndex: 2)
        let resumeStale = store.resumeDataURL(recordID: "gone", partIndex: 1)
        try Data("orphan".utf8).write(to: store.directory.appendingPathComponent("Old Book - 1234.m4b"))
        try Data("orphan".utf8).write(to: store.directory.appendingPathComponent("leftover.mp3"))
        let folder = store.directory.appendingPathComponent("User Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let result = store.sweepOrphans()

        XCTAssertEqual(result.removedRecords, ["broken"])
        XCTAssertEqual(result.removedFiles, ["Old Book - 1234.m4b", "leftover.mp3"])
        XCTAssertNil(store.record(for: "broken"))
        XCTAssertFalse(exists("broken - 1.mp3"), "a dangling record's remaining files go too")
        XCTAssertTrue(store.isComplete("good"))
        XCTAssertTrue(exists("partial - 1.mp3"), "a paused book's finished file is referenced")
        XCTAssertTrue(exists("downloads.json"))
        XCTAssertTrue(exists("User Folder"), "folders are left alone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: resumeKept.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeStale.path))

        let reloaded = DownloadStore(directory: store.directory)
        XCTAssertNil(reloaded.record(for: "broken"), "the removal is persisted")
        XCTAssertEqual(reloaded.sweepOrphans(), OrphanSweepResult(), "a second sweep finds nothing")
    }

    // MARK: Accounting

    func test_totalMatchesFolderSizeWithinOnePercent() throws {
        try seedBook("a", sizes: [1_048_576, 2_097_152])
        try seedBook("b", sizes: [524_288 + 123])
        store.saveResumeData(Data(repeating: 1, count: 10_000), recordID: "b", partIndex: 9)
        store.markPlayed(id: "a", at: Date(timeIntervalSince1970: 5_000))

        let summary = store.storageSummary()

        // The folder's size measured independently: every file's length.
        var folderBytes: Int64 = 0
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: store.directory, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]))
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if values.isDirectory != true { folderBytes += Int64(values.fileSize ?? 0) }
        }
        XCTAssertEqual(Double(summary.totalBytes), Double(folderBytes), accuracy: Double(folderBytes) * 0.01)
        XCTAssertEqual(summary.books.map(\.id), ["a", "b"], "largest first")
        XCTAssertEqual(Double(summary.books[0].bytes), Double(3_145_728), accuracy: 3_145_728 * 0.01)
        XCTAssertEqual(summary.books[0].lastPlayedAt, Date(timeIntervalSince1970: 5_000))
        XCTAssertNil(summary.books[1].lastPlayedAt)
        XCTAssertEqual(DownloadStore(directory: store.directory).record(for: "a")?.lastPlayedAt, Date(timeIntervalSince1970: 5_000), "last played is persisted")
        XCTAssertNotNil(summary.freeBytes)
    }

    func test_removeAllFreesTheSpaceAndTouchesNothingElse() throws {
        try seedBook("a", sizes: [200_000])
        try seedBook("b", sizes: [300_000, 100])
        store.saveResumeData(Data("r".utf8), recordID: "b", partIndex: 3)
        let outside = tempDir.appendingPathComponent("playback-progress.json")
        try Data("progress".utf8).write(to: outside)
        let before = store.totalBytesOnDisk

        store.removeAll()

        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), ["downloads.json"])
        XCTAssertLessThan(store.totalBytesOnDisk, before / 100)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "progress", "data outside the downloads folder is kept")
        XCTAssertTrue(DownloadStore(directory: store.directory).records.isEmpty)
    }

    func test_managerRemoveAllStopsTransfers() async throws {
        let transport = FakeDownloadTransport(staging: tempDir.appendingPathComponent("staging"))
        let manager = DownloadManager(store: store, transport: transport, retryDelay: { _ in 0 }, relaunchGrace: 0)
        for _ in 0..<20 { await Task.yield() }
        let item = try JSONDecoder().decode(
            ShelfCore.LibraryItem.self,
            from: JSONSerialization.data(withJSONObject: ["id": "x", "libraryId": "l", "mediaType": "book", "addedAt": 0, "media": ["id": "m", "metadata": ["title": "T"]]] as [String: Any])
        )
        manager.start(item: item, parts: [.init(index: 1, url: URL(string: "https://e.com/1")!, fileName: "x.mp3", startOffset: 0, duration: 1)], token: nil, allowsCellular: true)
        XCTAssertEqual(transport.active.count, 1)
        manager.removeAll()
        XCTAssertEqual(transport.active.count, 0)
        XCTAssertNil(store.record(for: "x"))
    }

    func test_markPlayedSkipsPersistWithinSixtySecondsAndIsCompleteDetectsMissingFiles() throws {
        let rec = try seedBook("a", sizes: [100])
        var writes = 0
        store.writeMetadata = { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        }

        let t0 = Date(timeIntervalSince1970: 10_000)
        store.markPlayed(id: "a", at: t0)
        XCTAssertEqual(writes, 1)

        store.markPlayed(id: "a", at: t0.addingTimeInterval(30))
        XCTAssertEqual(writes, 1, "within 60s avoids rewriting downloads.json")

        store.markPlayed(id: "a", at: t0.addingTimeInterval(60))
        XCTAssertEqual(writes, 2, "at >= 60s persists updated lastPlayedAt")

        XCTAssertTrue(store.isComplete("a"))
        try FileManager.default.removeItem(at: store.localURL(for: rec.resolvedParts[0]))
        XCTAssertNil(store.localTracks(for: "a"), "localTracks still verifies disk files")
        XCTAssertFalse(store.isComplete("a"), "isComplete reflects missing file invalidated by localTracks")
    }
}
