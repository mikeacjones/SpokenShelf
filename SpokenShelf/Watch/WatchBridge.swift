import CryptoKit
import Foundation
import Observation
import ShelfCore
import UIKit
import ShelfPhoneCore

/// The Apple Watch's books as the phone sees and manages them: what the
/// watch last said it holds, what the phone has asked it to hold or let
/// go of, and the limit on it all. Everything about the watch's books
/// can be done from here; the watch carries it out when it next can, and
/// what it does is what counts (`report`).
@Observable
@MainActor
final class WatchStorageOnPhone {
    private(set) var report: WatchStorageReport?
    private(set) var heardAt: Date?
    private(set) var isWatchReachable = false
    /// Whether there is a paired watch with the app on it.
    private(set) var hasWatchApp = false
    /// Whether a watch is paired at all.
    private(set) var hasPairedWatch = false
    /// A watch is paired and SpokenShelf is not on it. Everything about
    /// the watch used to be hidden then, with nothing to say why; the
    /// listener is told how to put the app on it.
    var needsWatchApp: Bool { hasPairedWatch && !hasWatchApp && report == nil }
    static let installTitle = "SpokenShelf Isn't on Your Apple Watch"
    static let installSteps = "Open the Watch app on this iPhone, find SpokenShelf under Available Apps and tap Install. Then open SpokenShelf on the watch once."
    /// What the phone has asked for. Kept across launches, and carried to
    /// the watch in the link's context.
    private(set) var requests: WatchRequests
    @ObservationIgnored fileprivate var ask: () -> Void = {}
    @ObservationIgnored fileprivate var askToRemove: (String) -> Void = { _ in }
    @ObservationIgnored var publish: (WatchRequests) -> Void = { _ in }
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "watch.requests"
    /// The numbers given to revisions and askings come from one count
    /// for the whole phone, not one per account. The watch keeps a
    /// single note of what it has carried out and answered; two accounts
    /// each counting from one would hand it the same numbers for
    /// different things, and it would take one account's new asking for
    /// the other's old one.
    @ObservationIgnored private let counter: UserDefaults
    private static let counterKey = "watch.requests.number"

    private var nextNumber: Int { max(counter.integer(forKey: Self.counterKey), requests.revision) + 1 }

    /// Books asked for only because a synced list holds them. One the
    /// listener sends by hand is theirs from then on, and stays when the
    /// list moves past it.
    private(set) var fromLists: Set<String>
    /// Books of synced lists that the listener took off the watch, here
    /// or there. The list does not put them back while it still holds
    /// them; sending one by hand does.
    private(set) var skipped: Set<String>
    private static let fromListsKey = "watch.requests.fromLists"
    private static let skippedKey = "watch.requests.skipped"

