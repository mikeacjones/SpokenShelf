import Foundation
import os

/// The on-device store: the library cache, progress mirror, listening
/// journal, position history, bookmarks, queue and offline operations.
///
/// Backed by the system SQLite (no dependency; see ss-19u.2). Two
/// connections share one WAL-mode file: `reader` for the main actor's
/// synchronous reads (Home must draw from it on the first frame) and
/// `writer` for everything else, so a sync's transaction never blocks a
/// read.
public final class LibraryDatabase: Sendable {
    let reader: SQLiteConnection
    let writer: SQLiteConnection
    let url: URL

    static let schemaVersion: Int64 = 5

    /// Which lists were changed on this device, and when in the order of
    /// such changes. A sync notes where that order stands before asking
    /// the server for the lists; when the answer comes, a list changed
    /// since, or one that had a change waiting when the server was asked,
    /// is newer here than in the answer and is left as it is. Every other
    /// list is taken from the answer.
    private let listEdits = OSAllocatedUnfairLock(initialState: (count: 0, when: [String: Int]()))

    func noteListEdit(key: String, serverID: String?) {
        listEdits.withLock { state in
            state.count += 1
            state.when[key] = state.count
            if let serverID { state.when[serverID] = state.count }
        }
    }

    /// Where list editing stands now, to compare when a sync's answer
    /// arrives.
    func listEditMark() throws -> (edits: Int, pending: Set<String>) {
        let pending = Set(try writer.query("SELECT DISTINCT itemId FROM pending_ops WHERE kind LIKE 'list%'") { $0.text(0) })
        return (listEdits.withLock { $0.count }, pending)
    }

