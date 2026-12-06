import XCTest
@testable import SpokenShelf
@testable import ShelfCore

/// A fake server for sync: a book library whose items, progress and
/// filter data the test edits between syncs.
final class FakeLibraryServer: @unchecked Sendable {
    struct Book {
        var id: String
        var title: String
        var series: String? = nil
        var updatedAt: Int64
        var addedAt: Int64 = 1
        var tags: [String] = []
        var genres: [String] = []
    }

    /// A second book library, "lib2", with these books.
    var secondLibrary = false
    var secondLibraryBooks: [Book] = []
    /// Called as the first library's books are asked for.
    var beforeItems: (() -> Void)?

    /// Series the server lists that none of these books is in, as a
    /// restricted user is told of series whose books they cannot see.
    var extraSeries: [String] = []

    private let lock = NSLock()
    private var _books: [Book] = []
    private var _progress: [[String: Any]] = []
    private var _failAfterPages: Int?
    private(set) var pageRequests = 0
    /// Every path asked for, in order.
    private(set) var paths: [String] = []
    /// The `limit` of each page request, in order.
    private(set) var pageLimits: [Int] = []
    /// Ids asked for one by one (`GET /api/items/<id>`).
    private(set) var itemRequests: [String] = []

    var books: [Book] {
        get { lock.withLock { _books } }
        set { lock.withLock { _books = newValue } }
    }
    var progress: [[String: Any]] {
        get { lock.withLock { _progress } }
        set { lock.withLock { _progress = newValue } }
    }
    /// Drops the connection after this many item pages.
    var failAfterPages: Int? {
        get { lock.withLock { _failAfterPages } }
        set { lock.withLock { _failAfterPages = newValue } }
    }

    func install() {
        OfflineURLProtocol.handler = { [self] request in self.respond(request) }
    }

    private func respond(_ request: URLRequest) -> (Int, Data) {
        let url = request.url!
        let path = url.path
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        func json(_ object: Any) -> (Int, Data) { (200, try! JSONSerialization.data(withJSONObject: object)) }
        lock.withLock { paths.append(path) }
        switch path {
        case "/ping":
            return json(["success": true])
        case "/api/libraries":
            let second: [[String: Any]] = secondLibrary ? [["id": "lib2", "name": "More", "mediaType": "book", "displayOrder": 3]] : []
            return json(["libraries": [["id": "lib", "name": "Books", "mediaType": "book", "displayOrder": 1],
                                       ["id": "pod", "name": "Pods", "mediaType": "podcast", "displayOrder": 2]] + second])
        case let path where path.hasPrefix("/api/libraries/lib2/"):
            // One answer serves its items, filter data and lists.
            let books = path.hasSuffix("/items") ? secondLibraryBooks.map { Self.itemJSON($0, library: "lib2") } : []
            return json(["results": books, "total": books.count, "limit": 50, "page": 0, "authors": [], "series": [], "narrators": [], "bookCount": books.count])
        case "/api/libraries/lib/items":
            beforeItems?()
            let shouldFail: Bool = lock.withLock {
                pageRequests += 1
                if let limit = _failAfterPages, pageRequests > limit { return true }
                return false
            }
            if shouldFail { return (-1, Data()) }
            let limit = Int(query["limit"] ?? "50")!, page = Int(query["page"] ?? "0")!
            lock.withLock { pageLimits.append(limit) }
            // As the real server: it orders by when a book was added when
            // asked to, and for a key it does not know ("updatedAt") it
            // answers in an order of its own, which is not by change.
            let sorted = query["sort"] == "addedAt" ? books.sorted { ($0.addedAt, $0.id) > ($1.addedAt, $1.id) } : books.sorted { $0.title < $1.title }
            let slice = Array(sorted.dropFirst(page * limit).prefix(limit))
            return json(["results": slice.map { Self.itemJSON($0) }, "total": sorted.count, "limit": limit, "page": page])
        case "/api/libraries/lib/filterdata":
            let series = Set(books.compactMap { $0.series?.components(separatedBy: " #").first }).union(extraSeries)
            return json(["authors": [["id": "a1", "name": "Author"]],
                         "series": series.sorted().map { ["id": "s-\($0)", "name": $0] },
                         "narrators": [], "bookCount": books.count])
        case "/api/libraries/lib/collections":
            return json(["results": [], "total": 0])
        case "/api/me":
            return json(["id": "u", "username": "u", "mediaProgress": progress])
        case let path where path.hasPrefix("/api/items/"):
            let id = String(path.dropFirst("/api/items/".count))
            lock.withLock { itemRequests.append(id) }
            guard let book = books.first(where: { $0.id == id }) else { return (404, Data("Not found".utf8)) }
            return json(Self.itemJSON(book))
        default:
            return (404, Data("Not found".utf8))
        }
    }

    static func itemJSON(_ b: Book, library: String = "lib") -> [String: Any] {
        [
            "id": b.id, "libraryId": library, "mediaType": "book", "addedAt": b.addedAt, "updatedAt": b.updatedAt,
            "media": ["id": "m-\(b.id)", "duration": 3600, "tags": b.tags,
                      "metadata": ["title": b.title, "authorName": "Author", "seriesName": b.series ?? "", "genres": b.genres,
                                   "titleIgnorePrefix": SortKey.ignoringArticle(b.title)]],
        ]
    }
}

@MainActor
final class LibrarySyncTests: XCTestCase {
    private var database: LibraryDatabase!
    private var server: FakeLibraryServer!

    override func setUp() async throws {
        database = try LibraryDatabase.temporary()
        server = FakeLibraryServer()
        server.install()
    }

    override func tearDown() async throws {
        OfflineURLProtocol.reset()
    }

