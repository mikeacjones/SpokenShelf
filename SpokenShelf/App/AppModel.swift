import Foundation
import Observation
import ShelfCore
import SwiftUI
import UIKit
import Network
import ShelfPhoneCore

/// Typed navigation destinations, shared by every tab's stack.
enum Route: Hashable {
    case book(String)
    case series(String)
    case author(String)
    case narrator(String)
    /// The books in a genre, by its exact name.
    case genre(String)
    /// The books carrying a tag, by its exact name.
    case tag(String)
    case collection(String)
    /// Every saved account's library, side by side.
    case allAccounts
    /// Every bookmark in the library.
    case bookmarks
    /// The books downloaded to this device.
    case downloaded
}

enum AppTab: Hashable {
    case home, library, search
}

/// The composition root: owns the stores and services and the actions
/// screens call. Views read the individual stores from the environment;
/// this model holds what spans them.
@Observable
@MainActor
final class AppModel {
    let auth: AuthStore
    let settings: SettingsStore
    let cache: LibraryCache
    let player: PlayerEngine
    let downloads: DownloadStore
    @ObservationIgnored let downloadManager: DownloadManager
    /// Download on play, next in series, the low-storage block and the
    /// removal of finished books.
    let automaticDownloads: AutomaticDownloads
    let history: PositionHistory
    let queue: UpNextQueue
    let bookmarks: BookmarkStore
    let bookLists: BookLists
    let sleepTimer: SleepTimer
    @ObservationIgnored let outbox: Outbox
    @ObservationIgnored let journal: ProgressJournal
    @ObservationIgnored let nowPlaying: NowPlayingPublishing
    @ObservationIgnored let isDemo: Bool
    @ObservationIgnored let device: AppDevice

    // MARK: UI state

    var selectedTab: AppTab = .home
    var homePath = NavigationPath()
    var libraryPath = NavigationPath()
    var searchPath = NavigationPath()
    let playerPresentation = PlayerPresentation()
    var isPlayerPresented = false {
        didSet {
            if !isPlayerPresented {
                playerPresentation.closeAll()
            }
        }
    }
    var isSettingsPresented = false
    /// Re-authentication sheet presented on `AppShell` from Home's expired-session notice.
    var isSigningInAgain = false
    /// Up Next editor sheet presented on `AppShell` from Home's Up Next shelf.
    var isEditingUpNext = false
    /// Downloads popover presented from Home's toolbar indicator.
    var isShowingDownloads = false
    /// Genres or Tags filter popover presented from Library's toolbar options menu.
    var libraryLabelPicker: LibraryLabelGroup?
    /// Player Lock: on-screen and remote controls except play/pause are
    /// disabled until unlocked with a long press.
    var isPlayerLocked = false {
        didSet {
            if isPlayerLocked {
                playerPresentation.closeAll()
            }
            applyRemotePolicy()
            if isPlayerLocked != oldValue {
                publishWidgetSnapshot(force: true)
            }
        }
    }
    /// App Group directory for widget snapshots and thumbnails; injectable for tests.
    @ObservationIgnored var widgetContainerURL: URL? = WidgetSnapshot.containerURL
    /// Set when another account's model is about to take over, so CarPlay
    /// can start over from that one.
    private(set) var isReplaced = false
    /// A one-line message shown briefly (e.g. "Not downloaded").
    var toast: String?
    /// The book being added to a playlist, while that sheet is up.
    var addingToList: LibraryItem?
    /// The book whose match is being fixed, while that sheet is up.
    var fixingMatch: LibraryItem?
    /// The book whose tags are being edited, while that sheet is up.
    var editingTags: LibraryItem?
    /// The player or a sheet is up, over whatever page the tabs show.
    /// Every full-screen cover and sheet `AppShell` presents belongs here.
    var coversPages: Bool {
        isPlayerPresented || isSettingsPresented || isSigningInAgain || isEditingUpNext || addingToList != nil || fixingMatch != nil || editingTags != nil
    }
    /// Showing how to put the app on a paired watch that lacks it.
    var isExplainingWatchInstall = false
    /// Whether the account may add files to the server, covers among
    /// them. Known offline too, from the last time the server said.
    private(set) var canUploadCovers = false
    /// Whether the account may change a book's tags
    /// (`MeResponse.Permissions.mayEditTags`). Known offline too.
    private(set) var canEditTags = false
    /// Bumped to ask the Search tab to put the cursor in its field.
    var searchFocusRequests = 0
    /// The book Up Next will start when the countdown ends.
    private(set) var upNextCountdown: (item: LibraryItem, deadline: Date)?
    /// Why the next book can't start (offline and not downloaded).
    private(set) var upNextMessage: String?
    /// Book ids whose automatic download was refused for lack of space.
    var lowStorageBlocked: Set<String> { automaticDownloads.blockedByLowStorage }
    /// Download errors already shown once.
    @ObservationIgnored private var reportedDownloadFailures: Set<String> = []
    @ObservationIgnored private var watchBridge: WatchBridge?
    #if DEBUG
    @ObservationIgnored private var pretendWatch: PretendWatch?
    #endif
    /// What is on the Apple Watch, for Settings.
    @ObservationIgnored private(set) lazy var watchStorage = WatchStorageOnPhone(defaults: environment.defaults)
    /// Whether to show anything about the watch's books: only with
    /// SpokenShelf on the watch, reachable or not, and not in the demo
    /// library, which a watch cannot sign in to. UI tests run the demo
    /// with a stand-in watch (`-pretendWatch`).
    var showsWatchBooks: Bool { watchStorage.hasWatchApp && (!isDemo || device.pretendsWatch) }
    /// A book's state with the watch, as covers and rows show it: nothing
    /// where the watch's books are not shown.
    func watchState(of id: String) -> WatchStorageOnPhone.BookState {
        showsWatchBooks ? watchStorage.state(of: id) : .notOnWatch
    }
    /// The lists kept on the watch, and how much of each.
    var watchLists = WatchListSync() {
        didSet {
            guard watchLists != oldValue else { return }
            watchLists.save(to: environment.defaults)
            refreshWatchLists()
        }
    }
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    /// True when the app is backgrounded or the screen is locked; injectable for tests.
    @ObservationIgnored var isInBackground: @MainActor () -> Bool = { UIApplication.shared.applicationState != .active }
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private static let lastItemKey = "player.lastItemID"
    /// The running model, for CarPlay and App Intents, which the system
    /// creates outside SwiftUI.
    static weak var current: AppModel?
    @ObservationIgnored private var didLaunch = false

    /// The account this model is built around.
    @ObservationIgnored let environment: AccountEnvironment

    convenience init(isDemo: Bool) {
        self.init(environment: isDemo ? .demo : .live())
    }

