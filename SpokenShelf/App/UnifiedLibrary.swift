import Foundation
import Observation
import ShelfCore
import ShelfPhoneCore

/// The libraries of every account saved on this device, side by side. Each
/// account keeps its own store; this reads them all, so books from two
/// servers can be browsed and searched in one place. It only reads: a book
/// is opened and played in its own account, which the app switches to.
@Observable
@MainActor
final class UnifiedLibrary {
    /// One account's library as it was last synced.
    struct Source: Identifiable {
        let id: String
        /// "user · server".
        let label: String
        let books: [LibraryItem]
        let progress: [String: MediaProgress]
        /// The server's address, for covers.
        let base: URL?
        let isSignedIn: Bool
        let entries: [Entry]
        let index: SearchIndex

        init(id: String, label: String, books: [LibraryItem], progress: [String: MediaProgress], base: URL?, isSignedIn: Bool) {
            self.id = id
            self.label = label
            self.books = books
            self.progress = progress
            self.base = base
            self.isSignedIn = isSignedIn
            self.entries = books
                .map {
                    Entry(book: $0, accountID: id, accountLabel: label, progress: progress[$0.id],
                          coverURL: LibraryService.coverURL(for: $0, base: base))
                }
                .sorted {
                    SortKey.ignoringArticle($0.book.title)
                        .localizedCaseInsensitiveCompare(SortKey.ignoringArticle($1.book.title)) == .orderedAscending
                }
            self.index = SearchIndex(books: books)
        }
    }

    /// A book and the account it belongs to.
    struct Entry: Identifiable {
        let book: LibraryItem
        let accountID: String
        let accountLabel: String
        let progress: MediaProgress?
        let coverURL: URL?
        // The same book id can be in two accounts (two users of a server).
        var id: String { accountID + "/" + book.id }
    }

    private(set) var sources: [Source] = []
    /// Books in progress across accounts, most recently listened first.
    private(set) var inProgress: [Entry] = []
    private(set) var isRefreshing = false

    /// Reads every saved account's store. Fast: a few thousand rows each.
    func load(_ accounts: [Accounts.Saved]) {
        let loaded = accounts.map { Self.read($0) }
        sources = loaded
        inProgress = loaded
            .flatMap(\.entries)
            .filter { ($0.progress?.effectiveProgress ?? 0) > 0 && $0.progress?.isFinished != true }
            .sorted { ($0.progress?.lastUpdate ?? 0) > ($1.progress?.lastUpdate ?? 0) }
    }

    /// Syncs the accounts that are not on screen with their servers, each
    /// with its own sign-in, then reads again. The account on screen keeps
    /// itself up to date. A server that cannot be reached is left as it
    /// was: one unreachable account does not hold up the rest.
    func refresh(_ accounts: [Accounts.Saved], activeID: String) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        // Asked each time round: the listener may switch while this runs.
        for account in accounts where account.id != activeID && account.id != AppModel.current?.environment.id {
            let environment = AccountEnvironment.live(id: account.id)
            let auth = environment.auth()
            await auth.restore()
            // Its listening first, so that what comes back is current.
            await InactiveAccountUpload.send(environment, restored: auth)
            guard case .signedIn = auth.state, let database = try? LibraryDatabase(url: environment.databaseURL) else { continue }
            _ = try? await LibrarySync(database: database).sync(service: LibraryService(client: auth.client))
        }
        load(accounts)
    }

    private static func read(_ account: Accounts.Saved) -> Source {
        let environment = AccountEnvironment.live(id: account.id)
        guard let database = environment.openExistingDatabase() else {
            return Source(id: account.id, label: account.label, books: [], progress: [:], base: environment.serverBase, isSignedIn: environment.hasSignIn)
        }
        let cache = environment.makeCache(database: database)
        return Source(id: account.id, label: account.label, books: cache.books, progress: cache.progress,
                      base: environment.serverBase, isSignedIn: environment.hasSignIn)
    }

    /// Every book of every account.
    var all: [Entry] { sources.flatMap(\.entries) }

    /// Books whose title, author, narrator or series matches, from every
    /// account, by the same rule as Search.
    func search(_ query: String) -> [Entry] {
        sources.flatMap { source -> [Entry] in
            let ids = Set(source.index.search(query).bookIDs)
            guard !ids.isEmpty else { return [] }
            return source.entries.filter { ids.contains($0.book.id) }
        }
    }
}
