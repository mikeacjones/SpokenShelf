import Foundation
import os
import ShelfCore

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
        /// True when `changed` is true exclusively because server progress changed.
        public var progressOnlyChanged = false
    }

    private let database: LibraryDatabase
    /// Per library store, what the last full pass settled: series names
    /// that could not be matched to stored audiobooks (e.g. restricted or
    /// ebook-only series) and how many non-playable items (ebook-only
    /// entries) the server counts in `total`. Neither is a reason to read
    /// everything again on every quick pass. Kept for the run of the app,
    /// across the instances made for each account.
    private static let settled = Settled()

    private final class Settled: @unchecked Sendable {
        private let lock = NSLock()
        private var misfitsByStore: [String: Set<String>] = [:]
        private var excludedByStore: [String: Int] = [:]
        func misfits(for key: String) -> Set<String> { lock.withLock { misfitsByStore[key] ?? [] } }
        func setMisfits(_ value: Set<String>, for key: String) { lock.withLock { misfitsByStore[key] = value } }
        func excluded(for key: String) -> Int { lock.withLock { excludedByStore[key] ?? 0 } }
        func setExcluded(_ value: Int, for key: String) { lock.withLock { excludedByStore[key] = value } }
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
        let existingLibraries = try database.libraries()
        let librariesChanged = existingLibraries.count != libraries.count || Set(existingLibraries) != Set(libraries)
        if librariesChanged { try database.replaceLibraries(libraries) }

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

        var groupsChanged = false
        for library in libraries where !library.isPodcast {
            try Task.checkCancellation()
            let key = database.url.path + "|" + library.id
            let readAll = try await syncBooks(libraryID: library.id, service: service, full: full, report: &report, onProgress: onProgress)
            if !readAll {
                // Before the series are built, so they are built from
                // the books as they now are.
                let inLibrary = changedBooks.filter { $0.libraryId == library.id }
                if !inLibrary.isEmpty {
                    let local = try database.bookIDs(libraryID: library.id)
                    let kept = inLibrary.filter(\.isLibraryBook)
                    let newlyKept = kept.filter { !local.contains($0.id) }.count
                    try database.upsertBooks(kept)
                    report.booksUpserted += kept.count
                    let dropped = inLibrary.filter { !$0.isLibraryBook && local.contains($0.id) }.map(\.id)
                    if !dropped.isEmpty {
                        try database.deleteBooks(ids: dropped)
                        report.booksDeleted += dropped.count
                    }
                    let delta = dropped.count - newlyKept
                    if delta != 0 {
                        Self.settled.setExcluded(max(0, Self.settled.excluded(for: key) + delta), for: key)
                    }
                }
            }
            var (misfit, firstGroupsChanged) = try await syncGroups(libraryID: library.id, service: service)
            if firstGroupsChanged { groupsChanged = true }
            if !readAll, misfit != Self.settled.misfits(for: key) {
                // The server's series do not fit the books stored here,
                // and not in the way they failed to after the last full
                // read: a book was changed since (matched, moved to
                // another series, a series renamed). The quick pass
                // cannot see that, so every book is read again now, and
                // the series built anew.
                _ = try await syncBooks(libraryID: library.id, service: service, full: true, report: &report, onProgress: onProgress)
                let (retriedMisfit, secondGroupsChanged) = try await syncGroups(libraryID: library.id, service: service)
                misfit = retriedMisfit
                if secondGroupsChanged { groupsChanged = true }
                Self.settled.setMisfits(misfit, for: key)
            } else if readAll {
                Self.settled.setMisfits(misfit, for: key)
            }
            report.librariesSynced += 1
        }

        let user = try await service.me()
        let progress = user.mediaProgress ?? []
        let existingProgress = try database.progress()
        let incomingProgress = Dictionary(
            progress.filter { $0.episodeId == nil }.map { ($0.libraryItemId, $0) },
            uniquingKeysWith: { a, b in (a.lastUpdate ?? 0) >= (b.lastUpdate ?? 0) ? a : b }
        )
        let progressChanged = incomingProgress != existingProgress
        if progressChanged { try database.upsertProgress(progress, replacingAll: true) }
        report.user = user
        let structuralChanged = librariesChanged || report.booksUpserted > 0 || report.booksDeleted > 0 || groupsChanged
        report.changed = structuralChanged || progressChanged
        report.progressOnlyChanged = !structuralChanged && progressChanged
        return report
    }

    // MARK: - Books

    /// Returns true when every book was read, not only new ones.
    private func syncBooks(libraryID: String, service: LibraryService, full: Bool, report: inout Report, onProgress: @Sendable (Double) -> Void) async throws -> Bool {
        var state = try database.syncState(libraryID: libraryID)
            ?? LibrarySyncState(libraryId: libraryID, cursor: 0, lastFullReconcile: nil, isComplete: false)

        let needsFullPass = full || !state.isComplete
            || state.lastFullReconcile.map { now().timeIntervalSince($0) > Self.fullPassInterval } ?? true

        let key = database.url.path + "|" + libraryID
        var newestSeen = state.cursor
        var seenPlayableIDs = Set<String>()
        var seenRawCount = 0
        var page = 0
        var total = 0
        var quickUpserts = 0
        var freshExcluded = 0
        var settledByFirstLook = false
        if state.isComplete, !needsFullPass, firstLook < pageSize {
            let response = try await service.itemsPage(libraryId: libraryID, limit: firstLook, page: 0)
            let freshAll = response.results.filter { $0.addedAt > state.cursor }
            // Settled when an item already accounted for is among them, or
            // the library has no more than these. With every one of them
            // new there may be more behind: read on in full pages below,
            // which take these again.
            if freshAll.count < response.results.count || response.results.count < firstLook {
                let freshKept = freshAll.filter(\.isLibraryBook)
                freshExcluded = freshAll.count - freshKept.count
                total = response.total
                newestSeen = max(newestSeen, response.results.map(\.addedAt).max() ?? 0)
                try database.upsertBooks(freshKept)
                report.booksUpserted += freshKept.count
                quickUpserts += freshKept.count
                settledByFirstLook = true
            }
        }
        pages: while !settledByFirstLook {
            try Task.checkCancellation()
            let response = try await service.itemsPage(libraryId: libraryID, limit: pageSize, page: page)
            total = response.total
            let items = response.results.filter(\.isLibraryBook)
            seenRawCount += response.results.count
            for item in items { seenPlayableIDs.insert(item.id) }
            newestSeen = max(newestSeen, response.results.map(\.addedAt).max() ?? 0)

            if state.isComplete && !needsFullPass {
                // Incremental: keep the library books added since the
                // cursor and stop at the first item that was not.
                let freshAll = response.results.filter { $0.addedAt > state.cursor }
                let freshKept = freshAll.filter(\.isLibraryBook)
                freshExcluded += freshAll.count - freshKept.count
                try database.upsertBooks(freshKept)
                report.booksUpserted += freshKept.count
                quickUpserts += freshKept.count
                if freshAll.count < response.results.count { break pages }
            } else {
                try database.upsertBooks(items)
                report.booksUpserted += items.count
                if !state.isComplete, total > 0 {
                    onProgress(min(Double(seenRawCount) / Double(total), 1))
                }
            }

            page += 1
            if response.results.count < pageSize || page * pageSize >= total { break }
        }

        let expectedExcluded = Self.settled.excluded(for: key) + freshExcluded
        if !needsFullPass, try database.bookIDs(libraryID: libraryID).count + expectedExcluded != total {
            // The server has more or fewer items than are accounted for:
            // one was added in a way the pass above did not see, or
            // removed. Everything is read again, now.
            // (Not counted twice: the full pass counts every book.)
            report.booksUpserted -= quickUpserts
            return try await syncBooks(libraryID: libraryID, service: service, full: true, report: &report, onProgress: onProgress)
        }
        if needsFullPass {
            // Every playable id the server has was seen above; the rest
            // are gone (or no longer carry audio).
            let local = try database.bookIDs(libraryID: libraryID)
            let removed = Array(local.subtracting(seenPlayableIDs))
            try database.deleteBooks(ids: removed)
            report.booksDeleted += removed.count
            Self.settled.setExcluded(max(0, total - seenPlayableIDs.count), for: key)
            state.lastFullReconcile = now()
        } else if freshExcluded > 0 {
            Self.settled.setExcluded(expectedExcluded, for: key)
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
    /// here disagree, and whether series, authors, or lists changed.
    private func syncGroups(libraryID: String, service: LibraryService) async throws -> (misfit: Set<String>, changed: Bool) {
        let listMark = try database.listEditMark()
        async let filterCall = service.filterData(libraryId: libraryID)
        async let collectionsCall = fetchLists(.collection, libraryID: libraryID, service: service)
        async let playlistsCall = fetchLists(.playlist, libraryID: libraryID, service: service)
        let filter = try await filterCall
        // A kind that could not be fetched is left as it was, not emptied.
        let collections = await collectionsCall
        let playlists = await playlistsCall

        let books = try database.books(libraryID: libraryID)
        let stale = Self.misfit(of: books, against: filter.series ?? [])
        let newSeries = Self.series(from: filter.series ?? [], books: books, libraryID: libraryID)
        let newAuthors = Self.authors(from: filter.authors ?? [], books: books, libraryID: libraryID)
        var changed = false
        if try database.series(libraryID: libraryID) != newSeries {
            try database.replaceSeries(libraryID: libraryID, newSeries)
            changed = true
        }
        if try database.authors(libraryID: libraryID) != newAuthors {
            try database.replaceAuthors(libraryID: libraryID, newAuthors)
            changed = true
        }
        // A list edited here since the server was asked is newer than the
        // answer and is kept; every other list is taken from it.
        let edited = database.listsChanged(since: listMark)
        if let collections, try database.replaceServerLists(libraryID: libraryID, kind: .collection, collections, keeping: edited) {
            changed = true
        }
        if let playlists, try database.replaceServerLists(libraryID: libraryID, kind: .playlist, playlists, keeping: edited) {
            changed = true
        }
        return (stale, changed)
    }

    private func fetchLists(_ kind: BookList.Kind, libraryID: String, service: LibraryService) async -> [ServerList]? {
        do {
            return try await service.lists(kind, libraryID: libraryID)
        } catch {
            if !Task.isCancelled {
                let label = kind == .collection ? "Collections" : "Playlists"
                Self.log.error("\(label, privacy: .public) sync failed: \(error.localizedDescription, privacy: .public)")
                DiagnosticsLog.shared.record("\(label) sync failed: \(error.localizedDescription)")
            }
            return nil
        }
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
        for book in books where book.isPlayableAudiobook {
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
        for book in books where book.isLibraryBook {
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