    init(environment: AccountEnvironment, device: AppDevice = .current) {
        self.environment = environment
        self.isDemo = environment.isDemo
        self.device = device
        PerfSignpost.beginLaunch()
        let keychain = environment.keychain
        #if DEBUG
        let shouldResetDemo = environment.isDemo && !DemoMode.keepsState
        #else
        let shouldResetDemo = environment.isDemo
        #endif
        if shouldResetDemo { DemoMode.resetLocalState(keychain: keychain) }
        let auth = environment.auth()
        let settings = SettingsStore(defaults: environment.settingsDefaults)
        let database: LibraryDatabase
        do {
            database = try LibraryDatabase(url: environment.databaseURL)
        } catch {
            // A damaged store must not keep the app from opening: start a
            // fresh one; the next sync refills it.
            DiagnosticsLog.shared.record("Library database open failed, recreating: \(error)")
            try? FileManager.default.removeItem(at: environment.databaseURL)
            database = (try? LibraryDatabase(url: environment.databaseURL)) ?? (try! LibraryDatabase.temporary())
        }
        let progressStore = PlaybackProgressStore(directory: environment.progressDirectory)
        let cache = environment.makeCache(database: database, progress: progressStore)
        let downloads = DownloadStore(directory: environment.downloadsDirectory)
        let manager = DownloadManager(
            store: downloads,
            identifier: environment.downloadSessionIdentifier,
            localSourceProvider: environment.localMedia
        )
        manager.prefetchCover = { url in
            guard let bucketed = CoverURL.url(base: url, width: 600, scale: 2) else { return }
            Task { _ = await CoverImageCache.shared.load(bucketed, maxPixel: 1200) }
        }
        let engine = PlayerEngine(
            service: { LibraryService(client: auth.client) },
            tokenProvider: { auth.token },
            deviceID: DeviceID.current,
            deviceModel: device.name,
            lifecycle: .iPhone
        )
        let outbox = Outbox(queue: PendingOperations(database: database))
        let history = PositionHistory(database: database)
        let journal = ProgressJournal(database: database)
        let sleepTimer = SleepTimer(shake: device.makeShakeDetector())

        self.auth = auth
        self.settings = settings
        self.cache = cache
        let settingsDefaults = environment.settingsDefaults
        cache.onLabelsGone = { LibraryOptions.forget(tags: $1, genres: $2, libraryID: $0, defaults: settingsDefaults) }
        self.player = engine
        self.downloads = downloads
        self.downloadManager = manager
        self.automaticDownloads = AutomaticDownloads(store: downloads, cache: cache)
        self.history = history
        self.queue = UpNextQueue(database: database)
        self.outbox = outbox
        self.journal = journal
        self.sleepTimer = sleepTimer
        self.nowPlaying = NowPlayingPublisherFactory.make(artwork: NowPlayingArtworkLoader(
            cached: { url in CoverURL.url(base: url, width: 600, scale: 2).flatMap { CoverImageCache.shared.cached($0, maxPixel: 1200) } },
            fetch: { url in
                guard let bucketed = CoverURL.url(base: url, width: 600, scale: 2) else { return nil }
                return await CoverImageCache.shared.load(bucketed, maxPixel: 1200)
            }))
        self.bookmarks = BookmarkStore(database: database, outbox: outbox)
        self.bookLists = BookLists(database: database, outbox: outbox)
        // Known offline too, from the last time the server said.
        self.bookLists.canEditCollections = environment.defaults.bool(forKey: Self.canEditCollectionsKey)
        self.canUploadCovers = environment.defaults.bool(forKey: Self.canUploadCoversKey)
        self.canEditTags = environment.defaults.bool(forKey: Self.canEditTagsKey)

        engine.progressStore = progressStore
        engine.downloadStore = downloads
        engine.journal = journal
        engine.history = history
        // A finished book, or one the library has with no progress, starts at 0:00.
        engine.knownPlace = { [cache] id in cache.progress(for: id).map { $0.isFinished ? 0 : $0.currentTime } ?? cache.book(id: id).map { _ in 0 } }
        // With the settings, not the account: each book's speed and voice
        // boost are the listener's, and settings sync carries them.
        engine.speeds = SpeedStore(defaults: environment.settingsDefaults)
        engine.pauseMarker = PauseMarker(defaults: environment.defaults)
        engine.sleepTimer = sleepTimer
        engine.sleepChimeURLProvider = { SleepChime.url() }
        if let localMedia = environment.localMedia { engine.localURLResolver = localMedia }
        engine.attach(nowPlaying: nowPlaying)
        wire()
        AppModel.current = self
        // From here this account's listening is sent by its own player.
        InactiveAccountUpload.stop(environment.id)
        PlaybackIntentRouter.handler = self
    }

    var service: LibraryService { LibraryService(client: auth.client) }

    /// Settings kept in step across the listener's devices through
    /// iCloud. Nil in the demo, which has no settings of its own to keep.
    @ObservationIgnored private(set) lazy var settingsSync: SettingsSync? = {
        guard !isDemo else { return nil }
        let sync = SettingsSync(
            defaults: environment.settingsDefaults, cloud: UbiquitousCloudStore(),
            keys: SettingsStore.syncedKeys + [SpeedStore.speedKey, SpeedStore.boostKey, "bookmarks.sort"],
            prefixes: ["library.options."], perEntry: [SpeedStore.speedKey], perEntryLists: [SpeedStore.boostKey]
        )
        sync.onPulled = { [weak self] _ in
            self?.settings.reload()
            self?.player.speeds?.reload()
        }
        return sync
    }()

    /// Whether books are in Spotlight: off until asked for.
    @ObservationIgnored private(set) lazy var systemSearch = SystemSearch(defaults: defaults)

    /// Changes pushed by the server while the app is open.
    @ObservationIgnored private(set) lazy var liveUpdates = LiveUpdates(model: self)

    /// Durations as the listener will hear them, by the setting: the
    /// player's rate for the loaded book, the remembered speed for another.
    @ObservationIgnored private(set) lazy var listeningTime = ListeningTime(
        isOn: { [settings] in settings.speedAdjustedTime },
        speed: { [weak self] in self?.speed(for: $0) ?? 1 }
    )

    /// The speed a book is played at here: the player's rate for the
    /// loaded book, the remembered speed for another, else the default.
    func speed(for itemID: String?) -> Float {
        if let itemID, itemID == player.loadedItem?.id { return player.rate }
        if settings.rememberSpeedPerBook, let itemID, let remembered = player.speeds?.speed(for: itemID) { return remembered }
        return Float(settings.defaultSpeed)
    }

    /// Defaults for UI preferences: the demo keeps its own, reset each
    /// launch.
    var defaults: UserDefaults { environment.defaults }
    /// Where the listener's own choices are kept, shared by every account
    /// and carried by settings sync: the settings, each book's speed, how
    /// each library is sorted and filtered.
    var settingsDefaults: UserDefaults { environment.settingsDefaults }