    /// The lists (by key or server id) for which an answer asked for at
    /// `mark` is out of date.
    func listsChanged(since mark: (edits: Int, pending: Set<String>)) -> Set<String> {
        let edited = listEdits.withLock { state in state.when.filter { $0.value > mark.edits }.map(\.key) }
        var stale = mark.pending.union(edited)
        // A waiting change names its list by key; the answer names it by
        // server id.
        for key in mark.pending {
            if let serverID = try? list(key: key)?.serverID { stale.insert(serverID) }
        }
        return stale
    }

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try SQLiteConnection(path: url.path)
        try Self.migrate(writer)
        reader = try SQLiteConnection(path: url.path)
    }

    /// An in-memory-like database in a temporary file, for tests and
    /// previews.
    public static func temporary() throws -> LibraryDatabase {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-\(UUID().uuidString).sqlite")
        return try LibraryDatabase(url: url)
    }

    public nonisolated static func defaultURL(demo: Bool = false) -> URL {
        let fm = FileManager.default
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        return support
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(demo ? "demo.sqlite" : "library.sqlite")
    }

    /// Removes account data from the database.
    ///
    /// - Parameter preservingUnsynced: When `true` (on sign-out, before it is
    ///   known whether the same account will sign back in), wipes server-mirror
    ///   tables while keeping unsynced listening journal entries, queued offline
    ///   operations, and the local bookmarks and lists those operations need.
    ///   When `false` (switching to a different account), wipes every table.
    func eraseAccountData(preservingUnsynced: Bool = false) throws {
        try writer.transaction {
            for table in ["books", "series", "series_books", "authors",
                          "progress", "libraries", "sync_state", "item_details",
                          "position_history", "queue"] {
                try writer.run("DELETE FROM \(table)")
            }
            if preservingUnsynced {
                try writer.run("DELETE FROM journal WHERE synced = 1")
                try writer.run(
                    "DELETE FROM bookmarks WHERE itemId NOT IN (SELECT itemId FROM pending_ops WHERE kind IN ('createBookmark', 'updateBookmark') AND itemId IS NOT NULL)"
                )
                try writer.run(
                    "DELETE FROM lists WHERE serverId IS NOT NULL AND key NOT IN (SELECT itemId FROM pending_ops WHERE kind LIKE 'list%' AND itemId IS NOT NULL)"
                )
                try writer.run("DELETE FROM list_books WHERE listKey NOT IN (SELECT key FROM lists)")
            } else {
                for table in ["lists", "list_books", "journal", "bookmarks", "pending_ops"] {
                    try writer.run("DELETE FROM \(table)")
                }
            }
        }
    }

    // MARK: - Schema

    /// Creates or migrates the tables. Upgrading from schema v4 adds the
    /// new book availability columns in place so unsynced offline data
    /// (journal, bookmarks, queue, pending operations) is never dropped.
    private static func migrate(_ db: SQLiteConnection) throws {
        let version = try db.query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        guard version != schemaVersion else { return }
        try db.transaction {
            if version == 4 {
                try db.execute("ALTER TABLE books ADD COLUMN isMissing INTEGER")
                try db.execute("ALTER TABLE books ADD COLUMN isInvalid INTEGER")
            } else {
                if version != 0 {
                    let tables = try db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'") { $0.text(0) }
                    for table in tables { try db.execute("DROP TABLE IF EXISTS \"\(table)\"") }
                }
                try db.execute(schema)
            }
            try db.execute("PRAGMA user_version = \(schemaVersion)")
        }
    }

    static let schema = """
    CREATE TABLE IF NOT EXISTS libraries (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, mediaType TEXT NOT NULL, displayOrder INTEGER
    );
    CREATE TABLE IF NOT EXISTS books (
        id TEXT PRIMARY KEY,
        libraryId TEXT NOT NULL,
        mediaId TEXT NOT NULL,
        title TEXT, titleIgnorePrefix TEXT, subtitle TEXT,
        author TEXT, authorLF TEXT, narrator TEXT, seriesName TEXT,
        genres TEXT, tags TEXT, publishedYear TEXT, publisher TEXT, description TEXT,
        isbn TEXT, asin TEXT, language TEXT, explicit INTEGER, abridged INTEGER,
        coverPath TEXT, numTracks INTEGER, numAudioFiles INTEGER, numChapters INTEGER,
        duration REAL, size INTEGER, numFiles INTEGER,
        addedAt INTEGER NOT NULL, updatedAt INTEGER,
        isMissing INTEGER, isInvalid INTEGER
    );
    CREATE INDEX IF NOT EXISTS books_library ON books(libraryId);
    CREATE TABLE IF NOT EXISTS series (
        id TEXT PRIMARY KEY, libraryId TEXT NOT NULL, name TEXT NOT NULL, nameIgnorePrefix TEXT, addedAt INTEGER
    );
    CREATE TABLE IF NOT EXISTS series_books (
        seriesId TEXT NOT NULL, bookId TEXT NOT NULL, sequence TEXT, position INTEGER NOT NULL,
        PRIMARY KEY (seriesId, bookId)
    );
    CREATE TABLE IF NOT EXISTS authors (
        id TEXT PRIMARY KEY, libraryId TEXT NOT NULL, name TEXT NOT NULL, lastFirst TEXT, numBooks INTEGER
    );
    -- Playlists and collections: each known by a key made on the device
    -- (for a list from the server, the server's id) with the server id
    -- beside it, empty until the server has the list.
    CREATE TABLE IF NOT EXISTS lists (
        key TEXT PRIMARY KEY, serverId TEXT, kind TEXT NOT NULL, libraryId TEXT NOT NULL,
        name TEXT NOT NULL, description TEXT, state TEXT NOT NULL DEFAULT 'saved', createdAt INTEGER NOT NULL DEFAULT 0,
        sentName TEXT, sentBooks TEXT, sentAt INTEGER
    );
    CREATE INDEX IF NOT EXISTS lists_library ON lists(libraryId);
    CREATE TABLE IF NOT EXISTS list_books (
        listKey TEXT NOT NULL, bookId TEXT NOT NULL, position INTEGER NOT NULL,
        PRIMARY KEY (listKey, bookId)
    );
    CREATE TABLE IF NOT EXISTS progress (
        itemId TEXT PRIMARY KEY, progressId TEXT, duration REAL, progress REAL, currentTime REAL,
        isFinished INTEGER, hideFromContinue INTEGER, lastUpdate INTEGER, startedAt INTEGER, finishedAt INTEGER
    );
    CREATE TABLE IF NOT EXISTS sync_state (
        libraryId TEXT PRIMARY KEY, cursor INTEGER NOT NULL, lastFullReconcile REAL, isComplete INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS item_details (
        itemId TEXT PRIMARY KEY, json BLOB NOT NULL, fetchedAt REAL NOT NULL
    );
    CREATE TABLE IF NOT EXISTS journal (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        itemId TEXT NOT NULL, position REAL NOT NULL, duration REAL NOT NULL,
        wallTime INTEGER NOT NULL, listened REAL NOT NULL,
        sessionId TEXT, sessionOpen INTEGER NOT NULL, isFinished INTEGER NOT NULL DEFAULT 0,
        synced INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS journal_unsynced ON journal(synced, itemId);
    CREATE TABLE IF NOT EXISTS position_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        itemId TEXT NOT NULL, fromPosition REAL NOT NULL, toPosition REAL NOT NULL,
        cause TEXT NOT NULL, at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS history_item ON position_history(itemId, at);
    CREATE TABLE IF NOT EXISTS bookmarks (
        itemId TEXT NOT NULL, time REAL NOT NULL, title TEXT NOT NULL, createdAt INTEGER NOT NULL,
        PRIMARY KEY (itemId, time)
    );
    CREATE TABLE IF NOT EXISTS queue (
        itemId TEXT PRIMARY KEY, position INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS pending_ops (
        id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, itemId TEXT, payload BLOB, createdAt REAL NOT NULL
    );
    """
}

