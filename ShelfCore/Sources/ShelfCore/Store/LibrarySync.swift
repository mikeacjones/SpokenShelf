import Foundation
import os

/// Refreshes the on-device library from the server. Runs off the main
/// actor; the cache reloads from the database when a sync finishes.
///
/// Per book library:
/// - First sync: a full paged load.
/// - Later syncs: pages newest-added first, until a book is no newer
///   than the newest already here, so only new books travel. The server
///   can order by when a book was added; it cannot order by when one
///   was last changed, and asked to, it answers in an order of its own.
/// - If the server then counts a different number of books than are
///   here, something was missed or removed, and a full pass follows at
///   once.
/// - If the server's series then do not fit the stored books, a book
///   already here was changed, and a full pass follows at once.
/// - A full pass also runs every few hours, and whenever the listener
///   asks for a refresh: it brings changes to books already here and
///   removes books deleted on the server. A change the server announces
///   over its socket while the app is open is not fetched by the quick
///   pass that follows; it waits for one of these.
/// - Series and author ids come from `/filterdata`; series membership and
///   order come from each book's series field, so no endpoint that embeds
///   whole books is needed.
/// - Progress is replaced from the user (`/api/me`) on every sync.
public actor LibrarySync {
    public struct Report: Sendable {
        public var librariesSynced = 0
        public var booksUpserted = 0
        public var booksDeleted = 0
        /// The user as the server had them at the end of the sync:
        /// progress, bookmarks, hidden series, permissions. Asked for
        /// once and handed on.
        public var user: MeResponse?
        /// Whether the sync stored anything differently: books written
        /// or removed, or other libraries, series, authors, lists or
        /// progress. Nearly every sync stores nothing new.
        public var changed = false
    }

    private let database: LibraryDatabase
    /// What still did not fit, per library store, after the last time
    /// every book was read. Some of it never can (a series with a comma
    /// in its name splits in a book's own field; a restricted user is
    /// told of series whose books they cannot see), and that much is no
    /// reason to read everything again. Anything else is. Kept for the
    /// run of the app, across the instances made for each account.
    private static let settledMisfits = Misfits()

    private final class Misfits: @unchecked Sendable {
        private let lock = NSLock()
        private var byStore: [String: Set<String>] = [:]
        /// Nil until the store has been read in full once in this run:
        /// the first quick pass then settles it only if all fits.
        func value(for key: String) -> Set<String> { lock.withLock { byStore[key] ?? [] } }
        func set(_ value: Set<String>, for key: String) { lock.withLock { byStore[key] = value } }
    }
    private let pageSize: Int
    private let now: @Sendable () -> Date
    private static let log = Logger(subsystem: "tv.cruzjones.spokenshelf", category: "sync")
    public static let signposter = OSSignposter(subsystem: "tv.cruzjones.spokenshelf", category: .pointsOfInterest)

    /// How many of the newest books a look for new ones asks for first.
    /// Nearly every sync finds nothing new, and a whole page of 200 to
    /// learn that is a quarter of a megabyte each time the app comes to
    /// the front.
    private let firstLook: Int

    public init(database: LibraryDatabase, pageSize: Int = 200, firstLook: Int = 20, now: @escaping @Sendable () -> Date = Date.init) {
        self.firstLook = firstLook
        self.database = database
        self.pageSize = pageSize
        self.now = now
    }

    /// Syncs every book library. `onProgress` reports the share of a first
    /// full load done, from 0 to 1; incremental syncs report nothing.
    ///
    /// - Parameters:
    ///   - full: read every book again, not only new ones: what a
    ///     refresh the listener asked for does.
    ///   - changed: books the server has said were changed. Each is read
    ///     by itself and stored, which the quick pass, looking only for
    ///     new books, would not do. One the server no longer has, will
    ///     not show this user, or fails to read is passed over.
    public func sync(service: LibraryService, full: Bool = false, changed: Set<String> = [],
                     onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Report {
        let signpost = Self.signposter.beginInterval("Library sync")
        defer { Self.signposter.endInterval("Library sync", signpost) }

        var report = Report()
        let libraries = try await service.libraries()
        let before = try stored(libraries)
        try database.replaceLibraries(libraries)

        var changedBooks: [LibraryItem] = []
        if !full {
            for id in changed.sorted() {
                try Task.checkCancellation()
                do {
                    changedBooks.append(try await service.item(id: id))
                } catch APIError.http(let status, _) where status == 404 || status == 403 || status >= 500 {
                    continue
                }
            }
        }

        for library in libraries where !library.isPodcast {
            try Task.checkCancellation()
            let readAll = try await syncBooks(libraryID: library.id, service: service, full: full, report: &report, onProgress: onProgress)
            if !readAll {
                // Before the series are built, so they are built from
                // the books as they now are.
                let here = changedBooks.filter { $0.libraryId == library.id && $0.mediaType == "book" }
                try database.upsertBooks(here)
                report.booksUpserted += here.count
            }
            var misfit = try await syncGroups(libraryID: library.id, service: service)
            let key = database.url.path + "|" + library.id
            if !readAll, misfit != Self.settledMisfits.value(for: key) {
                // The server's series do not fit the books stored here,
                // and not in the way they failed to after the last full
                // read: a book was changed since (matched, moved to
                // another series, a series renamed). The quick pass
                // cannot see that, so every book is read again now, and
                // the series built anew.
                _ = try await syncBooks(libraryID: library.id, service: service, full: true, report: &report, onProgress: onProgress)
                misfit = try await syncGroups(libraryID: library.id, service: service)
                Self.settledMisfits.set(misfit, for: key)
            } else if readAll {
                Self.settledMisfits.set(misfit, for: key)
            }
            report.librariesSynced += 1
        }

        let user = try await service.me()
        let progress = user.mediaProgress ?? []
        try database.upsertProgress(progress, replacingAll: true)
        report.user = user
        report.changed = try report.booksUpserted + report.booksDeleted > 0 || stored(libraries) != before
        return report
    }

    /// What a sync stores besides books, to tell whether it changed.
    private func stored(_ libraries: [Library]) throws -> [AnyHashable] {
        var all: [AnyHashable] = [try database.libraries(), try database.progress()]
        for library in libraries where !library.isPodcast {
            all += [try database.series(libraryID: library.id), try database.authors(libraryID: library.id),
                    try database.lists(libraryID: library.id)]
        }
        return all
    }

    // MARK: - Books

    /// Returns true when every book was read, not only new ones.
    private func syncBooks(libraryID: String, service: LibraryService, full: Bool, report: inout Report, onProgress: @Sendable (Double) -> Void) async throws -> Bool {
        var state = try database.syncState(libraryID: libraryID)
            ?? LibrarySyncState(libraryId: libraryID, cursor: 0, lastFullReconcile: nil, isComplete: false)

        let needsFullPass = full || !state.isComplete
            || state.lastFullReconcile.map { now().timeIntervalSince($0) > Self.fullPassInterval } ?? true

        var newestSeen = state.cursor
        var seenIDs = Set<String>()
        var page = 0
        var total = 0
        var quickUpserts = 0
        var settledByFirstLook = false
        if state.isComplete, !needsFullPass, firstLook < pageSize {
            let response = try await service.itemsPage(libraryId: libraryID, limit: firstLook, page: 0)
            let items = response.results.filter { $0.mediaType == "book" }
            let fresh = items.filter { $0.addedAt > state.cursor }
            // Settled when a book already here is among them, or the
            // library has no more than these. With every one of them
            // new there may be more behind: read on in full pages
            // below, which take these again.
            if fresh.count < items.count || response.results.count < firstLook {
                total = response.total
                newestSeen = max(newestSeen, items.map(\.addedAt).max() ?? 0)
                try database.upsertBooks(fresh)
                report.booksUpserted += fresh.count
                quickUpserts += fresh.count
                settledByFirstLook = true
            }
        }
        pages: while !settledByFirstLook {
            try Task.checkCancellation()
            let response = try await service.itemsPage(libraryId: libraryID, limit: pageSize, page: page)
            total = response.total
            let items = response.results.filter { $0.mediaType == "book" }
            for item in response.results { seenIDs.insert(item.id) }
            newestSeen = max(newestSeen, items.map(\.addedAt).max() ?? 0)

            if state.isComplete && !needsFullPass {
                // Incremental: keep the books added since the cursor and
                // stop at the first one that was not.
                let fresh = items.filter { $0.addedAt > state.cursor }
                try database.upsertBooks(fresh)
                report.booksUpserted += fresh.count
                quickUpserts += fresh.count
                if fresh.count < items.count { break pages }
            } else {
                try database.upsertBooks(items)
                report.booksUpserted += items.count
                if !state.isComplete, total > 0 {
                    onProgress(min(Double(seenIDs.count) / Double(total), 1))
                }
            }

            page += 1
            if response.results.count < pageSize || page * pageSize >= total { break }
        }

        if !needsFullPass, try database.bookIDs(libraryID: libraryID).count != total {
            // The server has more or fewer books than are here: one was
            // added in a way the pass above did not see, or removed.
            // Everything is read again, now.
            // (Not counted twice: the full pass counts every book.)
            report.booksUpserted -= quickUpserts
            return try await syncBooks(libraryID: libraryID, service: service, full: true, report: &report, onProgress: onProgress)
        }
        if needsFullPass {
            // Every id the server has was seen above; the rest are gone.
            let local = try database.bookIDs(libraryID: libraryID)
            let removed = Array(local.subtracting(seenIDs))
            try database.deleteBooks(ids: removed)
            report.booksDeleted += removed.count
            state.lastFullReconcile = now()
        }
        state.cursor = newestSeen
        state.isComplete = true
        try database.save(state)
        if needsFullPass { onProgress(1) }
        return needsFullPass
    }

    /// How long the quick pass alone is trusted. A change to a book
    /// already here that does not show in the series (a new title or
    /// cover) waits this long at most, or for a refresh the listener
    /// asks for.
    static let fullPassInterval: TimeInterval = 6 * 3600

    // MARK: - Series, authors, collections

    /// Returns the series names on which the server and the books stored
    /// here disagree; empty when they fit.
    private func syncGroups(libraryID: String, service: LibraryService) async throws -> Set<String> {
        let listMark = try database.listEditMark()
        async let filterCall = service.filterData(libraryId: libraryID)
        async let collectionsCall = service.lists(.collection, libraryID: libraryID)
        async let playlistsCall = service.lists(.playlist, libraryID: libraryID)
        let filter = try await filterCall
        // A kind that could not be fetched is left as it was, not emptied.
        let collections = try? await collectionsCall
        let playlists = try? await playlistsCall

        let books = try database.books(libraryID: libraryID)
        let stale = Self.misfit(of: books, against: filter.series ?? [])
        try database.replaceSeries(libraryID: libraryID, Self.series(from: filter.series ?? [], books: books, libraryID: libraryID))
        try database.replaceAuthors(libraryID: libraryID, Self.authors(from: filter.authors ?? [], books: books, libraryID: libraryID))
        // A list edited here since the server was asked is newer than the
        // answer and is kept; every other list is taken from it.
        let edited = database.listsChanged(since: listMark)
        if let collections { try database.replaceServerLists(libraryID: libraryID, kind: .collection, collections, keeping: edited) }
        if let playlists { try database.replaceServerLists(libraryID: libraryID, kind: .playlist, playlists, keeping: edited) }
        return stale
    }

    /// The server lists a series for every book that names one, so its
    /// list and the stored books should name the same series. The names
    /// on which they differ (a series here that the server no longer
    /// has, or one on the server that no stored book is in) point to a
    /// stored book that has changed on the server since it was read.
    public static func misfit(of books: [LibraryItem], against named: [LibraryFilterData.Named]) -> Set<String> {
        let listed = Set(named.map { SeriesNameParser.key($0.name) })
        let stored = Set(books.flatMap { $0.seriesMemberships(known: listed).map { SeriesNameParser.key($0.name) } })
        return stored.symmetricDifference(listed)
    }

    /// Builds series from their names and the books that name them, in
    /// sequence order.
    public static func series(from named: [LibraryFilterData.Named], books: [LibraryItem], libraryID: String) -> [SeriesEntry] {
        var members: [String: [SeriesBook]] = [:]
        var firstAdded: [String: Int64] = [:]
        let known = Set(named.map { SeriesNameParser.key($0.name) })
        for book in books {
            for membership in book.seriesMemberships(known: known) {
                let key = SeriesNameParser.key(membership.name)
                members[key, default: []].append(SeriesBook(bookID: book.id, sequence: membership.sequence))
                firstAdded[key] = min(firstAdded[key] ?? .max, book.addedAt)
            }
        }
        return named.compactMap { ref in
            let key = SeriesNameParser.key(ref.name)
            guard let list = members[key], !list.isEmpty else { return nil }
            let ordered = list.sorted { lhs, rhs in
                if lhs.sequence == rhs.sequence { return lhs.bookID < rhs.bookID }
                return SeriesNameParser.precedes(lhs.sequence, rhs.sequence)
            }
            let name = ref.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return SeriesEntry(id: ref.id, libraryId: libraryID, name: name,
                               nameIgnorePrefix: SortKey.ignoringArticle(name),
                               addedAt: firstAdded[key], books: ordered)
        }
    }

    public static func authors(from named: [LibraryFilterData.Named], books: [LibraryItem], libraryID: String) -> [AuthorEntry] {
        var counts: [String: Int] = [:]
        var lastFirst: [String: String] = [:]
        for book in books {
            let names = book.authorName.components(separatedBy: ", ").filter { !$0.isEmpty }
            let lf = book.media.metadata.authorNameLF?.components(separatedBy: ", ")
            for (index, name) in names.enumerated() {
                counts[name.lowercased(), default: 0] += 1
                // "Last, First" pairs line up with the names when every
                // author has both parts.
                if let lf, lf.count == names.count * 2 {
                    lastFirst[name.lowercased()] = "\(lf[index * 2]), \(lf[index * 2 + 1])"
                }
            }
        }
        return named.compactMap { ref in
            let count = counts[ref.name.lowercased()] ?? 0
            guard count > 0 else { return nil }
            return AuthorEntry(id: ref.id, libraryId: libraryID, name: ref.name,
                               lastFirst: lastFirst[ref.name.lowercased()] ?? SortKey.lastFirst(ref.name), numBooks: count)
        }
    }
}

public enum SortKey {
    /// "The Hobbit" sorts as "Hobbit, The", like the server's
    /// `titleIgnorePrefix`.
    public static func ignoringArticle(_ value: String) -> String {
        for article in ["The ", "A ", "An "] where value.hasPrefix(article) && value.count > article.count {
            return String(value.dropFirst(article.count)) + ", " + article.trimmingCharacters(in: .whitespaces)
        }
        return value
    }

    /// "Arthur Conan Doyle" → "Doyle, Arthur Conan".
    public static func lastFirst(_ name: String) -> String {
        let parts = name.split(separator: " ")
        guard parts.count > 1, let last = parts.last else { return name }
        return "\(last), \(parts.dropLast().joined(separator: " "))"
    }
}