    var isSignedIn: Bool {
        if case .signedIn = auth.state { return true }
        return false
    }

    private var isOfflineUser: Bool {
        if case .signedIn(let user) = auth.state { return user.isOfflinePlaceholder }
        return false
    }

    // MARK: Wiring

    private func wire() {
        let headers: @MainActor () -> [String: String] = { [weak self] in self?.auth.serverStore.customHeaders ?? [:] }
        player.extraHeaders = headers
        downloadManager.extraHeaders = headers
        downloadManager.serverBaseURL = { [weak self] in self?.auth.serverStore.config.baseURL }
        CoverImageCache.shared.extraHeaders = { [weak self] in self?.auth.serverStore.customHeaders ?? [:] }
        if let session = environment.coverSession { CoverImageCache.shared.session = session }

        downloadManager.refreshToken = { [weak self] rejected in await self?.auth.recoverToken(rejected: rejected) }
        // One rule for when the server can be reached, for every change
        // the listener makes.
        outbox.transport = { [weak self] in
            guard let self, self.isSignedIn else { return nil }
            return LibraryServiceTransport(service: self.service, database: self.cache.database)
        }
        outbox.believesOffline = { [weak self] in (self?.cache.isOffline ?? true) || self?.auth.sessionEnded == true }
        player.cachedChapters = { [weak self] id in self?.cache.details(for: id)?.chapters.nonEmpty }
        player.onStreamingLoad = { [weak self] item in self?.autoDownloadOnPlay(item) }
        // Played after a mark that has not reached the server yet: the
        // mark is taken back, and the place saved at once in its stead
        // so that nothing is owed to the server but what is true now.
        player.onPlay = { [weak self] id in
            guard let self, self.outbox.withdrawPlace(itemID: id) else { return }
            self.player.saveNow()
        }
        player.onPositionSaved = { [weak self] id in
            self?.cache.refreshLocalProgress()
            if let self, let record = self.downloads.record(for: id),
               record.lastPlayedAt.map({ Date().timeIntervalSince($0) > 60 }) ?? true {
                self.downloads.markPlayed(id: id)
            }
            self?.publishWidgetSnapshot()
        }
        player.onBookFinished = { [weak self] item in await self?.bookFinished(item) }
        player.onTick = { [weak self] in self?.checkNextInSeriesDownload() }
        player.onPlaybackError = { [weak self] message in self?.showToast(message) }
        automaticDownloads.start = { [weak self] item in self?.beginDownload(item, automatic: true) }
        sleepTimer.onExtended = { [weak self] in
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            self?.showToast("Sleep timer extended")
        }
        settings.onChange = { [weak self] in
            self?.applySettings()
            // The widget's time left follows the time setting, at once.
            self?.publishWidgetSnapshot(force: true)
        }
        observe({ $0.downloads.records }) { $0.downloadsChanged() }
        observe({ $0.bookmarks.revision }) { $0.settleTranscriptions() }
        observe({ $0.player.state }) { $0.publishWidgetSnapshot() }
        observe({ $0.player.loadedItem?.id }) { $0.publishWidgetSnapshot(force: true) }
        observe({ $0.player.rate }) { $0.publishWidgetSnapshot(force: true) }
        observe({ $0.queue.itemIDs }) { if $0.isSignedIn { $0.publishWidgetSnapshot(force: true) } }
        applySettings()
    }

    @MainActor
    private final class ObservedBox<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    func observe<Value: Equatable>(
        _ read: @escaping @MainActor @Sendable (AppModel) -> Value,
        onChange: @escaping @MainActor @Sendable (AppModel) -> Void
    ) {
        armObserver(read, box: ObservedBox(read(self)), onChange: onChange)
    }