// MARK: - Library cache

extension LibraryDatabase {
    /// Reads everything the screens need for one library, plus the list of
    /// libraries. Runs on the reader connection; cheap enough for launch.
    func snapshot(libraryID: String?) throws -> LibrarySnapshot {
        var snap = LibrarySnapshot()
        snap.libraries = try libraries()
        snap.syncStates = Dictionary(uniqueKeysWithValues: try syncStates().map { ($0.libraryId, $0) })
        guard let libraryID = libraryID ?? snap.libraries.first(where: { !$0.isPodcast })?.id else { return snap }
        snap.books = try books(libraryID: libraryID)
        snap.series = try series(libraryID: libraryID)
        snap.authors = try authors(libraryID: libraryID)
        snap.collections = try collections(libraryID: libraryID)
        snap.progress = try progress()
        return snap
    }

    func libraries() throws -> [Library] {
        try reader.query("SELECT id, name, mediaType, displayOrder FROM libraries ORDER BY displayOrder, name") {
            Library(id: $0.text(0), name: $0.text(1), mediaType: $0.text(2), displayOrder: $0.optionalInt(3).map(Int.init))
        }
    }

    func authors(libraryID: String) throws -> [AuthorEntry] {
        try reader.query(
            "SELECT id, libraryId, name, lastFirst, numBooks FROM authors WHERE libraryId = ? ORDER BY COALESCE(lastFirst, name) COLLATE NOCASE",
            [.text(libraryID)]
        ) { AuthorEntry(id: $0.text(0), libraryId: $0.text(1), name: $0.text(2), lastFirst: $0.optionalText(3), numBooks: Int($0.int(4))) }
    }

    private static let bookColumns = """
    id, libraryId, mediaId, title, titleIgnorePrefix, subtitle, author, authorLF, narrator, seriesName,
    genres, tags, publishedYear, publisher, description, isbn, asin, language, explicit, abridged,
    coverPath, numTracks, numAudioFiles, numChapters, duration, size, numFiles, addedAt, updatedAt,
    isMissing, isInvalid
    """

    func books(libraryID: String) throws -> [LibraryItem] {
        try reader.query("SELECT \(Self.bookColumns) FROM books WHERE libraryId = ?", [.text(libraryID)], Self.book(from:))
            .filter(\.isLibraryBook)
    }

    func book(id: String) throws -> LibraryItem? {
        try reader.query("SELECT \(Self.bookColumns) FROM books WHERE id = ?", [.text(id)], Self.book(from:))
            .first
            .flatMap { $0.isLibraryBook ? $0 : nil }
    }