    private var service: LibraryService {
        LibraryService(client: offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t"))
    }

    private func sync(now: Date = Date()) async throws -> LibrarySync.Report {
        try await LibrarySync(database: database, pageSize: 3, now: { now }).sync(service: service)
    }

    /// The user comes with their progress: one request, not two.
    func test_aSyncAsksForTheUserOnceAndNotForProgressBesides() async throws {
        server.books = (1...3).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: 1, addedAt: Int64($0)) }
        server.progress = [["id": "p", "libraryItemId": "b2", "duration": 100, "progress": 0.5, "currentTime": 50, "isFinished": false, "lastUpdate": 5]]
        _ = try await sync()
        let from = server.paths.count
        let report = try await sync()
        let asked = Array(server.paths[from...])
        XCTAssertEqual(asked.filter { $0 == "/api/me" }.count, 1)
        XCTAssertFalse(asked.contains("/api/me/progress"))
        XCTAssertEqual(report.user?.mediaProgress?.map(\.libraryItemId), ["b2"])
        XCTAssertEqual(try database.progress()["b2"]?.currentTime, 50)
        XCTAssertEqual(asked.count, 6, "libraries, the newest books, the series and authors, two kinds of list, the user: \(asked)")
    }

    // MARK: The first look

    private func sync(pageSize: Int, firstLook: Int) async throws -> LibrarySync.Report {
        try await LibrarySync(database: database, pageSize: pageSize, firstLook: firstLook, now: { Date() }).sync(service: service)
    }

    /// Nearly every sync finds nothing new. It asks for a few of the
    /// newest books to learn that, not a whole page.
    func test_aLookForNewBooksAsksForAFewFirst() async throws {
        server.books = (1...30).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: 1, addedAt: Int64($0)) }
        _ = try await sync(pageSize: 10, firstLook: 3)
        XCTAssertEqual(server.pageLimits, [10, 10, 10], "the first read of a library is in full pages")

        var from = server.pageLimits.count
        var report = try await sync(pageSize: 10, firstLook: 3)
        XCTAssertEqual(Array(server.pageLimits[from...]), [3], "nothing new: three books asked for, and no more")
        XCTAssertEqual(report.booksUpserted, 0)

        // One new book: found by the look.
        server.books.append(.init(id: "n1", title: "New 1", updatedAt: 1, addedAt: 100))
        from = server.pageLimits.count
        report = try await sync(pageSize: 10, firstLook: 3)
        XCTAssertEqual(Array(server.pageLimits[from...]), [3])
        XCTAssertEqual(report.booksUpserted, 1)
        XCTAssertNotNil(try database.book(id: "n1"))

        // More new books than the look holds: read on in full pages,
        // and each is stored and counted once.
        for n in 2...8 { server.books.append(.init(id: "n\(n)", title: "New \(n)", updatedAt: 1, addedAt: Int64(100 + n))) }
        from = server.pageLimits.count
        report = try await sync(pageSize: 10, firstLook: 3)
        XCTAssertEqual(Array(server.pageLimits[from...]), [3, 10])
        XCTAssertEqual(report.booksUpserted, 7)
        XCTAssertEqual(try database.bookIDs(libraryID: "lib").count, 38)

        // A book removed: the look sees the count is off, and every
        // book is read again.
        server.books.removeAll { $0.id == "b5" }
        from = server.pageLimits.count
        report = try await sync(pageSize: 10, firstLook: 3)
        XCTAssertEqual(Array(server.pageLimits[from...]), [3, 10, 10, 10, 10])
        XCTAssertEqual(report.booksDeleted, 1)
        XCTAssertNil(try database.book(id: "b5"))
    }

    func test_aLibrarySmallerThanTheLookIsSettledByIt() async throws {
        server.books = (1...2).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: 1, addedAt: Int64($0)) }
        _ = try await sync(pageSize: 10, firstLook: 5)
        server.books.append(.init(id: "b3", title: "Book 3", updatedAt: 1, addedAt: 3))
        let from = server.pageLimits.count
        let report = try await sync(pageSize: 10, firstLook: 5)
        XCTAssertEqual(Array(server.pageLimits[from...]), [5], "all three are new or known within the look")
        XCTAssertEqual(report.booksUpserted, 1)
    }

    /// The quick pass looks only for new books. A book the server says
    /// was changed is read by itself, and the series are built from it.
    func test_aBookTheServerSaysChangedIsReadByItselfAndNoOther() async throws {
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: 1, addedAt: Int64($0)) }
        _ = try await sync()
        server.books[2].title = "Renamed"
        server.books[2].updatedAt = 99
        _ = try await sync()
        XCTAssertEqual(try database.book(id: "b3")?.title, "Book 3", "the quick pass alone does not see a change to a book it has")

        var before = server.pageRequests
        let report = try await LibrarySync(database: database, pageSize: 3, now: { Date() })
            .sync(service: service, changed: ["b3", "gone"])
        XCTAssertEqual(try database.book(id: "b3")?.title, "Renamed")
        XCTAssertEqual(server.itemRequests, ["b3", "gone"], "each asked for once; one the server no longer has is passed over")
        XCTAssertEqual(server.pageRequests - before, 1, "and only the newest page of the library is read")
        XCTAssertEqual(report.booksUpserted, 1)

        // Moved into a series: read by itself it is in the series at
        // once, where the quick pass would find the series without its
        // book and read the whole library to put that right.
        server.books[4].series = "Saga #2"
        before = server.pageRequests
        _ = try await LibrarySync(database: database, pageSize: 3, now: { Date() }).sync(service: service, changed: ["b5"])
        let saga = try XCTUnwrap(try database.snapshot(libraryID: "lib").series.first { $0.name == "Saga" })
        XCTAssertEqual(saga.books.map(\.bookID), ["b5"])
        XCTAssertEqual(server.pageRequests - before, 1, "no read of every book")
    }

    func test_aChangedBookTheServerFailsToReadIsPassedOver() async throws {
        server.books = [.init(id: "b1", title: "One", updatedAt: 1)]
        let answer = OfflineURLProtocol.handler!
        OfflineURLProtocol.handler = { $0.url!.path == "/api/items/b1" ? (500, Data()) : answer($0) }
        let report = try await LibrarySync(database: database, pageSize: 3, now: { Date() }).sync(service: service, changed: ["b1"])
        XCTAssertEqual(report.librariesSynced, 1)
    }

    func test_aChangedBookThatCannotBeFetchedFailsTheSyncAsBeingOfflineDoes() async throws {
        server.books = (1...3).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: 1, addedAt: Int64($0)) }
        _ = try await sync()
        server.failAfterPages = 0
        do {
            _ = try await LibrarySync(database: database, pageSize: 3, now: { Date() }).sync(service: service, changed: ["b1"])
            XCTFail("the library could not be read")
        } catch {}
    }

    func test_firstSyncPagesThroughEverythingAndHidesPodcastLibraries() async throws {
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0)) }
        let report = try await sync()
        XCTAssertEqual(report.booksUpserted, 8)
        XCTAssertEqual(try database.books(libraryID: "lib").count, 8)
        XCTAssertEqual(server.pageRequests, 3, "8 books in pages of 3")
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        XCTAssertEqual(cache.libraries.map(\.id), ["lib"], "podcast libraries are hidden")
        XCTAssertEqual(cache.books.count, 8)
    }

    private func sync(full: Bool) async throws -> LibrarySync.Report {
        try await LibrarySync(database: database, pageSize: 3).sync(service: service, full: full)
    }

    func test_laterSyncsFetchOnlyTheBooksAddedSince() async throws {
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0)) }
        _ = try await sync()
        XCTAssertEqual(try database.syncState(libraryID: "lib")?.cursor, 8)

        server.books.append(.init(id: "b9", title: "New", updatedAt: 21, addedAt: 21))
        let before = server.pageRequests
        let report = try await sync()
        XCTAssertEqual(report.booksUpserted, 1)
        XCTAssertEqual(server.pageRequests - before, 1, "stops at the first page reaching the cursor")
        XCTAssertNotNil(try database.book(id: "b9"))
        XCTAssertEqual(try database.syncState(libraryID: "lib")?.cursor, 21)
    }

    /// The fault this replaces: the sync asked for books newest-changed
    /// first, which the server cannot do, and stopped at the first book
    /// on the first page that was not new. In a library of more than one
    /// page a new book elsewhere in the server's own order was not seen
    /// until the next day's full pass.
    func test_aNewBookIsFoundWhereverItFallsInTheServersOwnOrder() async throws {
        server.books = (1...20).map { .init(id: "b\($0)", title: String(format: "Book %02d", $0), updatedAt: Int64($0), addedAt: Int64($0)) }
        _ = try await sync()
        // Last by title, and so on the last page of an unordered answer.
        server.books.append(.init(id: "new", title: "Zebra", updatedAt: 100, addedAt: 100))
        _ = try await sync()
        XCTAssertNotNil(try database.book(id: "new"))
    }

    /// A book the server stamps as added before the newest one here (a
    /// file with an old date, or a clock set back) is not ahead of the
    /// cursor. The count gives it away, and everything is read again.
    func test_aBookAddedBehindTheCursorIsFoundBecauseTheCountDiffers() async throws {
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0) + 10) }
        _ = try await sync()
        server.books.append(.init(id: "old", title: "Old Stamp", updatedAt: 5, addedAt: 5))
        _ = try await sync()
        XCTAssertNotNil(try database.book(id: "old"))
        // And a removal is seen the same way, without waiting a day.
        server.books.removeAll { $0.id == "b2" }
        let report = try await sync()
        XCTAssertEqual(report.booksDeleted, 1)
        XCTAssertNil(try database.book(id: "b2"))
    }

    /// A change to a book already here does not move it in any order the
    /// server can give. It comes with a full pass: the daily one, or the
    /// refresh the listener asks for.
    func test_aChangeToABookAlreadyHereComesWithARefreshTheListenerAsksFor() async throws {
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0)) }
        _ = try await sync()
        server.books[2].title = "Renamed"
        server.books[2].updatedAt = 20
        _ = try await sync()
        XCTAssertEqual(try database.book(id: "b3")?.title, "Book 3", "not by the quick pass")
        _ = try await sync(full: true)
        XCTAssertEqual(try database.book(id: "b3")?.title, "Renamed")
    }

    /// A removal changes the count, with or without a new book beside
    /// it, so it is seen at the next sync and not a day later.
    func test_aRemovedBookIsGoneAtTheNextSyncEvenWhenAnotherWasAdded() async throws {
        let start = Date()
        server.books = (1...5).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0)) }
        _ = try await sync(now: start)
        server.books.removeAll { $0.id == "b2" }
        server.books.append(.init(id: "b6", title: "Book 6", updatedAt: 6, addedAt: 6))
        let report = try await sync(now: start.addingTimeInterval(3600))
        XCTAssertEqual(report.booksDeleted, 1)
        XCTAssertNil(try database.book(id: "b2"))
        XCTAssertNotNil(try database.book(id: "b6"))
    }

    /// Reported from use: books were matched on the server, which put
    /// them in a series under a new name, and the app went on showing
    /// the old series with the old books. Nothing was added or removed,
    /// so the quick pass saw nothing; the series no longer fitting the
    /// stored books is what gives it away.
    func test_booksMovedToAnotherSeriesOnTheServerAreReadAgainAtTheNextSync() async throws {
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0)) }
        server.books[0].series = "Discworld: Rincewind #1"
        server.books[1].series = "Discworld: Rincewind #2"
        _ = try await sync()
        var cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        XCTAssertEqual(cache.series.map(\.name), ["Discworld: Rincewind"])

        // Matched: the two move to "Discworld", and a third joins them.
        server.books[0].series = "Discworld #1"
        server.books[1].series = "Discworld #2"
        server.books[2].series = "Discworld #3"
        _ = try await sync()
        cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        XCTAssertEqual(cache.series.map(\.name), ["Discworld"], "the old series is gone and the new one is here")
        XCTAssertEqual(cache.series.first?.books.count, 3)

        // And when they fit, the quick pass is all there is.
        let before = server.pageRequests
        _ = try await sync()
        XCTAssertEqual(server.pageRequests - before, 1)
    }

    /// A library whose series cannot be matched to its books (the
    /// server lists one whose books this user cannot see) is not read in
    /// full at every sync; but a real change in it is still noticed.
    func test_aLibraryWhoseSeriesNeverFitIsReadInFullOnlyWhenSomethingChanges() async throws {
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0)) }
        server.extraSeries = ["Hidden From This User"]
        server.books[1].series = "Saga #1"
        _ = try await sync()                      // every book read: what does not fit is settled
        var before = server.pageRequests
        _ = try await sync()
        XCTAssertEqual(server.pageRequests - before, 1, "the same misfit as before is no news")

        // A real change: a book moves to a series under a new name.
        server.books[1].series = "Epic #1"
        before = server.pageRequests
        _ = try await sync()
        XCTAssertEqual(server.pageRequests - before, 1 + 3, "noticed, and every book read again")
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        XCTAssertTrue(cache.series.contains { $0.name == "Epic" })
        XCTAssertFalse(cache.series.contains { $0.name == "Saga" })
        before = server.pageRequests
        _ = try await sync()
        XCTAssertEqual(server.pageRequests - before, 1)
    }

    /// A series with a comma in its name, one with a " #" in it and one
    /// the server keeps with spaces round it are whole series, in the
    /// list and fitting, because the server's own names say how to read
    /// each book's line.
    func test_seriesWithCommasHashesAndPaddingInTheirNamesAreBuiltWhole() async throws {
        server.books = (1...6).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0)) }
        server.books[0].series = "Tales, Retold #1"
        server.books[1].series = "Tales, Retold #2, Saga #1"
        server.books[2].series = "Saga #2"
        server.books[3].series = "  Padded   #1"
        _ = try await sync()
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        let byName = Dictionary(uniqueKeysWithValues: cache.series.map { ($0.name, $0.books.map(\.bookID)) })
        XCTAssertEqual(byName["Tales, Retold"], ["b1", "b2"])
        XCTAssertEqual(byName["Saga"], ["b2", "b3"])
        XCTAssertEqual(byName["Padded"], ["b4"], "shown without the spaces the server keeps")
        XCTAssertNil(byName["Tales"])
        XCTAssertNil(byName["Retold"])
        // And nothing misfits: the next sync is the quick one alone.
        let before = server.pageRequests
        _ = try await sync()
        XCTAssertEqual(server.pageRequests - before, 1)
    }

    func test_aSeriesLineIsReadWithTheKnownNamesToHand() {
        func read(_ line: String, _ known: String...) -> [String] {
            SeriesNameParser.parse(line, known: Set(known.map(SeriesNameParser.key))).map { entry in entry.sequence.map { "\(entry.name)|\($0)" } ?? entry.name }
        }
        XCTAssertEqual(read("Tales, Retold #1", "Tales, Retold"), ["Tales, Retold|1"])
        XCTAssertEqual(read("Tales, Retold #1", "Tales", "Retold"), ["Tales", "Retold|1"], "two series, when those are the names")
        XCTAssertEqual(read("A #1, Tales, Retold #2, B", "A", "B", "Tales, Retold"), ["A|1", "Tales, Retold|2", "B"])
        XCTAssertEqual(read("Vol #2", "Vol"), ["Vol|2"], "the second book of Vol")
        XCTAssertEqual(read("Vol #2", "Vol #2"), ["Vol #2"], "a series called Vol #2, with no number")
        XCTAssertEqual(read("Vol #2 #3", "Vol #2"), ["Vol #2|3"])
        XCTAssertEqual(read("Padded   #1", "  Padded  "), ["Padded|1"], "the server keeps a name as typed, spaces and all")
        XCTAssertEqual(read("Unknown #4, Saga #1", "Saga"), ["Unknown|4", "Saga|1"], "what is not known is read as before")
        XCTAssertEqual(read("", "Saga"), [])
        XCTAssertEqual(SeriesNameParser.parse("Saga #1, Other", known: []).map(\.name), ["Saga", "Other"])
    }

    func test_theMisfitIsTheSeriesNamedOnOneSideOnly() {
        func book(_ id: String, _ series: String?) -> ShelfCore.LibraryItem {
            let json = FakeLibraryServer.itemJSON(.init(id: id, title: id, series: series, updatedAt: 1))
            return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
        }
        func named(_ names: String...) -> [LibraryFilterData.Named] {
            try! JSONDecoder().decode([LibraryFilterData.Named].self, from: JSONSerialization.data(withJSONObject: names.map { ["id": "s-\($0)", "name": $0] }))
        }
        let books = [book("a", "Saga #1"), book("b", "Saga #2, Other #1"), book("c", nil)]
        XCTAssertEqual(LibrarySync.misfit(of: books, against: named("Saga", "Other")), [])
        XCTAssertEqual(LibrarySync.misfit(of: books, against: named("saga", "OTHER")), [], "names are compared without case, as series are built")
        XCTAssertEqual(LibrarySync.misfit(of: books, against: named("Saga")), ["other"], "a series here that the server no longer has")
        XCTAssertEqual(LibrarySync.misfit(of: books, against: named("Saga", "Other", "New")), ["new"], "a series on the server that no stored book is in")
        XCTAssertEqual(LibrarySync.misfit(of: [book("c", nil)], against: []), [])
    }

    /// With nothing added or removed, the quick pass reads one page and
    /// a full pass every few hours reads them all.
    func test_aFullPassRunsOnceADay() async throws {
        let start = Date()
        server.books = (1...8).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0), addedAt: Int64($0)) }
        _ = try await sync(now: start)
        var before = server.pageRequests
        _ = try await sync(now: start.addingTimeInterval(3600))
        XCTAssertEqual(server.pageRequests - before, 1)
        before = server.pageRequests
        _ = try await sync(now: start.addingTimeInterval(25 * 3600))
        XCTAssertEqual(server.pageRequests - before, 3, "8 books in pages of 3")
    }

    func test_interruptedFirstSyncLeavesAConsistentCacheAndFinishesNextTime() async throws {
        server.books = (1...9).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0)) }
        server.failAfterPages = 1
        do {
            _ = try await sync()
            XCTFail("expected the dropped connection to fail the sync")
        } catch {}
        XCTAssertEqual(try database.books(libraryID: "lib").count, 3, "the first page is kept")
        XCTAssertNotEqual(try database.syncState(libraryID: "lib")?.isComplete, true)

        server.failAfterPages = nil
        _ = try await sync()
        XCTAssertEqual(try database.books(libraryID: "lib").count, 9)
        XCTAssertEqual(try database.syncState(libraryID: "lib")?.isComplete, true)
    }

    func test_seriesAreBuiltFromBooksInSequenceOrderIncludingDecimals() async throws {
        server.books = [
            .init(id: "c", title: "Three", series: "Saga #3", updatedAt: 3),
            .init(id: "a", title: "One", series: "Saga #1", updatedAt: 1),
            .init(id: "b", title: "One and a half", series: "Saga #1.5", updatedAt: 2),
            .init(id: "d", title: "Ten", series: "Saga #10", updatedAt: 4),
        ]
        _ = try await sync()
        let series = try database.series(libraryID: "lib")
        XCTAssertEqual(series.count, 1)
        XCTAssertEqual(series[0].books.map(\.bookID), ["a", "b", "c", "d"])
    }

    func test_progressIsReplacedOnSync() async throws {
        server.books = [.init(id: "b1", title: "One", updatedAt: 1)]
        server.progress = [["id": "p1", "libraryItemId": "b1", "duration": 3600, "progress": 0.5, "currentTime": 1800,
                            "isFinished": false, "lastUpdate": 1000]]
        _ = try await sync()
        XCTAssertEqual(try database.progress()["b1"]?.currentTime, 1800)
        server.progress = []
        _ = try await sync()
        XCTAssertNil(try database.progress()["b1"])
    }

    /// The cache is read again only after a sync that says it changed
    /// something, which nearly every sync does not.
    func test_aSyncSaysWhetherItStoredAnythingNew() async throws {
        server.books = [.init(id: "b1", title: "One", series: "Saga #1", updatedAt: 1)]
        _ = try await sync()
        let nothing = try await sync()
        XCTAssertFalse(nothing.changed)

        server.progress = [["id": "p1", "libraryItemId": "b1", "duration": 3600, "progress": 0.5, "currentTime": 1800,
                            "isFinished": false, "lastUpdate": 1000]]
        let progress = try await sync()
        XCTAssertTrue(progress.changed)

        server.books.append(.init(id: "b2", title: "Two", updatedAt: 2, addedAt: 2))
        let book = try await sync()
        XCTAssertTrue(book.changed)
    }

    func test_newerLocalProgressIsNotOverwrittenBySync() async throws {
        server.books = [.init(id: "b1", title: "One", updatedAt: 1)]
        server.progress = [["id": "p1", "libraryItemId": "b1", "duration": 3600, "progress": 0.1, "currentTime": 360,
                            "isFinished": false, "lastUpdate": 1000]]
        let local = PlaybackProgressStore(directory: tempDir())
        local.save(itemId: "b1", duration: 3600, currentTime: 2000, isFinished: false, pendingSync: false, updatedAt: 5000)
        let cache = LibraryCache(database: database, localProgress: local)
        await cache.refresh(service: service)
        XCTAssertEqual(cache.progress(for: "b1")?.currentTime, 2000, "later wall-clock update wins")

        server.progress = [["id": "p1", "libraryItemId": "b1", "duration": 3600, "progress": 0.9, "currentTime": 3240,
                            "isFinished": false, "lastUpdate": 9000]]
        await cache.refresh(service: service)
        XCTAssertEqual(cache.progress(for: "b1")?.currentTime, 3240, "a newer server update wins")
    }

    func test_offlineSyncMarksTheCacheOfflineAndKeepsContent() async throws {
        server.books = [.init(id: "b1", title: "One", updatedAt: 1)]
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        await cache.refresh(service: service)
        XCTAssertEqual(cache.books.count, 1)
        OfflineURLProtocol.handler = nil
        await cache.refresh(service: service)
        XCTAssertTrue(cache.isOffline)
        XCTAssertEqual(cache.books.count, 1)
    }

    func test_aServerAnsweringEveryRequestWithAServerErrorIsOffline() async {
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        OfflineURLProtocol.handler = { _ in (500, Data()) }
        await cache.refresh(service: service)
        XCTAssertTrue(cache.isOffline)
    }

    func test_oneEndpointFailingOnAServerThatAnswersIsNotOffline() async {
        server.books = [.init(id: "b1", title: "One", updatedAt: 1)]
        let answer = OfflineURLProtocol.handler!
        OfflineURLProtocol.handler = { $0.url!.path.hasSuffix("/filterdata") ? (500, Data()) : answer($0) }
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        await cache.refresh(service: service)
        XCTAssertFalse(cache.isOffline, "books that are not downloaded stay playable")
    }

    func test_theServerIsAskedAtItsOwnAddressWithNoTokenSoARefusalRenewsNothing() async {
        var client = offlineClient(config: ServerConfig(url: "https://offline.example.com/abs", username: "u"), token: "t")
        client.extraHeaders = ["X-Proxy": "yes"]
        client.authRecovery = { _ in "renewed" }
        OfflineURLProtocol.handler = { ($0.url!.lastPathComponent == "ping" ? 401 : 503, Data()) }
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        await cache.refresh(service: LibraryService(client: client))
        let asked = OfflineURLProtocol.receivedRequests.filter { $0.url!.lastPathComponent == "ping" }
        XCTAssertEqual(asked.map(\.url?.path), ["/abs/ping"], "asked once, and not again with a renewed token")
        XCTAssertNil(asked.first?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(asked.first?.value(forHTTPHeaderField: "X-Proxy"), "yes")
        XCTAssertFalse(cache.isOffline, "a refusal is an answer")
    }

    func test_aServerThatDoesNotAnswerInTheTimeItHasIsOffline() async {
        OfflineURLProtocol.handler = { _ in (OfflineURLProtocol.hangs, Data()) }
        let start = Date()
        let isOffline = await LibraryCache.isConnectivityError(APIError.http(status: 503, message: nil), client: service.client, pingTimeout: 0.5)
        XCTAssertTrue(isOffline)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10, "its own time, not the minute this session gives a request")
    }

    func test_aRefusedSessionIsNotOffline() async {
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        OfflineURLProtocol.handler = { _ in (401, Data()) }
        await cache.refresh(service: service)
        XCTAssertFalse(cache.isOffline, "signing in again has its own notice")
    }

    func test_cacheReadsEverythingBackWithoutTheNetwork() async throws {
        server.books = [.init(id: "b1", title: "The Hobbit", series: "Middle #1", updatedAt: 1)]
        _ = try await sync()
        OfflineURLProtocol.handler = nil
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir()))
        XCTAssertEqual(cache.book(id: "b1")?.title, "The Hobbit")
        XCTAssertEqual(cache.book(id: "b1")?.media.metadata.titleIgnorePrefix, "Hobbit, The")
        XCTAssertEqual(cache.series.first?.name, "Middle")
        XCTAssertEqual(cache.authors.first?.name, "Author")
    }

    func test_fiveThousandBooksSyncOffTheMainActorQuickly() async throws {
        server.books = (1...5000).map { .init(id: "b\($0)", title: "Book \($0)", updatedAt: Int64($0)) }
        let start = Date()
        _ = try await LibrarySync(database: database, pageSize: 500).sync(service: service)
        XCTAssertEqual(try database.books(libraryID: "lib").count, 5000)
        TestClock.assertNotRunaway(since: start, "syncing 5,000 books")
    }

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
}