    init(defaults: UserDefaults = .standard, counter: UserDefaults = .standard) {
        self.defaults = defaults
        self.counter = counter
        requests = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(WatchRequests.self, from: $0) } ?? WatchRequests()
        fromLists = Set(defaults.stringArray(forKey: Self.fromListsKey) ?? [])
        skipped = Set(defaults.stringArray(forKey: Self.skippedKey) ?? [])
    }

    private func saveListMarks() {
        defaults.set(fromLists.sorted(), forKey: Self.fromListsKey)
        defaults.set(skipped.sorted(), forKey: Self.skippedKey)
    }

    /// What the synced lists now call for, in order. Books they newly
    /// call for are asked for; books they no longer do are asked off,
    /// unless the listener sent them by hand.
    ///
    /// - Parameter stillInLists: every unfinished book the synced lists
    ///   hold. A book the listener took off stays off while it is one
    ///   of these, and the list keeps the next one in its place.
    func setListBooks(_ items: [LibraryItem], stillInLists: Set<String>) {
        let called = Set(items.map(\.id))
        var next = requests
        var marks = (fromLists, skipped)
        // A skip lasts while a synced list still holds the book.
        marks.1.formIntersection(stillInLists)
        for id in marks.0.subtracting(called) {
            marks.0.remove(id)
            guard next.wanted.contains(where: { $0.id == id }) || report?.books.contains(where: { $0.id == id }) == true else { continue }
            next.wanted.removeAll { $0.id == id }
            if !next.unwanted.contains(id) { next.unwanted.append(id) }
        }
        var number = nextNumber
        for item in items where !marks.1.contains(item.id) && !next.wanted.contains(where: { $0.id == item.id }) {
            // Already there, by hand or from before: nothing to ask.
            if report?.books.contains(where: { $0.id == item.id }) == true, !next.unwanted.contains(item.id) { continue }
            next.unwanted.removeAll { $0 == item.id }
            next.wanted.append(.init(id: item.id, title: item.title, author: item.authorName, asked: number))
            number += 1
            marks.0.insert(item.id)
        }
        if marks.0 != fromLists || marks.1 != skipped {
            fromLists = marks.0
            skipped = marks.1
            saveListMarks()
        }
        set(next)
    }

    /// Where a book stands with the watch.
    enum BookState: Equatable {
        case notOnWatch
        /// Asked for; the watch has not started on it (it may be away).
        case waiting
        case downloading
        case onWatch
        /// Asked for and turned down, or its download there failed, with
        /// the watch's reason.
        case refused(String)
    }

    func state(of id: String) -> BookState {
        let book = requests.unwanted.contains(id) ? nil : report?.books.first { $0.id == id }
        if book?.isComplete == true { return .onWatch }
        let wanted = requests.wanted.first { $0.id == id }
        // Refused, if that is the watch's answer to this asking and not
        // to an earlier one: it could not take the book, or its download
        // there failed. Of a book on the watch that the phone did not
        // ask for, a refusal can only be a failed download.
        if let refusal = report?.refused[id], wanted.map({ $0.asked == refusal.asked }) ?? (book != nil) { return .refused(refusal.reason) }
        // Asked again (Retry) and not acted on yet: waiting, like any
        // asking the watch has not got to.
        if book != nil { return (wanted?.asked ?? 0) > (report?.carriedOut ?? 0) ? .waiting : .downloading }
        return wanted == nil ? .notOnWatch : .waiting
    }

    /// How far the watch has got with downloading a book, 0 to 1, if it
    /// said so in the last ten seconds. An older figure is not shown at
    /// all: the watch may have gone out of reach, and its download moves
    /// on without telling the phone.
    func progress(of id: String, now: Date) -> Double? {
        guard let heardAt, now.timeIntervalSince(heardAt) < 10 else { return nil }
        return report?.books.first { $0.id == id }?.progress
    }

    /// Every book the watch holds or has been asked for, as Settings lists
    /// them: those it could not take first, then those on their way
    /// (oldest asking first), then those on it, largest first.
    var books: [WatchStorageReport.Book] {
        let held = report?.books ?? []
        let asked = requests.wanted.filter { book in !held.contains { $0.id == book.id } }
            .map { WatchStorageReport.Book(id: $0.id, title: $0.title, bytes: 0, isComplete: false) }
        func rank(_ book: WatchStorageReport.Book) -> Int {
            switch state(of: book.id) {
            case .refused: 0
            case .onWatch: 2
            default: 1
            }
        }
        return (held.filter { !requests.unwanted.contains($0.id) } + asked).sorted { rank($0) < rank($1) }
    }

    /// "1.2 GB left of 2 GB", or with no limit "1.2 GB used"; nil until
    /// the watch has reported.
    var room: String? {
        guard let used = report?.usedBytes else { return nil }
        guard let limit = policy.limitBytes else { return "\(WatchStorageReport.size(used)) used" }
        return "\(WatchStorageReport.size(max(limit - used, 0))) left of \(WatchStorageReport.limitName(limit))"
    }

    /// A tap in Add Books: asks for a book not asked for, and takes back
    /// an asking the watch has not met (waiting, or turned down). A book
    /// the watch holds or is fetching stays: taking it off is a deliberate
    /// swipe or Edit on the page beneath, and a stray tap in a picker
    /// should not cost a long download.
    func toggle(_ item: LibraryItem) {
        switch state(of: item.id) {
        case .notOnWatch: send(item)
        case .waiting, .refused: remove(item.id)
        case .downloading, .onWatch: break
        }
    }

    /// The limit and finished-book rule in force, as far as the phone
    /// knows: what it last set, else what the watch reported.
    var policy: WatchStoragePolicy { requests.policy ?? report?.policy ?? WatchStoragePolicy() }

    /// True when the watch has acted on everything the phone now asks.
    var isUpToDate: Bool { (report?.carriedOut ?? -1) >= requests.revision }

    /// Asks the watch for what is on it now.
    func refresh() { ask() }

    /// Asks for a book to be put on the watch. Asking again for one that
    /// was refused, or that was taken off on the watch, is a new asking.
    func send(_ item: LibraryItem) {
        // By hand: the listener's own from now on, whatever a list says.
        if fromLists.remove(item.id) != nil || skipped.remove(item.id) != nil { saveListMarks() }
        var next = requests
        next.unwanted.removeAll { $0 == item.id }
        next.wanted.removeAll { $0.id == item.id }
        next.wanted.append(.init(id: item.id, title: item.title, author: item.authorName, asked: nextNumber))
        set(next)
    }

    /// Takes a book off the watch, or withdraws the asking for it.
    func remove(_ id: String) {
        // Of a synced list: not put back while the list still holds it.
        if fromLists.remove(id) != nil {
            skipped.insert(id)
            saveListMarks()
        }
        var next = requests
        let wasWanted = next.wanted.contains { $0.id == id }
        next.wanted.removeAll { $0.id == id }
        // Asked off whenever the watch has it or may be fetching it: its
        // last report can be older than its starting on the book.
        if wasWanted || report?.books.contains(where: { $0.id == id }) == true, !next.unwanted.contains(id) {
            next.unwanted.append(id)
            // Not without end, for a watch that never reports: past 200,
            // the oldest the watch is not known to hold are let go. One
            // it holds is always kept, however many there are.
            if next.unwanted.count > 200 {
                let held = Set(report?.books.map(\.id) ?? [])
                var over = next.unwanted.count - 200
                next.unwanted.removeAll { candidate in
                    guard over > 0, !held.contains(candidate) else { return false }
                    over -= 1
                    return true
                }
            }
        }
        set(next)
        // At once when the watch is listening; the request stands either way.
        askToRemove(id)
    }

    func setPolicy(_ policy: WatchStoragePolicy) {
        guard policy != self.policy || requests.policy == nil else { return }
        var next = requests
        next.policy = policy
        next.policySetAt = nextNumber
        set(next)
    }

    /// Signing out: this account asks nothing more of the watch.
    func clear() {
        fromLists = []
        skipped = []
        saveListMarks()
        report = nil
        set(WatchRequests())
    }

    private func set(_ next: WatchRequests) {
        var next = next
        next.revision = requests.revision
        guard next != requests else { return }
        next.revision = nextNumber
        counter.set(next.revision, forKey: Self.counterKey)
        requests = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.key)
        publish(next)
    }

    /// The watch reported (called by the bridge).
    func heard(_ report: WatchStorageReport) {
        self.report = report
        heardAt = Date()
        var next = requests
        // A book the listener took off on the watch itself is no longer
        // asked for, unless it has been asked for again since.
        let droppedThere = next.wanted.filter { report.dropped[$0.id] == $0.asked }.map(\.id)
        next.wanted.removeAll { report.dropped[$0.id] == $0.asked }
        // Taken off on the watch: a synced list does not put it back.
        let ofLists = droppedThere.filter { fromLists.contains($0) }
        if !ofLists.isEmpty {
            fromLists.subtract(ofLists)
            skipped.formUnion(ofLists)
            saveListMarks()
        }
        // Once the watch has acted on everything now asked, a book it no
        // longer holds needs no more asking off, and a policy that
        // differs from the phone's was changed on the watch: the watch's
        // is the one in force, and is what the phone then shows.
        if report.carriedOut >= requests.revision {
            let held = Set(report.books.map(\.id))
            next.unwanted.removeAll { !held.contains($0) }
            if let mine = next.policy, mine != report.policy {
                next.policy = nil
                next.policySetAt = nil
            }
        }
        set(next)
    }

    fileprivate func reachable(_ value: Bool) { isWatchReachable = value }
    func watchApp(_ present: Bool, paired: Bool) {
        if hasWatchApp != present { hasWatchApp = present }
        if hasPairedWatch != paired { hasPairedWatch = paired }
    }
}

