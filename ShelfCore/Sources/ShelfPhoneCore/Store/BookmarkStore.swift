import Foundation
import Observation
import ShelfCore

/// A bookmark with what a list across books needs to show beside it.
public struct BookmarkEntry: Identifiable, Hashable, Sendable {
    public let bookmark: Bookmark
    public let bookTitle: String?
    public let bookAuthor: String?
    public let libraryID: String?

    public init(bookmark: Bookmark, bookTitle: String?, bookAuthor: String?, libraryID: String?) {
        self.bookmark = bookmark
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.libraryID = libraryID
    }

    public var id: String { bookmark.id }

    /// The entries whose note or book title has a word starting with each
    /// word of the query, folded the way `SearchIndex` folds book titles.
    /// A scan: there are a few hundred bookmarks at most.
    public static func matching(_ query: String, in entries: [BookmarkEntry], limit: Int = 50) -> [BookmarkEntry] {
        let q = SearchIndex.tokens(query)
        guard !q.isEmpty else { return [] }
        var found: [BookmarkEntry] = []
        for entry in entries {
            let field = SearchIndex.tokens(entry.bookmark.title) + SearchIndex.tokens(entry.bookTitle ?? "")
            if q.allSatisfy({ word in field.contains { $0.hasPrefix(word) } }) {
                found.append(entry)
                if found.count == limit { break }
            }
        }
        return found
    }
}

/// Bookmarks stored locally first. Every create, edit and delete applies
/// to the local store at once and is handed to the `Outbox`, which sends
/// it or keeps it until it can.
@Observable
@MainActor
public final class BookmarkStore {
    public private(set) var revision = 0
    @ObservationIgnored private let database: LibraryDatabase
    @ObservationIgnored private let outbox: Outbox

    public init(database: LibraryDatabase, outbox: Outbox) {
        self.database = database
        self.outbox = outbox
    }

    /// The store changed underneath (for example after an account erase).
    public func refresh() { revision += 1 }

    public func bookmarks(for itemID: String) -> [Bookmark] {
        _ = revision
        return (try? database.reader.query(
            "SELECT itemId, title, time, createdAt FROM bookmarks WHERE itemId = ? ORDER BY time",
            [.text(itemID)]
        ) { Bookmark(libraryItemId: $0.text(0), title: $0.text(1), time: $0.double(2), createdAt: $0.int(3)) }) ?? []
    }

    /// Every bookmark, newest first, with the title and author of its book
    /// so a list can be drawn without a lookup per row. A bookmark whose
    /// book has left the cache is still returned, without them.
    public func all() -> [BookmarkEntry] {
        _ = revision
        return (try? database.reader.query(
            """
            SELECT b.itemId, b.title, b.time, b.createdAt, k.title, k.author, k.libraryId
            FROM bookmarks b LEFT JOIN books k ON k.id = b.itemId
            ORDER BY b.createdAt DESC, b.itemId, b.time
            """
        ) { row in
            BookmarkEntry(
                bookmark: Bookmark(libraryItemId: row.text(0), title: row.text(1), time: row.double(2), createdAt: row.int(3)),
                bookTitle: row.optionalText(4), bookAuthor: row.optionalText(5), libraryID: row.optionalText(6)
            )
        }) ?? []
    }

    /// The server keys bookmarks on whole seconds, so times are floored.
    public static func key(_ time: Double) -> Double { max(time.rounded(.down), 0) }

    /// Adds a bookmark, or retitles the one already at that second (the
    /// server would refuse a second one there).
    @discardableResult
    public func add(itemID: String, time: Double, title: String) async -> Bookmark {
        let (bookmark, sending) = addNow(itemID: itemID, time: time, title: title)
        await sending?.value
        return bookmark
    }

    /// Adds the bookmark on this device and hands it to the outbox,
    /// without waiting for the server: the bookmark exists from this
    /// moment, whatever the network is doing. The task finishes when the
    /// queue has been sent as far as it would go.
    @discardableResult
    public func addNow(itemID: String, time: Double, title: String) -> (bookmark: Bookmark, sending: Task<Void, Never>?) {
        let t = Self.key(time)
        let exists = bookmarks(for: itemID).contains { $0.time == t }
        let bookmark = Bookmark(libraryItemId: itemID, title: title, time: t, createdAt: PlaybackProgressStore.nowMillis())
        write(bookmark)
        let sending = outbox.submit(exists ? .updateBookmark(itemID: itemID, time: t, title: title) : .createBookmark(itemID: itemID, time: t, title: title))
        return (bookmark, sending)
    }

    public func rename(_ bookmark: Bookmark, to title: String) async {
        var updated = bookmark
        updated.title = title
        write(updated)
        await outbox.submit(.updateBookmark(itemID: bookmark.libraryItemId, time: bookmark.time, title: title))?.value
    }

    public func delete(_ bookmark: Bookmark) async {
        try? database.writer.run("DELETE FROM bookmarks WHERE itemId = ? AND time = ?", [.text(bookmark.libraryItemId), .double(bookmark.time)])
        revision += 1
        await outbox.submit(.deleteBookmark(itemID: bookmark.libraryItemId, time: bookmark.time))?.value
    }

    /// Replaces local bookmarks with the server's, keeping local changes
    /// that are still waiting to be sent.
    public func replace(with server: [Bookmark]) {
        let queued = outbox.waiting
        try? database.writer.transaction {
            try database.writer.run("DELETE FROM bookmarks")
            try database.writer.runMany(
                "INSERT OR REPLACE INTO bookmarks (itemId, time, title, createdAt) VALUES (?, ?, ?, ?)",
                server.map { [.text($0.libraryItemId), .double(Self.key($0.time)), .text($0.title), .int($0.createdAt ?? 0)] }
            )
            for op in queued {
                switch op {
                case .createBookmark(let id, let time, let title), .updateBookmark(let id, let time, let title):
                    try database.writer.run(
                        "INSERT OR REPLACE INTO bookmarks (itemId, time, title, createdAt) VALUES (?, ?, ?, ?)",
                        [.text(id), .double(time), .text(title), .int(PlaybackProgressStore.nowMillis())]
                    )
                case .deleteBookmark(let id, let time):
                    try database.writer.run("DELETE FROM bookmarks WHERE itemId = ? AND time = ?", [.text(id), .double(time)])
                case .progress, .hideSeries, .listCreate, .listRename, .listSetBooks, .listDelete:
                    break
                }
            }
        }
        revision += 1
    }

    private func write(_ bookmark: Bookmark) {
        try? database.writer.run(
            "INSERT OR REPLACE INTO bookmarks (itemId, time, title, createdAt) VALUES (?, ?, ?, ?)",
            [.text(bookmark.libraryItemId), .double(bookmark.time), .text(bookmark.title), .int(bookmark.createdAt ?? 0)]
        )
        revision += 1
    }
}