final class SeriesNameParserTests: XCTestCase {
    func test_parsesNamesAndSequences() {
        let parsed = SeriesNameParser.parse("Saga #1, Other, Series #2.5")
        XCTAssertEqual(parsed.map(\.name), ["Saga", "Other", "Series"])
        XCTAssertEqual(parsed.map(\.sequence), ["1", nil, "2.5"])
        XCTAssertTrue(SeriesNameParser.parse("  ").isEmpty)
    }

    func test_ordersDecimalSequencesNumerically() {
        let sorted = ["10", "1.5", "2", nil, "1"].sorted { SeriesNameParser.precedes($0, $1) }
        XCTAssertEqual(sorted, ["1", "1.5", "2", "10", nil])
    }
}

final class SearchIndexTests: XCTestCase {
    private func book(_ id: String, _ title: String, author: String = "Someone", narrator: String? = nil, series: String? = nil,
                      tags: [String] = [], genres: [String] = []) -> ShelfCore.LibraryItem {
        let json: [String: Any] = [
            "id": id, "libraryId": "l", "mediaType": "book", "addedAt": 1,
            "media": ["id": "m\(id)", "tags": tags,
                      "metadata": ["title": title, "authorName": author, "narratorName": narrator ?? "", "seriesName": series ?? "",
                                   "genres": genres]],
        ]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func test_diacriticsApostrophesAndArticles() {
        let index = SearchIndex(books: [
            book("1", "Les Misérables", author: "Victor Hugo"),
            book("2", "Jo's Boys", author: "Louisa May Alcott"),
            book("3", "The Hound of the Baskervilles", author: "Arthur Conan Doyle", series: "Sherlock Holmes #5"),
            book("4", "Émile", author: "Jean-Jacques Rousseau"),
        ])
        XCTAssertEqual(index.search("miserables").bookIDs, ["1"])
        XCTAssertEqual(index.search("MISÉR").bookIDs, ["1"])
        XCTAssertEqual(index.search("jos").bookIDs, ["2"])
        XCTAssertEqual(index.search("jo's boys").bookIDs, ["2"])
        XCTAssertEqual(index.search("hound").bookIDs, ["3"])
        XCTAssertEqual(index.search("the hound").bookIDs, ["3"])
        XCTAssertEqual(index.search("emile").bookIDs, ["4"])
        XCTAssertEqual(index.search("holmes").seriesNames, ["Sherlock Holmes"])
        XCTAssertEqual(index.search("doyle").authorNames, ["Arthur Conan Doyle"])
    }

    func test_ranksTitleMatchesBeforeAuthorAndNarrator() {
        let index = SearchIndex(books: [
            book("n", "Quiet", narrator: "Ann Hound"),
            book("a", "Other", author: "Hound Writer"),
            book("t", "Hound Days"),
        ])
        XCTAssertEqual(index.search("hound").bookIDs, ["t", "a", "n"])
        XCTAssertEqual(index.search("ann").narratorNames, ["Ann Hound"])
    }

    func test_aTagIsFoundWithItsBooksAfterTheirOtherFields() {
        let index = SearchIndex(books: [
            book("tagged", "Quiet", tags: ["Christmas", "Road Trip"]),
            book("title", "Christmas Days"),
            book("lower", "Other", tags: ["christmas"]),
            book("split", "Again", tags: ["Road", "Trips"]),
        ])
        let found = index.search("christmas")
        XCTAssertEqual(found.tagNames, ["christmas", "Christmas"], "two tags, folded alike, kept apart")
        XCTAssertEqual(found.bookIDs, ["title", "tagged", "lower"], "a title match first")
        XCTAssertEqual(index.search("road trip").bookIDs, ["tagged"], "the words within one tag, not across two")
        XCTAssertEqual(index.search("road trip").tagNames, ["Road Trip"])
        XCTAssertTrue(index.search("kids").isEmpty)
    }

    func test_aGenreIsFoundWithItsBooksAtTheTagsRank() {
        let index = SearchIndex(books: [
            book("genre", "Quiet", genres: ["Mystery", "Short Stories"]),
            book("title", "Mystery Days"),
            book("lower", "Other", genres: ["mystery"]),
            book("split", "Again", genres: ["Short", "Stories"]),
            book("both", "Home", tags: ["Family"], genres: ["Family"]),
        ])
        let found = index.search("mystery")
        XCTAssertEqual(found.genreNames, ["mystery", "Mystery"], "two genres, folded alike, kept apart")
        XCTAssertEqual(found.bookIDs, ["title", "genre", "lower"], "a title match first")
        XCTAssertEqual(index.search("short stories").bookIDs, ["genre"], "the words within one genre, not across two")
        let family = index.search("family")
        XCTAssertEqual(family.genreNames, ["Family"])
        XCTAssertEqual(family.tagNames, ["Family"])
    }

    func test_twoThousandBooksSearchWellUnderBudget() {
        let books = (0..<2000).map { book("\($0)", "Book number \($0) of the long saga", author: "Author \($0 % 50)") }
        let index = SearchIndex(books: books)
        let start = Date()
        for query in ["b", "bo", "boo", "book", "book 1", "saga", "author 7"] { _ = index.search(query) }
        TestClock.assertNotRunaway(since: start, "seven searches over 2,000 books")
    }
}

@MainActor
final class LibraryQueryTests: XCTestCase {
    private func book(_ id: String, _ title: String, added: Int64 = 1, duration: Double = 100, tags: [String] = [],
                      genres: [String] = []) -> ShelfCore.LibraryItem {
        let json: [String: Any] = ["id": id, "libraryId": "l", "mediaType": "book", "addedAt": added,
                                   "media": ["id": "m\(id)", "duration": duration, "tags": tags,
                                             "metadata": ["title": title, "authorName": "A", "genres": genres]]]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func progress(_ id: String, time: Double, finished: Bool = false, updated: Int64 = 1) -> MediaProgress {
        MediaProgress(id: id, libraryItemId: id, episodeId: nil, duration: 100, progress: time / 100, currentTime: time,
                      isFinished: finished, hideFromContinueListening: nil, lastUpdate: updated, startedAt: nil, finishedAt: nil)
    }

    func test_filtersMatchProgressDownloadsAndTheWatch() {
        let books = [book("1", "A"), book("2", "B"), book("3", "C"), book("4", "D")]
        let p = ["1": progress("1", time: 10), "2": progress("2", time: 100, finished: true)]
        func ids(_ f: LibraryOptions.Filter) -> [String] {
            LibraryQuery.books(books, sort: .title, filter: f, genres: [], tags: [], progress: p, isDownloaded: { $0 == "4" },
                               watch: { ["2": .waiting, "3": .onWatch, "4": .downloading][$0] ?? .notOnWatch }).map(\.id)
        }
        XCTAssertEqual(ids(.inProgress), ["1"])
        XCTAssertEqual(ids(.finished), ["2"])
        XCTAssertEqual(ids(.notStarted), ["3", "4"])
        XCTAssertEqual(ids(.downloaded), ["4"])
        XCTAssertEqual(ids(.onWatch), ["3", "4"], "held or being fetched, not only asked for")
        XCTAssertEqual(ids(.all).count, 4)
    }

    /// A place or fraction the server should never send (below zero, not
    /// a number) leaves a book in neither In Progress nor Not Started.
    func test_aNonsensePlaceIsNeitherInProgressNorNotStarted() {
        func odd(_ id: String, time: Double, fraction: Double, duration: Double) -> MediaProgress {
            MediaProgress(id: id, libraryItemId: id, episodeId: nil, duration: duration, progress: fraction, currentTime: time, isFinished: false)
        }
        let p = ["1": odd("1", time: -5, fraction: 0.5, duration: 3600), "2": odd("2", time: -5, fraction: -0.5, duration: 0),
                 "3": odd("3", time: .nan, fraction: 0, duration: 3600), "4": odd("4", time: 0, fraction: .nan, duration: 0)]
        for filter in [LibraryOptions.Filter.inProgress, .notStarted] {
            let ids = LibraryQuery.books(["1", "2", "3", "4"].map { book($0, $0) }, sort: .title, filter: filter, genres: [], tags: [],
                                         progress: p, isDownloaded: { _ in false }, watch: { _ in .notOnWatch }).map(\.id)
            XCTAssertEqual(ids, [], "\(filter)")
        }
    }

    /// Home and the Library are built again when a book is begun, and a
    /// finished book counts as begun.
    func test_aFinishedBookStandsAsBegun() throws {
        let database = try LibraryDatabase.temporary()
        try database.replaceLibraries([Library(id: "l", name: "Books", mediaType: "book", displayOrder: 1)])
        try database.upsertBooks([book("1", "A")])
        try database.upsertProgress([progress("1", time: 100, finished: true)], replacingAll: true)
        let local = PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let cache = LibraryCache(database: database, localProgress: local)
        XCTAssertEqual(cache.standing.marks["1"]?.started, true)
    }

    func test_sortsIgnoreLeadingArticles() {
        let books = [book("1", "The Zebra"), book("2", "Apple"), book("3", "A Mango")]
        XCTAssertEqual(LibraryQuery.sorted(books, by: .title, progress: [:]).map(\.id), ["2", "3", "1"])
    }

    func test_otherSorts() {
        let books = [book("1", "A", added: 1, duration: 50), book("2", "B", added: 3, duration: 500), book("3", "C", added: 2, duration: 5)]
        XCTAssertEqual(LibraryQuery.sorted(books, by: .recentlyAdded, progress: [:]).map(\.id), ["2", "3", "1"])
        XCTAssertEqual(LibraryQuery.sorted(books, by: .duration, progress: [:]).map(\.id), ["2", "1", "3"])
        let p = ["3": progress("3", time: 1, updated: 50), "1": progress("1", time: 1, updated: 10)]
        XCTAssertEqual(LibraryQuery.sorted(books, by: .recentlyListened, progress: p).map(\.id), ["3", "1", "2"])
    }

    func test_twoThousandBooksSortAndFilterUnderBudget() {
        let books = (0..<2000).map { book("\($0)", "Title \(2000 - $0)", added: Int64($0)) }
        let start = Date()
        let result = LibraryQuery.books(books, sort: .title, filter: .notStarted, genres: [], tags: [], progress: [:], isDownloaded: { _ in false },
                                        watch: { _ in .notOnWatch })
        XCTAssertEqual(result.count, 2000)
        TestClock.assertNotRunaway(since: start, "sorting and filtering 2,000 books")
    }

    func test_optionsPersistPerLibrary() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var options = LibraryOptions()
        options.sort = .duration
        options.grid = false
        options.save(libraryID: "x", defaults: defaults)
        XCTAssertEqual(LibraryOptions.load(libraryID: "x", defaults: defaults), options)
        XCTAssertEqual(LibraryOptions.load(libraryID: "y", defaults: defaults), LibraryOptions())
    }

