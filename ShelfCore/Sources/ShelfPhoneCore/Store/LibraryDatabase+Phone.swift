@_exported import ShelfCore
import Foundation
import os

extension LibraryDatabase {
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

    // MARK: - Library cache

    /// Reads everything the screens need for one library, plus the list of
    /// libraries. Runs on the reader connection; cheap enough for launch.
    func snapshot(libraryID: String?, knownLibraries: [Library]? = nil) throws -> LibrarySnapshot {
        var snap = LibrarySnapshot()
        snap.libraries = try knownLibraries ?? libraries()
        snap.syncStates = Dictionary(uniqueKeysWithValues: try syncStates().map { ($0.libraryId, $0) })
        let resolvedID: String?
        if knownLibraries != nil {
            resolvedID = libraryID
        } else if let libraryID {
            resolvedID = libraryID
        } else {
            let populated = try bookLibraryIDs()
            resolvedID = LibraryCache.visibleLibraries(from: snap.libraries, populatedIDs: populated, syncStates: snap.syncStates).first?.id
        }
        guard let resolvedID else { return snap }
        snap.books = try books(libraryID: resolvedID)
        snap.series = try series(libraryID: resolvedID)
        snap.authors = try authors(libraryID: resolvedID)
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

    private static let libraryBookPredicate = """
    ((COALESCE(duration, 0) > 0 AND COALESCE(numAudioFiles, 1) > 0 AND COALESCE(numTracks, 1) > 0)
     OR isMissing = 1 OR isInvalid = 1)
    """

    func bookLibraryIDs() throws -> Set<String> {
        Set(try reader.query("SELECT DISTINCT libraryId FROM books WHERE \(Self.libraryBookPredicate)") { $0.text(0) })
    }

    func books(libraryID: String) throws -> [LibraryItem] {
        try reader.query(
            "SELECT \(Self.bookColumns) FROM books WHERE libraryId = ? AND \(Self.libraryBookPredicate)",
            [.text(libraryID)],
            Self.book(from:)
        )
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

    // MARK: Series, authors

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