/// Keeps the Apple Watch app's picture of this phone current, and carries
/// out what the watch asks of the player.
///
/// It publishes two things through `PhoneSideLink`: the watch shelf
/// (`WatchShelf.make`) and the player state (`PhonePlayerState.make`).
/// Each is rebuilt whenever something it was built from changes; the link
/// itself decides whether the result is worth sending.
@MainActor
final class WatchBridge {
    /// Weak: a publish scheduled by an observation can run after the app
    /// has replaced its model (entering or leaving the demo library).
    private weak var model: AppModel?
    private let link: PhoneSideLink
    /// Shelf books whose cover has been asked for, so each is prepared
    /// once however often the shelf is rebuilt.
    private var coversRequested: Set<String> = []
    /// Whether shelf/player/account observation loops are active (only when a
    /// paired watch has the SpokenShelf Watch app installed).
    private var isPublishing = false
    private var publishingGeneration = 0

    init(model: AppModel, link: PhoneSideLink) {
        self.model = model
        self.link = link
        let storage = model.watchStorage
        link.onStorage = { [weak storage] report in storage?.heard(report) }
        link.onReachabilityChange = { [weak self, weak storage, weak link] reachable in
            storage?.reachable(reachable)
            storage?.watchApp(link?.hasWatchApp ?? false, paired: link?.isWatchPaired ?? false)
            self?.syncPublishingState()
            if reachable, link?.hasWatchApp == true { link?.requestStorage() }
        }
        storage.ask = { [weak self, weak link, weak storage] in
            storage?.reachable(link?.isWatchReachable ?? false)
            storage?.watchApp(link?.hasWatchApp ?? false, paired: link?.isWatchPaired ?? false)
            self?.syncPublishingState()
            if link?.hasWatchApp == true { link?.requestStorage() }
        }
        storage.askToRemove = { [weak link] id in link?.removeWatchDownload(id: id) }
        storage.publish = { [weak link] requests in
            guard let link, link.hasWatchApp else { return }
            link.publish(requests: requests)
        }
        link.onCommand = { [weak self] command in self?.perform(command) }
        link.onDeviceLog = { line in DiagnosticsLog.shared.record("Watch: \(line)") }
        link.credentials = { [weak self] in
            guard let model = self?.model else { return nil }
            return WatchAccount.credentials(auth: model.auth, isDemo: model.isDemo)
        }
        link.lendToken = { [weak self] refused in
            guard let model = self?.model else { return nil }
            return await WatchAccount.lentToken(auth: model.auth, isDemo: model.isDemo, refused: refused)
        }
    }