    /// All is in force while the watch's books are not shown, and the
    /// saved choice comes back with them: the watch app reads as missing
    /// until the link to the watch is up.
    func test_aSavedOnAppleWatchFilterListsEverythingWithoutTheWatch() {
        var options = LibraryOptions()
        options.filter = .onWatch
        XCTAssertEqual(options.filter(showingWatch: false), .all)
        XCTAssertEqual(options.filter(showingWatch: true), .onWatch)
    }

    /// Tags narrow the books before the filter, a book with any of them
    /// is listed, and the sort applies.
    func test_severalTagsCombineWithTheFilterAndTheSort() {
        let books = [book("1", "C", duration: 5, tags: ["Kids"]), book("2", "B", duration: 50, tags: ["kids", "Road Trip"]),
                     book("3", "A", duration: 500, tags: ["Book Club"]), book("4", "D", duration: 1, tags: ["Kids", "Road Trip"])]
        let p = ["1": progress("1", time: 10), "2": progress("2", time: 10), "3": progress("3", time: 10)]
        func ids(_ f: LibraryOptions.Filter, _ sort: LibraryOptions.Sort, _ tags: [String]) -> [String] {
            LibraryQuery.books(books, sort: sort, filter: f, genres: [], tags: tags, progress: p, isDownloaded: { _ in false },
                               watch: { _ in .notOnWatch }).map(\.id)
        }
        XCTAssertEqual(ids(.all, .title, ["Kids", "Road Trip"]), ["2", "1", "4"], "either tag, each book once")
        XCTAssertEqual(ids(.inProgress, .duration, ["Kids", "Road Trip"]), ["2", "1"])
        XCTAssertEqual(ids(.all, .title, ["kids"]), ["2"], "the exact name")
        XCTAssertEqual(ids(.finished, .title, ["Kids", "Road Trip"]), [])
        XCTAssertEqual(ids(.all, .title, []).count, 4)
    }