    private func armObserver<Value: Equatable>(
        _ read: @escaping @MainActor @Sendable (AppModel) -> Value,
        box: ObservedBox<Value>,
        onChange: @escaping @MainActor @Sendable (AppModel) -> Void
    ) {
        withObservationTracking { _ = read(self) } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isReplaced else { return }
                let next = read(self)
                self.armObserver(read, box: box, onChange: onChange)
                if next != box.value {
                    box.value = next
                    onChange(self)
                }
            }
        }
    }

    func applySettings() {
        player.skipBackInterval = Double(settings.skipBackInterval)
        player.skipForwardInterval = Double(settings.skipForwardInterval)
        player.smartRewindEnabled = settings.smartRewind
        player.rememberSpeedPerBook = settings.rememberSpeedPerBook
        player.defaultSpeed = Float(settings.defaultSpeed)
        sleepTimer.fadeEnabled = settings.sleepTimerFade
        sleepTimer.shakeEnabled = settings.shakeToExtend
        sleepTimer.chimeEnabled = settings.sleepChime
        sleepTimer.rewindAfterSleep = TimeInterval(settings.sleepRewind)
        sleepTimer.setDefaultMinutes(settings.sleepTimerMinutes)
        sleepTimer.autoStart = .init(
            enabled: settings.autoSleepTimer,
            startMinute: settings.autoSleepStart,
            endMinute: settings.autoSleepEnd,
            minutes: settings.sleepTimerMinutes
        )
        automaticDownloads.rules = .init(
            onPlay: settings.autoDownload,
            nextInSeries: settings.nextInSeriesDownload,
            removeFinished: settings.removeFinished
        )
        applyRemotePolicy()
    }

    func applyRemotePolicy() {
        nowPlaying.apply(RemoteControlPolicy(
            scrubbing: settings.lockScreenScrubbing,
            buttons: settings.lockScreenButtons,
            headphonePresses: settings.headphonePresses,
            playPauseOnly: settings.limitLockScreenControls || isPlayerLocked,
            skipBack: Double(settings.skipBackInterval),
            skipForward: Double(settings.skipForwardInterval)
        ))
    }

    // MARK: Lifecycle

    /// Launch: nothing here touches the network before the first frame.
    /// The cache was read in `init`; the last book is restored paused.
    func launch() {
        guard !didLaunch else { return }
        didLaunch = true
        updateCoverBase()
        _ = downloads.sweepOrphans()
        restoreLastBook()
        removeFinishedDownloads()
        preloadCovers()
        MetricKitReporter.shared.start()
        startWatchBridge()
        watchLists = WatchListSync.load(from: environment.defaults)
        followListsForTheWatch()
    }

    #if DEBUG
    @ObservationIgnored private var didPretendDownloads = false

    /// For UI tests and screenshots (`-pretendDownloads`): two downloads
    /// that are not finished, one paused part-way and one failed. The
    /// demo's own downloads are local copies and are done at once.
    private func pretendDownloadsIfRequested() {
        // Once, when the library is first in: a download the test then
        // cancels must not come back with the next sync.
        guard ProcessInfo.processInfo.arguments.contains("-pretendDownloads"), !didPretendDownloads, !cache.books.isEmpty else { return }
        didPretendDownloads = true
        let megabyte: Int64 = 1_000_000
        for (index, book) in cache.books.sorted(by: { $0.title < $1.title }).prefix(2).enumerated() where downloads.record(for: book.id) == nil {
            downloads.upsert(DownloadRecord(
                id: book.id, title: book.title, author: book.authorName, duration: book.duration, fileName: "\(book.id).mp3",
                remoteURL: "https://invalid.local/\(book.id)", totalBytes: 300 * megabyte, downloadedBytes: index == 0 ? 120 * megabyte : 30 * megabyte,
                status: index == 0 ? .paused : .failed, lastError: index == 0 ? nil : "The server could not be reached",
                startedAt: Date().addingTimeInterval(Double(index)), completedAt: nil, cachedItem: book
            ), persist: false)
        }
    }
    #endif

    /// The Apple Watch app's link to this phone, when the device can pair
    /// with a watch at all.
    private func startWatchBridge() {
        // The unit tests build app models of their own; none of them should
        // take over the simulator's real session with a watch.
        guard watchBridge == nil, !SpokenShelfApp.isHostingUnitTests else { return }
        #if DEBUG
        // UI tests have no paired watch: `-pretendWatch` puts a stand-in
        // at the other end of the link, which "downloads" what it is
        // asked for and reports it.
        if device.pretendsWatch {
            let (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
            pretendWatch = PretendWatch(transport: watchWire) { [cache] in cache.book(id: $0)?.size ?? 0 }
            let bridge = WatchBridge(model: self, link: PhoneSideLink(transport: phoneWire))
            watchBridge = bridge
            bridge.start()
            pretendWatch?.start()
            return
        }
        #endif
        guard let transport = WatchConnectivityTransport.makeIfSupported() else { return }
        let bridge = WatchBridge(model: self, link: PhoneSideLink(transport: transport))
        watchBridge = bridge
        bridge.start()
    }

    /// For an intent or CarPlay that starts the app with no window: do what
    /// the first frame would have done.
    func launchIfNeeded() async {
        launch()
        if auth.state == .loading { await auth.restore() }
    }

    func didSignIn() async {
        reconcileSignedInAccount()
        updateCoverBase()
        startNetworkMonitor()
        await resolveServerAddress()
        resumeDownloadsPausedBySignOut()
        await syncNow(resolvingAddress: false)
        // Only now, with the first sync done: never on the way to the
        // first frame.
        liveUpdates.start()
        settingsSync?.start()
        CoverImageCache.shared.trimDisk(keeping: downloads.records.keys.compactMap { id in
            knownBook(id: id).flatMap(LibraryService.coverURL(for:))
        })
    }

    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathStatus: NWPath.Status?

    /// On each network change: re-pick the server address, and sync when
    /// the connection comes back.
    private func startNetworkMonitor() {
        guard pathMonitor == nil, !isDemo else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { @Sendable [weak self] path in
            let status = path.status
            Task { @MainActor in self?.networkChanged(status) }
        }
        monitor.start(queue: DispatchQueue(label: "spokenshelf.network"))
        pathMonitor = monitor
    }

    private func networkChanged(_ status: NWPath.Status) {
        defer { lastPathStatus = status }
        guard lastPathStatus != nil, isSignedIn else { return }
        Task {
            if status == .satisfied {
                await syncNow()
            } else {
                await resolveServerAddress()
                cache.noteConnectivity(online: false)
            }
        }
    }

    func willEnterForeground() async {
        // Whether a watch is paired and has the app is read again each
        // time the app comes to the front: seen on a phone, the app
        // went on not knowing of the watch until it was closed and
        // opened again.
        watchStorage.refresh()
        guard isSignedIn else { return }
        await resolveServerAddress()
        // A password the server refused in a bad moment may be accepted now.
        let wasEnded = auth.sessionEnded
        await auth.retryEndedSession()
        // Signed in again just now: the app picks up as after any
        // sign-in, which does all of what follows.
        if wasEnded, !auth.sessionEnded { return }
        await auth.confirmUser()
        removeFinishedDownloads()
        await syncNow(resolvingAddress: false)
        liveUpdates.start()
    }

    /// The app left the foreground: no socket is kept open behind it.
    func didEnterBackground() {
        player.saveNow()
        // The widget is about to be what the listener sees.
        publishWidgetSnapshot(force: true)
        liveUpdates.stop()
    }

    /// - Parameter full: the listener asked for a refresh: every book is
    ///   read again, so changes to books already here come too.
    func syncNow(full: Bool = false, resolvingAddress: Bool = true) async {
        // With the session ended there is nothing to sync with until the
        // listener signs in again; the account works as it does offline.
        guard isSignedIn, !auth.sessionEnded else { return }
        if resolvingAddress { await resolveServerAddress() }
        let wasOfflineUser = isOfflineUser
        await auth.confirmUser()
        if wasOfflineUser, !isOfflineUser { liveUpdates.start() }
        reconcileSignedInAccount()
        updateCoverBase()
        let svc = service
        await outbox.flush()
        await cache.refresh(service: svc, full: full)
        showLoadedBookAsTheLibraryHasIt()
        preloadCovers()
        guard !cache.isOffline else { return }
        if let me = cache.lastSyncedUser { apply(user: me) }
        await player.syncPendingProgress()
        // The book in the player goes where another device has taken it
        // since, as when the server tells of it at once.
        if let id = player.loadedItem?.id, let copy = cache.lastSyncedUser?.progressByItem[id] { player.adopt(serverProgress: copy) }
        cache.refreshLocalProgress()
        bookLists.refresh()
        systemSearch.update(books: cache.books)
        removeFinishedDownloads()
        refreshWatchLists()
        publishWidgetSnapshot(force: true)
        #if DEBUG
        pretendDownloadsIfRequested()
        #endif
    }

    /// After the library was read: the book in the player is a copy
    /// made when it was loaded, and would go on showing its old title
    /// and cover.
    func showLoadedBookAsTheLibraryHasIt() {
        guard let id = player.loadedItem?.id, let now = cache.book(id: id) else { return }
        let previousCover = player.coverURL
        player.loadedBookChanged(now)
        if player.coverURL != previousCover { publishWidgetSnapshot(force: true) }
    }

    /// "user · server" for the signed-in account, as the list of accounts
    /// shows it; nil while signed out.
    var accountLabel: String? {
        guard case .signedIn(let user) = auth.state, !user.isOfflinePlaceholder else { return nil }
        // With the port when there is one: two servers on one host are
        // two different accounts.
        let url = auth.serverStore.config.primaryURL
        let host = url?.host().map { name in url?.port.map { "\(name):\($0)" } ?? name } ?? auth.serverStore.config.url
        return host.isEmpty ? user.username : "\(user.username) · \(host)"
    }

    /// The server's address and the user, lowercased: what makes two
    /// saved accounts the same account. Nil while signed out.
    var accountIdentity: String? {
        guard case .signedIn(let user) = auth.state, !user.isOfflinePlaceholder else { return nil }
        let address = auth.serverStore.config.url.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
        return address.isEmpty ? nil : "\(address)\n\(user.username.lowercased())"
    }

    /// Another account is about to take this one's place on screen: save
    /// where playback is and let go of what only one model may hold.
    /// - Parameter erasing: the account is being removed.
    func prepareToBeReplaced(erasing: Bool = false) {
        // Spotlight shows the books of the account on screen; the next
        // account indexes its own at its first sync.
        if systemSearch.isEnabled { systemSearch.forget() }
        isReplaced = true
        liveUpdates.stop()
        player.saveNow()
        player.teardown(signingOut: erasing)
        pathMonitor?.cancel()
        pathMonitor = nil
        if erasing {
            clearWidgetSnapshot()
        }
    }

    /// The user as the server has them: bookmarks and the series hidden
    /// from Continue Series. Called by a sync and by a pushed change.
    func apply(user me: MeResponse) {
        if !me.id.isEmpty, me.id != AuthUser.offlinePlaceholderID {
            defaults.set(me.id, forKey: Self.lastUserIDKey)
        }
        bookmarks.replace(with: me.bookmarks ?? [])
        // Only with nothing queued: a removal still waiting to be sent
        // is not in the server's list yet.
        if outbox.waitingCount == 0, let hidden = me.seriesHideFromContinueListening { cache.setHiddenSeries(Set(hidden)) }
        if let mayEdit = me.permissions?.update {
            bookLists.canEditCollections = mayEdit
            defaults.set(mayEdit, forKey: Self.canEditCollectionsKey)
        }
        if let mayUpload = me.permissions?.upload {
            canUploadCovers = mayUpload
            defaults.set(mayUpload, forKey: Self.canUploadCoversKey)
        }
        if let permissions = me.permissions {
            canEditTags = permissions.mayEditTags
            defaults.set(canEditTags, forKey: Self.canEditTagsKey)
        }
    }

    static let canEditCollectionsKey = "account.canEditCollections"
    static let canEditTagsKey = "account.canEditTags"
    static let canUploadCoversKey = "account.canUploadCovers"

    // MARK: Fixing a book's match

    /// Whether the account may change a book's details on the server:
    /// the same permission that lets it edit collections.
    var canEditBooks: Bool { bookLists.canEditCollections }

    /// The demo has no server to change, unless a test asks for one that
    /// plays along (`-demo-editing`).
    var isDemoWithoutEditing: Bool {
        #if DEBUG
        isDemo && !ProcessInfo.processInfo.arguments.contains("-demo-editing")
        #else
        isDemo
        #endif
    }

    /// Applies the chosen parts of a match to a book on the server, then
    /// reads the library again so the book, its series and its author
    /// show as they now are. Throws when the server does not take it.
    func applyMatch(_ update: MatchUpdate, to item: LibraryItem) async throws {
        try await service.applyMatch(itemID: item.id, update)
        await syncNow(full: true)
    }

    /// Saves tag changes to a book on the server and shows its tags as
    /// the server now has them. Throws when the server does not take
    /// them, or its answer does not arrive.
    func setTags(_ edit: TagEdit, for item: LibraryItem) async throws {
        await showSaved(tags: try await service.saveTags(itemID: item.id, edit), ofBook: item.id)
    }

    /// Saved tags, shown wherever the book is: its row in its own
    /// library, and the downloaded copy, which a book page shows for a
    /// book outside the library on screen.
    func showSaved(tags: [String], ofBook id: String) async {
        await cache.setTags(tags, ofBook: id)
        guard var copy = downloads.cachedItem(for: id) else { return }
        copy.media.tags = tags
        downloads.cacheMetadata(for: [copy])
    }

    // MARK: Playback actions

    /// Why a book cannot be played right now.
    func notPlayableNote(for item: LibraryItem) -> String {
        if item.isUnavailable {
            return item.isInvalid == true && item.isMissing != true
                ? "Unavailable on the server — its audio files are invalid."
                : "Unavailable on the server — its files are missing."
        }
        return auth.sessionEnded
            ? "Not downloaded. Sign in again to play it."
            : "Not downloaded. You can play it when you're back online."
    }

    /// Whether a book can be played right now: downloaded, or available online.
    func isPlayable(_ item: LibraryItem) -> Bool {
        if downloads.isComplete(item.id) { return true }
        if item.isUnavailable { return false }
        // With the session ended the server will not serve a stream any
        // more than it would offline.
        return !cache.isOffline && !auth.sessionEnded
    }

    /// Starts a book (or resumes the loaded one) without opening the
    /// player.
    func play(_ item: LibraryItem, at position: Double? = nil, cause: SeekCause = .chapter) {
        guard isPlayable(item) else {
            showToast(notPlayableNote(for: item))
            return
        }
        PerfSignpost.beginResume()
        cancelUpNextCountdown()
        rememberLoaded(item)
        if player.loadedItem?.id == item.id, player.state != .idle, !isFailed {
            guard player.state != .loading else { return }
            if let position { player.seek(to: position, cause: cause) }
            if !player.isPlaying { startPlayback() }
            return
        }
        Task {
            await player.load(item: item)
            guard player.loadedItem?.id == item.id, player.state == .ready else { return }
            if let position { player.seek(to: position, cause: cause) }
            startPlayback()
        }
    }

    private var isFailed: Bool {
        if case .failed = player.state { return true }
        return false
    }

    private func startPlayback() {
        player.play()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func togglePlayPause() {
        guard player.state != .loading else { return }
        if player.isPlaying {
            player.pause()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else if let item = player.loadedItem {
            play(item)
        }
    }

    // MARK: Bookmarks, lists and navigation: see AppModel+Bookmarks.swift,
    // AppModel+Lists.swift and AppModel+Navigation.swift

    private func restoreLastBook() {
        guard let id = defaults.string(forKey: Self.lastItemKey),
              let item = cache.book(id: id) ?? downloads.cachedItem(for: id) else { return }
        player.restore(item: item, chapters: cache.details(for: id)?.chapters ?? [])
    }

    private func rememberLoaded(_ item: LibraryItem) {
        defaults.set(item.id, forKey: Self.lastItemKey)
    }

    func signOut() {
        player.saveNow()
        let preserved = recordPreservedOwnerForSignOut()
        pauseDownloadsForSignOut(owner: preserved)
        liveUpdates.stop()
        player.teardown(signingOut: true)
        defaults.removeObject(forKey: Self.lastItemKey)
        cache.eraseAll(preservingUnsynced: preserved != nil)
        queue.removeAll()
        history.eraseAll()
        transcriptions = [:]
        dismissModals()
        homePath = NavigationPath()
        libraryPath = NavigationPath()
        searchPath = NavigationPath()
        auth.signOut()
        // The account asks nothing more of the watch, by hand or by list.
        watchLists = WatchListSync()
        watchStorage.clear()
        systemSearch.forget()
        bookLists.canEditCollections = false
        defaults.removeObject(forKey: Self.canEditCollectionsKey)
        canEditTags = false
        defaults.removeObject(forKey: Self.canEditTagsKey)
        canUploadCovers = false
        defaults.removeObject(forKey: Self.canUploadCoversKey)
        bookmarks.refresh()
        bookLists.refresh()
        clearWidgetSnapshot()
    }

    // MARK: Preserving unsynced data across sign-out and address changes

    private struct PreservedOwner {
        let userID: String?
        let username: String

        init(userID: String?, username: String) {
            self.userID = userID.flatMap { $0.isEmpty ? nil : $0 }
            self.username = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        init?(dictionary: [String: Any]) {
            self.init(userID: dictionary["userID"] as? String, username: dictionary["username"] as? String ?? "")
            guard userID != nil || !username.isEmpty else { return nil }
        }

        var dictionary: [String: Any] {
            var dict: [String: Any] = ["username": username]
            if let userID { dict["userID"] = userID }
            return dict
        }

        func matches(_ user: AuthUser) -> Bool {
            if let userID { return userID == user.id }
            return !username.isEmpty && username == user.username.lowercased()
        }
    }

    @ObservationIgnored private static let lastUserIDKey = "account.lastUserID"
    @ObservationIgnored private static let preservedOwnerKey = "account.preservedOwner"

    private var preservedOwner: PreservedOwner? {
        defaults.dictionary(forKey: Self.preservedOwnerKey).flatMap(PreservedOwner.init(dictionary:))
    }

    /// Captures who owns any unsynced listening, bookmarks, or queued operations
    /// left behind on sign-out so they can be uploaded if the same account signs
    /// back in (even at a new server address) and wiped if a different account
    /// signs in.
    private func recordPreservedOwnerForSignOut() -> PreservedOwner? {
        guard case .signedIn(let user) = auth.state else {
            return preservedOwner
        }
        let userID = !user.isOfflinePlaceholder ? user.id : defaults.string(forKey: Self.lastUserIDKey)
        let rawUsername = !user.isOfflinePlaceholder ? user.username : auth.serverStore.config.username
        let owner = PreservedOwner(userID: userID, username: rawUsername)
        guard owner.userID != nil || !owner.username.isEmpty else {
            defaults.removeObject(forKey: Self.preservedOwnerKey)
            return nil
        }
        defaults.set(owner.dictionary, forKey: Self.preservedOwnerKey)
        return owner
    }

    /// Reconciles any unsynced data preserved across sign-out against the newly
    /// signed-in account. Same account keeps and uploads it; a different account
    /// clears everything before any sync or outbox flush runs.
    private func reconcileSignedInAccount() {
        guard case .signedIn(let user) = auth.state, !user.isOfflinePlaceholder else { return }
        defaults.set(user.id, forKey: Self.lastUserIDKey)
        guard let preserved = preservedOwner else { return }
        defaults.removeObject(forKey: Self.preservedOwnerKey)
        guard !preserved.matches(user) else { return }
        cache.eraseAll(preservingUnsynced: false)
        queue.removeAll()
        history.eraseAll()
        defaults.removeObject(forKey: Self.pausedBySignOutKey)
        bookmarks.refresh()
        bookLists.refresh()
        clearWidgetSnapshot()
    }

    // MARK: Downloads across a sign-out

    @ObservationIgnored private static let pausedBySignOutKey = "downloads.pausedBySignOut"

    /// Signing out keeps what is downloaded and stops what was coming
    /// in: a transfer carries its own token, and left alone it went on
    /// taking files from the server after the sign-in screen was up.
    /// Which ones were stopped, and whose they were, is kept, so the
    /// same listener signing in again gets them going without asking.
    private func pauseDownloadsForSignOut(owner: PreservedOwner?) {
        let ids = downloads.active.map(\.id)
        // Nothing of this sign-in is left with them: see `pause`.
        for id in ids { downloadManager.pause(id: id, keepingResumeData: false) }
        // Nor with those paused before: they are taken up, if ever,
        // under another sign-in.
        for record in downloads.records.values where record.status == .paused { downloadManager.forgetSignIn(id: record.id) }
        if let owner, !ids.isEmpty {
            var saved = owner.dictionary
            saved["ids"] = ids
            if let identity = accountIdentity { saved["identity"] = identity }
            defaults.set(saved, forKey: Self.pausedBySignOutKey)
        } else {
            defaults.removeObject(forKey: Self.pausedBySignOutKey)
        }
    }

    /// Carries on the downloads the last sign-out stopped, for the
    /// listener who was signed in then (including after a server address
    /// change). Anyone else leaves them paused.
    func resumeDownloadsPausedBySignOut() {
        reconcileSignedInAccount()
        guard case .signedIn(let user) = auth.state, !user.isOfflinePlaceholder,
              let saved = defaults.dictionary(forKey: Self.pausedBySignOutKey)
        else { return }
        defaults.removeObject(forKey: Self.pausedBySignOutKey)
        let matches = PreservedOwner(dictionary: saved)?.matches(user)
            ?? (saved["identity"] as? String == accountIdentity)
        guard matches, let ids = saved["ids"] as? [String] else { return }
        for id in ids where downloads.record(for: id)?.status == .paused { resumeDownload(id: id) }
    }

    /// A book this device can show and play: in the library on screen, or
    /// downloaded.
    func knownBook(id: String) -> LibraryItem? {
        cache.book(id: id) ?? downloads.cachedItem(for: id)
    }

    /// What Home shows now, by the listener's settings. Home, CarPlay,
    /// Siri suggestions and cover preloading all ask here, so they agree.
    /// Built again only when what it is built from has changed, which a
    /// position saved does not (`LibraryCache.standing`).
    func homeSections() -> HomeSections {
        let loadedID = player.loadedItem?.id
        // The downloads' books, not their records: `markPlayed` stamps a
        // record at each position saved.
        let inputs: [AnyHashable] = [cache.books, cache.series, cache.hiddenSeriesIDs, cache.standing, queue.itemIDs,
                                     downloads.completed.map { cache.book(id: $0.id) ?? $0.cachedItem },
                                     loadedID.flatMap(knownBook), settings.homeShowsFinished]
        if let builtHome, builtHome.inputs == inputs { return builtHome.sections }
        let sections = HomeSections(cache: cache, downloads: downloads, queue: queue, loadedID: loadedID,
                                    hidesFinished: !settings.homeShowsFinished)
        builtHome = (inputs, sections)
        return sections
    }
    @ObservationIgnored private var builtHome: (inputs: [AnyHashable], sections: HomeSections)?

    /// The Library's books by the listener's options, sorted again only
    /// when what they are built from has changed. Not kept for the
    /// downloads and the watch, whose few books are quickly sorted.
    func libraryBooks(_ options: LibraryOptions) -> [LibraryItem] {
        let filter = options.filter(showingWatch: showsWatchBooks)
        let genres = options.genres(in: cache.genres), tags = options.tags(in: cache.tags)
        let inputs: [AnyHashable] = [cache.books, options.sort, filter, genres, tags, cache.standing]
        if filter != .downloaded, filter != .onWatch, let builtLibrary, builtLibrary.inputs == inputs { return builtLibrary.books }
        let books = LibraryQuery.books(cache.books, sort: options.sort, filter: filter, genres: genres, tags: tags, progress: cache.progress,
                                       isDownloaded: { self.downloads.isComplete($0) }, watch: watchState)
        builtLibrary = (inputs, books)
        return books
    }
    @ObservationIgnored private var builtLibrary: (inputs: [AnyHashable], books: [LibraryItem])?

    /// Where transcribing a bookmark stands, by `Bookmark.id`, with the
    /// bookmark as it was then.
    var transcriptions: [String: (bookmark: Bookmark, state: TranscriptionState)] = [:]

    /// Whether this device can turn audio into text at all.
    var canTranscribe: Bool { Self.usesScriptedSpeech || SystemSpeechEngine.isAvailable }

    /// UI tests run where there is no speech model (the simulator has
    /// none): `-scriptedSpeech` swaps in a recogniser that always hears
    /// the same sentence. Debug builds only.
    private static var usesScriptedSpeech: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-scriptedSpeech")
        #else
        false
        #endif
    }

    private static var speechEngine: any SpeechEngine {
        #if DEBUG
        usesScriptedSpeech ? ScriptedSpeechEngine() : SystemSpeechEngine()
        #else
        SystemSpeechEngine()
        #endif
    }

    @ObservationIgnored lazy var transcriber = PassageTranscriber(
        tracks: { [weak self] itemID in await self?.downloadedTracks(of: itemID) },
        language: { [weak self] itemID in await self?.knownBook(id: itemID)?.media.metadata.language },
        engine: Self.speechEngine
    )

    // MARK: Up Next

    private func bookFinished(_ item: LibraryItem) async {
        // If the listener started another book (or restarted this one) while
        // end-of-book sync was in flight, only record the finished book and
        // never hijack active playback with Up Next.
        let restartedSameBook = player.loadedItem?.id == item.id && (player.isPlaying || player.state == .loading)
        let listenerMovedOn = player.loadedItem?.id != item.id || restartedSameBook
        if !restartedSameBook {
            cache.applyProgressEdit(itemID: item.id) {
                $0.isFinished = true
                $0.progress = 1
                $0.currentTime = item.duration
                $0.lastUpdate = PlaybackProgressStore.nowMillis()
            }
            removeFinishedDownloads()
        }
        guard !listenerMovedOn else { return }
        // A sleep timer that ended playback means the listener is asleep.
        guard !sleepTimer.endedPlaybackRecently(within: 10) else { return }
        guard let next = nextBook(after: item) else { return }
        guard isPlayable(next) else {
            upNextMessage = next.isUnavailable
                ? "Up next: \(next.title) is unavailable on the server."
                : "Up next: \(next.title) isn't downloaded. It will play when you're back online."
            return
        }
        if isInBackground() {
            // While backgrounded or locked, start the next book immediately
            // under the end-of-book background task assertion so iOS doesn't
            // suspend during a silent countdown.
            cancelUpNextCountdown()
            rememberLoaded(next)
            await player.load(item: next)
            guard player.loadedItem?.id == next.id, player.state == .ready else { return }
            if queue.itemIDs.first == next.id { _ = queue.popFirst() }
            startPlayback()
            return
        }
        upNextCountdown = (next, Date().addingTimeInterval(10))
        countdownTask?.cancel()
        countdownTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.upNextCountdown?.item.id == next.id else { return }
            self.upNextCountdown = nil
            if self.queue.itemIDs.first == next.id { _ = self.queue.popFirst() }
            self.play(next, cause: .queue)
        }
    }

    /// Up Next first; otherwise the next book in the series, when that
    /// setting is on.
    func nextBook(after item: LibraryItem) -> LibraryItem? {
        if let id = queue.itemIDs.first(where: { $0 != item.id }), let next = cache.book(id: id) {
            return next
        }
        guard settings.continueToNextInSeries else { return nil }
        return cache.nextInSeries(after: item.id)
    }

    func cancelUpNextCountdown() {
        countdownTask?.cancel()
        upNextCountdown = nil
        upNextMessage = nil
    }

    func playUpNextNow() {
        guard let next = upNextCountdown?.item else { return }
        cancelUpNextCountdown()
        if queue.itemIDs.first == next.id { _ = queue.popFirst() }
        play(next, cause: .queue)
    }

    // MARK: Library actions

    func markFinished(_ item: LibraryItem, _ finished: Bool) {
        let now = PlaybackProgressStore.nowMillis()
        cache.applyProgressEdit(itemID: item.id) {
            $0.isFinished = finished
            $0.progress = finished ? 1 : 0
            $0.currentTime = finished ? item.duration : 0
            $0.lastUpdate = now
            $0.finishedAt = finished ? now : nil
        }
        // Before the record is written: stopping the player saves its
        // place, and the record written below must be the last word.
        if player.loadedItem?.id == item.id {
            if finished { player.loadedBookWasMarkedPlayed() } else { player.loadedBookWasMarkedUnplayed() }
        }
        player.progressStore.save(itemId: item.id, duration: item.duration, currentTime: finished ? item.duration : 0,
                                  isFinished: finished, pendingSync: false, updatedAt: now)
        if player.loadedItem?.id == item.id, !finished {
            // Unplayed means back at the start, also for the book in the
            // player: it stops there, rather than playing on from where
            // it was and saving that place again a moment later.
            if player.isPlaying { player.pause() }
            player.seek(to: 0, cause: .reload)
        }
        cache.refreshLocalProgress()
        outbox.submit(.progress(itemID: item.id, update: MediaProgressUpdate(
            duration: item.duration > 0 ? item.duration : nil,
            currentTime: finished ? item.duration : 0, progress: finished ? 1 : 0, isFinished: finished
        )))
        if finished { removeFinishedDownloads() }
        refreshWatchLists()
        publishWidgetSnapshot(force: true)
    }

    func removeFromContinue(_ item: LibraryItem) {
        cache.applyProgressEdit(itemID: item.id) { $0.hideFromContinueListening = true }
        outbox.submit(.progress(itemID: item.id, update: MediaProgressUpdate(hideFromContinueListening: true)))
        publishWidgetSnapshot(force: true)
    }

    /// Takes the series this book stands for off Home's Continue Series
    /// shelf. It comes back when a book in the series is played again.
    func removeFromContinueSeries(_ item: LibraryItem) {
        guard let seriesID = homeSections().continueSeriesIDs[item.id] else { return }
        cache.hideSeries(seriesID)
        outbox.submit(.hideSeries(itemID: seriesID))
    }

    // MARK: Downloads

    func download(_ item: LibraryItem) {
        automaticDownloads.listenerRequested(item.id)
        beginDownload(item, automatic: false)
    }

    /// Starts or resumes the transfer; the rules have already had their say.
    private func beginDownload(_ item: LibraryItem, automatic: Bool) {
        guard !item.isUnavailable else {
            if !automatic { showToast(notPlayableNote(for: item)) }
            failTranscriptions(awaiting: item.id)
            return
        }
        guard !auth.sessionEnded else {
            if !automatic { showToast("Sign in again to download.") }
            failTranscriptions(awaiting: item.id)
            return
        }
        reportedDownloadFailures.remove(item.id)
        if downloads.record(for: item.id)?.isResumable == true {
            downloadManager.resume(id: item.id, allowsCellular: settings.downloadOverCellular, token: auth.token)
            return
        }
        let manager = downloadManager
        let auth = auth
        let cellular = settings.downloadOverCellular
        Task {
            do {
                try await manager.startDownload(item: item, auth: auth, allowsCellular: cellular)
            } catch {
                DiagnosticsLog.shared.record("Download start failed: \(error.localizedDescription)")
                if !automatic { showToast("Couldn't start the download") }
                failTranscriptions(awaiting: item.id)
            }
        }
    }

    func removeDownload(_ item: LibraryItem) {
        removeDownloads([item.id])
    }

    /// The book playing from its downloaded files: they stay until it is
    /// paused, so neither a delete nor Storage's selection takes them.
    var playingFromFiles: String? {
        player.isPlaying && !player.isStreaming ? player.loadedItem?.id : nil
    }

    func removeDownloads(_ ids: Set<String>) {
        var ids = ids
        if let playing = playingFromFiles, ids.remove(playing) != nil {
            showToast("Pause the book before removing its download")
        }
        downloadManager.remove(ids: ids)
    }

    func pauseDownload(_ item: LibraryItem) {
        downloadManager.pause(id: item.id)
    }

    // By id, for the list of what is downloading, where a book may be
    // one the library no longer has.

    func pauseDownload(id: String) {
        downloadManager.pause(id: id)
    }

    /// Carries on a paused download, or tries a failed one again.
    func resumeDownload(id: String) {
        guard !auth.sessionEnded else { return showToast("Sign in again to download.") }
        reportedDownloadFailures.remove(id)
        automaticDownloads.listenerRequested(id)
        downloadManager.resume(id: id, allowsCellular: settings.downloadOverCellular, token: auth.token)
    }

    /// Gives a download up: the transfer stops and what came in is deleted.
    func cancelDownload(_ id: String) {
        downloadManager.remove(id: id)
    }

    func pauseAllDownloads() {
        for record in downloads.active { downloadManager.pause(id: record.id) }
    }

    func resumeAllDownloads() {
        guard !auth.sessionEnded else { return showToast("Sign in again to download.") }
        for record in downloads.records.values where record.isResumable {
            resumeDownload(id: record.id)
        }
    }

    /// A book started streaming: the automatic download rules decide
    /// whether to save it, and whether the next in its series is due.
    private func autoDownloadOnPlay(_ item: LibraryItem) {
        // "When I Start a Book" should not wait for the first player tick.
        checkNextInSeriesDownload()
        automaticDownloads.bookStartedStreaming(item)
    }

    /// Called on every player tick.
    func checkNextInSeriesDownload() {
        guard let item = player.loadedItem else { return }
        automaticDownloads.playbackAdvanced(in: item, progress: player.progress)
    }

    /// Called when the download store changes: switch the player onto a
    /// finished download, and report a failure once.
    func downloadsChanged() {
        player.switchToDownloadedFilesIfAvailable()
        settleTranscriptions()
        for record in downloads.records.values where record.status == .failed && !reportedDownloadFailures.contains(record.id) {
            reportedDownloadFailures.insert(record.id)
            if record.id == player.loadedItem?.id { showToast("Download failed. Retry from the book's page.") }
        }
    }

    /// Removes downloads of finished books after the configured delay,
    /// never the loaded book.
    func removeFinishedDownloads() {
        automaticDownloads.removeFinished(loadedItemID: player.loadedItem?.id)
    }

    // MARK: Server address

    @ObservationIgnored var addressResolver = ServerAddressResolver()

    /// Uses the local address when it answers as the same server, else the
    /// primary. Silent; a downloaded book keeps playing either way.
    func resolveServerAddress() async {
        guard !isDemo, case .signedIn(let user) = auth.state else { return }
        let config = auth.serverStore.config
        guard let local = config.localBaseURL else {
            auth.serverStore.setUseLocal(false)
            return updateCoverBase()
        }
        let answers = await addressResolver.localAddressAnswers(
            local,
            token: auth.token,
            userID: user.id,
            username: config.username,
            headers: config.customHeaders
        )
        guard isSignedIn, auth.serverStore.config.localBaseURL == local else { return }
        auth.serverStore.setUseLocal(answers)
        updateCoverBase()
        // Follows the address if it is running; does not start it early.
        if liveUpdates.isRunning { liveUpdates.start() }
    }

    /// Builds the ordered cover preload requests for visible Home sections
    /// and the top of the Library at their actual displayed cover widths.
    func coverPreloadRequests(canvas: CoverPreloader.Canvas? = nil, scale: CGFloat? = nil) -> [CoverRequest] {
        guard LibraryService.coverBase != nil, !cache.books.isEmpty else { return [] }
        let options = LibraryOptions.load(libraryID: cache.selectedLibraryID, defaults: settingsDefaults)
        let library = options.scope == .books ? libraryBooks(options) : []
        let home = homeSections()
        let shelves = settings.homeLayout
            .shown(offline: cache.isOffline)
            .map { home.items(for: $0) }
            .filter { !$0.isEmpty }
        let activeCanvas = canvas ?? CoverPreloader.currentCanvas(homeShowsList: settings.homeShowsList)
        return CoverPreloader.requests(
            shelves: shelves,
            library: library,
            libraryIsGrid: options.grid,
            gridWidth: CoverPreloader.gridCellWidth(),
            canvas: activeCanvas,
            scale: scale ?? CoverPreloader.screenScale
        )
    }

    /// Starts loading the covers Home and the top of the Library will
    /// show, in the Library's saved order. Called at launch (from the
    /// cache, before any sync) and after each sync brings new books.
    func preloadCovers() {
        let requests = coverPreloadRequests()
        guard !requests.isEmpty else { return }
        CoverImageCache.shared.preload(requests)
    }

    func updateCoverBase() {
        LibraryService.coverBase = auth.serverStore.config.baseURL
    }

    // MARK: Toast

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}