    private static func book(from row: SQLRow) -> LibraryItem {
        func list(_ column: Int32) -> [String]? {
            row.optionalText(column).map { $0.isEmpty ? [] : $0.components(separatedBy: "\u{1F}") }
        }
        let metadata = MediaMetadata(
            title: row.optionalText(3),
            subtitle: row.optionalText(5),
            authorName: row.optionalText(6),
            narratorName: row.optionalText(8),
            seriesName: row.optionalText(9),
            genres: list(10),
            publishedYear: row.optionalText(12),
            description: row.optionalText(14),
            isbn: row.optionalText(15),
            asin: row.optionalText(16),
            language: row.optionalText(17),
            explicit: row.optionalBool(18),
            abridged: row.optionalBool(19),
            titleIgnorePrefix: row.optionalText(4),
            authorNameLF: row.optionalText(7),
            publisher: row.optionalText(13)
        )
        let media = Media(
            id: row.text(2),
            metadata: metadata,
            coverPath: row.optionalText(20),
            tags: list(11),
            numTracks: row.optionalInt(21).map(Int.init),
            numAudioFiles: row.optionalInt(22).map(Int.init),
            numChapters: row.optionalInt(23).map(Int.init),
            duration: row.optionalDouble(24),
            size: row.optionalInt(25)
        )
        return LibraryItem(
            id: row.text(0),
            libraryId: row.text(1),
            mediaType: "book",
            addedAt: row.int(27),
            updatedAt: row.optionalInt(28),
            media: media,
            numFiles: row.optionalInt(26).map(Int.init),
            size: row.optionalInt(25),
            isMissing: row.optionalBool(29),
            isInvalid: row.optionalBool(30)
        )
    }

    func upsertBooks(_ items: [LibraryItem]) throws {
        let rows: [[SQLValue]] = items.filter(\.isLibraryBook).map { item in
            let m = item.media.metadata
            return [
                .text(item.id), .text(item.libraryId), .text(item.media.id),
                SQLValue(m.title), SQLValue(m.titleIgnorePrefix), SQLValue(m.subtitle),
                SQLValue(item.authorName.isEmpty ? nil : item.authorName), SQLValue(m.authorNameLF), SQLValue(item.narratorName), SQLValue(item.seriesName),
                SQLValue(m.genres?.joined(separator: "\u{1F}")), SQLValue(item.media.tags?.joined(separator: "\u{1F}")),
                SQLValue(m.publishedYear), SQLValue(m.publisher), SQLValue(m.description),
                SQLValue(m.isbn), SQLValue(m.asin), SQLValue(m.language), SQLValue(m.explicit), SQLValue(m.abridged),
                SQLValue(item.media.coverPath), SQLValue(item.media.numTracks), SQLValue(item.media.numAudioFiles),
                SQLValue(item.media.numChapters), SQLValue(item.media.duration), SQLValue(item.size ?? item.media.size),
                SQLValue(item.numFiles), .int(item.addedAt), SQLValue(item.updatedAt),
                SQLValue(item.isMissing), SQLValue(item.isInvalid),
            ]
        }
        guard let first = rows.first else { return }
        let placeholders = Array(repeating: "?", count: first.count).joined(separator: ", ")
        try writer.transaction {
            try writer.runMany("INSERT OR REPLACE INTO books (\(Self.bookColumns)) VALUES (\(placeholders))", rows)
        }
    }

    func deleteBooks(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try writer.transaction {
            try writer.runMany("DELETE FROM books WHERE id = ?", ids.map { [.text($0)] })
            try writer.runMany("DELETE FROM series_books WHERE bookId = ?", ids.map { [.text($0)] })
            try writer.runMany("DELETE FROM list_books WHERE bookId = ?", ids.map { [.text($0)] })
            try writer.runMany("DELETE FROM item_details WHERE itemId = ?", ids.map { [.text($0)] })
        }
    }