    /// Genres narrow the books as tags do: a book needs one of the genres
    /// and one of the tags.
    func test_severalGenresCombineWithSeveralTagsTheFilterAndTheSort() {
        let books = [book("1", "C", duration: 5, tags: ["Kids"], genres: ["Mystery"]),
                     book("2", "B", duration: 50, tags: ["Road Trip"], genres: ["Romance"]),
                     book("3", "A", duration: 500, tags: ["Kids"], genres: ["Adventure"]),
                     book("4", "D", duration: 1, tags: ["Book Club"], genres: ["Mystery"]),
                     book("5", "E", duration: 2, genres: ["Romance"])]
        let p = ["1": progress("1", time: 10), "2": progress("2", time: 10), "3": progress("3", time: 10),
                 "4": progress("4", time: 10), "5": progress("5", time: 10)]
        func ids(_ sort: LibraryOptions.Sort, _ genres: [String], _ tags: [String]) -> [String] {
            LibraryQuery.books(books, sort: sort, filter: .inProgress, genres: genres, tags: tags, progress: p, isDownloaded: { _ in false },
                               watch: { _ in .notOnWatch }).map(\.id)
        }
        XCTAssertEqual(ids(.duration, ["Mystery", "Romance"], []), ["2", "1", "5", "4"], "either genre, by duration")
        XCTAssertEqual(ids(.title, ["Mystery", "Romance"], ["Kids", "Road Trip"]), ["2", "1"], "one of each")
    }

