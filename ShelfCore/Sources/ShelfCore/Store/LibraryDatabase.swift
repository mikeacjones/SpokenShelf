import Foundation
import os

/// The on-device store: the library cache, progress mirror, listening
/// journal, position history, bookmarks, queue and offline operations.
///
/// Backed by the system SQLite (no external dependency). Two
/// connections share one WAL-mode file: `reader` for the main actor's
/// synchronous reads (Home must draw from it on the first frame) and
/// `writer` for everything else, so a sync's transaction never blocks a
/// read.
public final class LibraryDatabase: Sendable {
    package let reader: SQLiteConnection
    package let writer: SQLiteConnection
    package let url: URL

    static let schemaVersion: Int64 = 6

    /// Which lists were changed on this device, and when in the order of
    /// such changes. A sync notes where that order stands before asking
    /// the server for the lists; when the answer comes, a list changed
    /// since, or one that had a change waiting when the server was asked,
    /// is newer here than in the answer and is left as it is. Every other
    /// list is taken from the answer.
    package let listEdits = OSAllocatedUnfairLock(initialState: (count: 0, when: [String: Int]()))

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
    package func eraseAccountData(preservingUnsynced: Bool = false) throws {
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
                try db.execute("CREATE INDEX IF NOT EXISTS series_books_book ON series_books(bookId)")
                try db.execute("CREATE INDEX IF NOT EXISTS list_books_book ON list_books(bookId)")
            } else if version == 5 {
                try db.execute("CREATE INDEX IF NOT EXISTS series_books_book ON series_books(bookId)")
                try db.execute("CREATE INDEX IF NOT EXISTS list_books_book ON list_books(bookId)")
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
    CREATE INDEX IF NOT EXISTS series_books_book ON series_books(bookId);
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
    CREATE INDEX IF NOT EXISTS list_books_book ON list_books(bookId);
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