    func bookIDs(libraryID: String) throws -> Set<String> {
        Set(try writer.query("SELECT id FROM books WHERE libraryId = ?", [.text(libraryID)]) { $0.text(0) })
    }

    func replaceLibraries(_ libraries: [Library]) throws {
        try writer.transaction {
            try writer.run("DELETE FROM libraries")
            try writer.runMany(
                "INSERT INTO libraries (id, name, mediaType, displayOrder) VALUES (?, ?, ?, ?)",
                libraries.map { [.text($0.id), .text($0.name), .text($0.mediaType), SQLValue($0.displayOrder)] }
            )
            // A library removed on the server takes its cache with it.
            let ids = libraries.map(\.id)
            let kept = ids.isEmpty ? "''" : ids.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ",")
            for table in ["books", "series", "authors", "lists", "sync_state"] {
                try writer.run("DELETE FROM \(table) WHERE libraryId NOT IN (\(kept))")
            }
            try writer.run("DELETE FROM list_books WHERE listKey NOT IN (SELECT key FROM lists)")
        }
    }

    // MARK: Series, authors, collections

    func series(libraryID: String) throws -> [SeriesEntry] {
        var members: [String: [SeriesBook]] = [:]
        _ = try reader.query(
            """
            SELECT sb.seriesId, sb.bookId, sb.sequence FROM series_books sb
            JOIN series s ON s.id = sb.seriesId WHERE s.libraryId = ? ORDER BY sb.seriesId, sb.position
            """,
            [.text(libraryID)]
        ) { row -> Void in
            members[row.text(0), default: []].append(SeriesBook(bookID: row.text(1), sequence: row.optionalText(2)))
        }
        return try reader.query(
            "SELECT id, libraryId, name, nameIgnorePrefix, addedAt FROM series WHERE libraryId = ? ORDER BY COALESCE(nameIgnorePrefix, name) COLLATE NOCASE",
            [.text(libraryID)]
        ) { row in
            let id = row.text(0)
            return SeriesEntry(id: id, libraryId: row.text(1), name: row.text(2), nameIgnorePrefix: row.optionalText(3),
                               addedAt: row.optionalInt(4), books: members[id] ?? [])
        }
    }

    func replaceSeries(libraryID: String, _ series: [SeriesEntry]) throws {
        try writer.transaction {
            try writer.run("DELETE FROM series_books WHERE seriesId IN (SELECT id FROM series WHERE libraryId = ?)", [.text(libraryID)])
            try writer.run("DELETE FROM series WHERE libraryId = ?", [.text(libraryID)])
            try writer.runMany(
                "INSERT OR REPLACE INTO series (id, libraryId, name, nameIgnorePrefix, addedAt) VALUES (?, ?, ?, ?, ?)",
                series.map { [.text($0.id), .text(libraryID), .text($0.name), SQLValue($0.nameIgnorePrefix), SQLValue($0.addedAt)] }
            )
            var rows: [[SQLValue]] = []
            for entry in series {
                for (position, book) in entry.books.enumerated() {
                    rows.append([.text(entry.id), .text(book.bookID), SQLValue(book.sequence), .int(Int64(position))])
                }
            }
            try writer.runMany("INSERT OR REPLACE INTO series_books (seriesId, bookId, sequence, position) VALUES (?, ?, ?, ?)", rows)
        }
    }

    func replaceAuthors(libraryID: String, _ authors: [AuthorEntry]) throws {
        try writer.transaction {
            try writer.run("DELETE FROM authors WHERE libraryId = ?", [.text(libraryID)])
            try writer.runMany(
                "INSERT OR REPLACE INTO authors (id, libraryId, name, lastFirst, numBooks) VALUES (?, ?, ?, ?, ?)",
                authors.map { [.text($0.id), .text(libraryID), .text($0.name), SQLValue($0.lastFirst), .int(Int64($0.numBooks))] }
            )
        }
    }

    /// The library's collections, for the screens that show only those.
    func collections(libraryID: String) throws -> [CollectionEntry] {
        try lists(libraryID: libraryID).filter { $0.kind == .collection }.map {
            CollectionEntry(id: $0.id, libraryId: $0.libraryID, name: $0.name, description: $0.description, bookIDs: $0.bookIDs)
        }
    }

    func progress() throws -> [String: MediaProgress] {
        let rows = try reader.query(
            "SELECT itemId, progressId, duration, progress, currentTime, isFinished, hideFromContinue, lastUpdate, startedAt, finishedAt FROM progress"
        ) { row in
            MediaProgress(
                id: row.optionalText(1) ?? row.text(0),
                libraryItemId: row.text(0),
                episodeId: nil,
                duration: row.double(2),
                progress: row.double(3),
                currentTime: row.double(4),
                isFinished: row.bool(5),
                hideFromContinueListening: row.optionalBool(6),
                lastUpdate: row.optionalInt(7),
                startedAt: row.optionalInt(8),
                finishedAt: row.optionalInt(9)
            )
        }
        return Dictionary(rows.map { ($0.libraryItemId, $0) }, uniquingKeysWith: { a, b in (a.lastUpdate ?? 0) >= (b.lastUpdate ?? 0) ? a : b })
    }

    /// Stores server progress. With `replacingAll`, entries the server no
    /// longer reports are dropped (a full `/api/me/progress` answer).
    func upsertProgress(_ entries: [MediaProgress], replacingAll: Bool = false) throws {
        try writer.transaction {
            if replacingAll { try writer.run("DELETE FROM progress") }
            try writer.runMany(
                """
                INSERT OR REPLACE INTO progress
                (itemId, progressId, duration, progress, currentTime, isFinished, hideFromContinue, lastUpdate, startedAt, finishedAt)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                entries.filter { $0.episodeId == nil }.map { p in
                    [.text(p.libraryItemId), .text(p.id), .double(p.duration), .double(p.progress), .double(p.currentTime),
                     SQLValue(p.isFinished), SQLValue(p.hideFromContinueListening), SQLValue(p.lastUpdate),
                     SQLValue(p.startedAt), SQLValue(p.finishedAt)]
                }
            )
        }
    }

    // MARK: Sync state

    func syncStates() throws -> [LibrarySyncState] {
        try reader.query("SELECT libraryId, cursor, lastFullReconcile, isComplete FROM sync_state") { row in
            LibrarySyncState(
                libraryId: row.text(0),
                cursor: row.int(1),
                lastFullReconcile: row.optionalDouble(2).map(Date.init(timeIntervalSince1970:)),
                isComplete: row.bool(3)
            )
        }
    }

    func syncState(libraryID: String) throws -> LibrarySyncState? {
        try writer.query("SELECT libraryId, cursor, lastFullReconcile, isComplete FROM sync_state WHERE libraryId = ?", [.text(libraryID)]) { row in
            LibrarySyncState(
                libraryId: row.text(0),
                cursor: row.int(1),
                lastFullReconcile: row.optionalDouble(2).map(Date.init(timeIntervalSince1970:)),
                isComplete: row.bool(3)
            )
        }.first
    }

    func save(_ state: LibrarySyncState) throws {
        try writer.run(
            "INSERT OR REPLACE INTO sync_state (libraryId, cursor, lastFullReconcile, isComplete) VALUES (?, ?, ?, ?)",
            [.text(state.libraryId), .int(state.cursor), SQLValue(state.lastFullReconcile?.timeIntervalSince1970), SQLValue(state.isComplete)]
        )
    }

    // MARK: Item details

    func details(itemID: String) throws -> ItemDetails? {
        try reader.query("SELECT json FROM item_details WHERE itemId = ?", [.text(itemID)]) { row in
            row.blob(0).flatMap { try? JSONDecoder().decode(ItemDetails.self, from: $0) }
        }.first ?? nil
    }

    func save(_ details: ItemDetails) throws {
        let data = try JSONEncoder().encode(details)
        try writer.run(
            "INSERT OR REPLACE INTO item_details (itemId, json, fetchedAt) VALUES (?, ?, ?)",
            [.text(details.itemId), .blob(data), .double(details.fetchedAt.timeIntervalSince1970)]
        )
    }
}