    /// Of the saved tags, those the library lists are in force, in the
    /// library's order; the others are kept.
    func test_savedTagsAreInForceOnlyWhileTheLibraryHasThem() {
        var options = LibraryOptions()
        options.tags = ["Road Trip", "Gone", "Kids"]
        XCTAssertEqual(options.tags(in: LabelIndex(books: [book("1", "A", tags: ["Road Trip", "Kids"])], \.shownTags)), ["Kids", "Road Trip"])
        XCTAssertEqual(options.tags(in: LabelIndex(books: [], \.shownTags)), [], "an empty or unloaded cache")
        XCTAssertEqual(options.tags, ["Road Trip", "Gone", "Kids"], "the choice is left alone")
    }

    func test_savedGenresAreInForceOnlyWhileTheLibraryHasThem() {
        var options = LibraryOptions()
        options.genres = ["Romance", "Gone", "Mystery"]
        XCTAssertEqual(options.genres(in: LabelIndex(books: [book("1", "A", genres: ["Romance", "Mystery"])], \.shownGenres)), ["Mystery", "Romance"])
        XCTAssertEqual(options.genres(in: LabelIndex(books: [], \.shownGenres)), [], "an empty or unloaded cache")
        XCTAssertEqual(options.genres, ["Romance", "Gone", "Mystery"], "the choice is left alone")
    }

    func test_optionsSavedByVersion112LoadWithNothingChosen() throws {
        let saved = #"{"scope":"books","sort":"duration","filter":"inProgress","grid":false}"#
        let options = try JSONDecoder().decode(LibraryOptions.self, from: Data(saved.utf8))
        XCTAssertEqual(options.sort, .duration)
        XCTAssertEqual(options.filter, .inProgress)
        XCTAssertEqual(options.tags, [])
        XCTAssertEqual(options.genres, [])
        var chosen = options
        chosen.tags = ["Kids", "Book Club"]
        chosen.genres = ["Mystery", "Holiday"]
        XCTAssertEqual(try JSONDecoder().decode(LibraryOptions.self, from: JSONEncoder().encode(chosen)), chosen)
        // What 1.1.2 reads of a value saved here, through iCloud.
        let read = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(chosen)) as? NSDictionary)
        let blob = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(saved.utf8)) as? NSDictionary)
        for key in ["scope", "sort", "filter", "grid"] { XCTAssertEqual(read[key] as? NSObject, blob[key] as? NSObject, key) }
    }

    func test_forgettingTagsRemovesOnlyTheNamedOnesInThatLibrary() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var options = LibraryOptions()
        options.sort = .duration
        options.tags = ["Kids", "Road Trip"]
        options.save(libraryID: "x", defaults: defaults)
        options.save(libraryID: "y", defaults: defaults)

        LibraryOptions.forget(tags: ["Book Club"], genres: [], libraryID: "x", defaults: defaults)
        XCTAssertEqual(LibraryOptions.load(libraryID: "x", defaults: defaults).tags, ["Kids", "Road Trip"], "not named")
        LibraryOptions.forget(tags: ["Road Trip"], genres: [], libraryID: "x", defaults: defaults)
        XCTAssertEqual(LibraryOptions.load(libraryID: "x", defaults: defaults).tags, ["Kids"])
        XCTAssertEqual(LibraryOptions.load(libraryID: "x", defaults: defaults).sort, .duration, "the rest is kept")
        XCTAssertEqual(LibraryOptions.load(libraryID: "y", defaults: defaults).tags, ["Kids", "Road Trip"], "another library's")
        LibraryOptions.forget(tags: ["Kids"], genres: [], libraryID: "z", defaults: defaults)
        XCTAssertNil(defaults.data(forKey: "library.options.z"), "nothing saved where nothing was")
    }

    func test_forgettingGenresRemovesOnlyTheNamedOnesInThatLibrary() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var options = LibraryOptions()
        options.genres = ["Mystery", "Romance"]
        options.tags = ["Kids", "Road Trip"]
        options.save(libraryID: "x", defaults: defaults)
        options.save(libraryID: "y", defaults: defaults)

        LibraryOptions.forget(tags: [], genres: ["Holiday"], libraryID: "x", defaults: defaults)
        XCTAssertEqual(LibraryOptions.load(libraryID: "x", defaults: defaults).genres, ["Mystery", "Romance"], "not named")
        LibraryOptions.forget(tags: [], genres: ["Mystery"], libraryID: "x", defaults: defaults)
        XCTAssertEqual(LibraryOptions.load(libraryID: "x", defaults: defaults).genres, ["Romance"])
        XCTAssertEqual(LibraryOptions.load(libraryID: "x", defaults: defaults).tags, ["Kids", "Road Trip"], "the tags are kept")
        LibraryOptions.forget(tags: ["Kids"], genres: ["Mystery"], libraryID: "y", defaults: defaults)
        let both = LibraryOptions.load(libraryID: "y", defaults: defaults)
        XCTAssertEqual(both.genres, ["Romance"], "one of each, together")
        XCTAssertEqual(both.tags, ["Road Trip"], "one of each, together")
    }
}