    func start() {
        link.start()
        if let storage = model?.watchStorage {
            storage.watchApp(link.hasWatchApp, paired: link.isWatchPaired)
            DiagnosticsLog.shared.record("Watch: paired \(link.isWatchPaired), app on it \(link.hasWatchApp)")
        }
        syncPublishingState()
    }

    // MARK: Publishing

    /// Starts or stops publishing loops based on whether the paired watch
    /// currently has the app installed, so iPhones without a watch app do not
    /// run observation loops or push WatchConnectivity contexts.
    private func syncPublishingState() {
        guard link.hasWatchApp else {
            if isPublishing {
                isPublishing = false
                publishingGeneration &+= 1
            }
            return
        }
        guard !isPublishing else { return }
        isPublishing = true
        publishingGeneration &+= 1
        let generation = publishingGeneration
        if let storage = model?.watchStorage {
            link.publish(requests: storage.requests)
        }
        publishShelf(generation: generation)
        publishPlayer(generation: generation)
        publishAccount(generation: generation)
    }

    private func publishShelf(generation: Int) {
        guard let model, isPublishing, publishingGeneration == generation, link.hasWatchApp else { return }
        let shelf = withObservationTracking {
            WatchShelf.make(
                sections: model.homeSections(),
                loaded: model.player.loadedItem,
                loadedChapters: model.player.chapters,
                progress: model.cache.progress,
                chapters: { [cache = model.cache] id in cache.details(for: id)?.chapters ?? [] },
                timeRate: { model.watchTimeRate(for: $0) },
                speed: { Double(model.speed(for: $0)) }
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.publishShelf(generation: generation) }
        }
        link.publish(shelf: shelf)
        sendCovers(for: shelf)
    }

