import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class DownloadStoreTests: XCTestCase {
    private var tempDir: URL!
    private var store: DownloadStore!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = DownloadStore(directory: tempDir)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func test_upsert_and_lookup() {
        let record = DownloadRecord(
            id: "abc",
            title: "Book",
            author: "Author",
            duration: 100,
            fileName: "abc.m4b",
            remoteURL: "https://example.com/abc",
            totalBytes: 1000,
            downloadedBytes: 250,
            status: .downloading,
            lastError: nil,
            startedAt: .now,
            completedAt: nil
        )
        store.upsert(record)
        XCTAssertEqual(store.record(for: "abc")?.status, .downloading)
        XCTAssertEqual(store.record(for: "abc")?.progress ?? -1, 0.25, accuracy: 0.001)
    }

    func test_completed_only_when_file_exists() {
        var record = DownloadRecord(
            id: "abc",
            title: "Book",
            author: "Author",
            duration: 100,
            fileName: "abc.m4b",
            remoteURL: "https://example.com/abc",
            totalBytes: 1000,
            downloadedBytes: 1000,
            status: .completed,
            lastError: nil,
            startedAt: .now,
            completedAt: .now
        )
        store.upsert(record)
        XCTAssertFalse(store.isComplete("abc"), "no file written yet")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try? Data("hi".utf8).write(to: store.localURL(for: record))
        XCTAssertTrue(store.isComplete("abc"))

        record.status = .downloading
        store.upsert(record)
        XCTAssertFalse(store.isComplete("abc"), "not yet completed")
    }

    func test_persistence_roundtrip() {
        let record = DownloadRecord(
            id: "abc",
            title: "Book",
            author: "Author",
            duration: 100,
            fileName: "abc.m4b",
            remoteURL: "https://example.com/abc",
            totalBytes: 1000,
            downloadedBytes: 1000,
            status: .completed,
            lastError: nil,
            startedAt: .now,
            completedAt: .now
        )
        store.upsert(record)

        let reloaded = DownloadStore(directory: tempDir)
        XCTAssertEqual(reloaded.record(for: "abc")?.title, "Book")
        XCTAssertEqual(reloaded.record(for: "abc")?.downloadedBytes, 1000)
    }

    func test_batch_collapses_nested_updates_into_single_disk_write() {
        let makeRecord: (String, String) -> DownloadRecord = { id, title in
            DownloadRecord(
                id: id,
                title: title,
                author: "Author",
                duration: 100,
                fileName: "\(id).m4b",
                remoteURL: "https://example.com/\(id)",
                totalBytes: 1000,
                downloadedBytes: 0,
                status: .queued,
                lastError: nil,
                startedAt: .now,
                completedAt: nil
            )
        }

        var writes = 0
        store.writeMetadata = { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        }

        store.batch {
            store.upsert(makeRecord("a", "First"))
            store.batch {
                store.upsert(makeRecord("b", "Second"))
                store.upsert(makeRecord("a", "First Updated"))
            }
            XCTAssertEqual(writes, 0, "nested batch does not flush early")
        }
        XCTAssertEqual(writes, 1, "outermost batch writes once")

        let reloaded = DownloadStore(directory: tempDir)
        XCTAssertEqual(reloaded.record(for: "a")?.title, "First Updated")
        XCTAssertEqual(reloaded.record(for: "b")?.title, "Second")

        store.batch {
            store.upsert(makeRecord("c", "In Memory Only"), persist: false)
        }
        XCTAssertEqual(writes, 1, "batch with no persisting updates does not write")
    }

    func test_remove_deletes_file_and_record() throws {
        let record = DownloadRecord(
            id: "abc",
            title: "Book",
            author: "Author",
            duration: 100,
            fileName: "abc.m4b",
            remoteURL: "https://example.com/abc",
            totalBytes: 1000,
            downloadedBytes: 1000,
            status: .completed,
            lastError: nil,
            startedAt: .now,
            completedAt: .now
        )
        store.upsert(record)
        try Data("hi".utf8).write(to: store.localURL(for: record))
        store.remove(id: "abc")
        XCTAssertNil(store.record(for: "abc"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.localURL(for: record).path))
    }

    func test_download_file_name_includes_item_id_to_avoid_title_collisions() {
        let first = Self.makeItem(id: "abcdef123456", title: "Same/Title")
        let second = Self.makeItem(id: "123456abcdef", title: "Same/Title")

        XCTAssertEqual(DownloadManager.makeFileName(for: first, ext: "m4b"), "Same Title - abcdef12.m4b")
        XCTAssertEqual(DownloadManager.makeFileName(for: second, ext: "m4b"), "Same Title - 123456ab.m4b")
        XCTAssertEqual(DownloadManager.makeFileName(for: first, ext: "mp3", part: 2), "Same Title - abcdef12 - 002.mp3")
    }

    func test_multi_file_book_is_complete_only_when_every_file_exists() throws {
        let parts = [
            DownloadPart(index: 1, fileName: "book - 001.mp3", startOffset: 0, duration: 60, totalBytes: 10, downloadedBytes: 10, state: .complete),
            DownloadPart(index: 2, fileName: "book - 002.mp3", startOffset: 60, duration: 40, totalBytes: 10, downloadedBytes: 10, state: .complete),
        ]
        let record = DownloadRecord(
            id: "multi",
            title: "Book",
            author: "Author",
            duration: 100,
            fileName: "book - 001.mp3",
            remoteURL: "https://example.com/api/items/multi/file/1",
            totalBytes: 20,
            downloadedBytes: 20,
            status: .completed,
            lastError: nil,
            startedAt: .now,
            completedAt: .now,
            parts: parts
        )
        store.upsert(record)
        try Data("a".utf8).write(to: store.localURL(for: parts[0]))
        XCTAssertNil(store.localTracks(for: "multi"), "second file is missing")
        XCTAssertFalse(store.isComplete("multi"))

        try Data("b".utf8).write(to: store.localURL(for: parts[1]))
        let tracks = try XCTUnwrap(store.localTracks(for: "multi"))
        XCTAssertEqual(tracks.map(\.startOffset), [0, 60])
        XCTAssertEqual(tracks.map(\.url.lastPathComponent), ["book - 001.mp3", "book - 002.mp3"])

        store.remove(id: "multi")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.localURL(for: parts[1]).path))
    }

    func test_multi_file_progress_waits_for_every_size_before_using_bytes() {
        var record = DownloadRecord(
            id: "multi",
            title: "Book",
            author: "Author",
            duration: 100,
            fileName: "a.mp3",
            remoteURL: "https://example.com/a",
            totalBytes: nil,
            downloadedBytes: 0,
            status: .downloading,
            lastError: nil,
            startedAt: .now,
            completedAt: nil,
            parts: [
                DownloadPart(index: 1, fileName: "a.mp3", startOffset: 0, duration: 50, totalBytes: 100, downloadedBytes: 100, state: .complete),
                DownloadPart(index: 2, fileName: "b.mp3", startOffset: 50, duration: 50, totalBytes: nil, downloadedBytes: 0, state: .queued),
            ]
        )
        record.recomputeBytes()
        XCTAssertNil(record.totalBytes)
        XCTAssertEqual(record.progress, 0.5, accuracy: 0.001)

        record.parts?[1].totalBytes = 300
        record.parts?[1].downloadedBytes = 100
        record.recomputeBytes()
        XCTAssertEqual(record.progress, 0.5, accuracy: 0.001)
        XCTAssertEqual(record.totalBytes, 400)
    }

    func test_saved_token_is_scrubbed_from_existing_records_on_load() throws {
        let record = DownloadRecord(
            id: "abc",
            title: "Book",
            author: "Author",
            duration: 100,
            fileName: "abc.m4b",
            remoteURL: "https://example.com/api/items/abc/file/1?token=secret",
            totalBytes: 1000,
            downloadedBytes: 1000,
            status: .completed,
            lastError: nil,
            startedAt: .now,
            completedAt: .now
        )
        store.upsert(record)

        let reloaded = DownloadStore(directory: tempDir)
        XCTAssertEqual(reloaded.record(for: "abc")?.remoteURL, "https://example.com/api/items/abc/file/1")
        let onDisk = try String(contentsOf: tempDir.appendingPathComponent("downloads.json"), encoding: .utf8)
        XCTAssertFalse(onDisk.contains("secret"))
    }

    func test_downloads_directory_is_excluded_from_backup() throws {
        let values = try tempDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func test_task_tag_roundtrip_keeps_ids_containing_the_separator() {
        let tag = TaskTag(recordID: "li_ab|cd", partIndex: 12)
        let decoded = TaskTag(tag.encoded)
        XCTAssertEqual(decoded?.recordID, "li_ab|cd")
        XCTAssertEqual(decoded?.partIndex, 12)
        XCTAssertNil(TaskTag(nil))
        XCTAssertNil(TaskTag("no-separator"))
    }

    private static func makeItem(id: String, title: String) -> ShelfCore.LibraryItem {
        ShelfCore.LibraryItem(
            id: id,
            libraryId: "library",
            mediaType: "book",
            addedAt: 0,
            updatedAt: nil,
            media: ShelfCore.Media(
                id: id,
                metadata: ShelfCore.MediaMetadata(
                    title: title,
                    subtitle: nil,
                    authorName: nil,
                    narratorName: nil,
                    seriesName: nil,
                    genres: nil,
                    publishedYear: nil,
                    description: nil,
                    isbn: nil,
                    asin: nil,
                    language: nil,
                    explicit: nil,
                    abridged: nil
                ),
                coverPath: nil,
                tags: nil,
                numTracks: nil,
                numAudioFiles: nil,
                numChapters: nil,
                duration: nil,
                size: nil
            ),
            numFiles: nil,
            size: nil
        )
    }
}