/// "Seen to go": the cache tells of a tag only when a refresh it watched,
/// in the same library, took it away.
@MainActor
final class TagsGoneTests: XCTestCase {
    private var server: FakeLibraryServer!
    private var cache: LibraryCache!
    private var told: [(library: String, names: Set<String>, genres: Set<String>)] = []
    private var saving: Task<Void, Never>?

    override func setUp() async throws {
        server = FakeLibraryServer()
        server.install()
        server.books = [.init(id: "b1", title: "One", updatedAt: 1, tags: ["Kids", "Road Trip"]),
                        .init(id: "b2", title: "Two", updatedAt: 1, tags: ["Kids"])]
        cache = LibraryCache(database: try LibraryDatabase.temporary(),
                             localProgress: PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                             defaults: UserDefaults(suiteName: UUID().uuidString)!)
        cache.onLabelsGone = { [unowned self] in told.append(($0, $1, $2)) }
    }

    override func tearDown() async throws {
        OfflineURLProtocol.reset()
    }

    private var service: LibraryService {
        LibraryService(client: offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t"))
    }

    func test_aTagASyncTookAwayIsToldOnce() async {
        await cache.refresh(service: service)
        XCTAssertEqual(cache.tags.names, ["Kids", "Road Trip"])
        XCTAssertTrue(told.isEmpty, "a first load only adds")
        server.books[0].tags = ["Kids"]
        await cache.refresh(service: service, full: true)
        XCTAssertEqual(told.map(\.library), ["lib"])
        XCTAssertEqual(told.map(\.names), [["Road Trip"]])
        await cache.refresh(service: service, full: true)
        XCTAssertEqual(told.count, 1)
    }

    func test_aTagAndAGenreGoneInOneSyncAreToldTogether() async {
        server.books[0].genres = ["Mystery", "Classics"]
        await cache.refresh(service: service)
        XCTAssertEqual(cache.genres.names, ["Classics", "Mystery"])
        server.books[0].tags = ["Kids"]
        server.books[0].genres = ["Classics"]
        await cache.refresh(service: service, full: true)
        XCTAssertEqual(told.map(\.library), ["lib"])
        XCTAssertEqual(told.map(\.names), [["Road Trip"]])
        XCTAssertEqual(told.map(\.genres), [["Mystery"]])
        await cache.refresh(service: service, full: true)
        XCTAssertEqual(told.count, 1)
    }

    func test_aFailedSyncTellsNothingAndTheNextGoodOneDoes() async {
        await cache.refresh(service: service)
        server.books[0].tags = ["Kids"]
        server.failAfterPages = 0
        await cache.refresh(service: service, full: true)
        XCTAssertTrue(told.isEmpty)
        server.failAfterPages = nil
        await cache.refresh(service: service, full: true)
        XCTAssertEqual(told.map(\.names), [["Road Trip"]])
    }

    func test_anOfflineSyncTellsNothing() async {
        await cache.refresh(service: service)
        server.books = []
        OfflineURLProtocol.handler = nil
        await cache.refresh(service: service, full: true)
        XCTAssertTrue(cache.isOffline)
        XCTAssertTrue(told.isEmpty)
    }

    func test_aQuickSyncThatReadsNoBookAgainTellsNothing() async {
        await cache.refresh(service: service)
        server.books[0].tags = ["Kids"]
        await cache.refresh(service: service)
        XCTAssertEqual(cache.tags.names, ["Kids", "Road Trip"], "the quick pass read no book again")
        XCTAssertTrue(told.isEmpty)
    }

    /// A saved edit shows at once, with no sync after it: the one that
    /// would follow can fail.
    func test_tagsSavedHereShowWithoutASyncAndATagGoneIsTold() async {
        await cache.refresh(service: service)
        OfflineURLProtocol.handler = nil
        await cache.setTags(["Kids", "Book Club"], ofBook: "b1")
        XCTAssertEqual(cache.book(id: "b1")?.shownTags, ["Kids", "Book Club"])
        XCTAssertEqual(cache.tags.names, ["Book Club", "Kids"])
        XCTAssertEqual(told.map(\.names), [["Road Trip"]])
        let reopened = LibraryCache(database: cache.database, localProgress: PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                                    defaults: UserDefaults(suiteName: UUID().uuidString)!)
        XCTAssertEqual(reopened.book(id: "b1")?.shownTags, ["Kids", "Book Club"], "stored, not only shown")
    }

    /// A sync that read the book before the edit does not put back the
    /// tags it read.
    func test_tagsSavedDuringASyncOutlastIt() async {
        await cache.refresh(service: service)
        let cache = self.cache!
        server.beforeItems = { [unowned self] in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    if saving == nil { saving = Task { await cache.setTags(["Kids", "Book Club"], ofBook: "b1") } }
                }
            }
        }
        await cache.refresh(service: service, full: true)
        await saving?.value
        XCTAssertEqual(cache.book(id: "b1")?.shownTags, ["Kids", "Book Club"])
    }

    /// A book in a library not on screen: its row is saved too, and is
    /// right when that library is chosen.
    func test_tagsSavedOnABookInAnotherLibraryShowThere() async {
        server.secondLibrary = true
        server.secondLibraryBooks = [.init(id: "c1", title: "Elsewhere", updatedAt: 1, tags: ["Old"])]
        await cache.refresh(service: service)
        OfflineURLProtocol.handler = nil
        await cache.setTags(["Old", "Saved"], ofBook: "c1")
        XCTAssertTrue(told.isEmpty)
        cache.selectLibrary("lib2")
        XCTAssertEqual(cache.book(id: "c1")?.shownTags, ["Old", "Saved"])
        XCTAssertEqual(cache.tags.names, ["Old", "Saved"])
    }

    func test_aSyncDuringWhichTheLibraryWasSwitchedTellsNothing() async {
        server.secondLibrary = true
        await cache.refresh(service: service)
        server.books[0].tags = ["Kids"]
        let cache = self.cache!
        server.beforeItems = { DispatchQueue.main.sync { MainActor.assumeIsolated { cache.selectLibrary("lib2") } } }
        await cache.refresh(service: service, full: true)
        XCTAssertEqual(cache.selectedLibraryID, "lib2")
        XCTAssertTrue(told.isEmpty)
    }
}