    /// Sends a small cover for each shelf book that has not had one: 200
    /// pixels is plenty for a watch row, and keeps each file to a few
    /// kilobytes.
    private func sendCovers(for shelf: WatchShelf) {
        guard let model else { return }
        for book in shelf.books where !coversRequested.contains(book.id) {
            guard let item = model.cache.book(id: book.id) ?? model.downloads.cachedItem(for: book.id), item.coverAvailable,
                  let baseURL = LibraryService.coverURL(for: item),
                  let url = CoverURL.url(base: baseURL, width: 200, scale: 1) else { continue }
            coversRequested.insert(book.id)
            Task { [weak self] in
                guard let image = await CoverImageCache.shared.load(url, maxPixel: 200),
                      let data = image.jpegData(compressionQuality: 0.7) else {
                    // Not available now (offline, say): try again next time.
                    self?.coversRequested.remove(book.id)
                    return
                }
                self?.link.publish(cover: data, for: book.id)
            }
        }
    }

    private func publishPlayer(generation: Int) {
        guard let model, isPublishing, publishingGeneration == generation, link.hasWatchApp else { return }
        let state = withObservationTracking {
            PhonePlayerState.make(player: model.player, sleepTimer: model.sleepTimer, history: model.history,
                                  scope: model.settings.scrubberScope,
                                  timeRate: model.watchTimeRate(for: model.player.loadedItem?.id), now: .now)
        } onChange: { [weak self] in
            Task { @MainActor in self?.publishPlayer(generation: generation) }
        }
        link.publish(player: state)
    }

    private func publishAccount(generation: Int) {
        guard let model, isPublishing, publishingGeneration == generation, link.hasWatchApp else { return }
        let marker = withObservationTracking {
            WatchAccount.marker(auth: model.auth, isDemo: model.isDemo)
        } onChange: { [weak self] in
            Task { @MainActor in self?.publishAccount(generation: generation) }
        }
        link.publish(account: marker)
    }

    // MARK: Commands

    func perform(_ command: WatchCommand) {
        guard let model else { return }
        let player = model.player
        switch command {
        case .play:
            Task { try? await model.intentResume() }
        case .pause:
            player.pause()
        case .skipBackward:
            player.skipBackward(cause: .watch)
        case .skipForward:
            player.skipForward(cause: .watch)
        case .seek(let position):
            guard player.loadedItem != nil, position.isFinite else { return }
            player.seek(to: position, cause: .watch)
        case .startSleepTimer(let minutes):
            guard minutes > 0 else { return }
            model.sleepTimer.start(minutes: minutes)
        case .sleepAtEndOfChapter:
            model.sleepTimer.startEndOfChapter()
        case .cancelSleepTimer:
            model.sleepTimer.cancel()
        case .undoJump:
            if let offer = model.history.undoOffer { player.undo(offer) }
        case .playBook(let id):
            Task {
                await model.launchIfNeeded()
                guard let item = model.cache.book(id: id), model.isPlayable(item) else { return }
                model.play(item, cause: .watch)
            }
        }
    }
}

extension AppModel {
    /// The speed the watch should show a book's time left at, or nil for
    /// book time: the phone's time setting and that book's speed.
    func watchTimeRate(for itemID: String?) -> Double? {
        let rate = Double(listeningTime.rate(for: itemID))
        return abs(rate - 1) < 0.005 ? nil : rate
    }
}

extension WatchShelf {
    /// The most books the watch shelf holds.
    static let bookLimit = 12

