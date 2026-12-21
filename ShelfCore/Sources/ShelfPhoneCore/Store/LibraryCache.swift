import Foundation
import Observation
import os
import ShelfCore

/// What every screen reads: the library as last synced, held in memory on
/// the main actor and loaded from `LibraryDatabase` in one read at launch,
/// so Home and Library draw on the first frame with no network call.
/// `LibrarySync` refreshes the database and `refresh()` reloads it here.
@Observable
@MainActor
public final class LibraryCache {
    public enum SyncStatus: Equatable {
        case idle
        /// The first full load of a library, with the share done.
        case initialLoad(Double)
        case syncing
    }

    // MARK: State

    /// Book libraries only; podcast libraries are hidden.
    public private(set) var libraries: [Library] = []
    public private(set) var selectedLibraryID: String?
    public private(set) var books: [LibraryItem] = [] {
        didSet { cachedStanding = nil }
    }
    public private(set) var booksByID: [String: LibraryItem] = [:]
    public private(set) var series: [SeriesEntry] = []
    public private(set) var authors: [AuthorEntry] = []
    public private(set) var narrators: [NarratorEntry] = []
    /// The tags of the selected library's books.
    public private(set) var tags = LabelIndex(books: [], \.shownTags)
    /// The genres of the selected library's books.
    public private(set) var genres = LabelIndex(books: [], \.shownGenres)
    /// Server progress merged with local, unsynced progress.
    public private(set) var progress: [String: MediaProgress] = [:] {
        didSet { cachedStanding = nil }
    }
    public private(set) var syncStatus: SyncStatus = .idle
    /// True when the last sync failed because the server couldn't be
    /// reached. Offline is a state, not an error: nothing is shown but a
    /// quiet line on Home.
    public private(set) var isOffline = false
    public private(set) var lastSyncError: String?
    public private(set) var lastSyncAt: Date?
    /// False until any library has been fully loaded once.
    public private(set) var hasLoadedOnce = false

