import Foundation
import ShelfCore

/// Applies what the server pushes (`ServerEvents`) through the same paths
/// a sync uses, so there is one way progress, bookmarks and library
/// changes reach the screens. It runs only with the app in the foreground
/// and signed in to a real server, and starts after the first sync, never
/// on the way to the first frame. The player, the listening journal and
/// the outbox know nothing of it: without a connection the app is exactly
/// what it was.
@MainActor
final class LiveUpdates {
    private let events = ServerEvents()
    private weak var model: AppModel?
    private let debounce: Duration
    private var listening: Task<Void, Never>?
    private var pendingRefresh: Task<Void, Never>?
    private var address: URL?
    private var hasBeenConnected = false
    private var lastCommand: Task<Void, Never>?
    /// Tests feed events without a socket behind them.
    var isApplyingForTests = false
    /// What a change in the library asks for.
    enum Refresh: Equatable {
        /// Look for new books, and read the series, authors and lists.
        case quick
        /// The same, and read these books again, one by one.
        case books(Set<String>)
        /// Read every book again.
        case everything
    }

    /// More changed books than this at once are a scan, or an edit of
    /// many: every book is read in one pass, not each by itself.
    static let manyBooks = 20
    /// Books the server has said were changed, not yet read again.
    private var changedBooks: Set<String> = []
    private var lastReadOfEverything: ContinuousClock.Instant?
    /// While a scan goes on, every book is read again this often at most.
    private let everythingGap: Duration
    /// The longest a change waits for the announcements to go quiet.
    /// They are gathered while they keep coming, but a steady run of
    /// them (someone editing book after book) must not hold every
    /// change back until it ends.
    private let longestWait: Duration
    /// When the first change not yet acted on was announced.
    private var waitingSince: ContinuousClock.Instant?
    /// What a library or lists change does, in place of a sync: tests.
    var refreshLibrary: (@MainActor (Refresh) async -> Void)?
    /// What reconnecting after a gap does: a full `syncNow`.
    var catchUp: (@MainActor () async -> Void)?

    init(model: AppModel, debounce: Duration = .seconds(2), everythingGap: Duration = .seconds(60),
         longestWait: Duration = .seconds(10)) {
        self.model = model
        self.debounce = debounce
        self.everythingGap = everythingGap
        self.longestWait = longestWait
        let stream = events.events
        listening = Task { [weak self] in
            for await event in stream { self?.handle(event) }
        }
    }

    deinit { listening?.cancel() }

    /// Connects; reconnects when the server's address has changed (the
    /// local address coming into or going out of reach); and when already
    /// set on this address, nudges a connection that is waiting to retry,
    /// since being called usually means the network just came back. Safe
    /// to call whenever the app might want updates.
    func start() {
        guard let model, !model.isDemo, case .signedIn(let user) = model.auth.state, user.id != "offline" else { return stop() }
        let target = model.auth.client.baseURL
        let auth = model.auth
        let headers = auth.serverStore.customHeaders
        let token: ServerEvents.TokenSource = { rejected in
            if let rejected { return await auth.recoverToken(rejected: rejected) }
            return await auth.token
        }
        let sameAddress = target == address
        address = target
        inOrder { [events] in
            if sameAddress {
                await events.retryNow(address: target, headers: headers, token: token)
            } else {
                await events.start(address: target, headers: headers, token: token)
            }
        }
    }

    var isRunning: Bool { address != nil }

    func stop() {
        guard address != nil else { return }
        address = nil
        hasBeenConnected = false
        changedBooks = []
        waitingSince = nil
        pendingRefresh?.cancel()
        inOrder { [events] in await events.stop() }
    }

    /// Starts and stops reach the socket in the order they were asked for.
    private func inOrder(_ work: @escaping @Sendable () async -> Void) {
        let previous = lastCommand
        lastCommand = Task {
            await previous?.value
            await work()
        }
    }

    /// One event from the server. Each case is safe to apply twice: the
    /// app's own changes come back as events too.
    func handle(_ event: ServerEvent) {
        // Stopped (signed out, in the background, another account): an
        // event still on its way is not this account's to apply.
        guard let model, isRunning || isApplyingForTests else { return }
        switch event {
        case .connected:
            // The first connection follows a sync. A later one follows a
            // gap in which anything may have changed.
            if hasBeenConnected { Task { await (catchUp ?? { await model.syncNow() })() } }
            hasBeenConnected = true
        case .disconnected:
            break
        case .progressChanged(let progress, let sessionID):
            // The echo of this device's own playback session.
            if let sessionID, sessionID == model.player.session?.id { return }
            model.cache.apply(serverProgress: [progress])
            model.player.adopt(serverProgress: progress)
        case .userChanged(let user):
            model.cache.apply(serverProgress: user.mediaProgress ?? [], replacingAll: true)
            model.apply(user: user)
            for progress in user.mediaProgress ?? [] { model.player.adopt(serverProgress: progress) }
        case .booksChanged(let ids):
            changedBooks.formUnion(ids)
            scheduleRefresh()
        case .libraryChanged, .listsChanged:
            scheduleRefresh()
        }
    }

    /// A scan or an edit sends a burst of events; they become one sync.
    /// The books it names are read again by themselves: the sync alone
    /// looks only for new books, and a book renamed, matched or given a
    /// new cover on the server would otherwise show as it was until the
    /// listener pulled to refresh.
    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let since = waitingSince ?? .now
        waitingSince = since
        let quiet = min(debounce, max(longestWait - (ContinuousClock.now - since), .zero))
        pendingRefresh = Task { [weak self] in
            try? await Task.sleep(for: quiet)
            guard !Task.isCancelled, let self else { return }
            if self.changedBooks.count > Self.manyBooks, let last = self.lastReadOfEverything {
                // A scan still going: what it names meanwhile is kept
                // for the next read of everything.
                let wait = self.everythingGap - (ContinuousClock.now - last)
                if wait > .zero { try? await Task.sleep(for: wait) }
                guard !Task.isCancelled else { return }
            }
            guard let model = self.model else { return }
            let ids = self.changedBooks
            self.changedBooks = []
            self.waitingSince = nil
            let refresh: Refresh = ids.isEmpty ? .quick : ids.count > Self.manyBooks ? .everything : .books(ids)
            if refresh == .everything { self.lastReadOfEverything = .now }
            if let refreshLibrary = self.refreshLibrary { return await refreshLibrary(refresh) }
            // A changed book may have a new cover at the old address.
            if case .books = refresh {
                for id in ids { LibraryService.coverChanged(for: id, in: model.defaults) }
            }
            await model.cache.refresh(service: model.service, full: refresh == .everything, changed: refresh == .everything ? [] : ids)
            model.showLoadedBookAsTheLibraryHasIt()
            model.bookLists.refresh()
            model.preloadCovers()
            if case .books = refresh {
                // Fetched while the server is in reach, also for a book
                // on no shelf that is preloaded.
                for id in ids {
                    guard let book = model.cache.book(id: id), let url = LibraryService.coverURL(for: book) else { continue }
                    Task { _ = await CoverImageCache.shared.load(url) }
                }
            }
        }
    }
}