    /// The watch shelf from what Home shows: the loaded book, then Up
    /// Next, then the books in progress, each book once.
    ///
    /// Positions are whole minutes. The shelf is resent whenever it
    /// changes, and a position to the second would change it on every
    /// save while a book plays; the exact position of the playing book
    /// travels in `PhonePlayerState` instead.
    @MainActor
    static func make(
        sections: HomeSections,
        loaded: LibraryItem?,
        loadedChapters: [BookChapter],
        progress: [String: MediaProgress],
        chapters: (String) -> [BookChapter],
        timeRate: (String) -> Double?,
        speed: (String) -> Double?
    ) -> WatchShelf {
        var seen = Set<String>()
        var books: [WatchShelfBook] = []
        func add(_ item: LibraryItem, _ place: WatchShelfBook.Place) {
            guard books.count < bookLimit, seen.insert(item.id).inserted else { return }
            let saved = progress[item.id]
            books.append(WatchShelfBook(
                id: item.id,
                title: item.title,
                author: item.authorName,
                duration: item.duration,
                position: ((saved?.currentTime ?? 0) / 60).rounded(.down) * 60,
                isFinished: saved?.isFinished ?? false,
                place: place,
                chapters: place == .current && !loadedChapters.isEmpty ? loadedChapters : chapters(item.id),
                timeRate: timeRate(item.id),
                speed: speed(item.id)
            ))
        }
        if let loaded { add(loaded, .current) }
        sections.upNext.forEach { add($0, .upNext) }
        sections.continueListening.forEach { add($0, .inProgress) }
        return WatchShelf(books: books)
    }
}

extension PhonePlayerState {
    /// The player as the watch should see it at `now`.
    @MainActor
    static func make(player: PlayerEngine, sleepTimer: ShelfCore.SleepTimer, history: PositionHistory,
                     scope: ScrubberScope, timeRate: Double?, now: Date) -> PhonePlayerState {
        guard let item = player.loadedItem else { return PhonePlayerState(asOf: now) }
        let chaptersLeft = sleepTimer.chaptersLeft.flatMap { $0 > 1 ? $0 : nil }
        // An offer for another book is not this book's to undo.
        let undo = history.undoOffer.flatMap { offer in
            offer.itemID == item.id
                ? PhonePlayerState.Undo(position: offer.from, expires: offer.at.addingTimeInterval(PositionHistory.offerDuration))
                : nil
        }
        // Observe discrete position discontinuities rather than 2 Hz smooth ticks.
        _ = player.positionRevision
        return PhonePlayerState(
            bookID: item.id,
            title: item.title,
            author: item.authorName,
            isPlaying: player.isPlaying,
            position: player.untrackedCurrentTime,
            duration: player.duration > 0 ? player.duration : item.duration,
            rate: player.rate,
            asOf: now,
            skipBack: player.skipBackInterval,
            skipForward: player.skipForwardInterval,
            sleepTimer: PhonePlayerState.SleepTimer(sleepTimer.mode),
            sleepChaptersLeft: chaptersLeft,
            progressScope: scope,
            timeRate: timeRate,
            undo: undo
        )
    }
}