/// Series order, through `SeriesReading`: the one place that decides what
/// is next, what is left and how far through a series the listener is.
final class SeriesReadingTests: XCTestCase {
    private func book(_ id: String, duration: Double = 3600, author: String = "A") -> ShelfCore.LibraryItem {
        let json: [String: Any] = ["id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0,
                                   "media": ["id": "m\(id)", "duration": duration, "metadata": ["title": "Book \(id)", "authorName": author]]]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func progress(_ id: String, time: Double, duration: Double = 3600, finished: Bool = false, finishedAt: Int64? = nil) -> MediaProgress {
        MediaProgress(id: id, libraryItemId: id, episodeId: nil, duration: duration, progress: time / duration, currentTime: time,
                      isFinished: finished, hideFromContinueListening: nil, lastUpdate: 1, startedAt: nil, finishedAt: finishedAt)
    }

    private func series(_ ids: [String]) -> SeriesEntry {
        SeriesEntry(id: "s", libraryId: "lib", name: "S", nameIgnorePrefix: nil, addedAt: nil,
                    books: ids.enumerated().map { SeriesBook(bookID: $1, sequence: "\($0 + 1)") })
    }

    private func reading(_ ids: [String], present: [String]? = nil, _ progress: [String: MediaProgress] = [:]) -> SeriesReading {
        SeriesReading(series: series(ids), books: (present ?? ids).map { book($0) }, progress: progress)
    }

    // MARK: What comes next

    func test_untouchedSeriesStartsAtBookOne() {
        let r = reading(["1", "2", "3"])
        XCTAssertEqual(r.state, .notStarted)
        XCTAssertEqual(r.next?.id, "1")
        XCTAssertFalse(r.nextIsStarted)
        XCTAssertEqual(r.firstUnstarted?.id, "1")
        XCTAssertNil(r.lastFinishedAt)
        XCTAssertEqual(r.remainingDuration, 3 * 3600)
        XCTAssertEqual(r.facts, "3 books · 3h")
        XCTAssertEqual(r.progressLine, "Not started")
        XCTAssertEqual(r.fractionFinished, 0)
    }

    func test_nextIsTheStartedBookElseTheFirstUnfinished() {
        XCTAssertEqual(reading(["1", "2", "3"], ["1": progress("1", time: 3600, finished: true)]).next?.id, "2")
        // A started book wins over an earlier untouched one.
        XCTAssertEqual(reading(["1", "2", "3"], ["3": progress("3", time: 5)]).next?.id, "3")
    }

    func test_partWayCountsFinishedBooksAndTimeLeft() {
        let r = reading(["1", "2", "3"], ["1": progress("1", time: 3600, finished: true, finishedAt: 50), "2": progress("2", time: 1800)])
        XCTAssertEqual(r.state, .inProgress)
        XCTAssertEqual(r.finished, 1)
        XCTAssertEqual(r.next?.id, "2")
        XCTAssertTrue(r.nextIsStarted)
        // Half of book 2 and all of book 3.
        XCTAssertEqual(r.remainingDuration, 1800 + 3600)
        XCTAssertEqual(r.progressLine, "1 of 3 finished · 1h 30m left")
        XCTAssertEqual(r.fractionFinished, 1.0 / 3, accuracy: 0.0001)
        // Home offers the first book not begun, and dates the series by its last finish.
        XCTAssertEqual(r.firstUnstarted?.id, "3")
        XCTAssertEqual(r.lastFinishedAt, 50)
    }

    func test_afterFinishingABookTheNextIsNotYetStarted() {
        let r = reading(["1", "2"], ["1": progress("1", time: 3600, finished: true)])
        XCTAssertEqual(r.state, .inProgress, "a finished book means the series is under way")
        XCTAssertEqual(r.next?.id, "2")
        XCTAssertFalse(r.nextIsStarted)
        XCTAssertEqual(r.lastFinishedAt, 1, "falls back to the last update when the server gave no finish time")
    }

    func test_everyBookFinished() {
        let r = reading(["1", "2"], ["1": progress("1", time: 3600, finished: true), "2": progress("2", time: 10, finished: true)])
        XCTAssertEqual(r.state, .finished)
        XCTAssertNil(r.next)
        XCTAssertNil(r.firstUnstarted)
        XCTAssertTrue(r.remaining.isEmpty)
        XCTAssertEqual(r.remainingDuration, 0)
        XCTAssertEqual(r.progressLine, "All 2 finished")
        XCTAssertEqual(r.fractionFinished, 1)
    }

    func test_nextAfterABookSkipsFinishedOnesAndStopsAtTheEnd() {
        let r = reading(["1", "2", "3", "4"], ["3": progress("3", time: 3600, finished: true)])
        XCTAssertEqual(r.next(after: "1")?.id, "2")
        XCTAssertEqual(r.next(after: "2")?.id, "4", "book 3 is finished")
        XCTAssertNil(r.next(after: "4"), "nothing follows the last book")
        XCTAssertNil(r.next(after: "not-in-series"))
        // It looks forward only: an unfinished earlier book is not "after".
        XCTAssertNil(reading(["1", "2"]).next(after: "2"))
    }

    // MARK: What is left

    func test_remainingBooksAreInListeningOrder() {
        // 1 finished, 2 skipped, 3 in progress (so it is next), 4 and 5 untouched.
        let r = reading(["1", "2", "3", "4", "5"], ["1": progress("1", time: 3600, finished: true), "3": progress("3", time: 600)])
        XCTAssertEqual(r.remaining.map(\.id), ["3", "4", "5", "2"], "from the next book on; a skipped book comes last")

        // Books already on the device or downloading are not asked for again.
        XCTAssertEqual(r.toDownload(limit: 3, hasDownload: { $0 == "4" }).map(\.id), ["3", "5", "2"])
        XCTAssertTrue(r.toDownload(limit: 3, hasDownload: { _ in true }).isEmpty)
        XCTAssertEqual(r.toDownload(hasDownload: { _ in false }).count, 4)
        XCTAssertTrue(r.toDownload(limit: 0, hasDownload: { _ in false }).isEmpty)

        // Not what is already queued, and not the book in the player.
        XCTAssertEqual(r.toQueue(queued: { $0 == "5" }, loadedID: "3").map(\.id), ["4", "2"])
    }

    // MARK: Odd data

    func test_booksTheServerRemovedAreNeitherCountedNorNext() {
        // No books left in the cache.
        let empty = reading(["1", "2"], present: [])
        XCTAssertEqual(empty.state, .notStarted)
        XCTAssertNil(empty.next)
        XCTAssertEqual(empty.fractionFinished, 0)
        XCTAssertEqual(empty.facts, "0 books")

        // Book 1 is gone: book 2 leads, and progress recorded for the
        // missing book does not count as a finished book.
        let r = reading(["1", "2", "3"], present: ["2", "3"], ["1": progress("1", time: 3600, finished: true)])
        XCTAssertEqual(r.total, 2)
        XCTAssertEqual(r.finished, 0)
        XCTAssertEqual(r.next?.id, "2")
        XCTAssertNil(r.next(after: "1"), "the missing book is not in the reading")
        XCTAssertEqual(r.sequences["2"], "2", "sequence numbers stay the series' own")
    }

    func test_zeroLengthsOverrunsAndMixedAuthors() {
        let books = [book("2", duration: 0, author: "A"), book("3", duration: 100, author: "B")]
        let odd = SeriesReading(series: series(["1", "2", "3"]), books: books, progress: ["3": progress("3", time: 500, duration: 100)])
        XCTAssertEqual(odd.next?.id, "3", "the started book")
        XCTAssertEqual(odd.remainingDuration, 0, "a position past the end is not negative time left")
        XCTAssertNil(odd.author)
        XCTAssertEqual(odd.facts, "2 books · 1m")
        XCTAssertEqual(reading(["1"]).author, "A")
    }

    func test_aMissingSequenceFallsBackToThePosition() {
        let entry = SeriesEntry(id: "s", libraryId: "lib", name: "S", nameIgnorePrefix: nil, addedAt: nil,
                                books: [SeriesBook(bookID: "1", sequence: "0.5"), SeriesBook(bookID: "2", sequence: nil)])
        let r = SeriesReading(series: entry, books: [book("1"), book("2")], progress: [:])
        XCTAssertEqual(r.sequences, ["1": "0.5", "2": "2"])
    }
}