    /// Built when something is first searched for, not at every read of
    /// the library: it was four fifths of that read, on the main thread
    /// (38 ms of 48 for 5,000 books), before the first frame and after
    /// every sync, for a search most launches never make.
    public var searchIndex: SearchIndex {
        if let builtIndex { return builtIndex }
        let index = SearchIndex(books: books, genres: genres, tags: tags)
        builtIndex = index
        return index
    }
    @ObservationIgnored private var builtIndex: SearchIndex?
    @ObservationIgnored private var cachedStanding: Standing?
    @ObservationIgnored public let database: LibraryDatabase
    @ObservationIgnored private let sync: LibrarySync
    /// The user as the last sync read them; nil when it did not finish.
    @ObservationIgnored public private(set) var lastSyncedUser: MeResponse?
    @ObservationIgnored public let localProgress: PlaybackProgressStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var activeSync: (id: UUID, full: Bool, startedAfter: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var syncSequence = 0
    /// Told of tags and genres this cache saw go: the library's tags or
    /// genres when a refresh began that are not among them once it has
    /// succeeded, in the same library. Called at most once a refresh, and
    /// only when either set has a name. Nothing else is taken as a label
    /// going: not a load, a switch of library, an erase, or a sync that
    /// failed, since each of those can show a list without a label that
    /// is still on the server.
    @ObservationIgnored public var onLabelsGone: ((_ libraryID: String, _ tags: Set<String>, _ genres: Set<String>) -> Void)?
    @ObservationIgnored private static let selectedLibraryKey = "library.selectedID"
    @ObservationIgnored private static let log = Logger(subsystem: "tv.cruzjones.spokenshelf", category: "cache")

    public init(database: LibraryDatabase, localProgress: PlaybackProgressStore, defaults: UserDefaults = .standard) {
        self.database = database
        self.sync = LibrarySync(database: database)
        self.localProgress = localProgress
        self.defaults = defaults
        self.selectedLibraryID = defaults.string(forKey: Self.selectedLibraryKey)
        self.hiddenSeriesIDs = Set(defaults.stringArray(forKey: Self.hiddenSeriesKey) ?? [])
        reload()
    }

    public var selectedLibrary: Library? {
        libraries.first { $0.id == selectedLibraryID } ?? libraries.first
    }

    public func book(id: String) -> LibraryItem? { booksByID[id] }

    public func progress(for id: String) -> MediaProgress? { progress[id] }

    // MARK: Loading

    /// Libraries shown in the Library switcher: excludes podcasts and any
    /// synced book library that holds zero playable audiobooks (such as
    /// ebook-only libraries, which Audiobookshelf also labels `mediaType == "book"`).
    /// Unsynced libraries stay visible until their first sync finishes, and
    /// if no library has audiobooks yet all non-podcast libraries remain so
    /// an empty server still shows a valid library.
    nonisolated package static func visibleLibraries(from all: [Library], populatedIDs: Set<String>,
                                                     syncStates: [String: LibrarySyncState]) -> [Library] {
        let bookLibraries = all.filter { !$0.isPodcast }
        let visible = bookLibraries.filter { populatedIDs.contains($0.id) || syncStates[$0.id]?.isComplete != true }
        return visible.isEmpty ? bookLibraries : visible
    }

    /// Reloads everything from the database. Synchronous: it is one read
    /// of a few thousand rows.
    public func reload() {
        let signpost = PerfSignpost.begin("Library cache open")
        defer { PerfSignpost.end("Library cache open", signpost) }
        do {
            let allLibraries = try database.libraries()
            let populated = try database.bookLibraryIDs()
            let syncStates = Dictionary(uniqueKeysWithValues: try database.syncStates().map { ($0.libraryId, $0) })
            libraries = Self.visibleLibraries(from: allLibraries, populatedIDs: populated, syncStates: syncStates)
            if selectedLibraryID == nil || !libraries.contains(where: { $0.id == selectedLibraryID }) {
                selectedLibraryID = libraries.first?.id
            }
            let snap = try database.snapshot(libraryID: selectedLibraryID, knownLibraries: allLibraries)
            apply(snap)
            hasLoadedOnce = snap.syncStates.values.contains(where: \.isComplete)
        } catch {
            Self.log.error("cache reload failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func apply(_ snap: LibrarySnapshot) {
        books = snap.books
        booksByID = Dictionary(snap.books.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        let known = Set(booksByID.keys)
        series = snap.series.compactMap { entry in
            var entry = entry
            entry.books = entry.books.filter { known.contains($0.bookID) }
            return entry.books.isEmpty ? nil : entry
        }
        authors = snap.authors
        narrators = Self.narrators(from: snap.books)
        tags = LabelIndex(books: snap.books, \.shownTags)
        genres = LabelIndex(books: snap.books, \.shownGenres)
        localProgress.standOverLateWords(snap.progress.values)
        progress = Self.merged(server: snap.progress, local: localProgress.records)
        builtIndex = nil
    }

    public static func narrators(from books: [LibraryItem]) -> [NarratorEntry] {
        var map: [String: (name: String, ids: [String])] = [:]
        for book in books {
            for name in (book.narratorName ?? "").components(separatedBy: ", ") where !name.isEmpty {
                map[name.lowercased(), default: (name, [])].ids.append(book.id)
            }
        }
        return map.values
            .map { NarratorEntry(name: $0.name, bookIDs: $0.ids) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func selectLibrary(_ id: String) {
        guard id != selectedLibraryID, libraries.contains(where: { $0.id == id }) else { return }
        selectedLibraryID = id
        defaults.set(id, forKey: Self.selectedLibraryKey)
        if let snap = try? database.snapshot(libraryID: id) { apply(snap) }
    }

    /// Re-reads local progress after the player saved a position, so
    /// every screen shows it without waiting for a sync.
    public func refreshLocalProgress() {
        let server = (try? database.progress()) ?? [:]
        localProgress.standOverLateWords(server.values)
        let merged = Self.merged(server: server, local: localProgress.records)
        if merged != progress { progress = merged }
    }

    // MARK: Sync

    /// Syncs with the server unless a sync is already running. Errors that
    /// mean "can't reach the server" set `isOffline`; nothing is thrown.
    ///
    /// - Parameters:
    ///   - full: read every book again, not only new ones.
    ///   - changed: books the server has said were changed, to be read
    ///     one by one (`LibrarySync.sync`).
    ///
    /// A plain refresh asked for while one is running is that one. One
    /// that asks for more, every book or particular ones, waits for it
    /// and then runs: the sync under way may have read those books
    /// before they changed, or not be reading them at all.
    public func refresh(service: LibraryService, full: Bool = false, changed: Set<String> = []) async {
        syncSequence += 1
        let requestedAt = syncSequence
        while let active = activeSync {
            await active.task.value
            guard full || !changed.isEmpty else { return }
            if active.full, active.startedAfter >= requestedAt { return }
            if Task.isCancelled { return }
        }
        let id = UUID()
        let startedAfter = syncSequence
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeSync?.id == id {
                    self.activeSync = nil
                }
                self.syncStatus = .idle
            }
            self.syncStatus = self.hasLoadedOnce ? .syncing : .initialLoad(0)
            self.lastSyncedUser = nil
            let before = (libraryID: self.selectedLibraryID, tags: self.tags, genres: self.genres)
            do {
                let report = try await self.sync.sync(service: service, full: full, changed: changed) { fraction in
                    Task { @MainActor in
                        guard case .initialLoad = self.syncStatus else { return }
                        self.syncStatus = .initialLoad(fraction)
                    }
                }
                Self.log.info("sync: \(report.booksUpserted) upserted, \(report.booksDeleted) deleted")
                self.isOffline = false
                self.lastSyncError = nil
                self.lastSyncAt = Date()
                self.lastSyncedUser = report.user
                // Not when nothing changed: the reload is tens of
                // milliseconds on the main thread at every foreground.
                // When only progress changed, refresh it in place so
                // SearchIndex and the book lists stay intact.
                if !self.hasLoadedOnce || (report.changed && !report.progressOnlyChanged) {
                    self.reload(tellingOfLabelsGoneSince: before)
                } else if report.progressOnlyChanged {
                    self.refreshLocalProgress()
                }
            } catch is CancellationError {
            } catch {
                self.isOffline = await Self.isConnectivityError(error, client: service.client)
                self.lastSyncError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DiagnosticsLog.shared.record("Library sync failed: \(self.lastSyncError ?? "")")
            }
        }
        activeSync = (id, full, startedAfter, task)
        await task.value
    }

    /// Marks the app offline without a sync attempt (e.g. a request
    /// elsewhere failed to connect).
    public func noteConnectivity(online: Bool) {
        if isOffline == online { isOffline = !online }
    }

    /// `pingTimeout` is what the sign-in screen's server check waits
    /// (`ServerProbe`), not the 20 seconds a request gets, which the
    /// refresh would spin through.
    public nonisolated static func isConnectivityError(_ error: Error, client: APIClient, pingTimeout: TimeInterval = 6) async -> Bool {
        // A 5xx may be one endpoint failing on a server that still plays
        // every book, so the server is asked something that depends on no
        // library or user: offline only if that gets a 5xx or no answer
        // either. A 4xx is an answer (a proxy that does not pass /ping).
        // Never from the cache: it would answer for a server that is gone.
        // Asked outside `get`, with no token: a 401 here must not start a
        // renewal of the session.
        if case APIError.http(let status, _) = error, status >= 500 {
            do {
                var ping = URLRequest(url: try client.url("/ping"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: pingTimeout)
                for (name, value) in client.extraHeaders { ping.setValue(value, forHTTPHeaderField: name) }
                let answer = try await client.session.data(for: ping).1 as? HTTPURLResponse
                return (answer?.statusCode ?? 500) >= 500
            } catch {
                return true
            }
        }
        if case APIError.transport(let underlying) = error {
            let code = (underlying as NSError).code
            return [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotFindHost,
                    NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed,
                    NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed, NSURLErrorSecureConnectionFailed]
                .contains(code)
        }
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        return false
    }

    /// Progress the server reported outside a sync (a pushed event). It is
    /// stored like a sync's, and what the screens show is merged with this
    /// device's own progress by `ProgressVerdict`: unsynced local
    /// listening stands until it is sent. With `replacingAll`, entries the
    /// server no longer has are dropped.
    public func apply(serverProgress entries: [MediaProgress], replacingAll: Bool = false) {
        let books = entries.filter { $0.episodeId == nil }
        guard replacingAll || !books.isEmpty else { return }
        try? database.upsertProgress(books, replacingAll: replacingAll)
        refreshLocalProgress()
    }

    // MARK: Local edits

    /// Applies an edit to the progress the screens show right away. The
    /// caller sends it to the server (or queues it).
    public func applyProgressEdit(itemID: String, _ edit: (inout MediaProgress) -> Void) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var entry = progress[itemID] ?? MediaProgress(
            id: itemID, libraryItemId: itemID, episodeId: nil,
            duration: booksByID[itemID]?.duration ?? 0, progress: 0, currentTime: 0,
            isFinished: false, hideFromContinueListening: nil, lastUpdate: now, startedAt: now, finishedAt: nil
        )
        edit(&entry)
        progress[itemID] = entry
        try? database.upsertProgress([entry])
    }

    /// A book's tags as the server has them after an edit made here,
    /// stored and shown at once: the edit's answer is enough, and a
    /// refresh after it could fail and leave the old tags showing. Waits
    /// for a running sync, which may have read the book before the edit.
    /// A book in another library has its stored row changed, which that
    /// library shows when it is chosen.
    public func setTags(_ tags: [String], ofBook id: String) async {
        while let active = activeSync { await active.task.value }
        guard var book = booksByID[id] ?? (try? database.book(id: id)) else { return }
        let before = (libraryID: selectedLibraryID, tags: self.tags, genres: genres)
        book.media.tags = tags
        try? database.upsertBooks([book])
        reload(tellingOfLabelsGoneSince: before)
    }

    /// Reloads, then tells `onLabelsGone` of the selected library's tags
    /// and genres at `before` that it has no longer.
    private func reload(tellingOfLabelsGoneSince before: (libraryID: String?, tags: LabelIndex, genres: LabelIndex)) {
        reload()
        guard let id = selectedLibraryID, id == before.libraryID else { return }
        let goneTags = Set(before.tags.names.filter { !tags.contains($0) })
        let goneGenres = Set(before.genres.names.filter { !genres.contains($0) })
        if !goneTags.isEmpty || !goneGenres.isEmpty { onLabelsGone?(id, goneTags, goneGenres) }
    }

    public func upsert(items: [LibraryItem]) {
        let kept = items.filter(\.isLibraryBook)
        guard !kept.isEmpty else { return }
        try? database.upsertBooks(kept)
        for item in kept where item.libraryId == selectedLibraryID {
            if booksByID[item.id] == nil { books.append(item) } else if let i = books.firstIndex(where: { $0.id == item.id }) { books[i] = item }
            booksByID[item.id] = item
        }
    }

    public func details(for itemID: String) -> ItemDetails? {
        try? database.details(itemID: itemID)
    }

    public func save(details: ItemDetails) {
        try? database.save(details)
    }

    /// Series removed from Continue Series, as the server last reported
    /// them plus any removed here since.
    public private(set) var hiddenSeriesIDs: Set<String> = []
    private static let hiddenSeriesKey = "home.hiddenSeries.v2"

    public func hideSeries(_ id: String) {
        setHiddenSeries(hiddenSeriesIDs.union([id]))
    }

    public func setHiddenSeries(_ ids: Set<String>) {
        guard ids != hiddenSeriesIDs else { return }
        hiddenSeriesIDs = ids
        defaults.set(ids.sorted(), forKey: Self.hiddenSeriesKey)
    }

    public func eraseAll(preservingUnsynced: Bool = false) {
        setHiddenSeries([])
        if !preservingUnsynced { localProgress.eraseAll() }
        try? database.eraseAccountData(preservingUnsynced: preservingUnsynced)
        libraries = []
        selectedLibraryID = nil
        apply(LibrarySnapshot())
        hasLoadedOnce = false
        isOffline = false
    }
}

extension LibraryCache {
    /// What of the progress decides where Home and the Library list a
    /// book: whether it is begun, finished or kept out of Continue, when
    /// a finished one was finished, and the order books were last played
    /// in. Not how far a book has got, which changes at every position
    /// saved, about every seven seconds while one plays.
    public struct Standing: Hashable {
        struct Mark: Hashable {
            let started: Bool, finished: Bool, hidden: Bool, finishedAt: Int64?
        }
        let marks: [String: Mark]
        /// Books last played at the same moment together: each screen
        /// orders those its own way, and one played since leaves them.
        let lastPlayedFirst: [Set<String>]
    }

    public var standing: Standing {
        _ = progress.count
        _ = books.count
        if let cachedStanding { return cachedStanding }
        let value = Standing(
            marks: progress.mapValues {
                .init(started: $0.effectiveProgress > 0 || $0.currentTime > 0, finished: $0.isFinished,
                      hidden: $0.hideFromContinueListening == true, finishedAt: $0.finishedAt)
            },
            lastPlayedFirst: Dictionary(grouping: progress.values) { $0.lastUpdate ?? 0 }.sorted { $0.key > $1.key }
                .map { Set($0.value.map(\.libraryItemId)) }
        )
        cachedStanding = value
        return value
    }

    /// What the screens show of each book: the server's copy, or this
    /// device's where its place stands (`ProgressVerdict`), keeping the
    /// flags only the server's copy carries.
    private static func merged(server: [String: MediaProgress], local: [String: PlaybackProgressRecord]) -> [String: MediaProgress] {
        var result = server
        for record in local.values {
            guard case .ours = ProgressVerdict(ours: record, theirs: server[record.itemId]) else { continue }
            var merged = record.mediaProgress
            if let s = server[record.itemId] {
                merged = MediaProgress(
                    id: s.id, libraryItemId: merged.libraryItemId, episodeId: nil,
                    duration: merged.duration > 0 ? merged.duration : s.duration,
                    progress: merged.progress, currentTime: merged.currentTime, isFinished: merged.isFinished,
                    hideFromContinueListening: s.hideFromContinueListening,
                    lastUpdate: merged.lastUpdate, startedAt: s.startedAt ?? merged.startedAt,
                    finishedAt: merged.isFinished ? (s.finishedAt ?? merged.finishedAt) : nil
                )
            }
            result[record.itemId] = merged
        }
        return result
    }
}