/// The phone's account as the watch is told about it.
@MainActor
enum WatchAccount {
    /// Which account the phone is on. The demo library counts as signed
    /// out: it lives inside the phone app, and a watch cannot sign in to
    /// it.
    static func marker(auth: AuthStore, isDemo: Bool, defaults: UserDefaults = .standard) -> WatchAccountMarker {
        guard !isDemo, case .signedIn(let user) = auth.state, auth.serverStore.config.primaryURL != nil else { return .signedOut }
        let config = auth.serverStore.config
        let password = auth.serverStore.storedPassword() ?? ""
        return WatchAccountMarker(
            kind: password.isEmpty ? .singleSignOn : .password,
            username: user.username,
            revision: revision(of: [config.url, config.localURL, config.username, password] + config.customHeaders.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] },
                               defaults: defaults)
        )
    }

    /// What the watch needs to sign in, or nil when there is no password
    /// to hand over.
    static func credentials(auth: AuthStore, isDemo: Bool, defaults: UserDefaults = .standard) -> WatchCredentials? {
        let marker = marker(auth: auth, isDemo: isDemo, defaults: defaults)
        guard marker.kind == .password, let password = auth.serverStore.storedPassword() else { return nil }
        let config = auth.serverStore.config
        return WatchCredentials(serverURL: config.url, localURL: config.localURL, username: config.username, password: password,
                                customHeaders: config.customHeaders, revision: marker.revision)
    }

    /// The phone's access token for the watch to borrow, when the account
    /// is one with no password to hand over. `refused` is the fingerprint
    /// of a token the server turned the watch away with: if that is still
    /// the phone's token, the phone renews it first (only the phone may),
    /// and nil comes back when it could not.
    static func lentToken(auth: AuthStore, isDemo: Bool, refused: String?, defaults: UserDefaults = .standard) async -> WatchLentToken? {
        let marker = marker(auth: auth, isDemo: isDemo, defaults: defaults)
        guard marker.kind == .singleSignOn, var token = auth.token, !token.isEmpty else { return nil }
        if let refused, WatchLentToken.fingerprint(of: token) == refused {
            guard let renewed = await auth.recoverToken(rejected: token), renewed != token else { return nil }
            token = renewed
        }
        // The account may have changed while the token was renewed.
        guard WatchAccount.marker(auth: auth, isDemo: isDemo, defaults: defaults).revision == marker.revision else { return nil }
        let config = auth.serverStore.config
        return WatchLentToken(serverURL: config.url, localURL: config.localURL, username: config.username, accessToken: token,
                              customHeaders: config.customHeaders, revision: marker.revision)
    }

    /// A keyed hash of the account's details: it changes when any of them
    /// does, and without the key, which never leaves this phone, it says
    /// nothing about them.
    static func revision(of fields: [String], defaults: UserDefaults) -> String {
        let keyName = "watch.account.revisionKey"
        let keyData: Data
        if let stored = defaults.data(forKey: keyName), stored.count == 32 {
            keyData = stored
        } else {
            keyData = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            defaults.set(keyData, forKey: keyName)
        }
        var hmac = HMAC<SHA256>(key: SymmetricKey(data: keyData))
        for field in fields {
            // Length-prefixed, so ["ab", "c"] and ["a", "bc"] differ.
            hmac.update(data: Data("\(field.utf8.count):".utf8))
            hmac.update(data: Data(field.utf8))
        }
        return Data(hmac.finalize()).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

#if DEBUG
/// A stand-in for the watch, for UI tests of the phone's side: the real
/// watch end of the link, with the least behind it that answers as a
/// watch would. A book asked for is "downloading" (40 percent of the
/// way) for a moment and then held, at the size the phone lists for it;
/// with four held it turns the next down, as a full watch does (the
/// demo's books are too small to reach any limit); one asked off is let
/// go.
@MainActor
final class PretendWatch {
    private let link: WatchSideLink
    private var held: [String: (title: String, done: Bool)] = [:]
    private var refused: [String: WatchStorageReport.Refusal] = [:]
    private var carriedOut = 0
    private let size: (String) -> Int64

    init(transport: WatchLinkTransport, size: @escaping (String) -> Int64) {
        self.size = size
        link = WatchSideLink(transport: transport, coverDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("PretendWatchCovers"))
        link.onStorageRequest = { [weak self] in self?.report() }
        link.onRemoveDownload = { [weak self] id in
            self?.held[id] = nil
            self?.report()
        }
    }

    func start() {
        link.start()
        follow()
    }

    private func follow() {
        let requests = withObservationTracking { link.requests } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        for id in requests.unwanted { held[id] = nil }
        refused = refused.filter { id, refusal in requests.wanted.contains { $0.id == id && $0.asked == refusal.asked } }
        for book in requests.wanted where held[book.id] == nil && refused[book.id] == nil {
            if held.count >= 4 {
                refused[book.id] = .init(asked: book.asked, reason: "Not enough space on this watch")
                continue
            }
            held[book.id] = (book.title, false)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                if self?.held[book.id] != nil { self?.held[book.id]?.done = true }
                self?.report()
            }
        }
        carriedOut = requests.revision
        report()
    }

    private func report() {
        let books = held.map { WatchStorageReport.Book(id: $0.key, title: $0.value.title, bytes: size($0.key), isComplete: $0.value.done,
                                                        progress: $0.value.done ? nil : 0.4) }
        link.send(storage: WatchStorageReport(books: books, policy: link.requests.policy ?? WatchStoragePolicy(), refused: refused, carriedOut: carriedOut))
    }
}
#endif
