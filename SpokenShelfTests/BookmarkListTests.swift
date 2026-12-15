import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class BookmarkListTests: XCTestCase {
    private func item(id: String, title: String, library: String = "lib") throws -> ShelfCore.LibraryItem {
        let object: [String: Any] = [
            "id": id, "libraryId": library, "mediaType": "book", "addedAt": 0,
            "media": ["id": "m-\(id)", "duration": 3600, "metadata": ["title": title, "authorName": "An Author"]],
        ]
        return try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func makeStore() throws -> (BookmarkStore, LibraryDatabase) {
        let database = try LibraryDatabase.temporary()
        let outbox = Outbox(queue: PendingOperations(database: database), transport: { nil })
        return (BookmarkStore(database: database, outbox: outbox), database)
    }

    func test_allReturnsEveryBookmarkNewestFirstWithItsBook() async throws {
        let (store, database) = try makeStore()
        try database.upsertBooks([item(id: "a", title: "The Hobbit"), item(id: "b", title: "Emma", library: "other")])
        await store.add(itemID: "a", time: 10, title: "First")
        try await Task.sleep(for: .milliseconds(5))
        await store.add(itemID: "b", time: 20, title: "Second")
        try await Task.sleep(for: .milliseconds(5))
        await store.add(itemID: "gone", time: 30, title: "Its book left the library")

        let all = store.all()
        XCTAssertEqual(all.map(\.bookmark.title), ["Its book left the library", "Second", "First"])
        XCTAssertEqual(all.map(\.bookTitle), [nil, "Emma", "The Hobbit"])
        XCTAssertEqual(all.map(\.libraryID), [nil, "other", "lib"])
        XCTAssertEqual(all.last?.bookAuthor, "An Author")
    }

    func test_allFollowsEditsAndDeletes() async throws {
        let (store, _) = try makeStore()
        let first = await store.add(itemID: "a", time: 10, title: "First")
        await store.rename(first, to: "Renamed")
        XCTAssertEqual(store.all().map(\.bookmark.title), ["Renamed"])
        await store.delete(first)
        XCTAssertTrue(store.all().isEmpty)
    }

    func test_searchMatchesNotesAndBookTitlesByWordPrefix() {
        func entry(_ note: String, book: String?) -> BookmarkEntry {
            BookmarkEntry(bookmark: Bookmark(libraryItemId: book ?? "x", title: note, time: 1, createdAt: 0),
                          bookTitle: book, bookAuthor: nil, libraryID: nil)
        }
        let entries = [
            entry("The dragon's hoard · 1:02:03", book: "The Hobbit"),
            entry("Don't forget this line", book: "Emma"),
            entry("Café scene", book: nil),
        ]
        XCTAssertEqual(BookmarkEntry.matching("drag", in: entries).map(\.bookmark.title), ["The dragon's hoard · 1:02:03"])
        XCTAssertEqual(BookmarkEntry.matching("hobbit hoard", in: entries).count, 1, "words may come from the note and the book")
        XCTAssertEqual(BookmarkEntry.matching("dont", in: entries).count, 1, "apostrophes are folded as in book search")
        XCTAssertEqual(BookmarkEntry.matching("cafe", in: entries).count, 1, "diacritics are folded")
        XCTAssertTrue(BookmarkEntry.matching("ragon", in: entries).isEmpty, "a prefix of a word, not any substring")
        XCTAssertTrue(BookmarkEntry.matching("   ", in: entries).isEmpty)
        XCTAssertEqual(BookmarkEntry.matching("e", in: entries, limit: 1).count, 1)
    }

    func test_bookmarksScreenKeepsToBooksThisDeviceHasAndSorts() {
        func entry(_ note: String, id: String, book: String?, time: Double) -> BookmarkEntry {
            BookmarkEntry(bookmark: Bookmark(libraryItemId: id, title: note, time: time, createdAt: 0),
                          bookTitle: book, bookAuthor: nil, libraryID: nil)
        }
        let all = [
            entry("z2", id: "z", book: "The Zebra", time: 50),
            entry("a1", id: "a", book: "An Apple", time: 9),
            entry("z1", id: "z", book: "The Zebra", time: 5),
            entry("elsewhere", id: "other-library", book: "Other", time: 1),
            entry("untitled", id: "downloaded", book: nil, time: 1),
        ]
        let known: Set<String> = ["z", "a", "downloaded"]
        let newest = BookmarksView.entries(all, sort: .newest) { known.contains($0) }
        XCTAssertEqual(newest.map(\.bookmark.title), ["z2", "a1", "z1", "untitled"], "a book this device does not have is left out; order kept")
        let byBook = BookmarksView.entries(all, sort: .book) { known.contains($0) }
        XCTAssertEqual(byBook.map(\.bookmark.title), ["a1", "z1", "z2", "untitled"], "by title ignoring the article, then by time; no title last")
        XCTAssertEqual(BookmarkGroup.byBook(newest).map(\.title), ["The Zebra", "An Apple", "Unknown Book"], "one group per book")
        XCTAssertEqual(BookmarkGroup.byBook(newest).first?.entries.count, 2)
    }

    func test_aNoteTheAppWroteIsShownWithoutRepeatingTheTime() {
        func shown(_ title: String, at time: Double) -> String {
            Bookmark(libraryItemId: "b", title: title, time: time, createdAt: 0).displayTitle
        }
        XCTAssertEqual(shown("Chapter 2 · 1:47", at: 107), "Chapter 2")
        XCTAssertEqual(shown("1:47", at: 107), "Bookmark", "a book with no chapters")
        XCTAssertEqual(shown("Chapter 2 · 1:47", at: 300), "Chapter 2 · 1:47", "not this bookmark's time: left alone")
        XCTAssertEqual(shown("Meet at 1:47", at: 107), "Meet at 1:47", "a note someone wrote is never trimmed")
    }

    func test_libraryOptionsMissingAFieldStillLoad() throws {
        let old = #"{"scope":"series","sort":"author","filter":"finished"}"#
        let options = try JSONDecoder().decode(LibraryOptions.self, from: Data(old.utf8))
        XCTAssertEqual(options.scope, .series)
        XCTAssertEqual(options.sort, .author)
        XCTAssertEqual(options.filter, .finished)
        XCTAssertTrue(options.grid, "a field that was not saved takes its default")
        let round = try JSONDecoder().decode(LibraryOptions.self, from: JSONEncoder().encode(LibraryOptions()))
        XCTAssertEqual(round, LibraryOptions())
    }
}
