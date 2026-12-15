import Observation
import ShelfCore
import WatchKit
import WidgetKit
import ShelfWatchCore

/// What the watch app's screens draw from: the link to the phone, and one
/// place to send a command from with the same feedback everywhere.
@Observable
@MainActor
final class WatchModel {
    let link: WatchSideLink
    /// A short message when a command could not be sent; cleared by the
    /// next one that goes through.
    private(set) var notice: String?
    /// The watch's own sign-in, kept in step with the phone's account. Nil
    /// in demo mode, which has no server.
    let account: WatchAccountSession?
    /// Downloads and playback on the watch itself. Nil in demo mode
    /// unless `-demo-empty` or `-demo-watch` asks for it.
    let listening: WatchListening?
    /// The watch's sign-in as the screens show it: the account's, or in
    /// demo mode the stand-in's.
    #if DEBUG
    var accountStatus: WatchAccountSession.Status? { account?.status ?? demoAccountStatus }
    @ObservationIgnored private var demoAccountStatus: WatchAccountSession.Status?
    #else
    var accountStatus: WatchAccountSession.Status? { account?.status }
    #endif
    /// Which player Now Playing shows and controls.
    enum Source { case phone, watch }
    private(set) var source: Source = .phone
    /// The progress bar scope last heard from the phone, cached off
    /// `UserDefaults` so 2 Hz Now Playing redraws never touch defaults.
    private(set) var progressScope: ScrubberScope = RemoteNowPlaying.RememberedScope.current()
    #if DEBUG
    /// Keeps the stand-in phone alive in demo mode.
    @ObservationIgnored private let demoPhone: DemoPhone?
    #endif

    /// The app's model: the real link, or with `-demo` a scripted phone in
    /// memory, so the screens can be shown and tested with no iPhone.
    init() {
        #if DEBUG
        if let server = TestServer.fromEnvironment() {
            // A UI test against a real server: the watch signs in by
            // itself, with a Keychain of its own, and a stand-in phone
            // publishes a shelf of that server's books.
            let (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
            let phone = DemoPhone(transport: phoneWire, books: [])
            demoPhone = phone
            link = WatchSideLink(transport: watchWire, coverDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("TestShelfCovers"))
            account = nil
            let keychain = Keychain(service: "tv.cruzjones.spokenshelf.watchkitapp.uitest")
            let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TestListening-\(UUID().uuidString)", isDirectory: true)
            listening = WatchListening(auth: auth, directory: directory, deviceID: DeviceID.current, lifecycle: .watch,
                                       sessionIdentifier: DownloadManager.sessionIdentifier + ".uitest")
            testServer = (server, auth, phone)
            wirePlayer()
            return
        }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains(DemoPhone.launchArgument) {
            let (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
            demoPhone = DemoPhone(transport: phoneWire, books: arguments.contains(DemoPhone.emptyArgument) ? [] : nil)
            link = WatchSideLink(transport: watchWire, coverDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("DemoShelfCovers"))
            account = nil
            if arguments.contains(DemoPhone.emptyArgument) || arguments.contains(DemoPhone.onWatchArgument) {
                // Empty, as a real watch starts, unless the stand-in's
                // books are asked for on the watch.
                let keychain = Keychain(service: "tv.cruzjones.spokenshelf.watchkitapp.demo")
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DemoListening-\(UUID().uuidString)", isDirectory: true)
                let demo = WatchListening(auth: AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain)), directory: directory,
                                          deviceID: DeviceID.current, sessionIdentifier: DownloadManager.sessionIdentifier + ".demo")
                if arguments.contains(DemoPhone.onWatchArgument) {
                    DemoPhone.fill(demo.downloads)
                    demoAccountStatus = .needsPhone
                }
                listening = demo
            } else {
                listening = nil
            }
            return
        }
        demoPhone = nil
        #endif
        link = WatchSideLink(transport: WatchConnectivityTransport.makeIfSupported() ?? InMemoryWatchLinkTransport())
        let auth = AuthStore()
        account = WatchAccountSession(link: link, auth: auth)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let log = DeviceLog(file: support.appendingPathComponent("device-log.txt"))
        listening = WatchListening(auth: auth, directory: support.appendingPathComponent("Listening", isDirectory: true),
                                   deviceID: DeviceID.current, lifecycle: .watch, log: log)
        // The phone's diagnostics export gets the watch's log too.
        log.onLine = { [link] line in link.forward(deviceLog: line) }
        wirePlayer()
    }

    /// Gives the watch's own player the shelf's places and the system's
    /// Now Playing, through which headphone presses arrive.
    private func wirePlayer() {
        guard let player = listening?.player else { return }
        player.knownPlace = { [link] id in link.shelf.books.first { $0.id == id && !$0.isFinished }?.position }
        // The cover the phone sent, by the book id in the server's
        // address for it (".../items/<id>/cover"); nothing is fetched.
        let artwork = NowPlayingArtworkLoader(
            cached: { [link] address in
                link.coverURL(for: address.deletingLastPathComponent().lastPathComponent).flatMap { UIImage(contentsOfFile: $0.path) }
            },
            fetch: { _ in nil })
        player.attach(nowPlaying: NowPlayingPublisherFactory.make(artwork: artwork))
    }

    func start() async {
        link.start()
        #if DEBUG
        demoPhone?.start()
        #endif
        keepWidget()
        #if DEBUG
        if let (server, auth, phone) = testServer {
            await auth.signIn(url: server.url, username: server.user, password: server.password)
            if case .signedIn = auth.state {
                isSignedInForTest = true
                phone.setBooks(await TestServer.shelf(auth: auth))
            } else {
                notice = auth.lastError ?? "Test sign-in failed"
            }
            startStorage()
            return
        }
        #endif
        await account?.start()
        await listening?.syncListening()
        startStorage()
    }

    // MARK: Storage

    /// Applies the storage policy and tells the phone what is on the
    /// watch, now and whenever the downloads, the shelf or the policy
    /// change.
    private func startStorage() {
        guard listening != nil else { return }
        link.onStorageRequest = { [weak self] in self?.reportStorage(evenIfUnchanged: true) }
        link.onRemoveDownload = { [weak self] id in self?.listening?.removeDownload(bookID: id, askedByPhone: true) }
        keepStorage()
    }

    private func keepStorage() {
        guard let listening else { return }
        let finished = withObservationTracking {
            _ = listening.downloads.records
            _ = listening.storagePolicy
            // The phone coming into reach is a reason to report too. Read
            // here, not through the link's one reachability callback,
            // which belongs to the account session.
            _ = link.isPhoneReachable
            // What the phone asked for, and whether this watch is signed
            // in to fetch it.
            _ = link.requests
            _ = listening.refused
            _ = listening.dropped
            _ = account?.status
            _ = listening.carriedOutRevision
            return Set(link.shelf.books.filter(\.isFinished).map(\.id))
        } onChange: { [weak self] in
            Task { @MainActor in self?.keepStorage() }
        }
        listening.downloadsChanged()
        listening.removeFinished(finished)
        // Not on every tick of a download's progress, which is what most
        // changes to the records are: only when what it depends on did.
        let requests = link.requests
        var signedIn = false
        if case .signedIn = listening.auth.state { signedIn = true }
        let matter = CarryOutInputs(requests: requests, books: Set(listening.downloads.records.keys), signedIn: signedIn,
                                    policy: listening.storagePolicy, refused: listening.refused)
        if matter != lastCarriedOut {
            lastCarriedOut = matter
            Task { [weak self] in
                await listening.carryOut(requests)
                self?.reportStorage()
            }
        }
        reportStorage()
    }

    /// The last report sent, without its progress figures, so that a
    /// download's progress, which changes many times a second, does not
    /// send one each time: a report goes by itself only when a book is
    /// added, finished or removed, or the policy changes. The figures go
    /// when the phone asks, which its book page does every two seconds
    /// while it shows a download to this watch.
    @ObservationIgnored private var lastStorageReport: WatchStorageReport?

    /// What a carrying-out of the phone's requests depends on.
    private struct CarryOutInputs: Equatable {
        var requests: WatchRequests
        var books: Set<String>
        var signedIn: Bool
        var policy: WatchStoragePolicy
        var refused: [String: WatchStorageReport.Refusal]
    }
    @ObservationIgnored private var lastCarriedOut: CarryOutInputs?

    private func reportStorage(evenIfUnchanged: Bool = false) {
        guard let listening else { return }
        // Out of reach: whatever the phone last heard may be stale by the
        // time it is back, so the next report goes whatever it says.
        guard link.isPhoneReachable else { lastStorageReport = nil; return }
        let report = listening.storageReport
        guard evenIfUnchanged || report.withoutFigures != lastStorageReport else { return }
        lastStorageReport = report.withoutFigures
        link.send(storage: report)
    }

    // MARK: Listening on the watch

    /// Plays a downloaded book on this watch and turns Now Playing to it.
    func playOnWatch(_ bookID: String) async {
        guard let listening else { return }
        if await listening.play(bookID: bookID, speed: link.shelf.books.first(where: { $0.id == bookID })?.speed) {
            notice = nil
            source = .watch
        } else {
            notice = listening.lastError
            WKInterfaceDevice.current().play(.failure)
        }
    }

    func downloadToWatch(_ bookID: String) async {
        guard let listening else { return }
        await listening.download(bookID: bookID)
        if let error = listening.lastError {
            notice = error
            WKInterfaceDevice.current().play(.failure)
        }
    }

    // MARK: The widget

    /// What the widget should show now: the watch's own player when Now
    /// Playing is on it, else the phone's.
    var widgetSnapshot: WatchWidgetSnapshot {
        if source == .watch, let player = listening?.player, let item = player.loadedItem {
            _ = player.positionRevision
            return WatchWidgetSnapshot(bookID: item.id, title: item.title, author: item.authorName,
                                       position: player.untrackedCurrentTime, duration: player.duration, isPlaying: player.isPlaying,
                                       rate: Double(player.rate))
        }
        return WatchWidgetSnapshot(phone: link.player)
    }

    @ObservationIgnored private var lastWidgetSnapshot: WatchWidgetSnapshot?

    /// Writes the widget's snapshot whenever it would look different,
    /// and asks the system to redraw it.
    private func keepWidget() {
        let (snapshot, phoneScope) = withObservationTracking {
            (widgetSnapshot, link.player?.progressScope)
        } onChange: { [weak self] in
            Task { @MainActor in self?.keepWidget() }
        }
        if let phoneScope, phoneScope != progressScope {
            progressScope = phoneScope
            RemoteNowPlaying.RememberedScope.remember(phoneScope)
        }
        // Just launched, with no word from the phone yet and nothing
        // playing here: what the widget shows from last time stands
        // until there is something to say.
        if lastWidgetSnapshot == nil, snapshot.bookID == nil, link.player == nil { return }
        guard lastWidgetSnapshot.map(snapshot.looksDifferent(from:)) ?? true else { return }
        lastWidgetSnapshot = snapshot
        snapshot.save()
        WidgetCenter.shared.reloadTimelines(ofKind: WatchWidgetSnapshot.kind)
    }

    /// The widget was tapped: carry on listening. Whatever is already
    /// playing is left alone; a tap never starts a second player. Else
    /// on the watch when the book is here, else on the phone.
    func resumeFromWidget() async {
        if source == .watch, listening?.player.isPlaying == true { return }
        if link.player?.isPlaying == true { return }
        // Opened by the tap, the app may not have heard from the phone
        // yet: the book is then the one the widget was showing.
        guard let bookID = widgetSnapshot.bookID ?? WatchWidgetSnapshot.load().bookID else { return }
        if source == .watch, let player = listening?.player, player.loadedItem?.id == bookID {
            player.play()
        } else if let listening, listening.state(of: bookID) == .downloaded {
            await playOnWatch(bookID)
        } else {
            send(.play)
        }
    }

    /// Starts, changes or turns off the sleep timer of the player Now
    /// Playing is on.
    func setSleepTimer(_ command: WatchCommand) {
        guard source == .watch, let timer = listening?.sleepTimer else { return send(command) }
        switch command {
        case .startSleepTimer(let minutes): timer.start(minutes: minutes)
        case .sleepAtEndOfChapter: timer.startEndOfChapter()
        default: timer.cancel()
        }
        WKInterfaceDevice.current().play(.click)
    }

    /// Now Playing goes back to the phone's player.
    func showPhonePlayer() {
        listening?.pause()
        source = .phone
    }

    /// True when this watch has its own session with the server, which is
    /// what downloading and playing here need.
    var isSignedInOnWatch: Bool {
        switch account?.status {
        // With a borrowed token that has run out, the watch is still on
        // its account: what is on it plays, as its status line says.
        case .signedIn, .needsPhoneToRenew: return true
        default:
            #if DEBUG
            return isSignedInForTest
            #else
            return false
            #endif
        }
    }

    #if DEBUG
    private var isSignedInForTest = false
    @ObservationIgnored private var testServer: (TestServer, AuthStore, DemoPhone)?
    #endif

    /// The phone's loaded book joined with its chapters, or nil.
    var nowPlaying: RemoteNowPlaying? {
        RemoteNowPlaying(player: link.player, shelf: link.shelf)
    }

    /// Sends a command to the phone's player, with a tap you can feel when
    /// it goes and a notice when the phone cannot be reached.
    func send(_ command: WatchCommand) {
        // Starting something on the phone hands Now Playing back to it;
        // two books playing at once is never what was meant.
        switch command {
        case .play, .playBook: showPhonePlayer()
        default: break
        }
        Task {
            do {
                try await link.send(command)
                notice = nil
                WKInterfaceDevice.current().play(.click)
            } catch {
                notice = "iPhone not reachable"
                WKInterfaceDevice.current().play(.failure)
            }
        }
    }
}

#if DEBUG
/// A server for UI tests to sign the watch in to directly, given in the
/// launch environment. Debug builds only.
struct TestServer {
    let url: String
    let user: String
    let password: String

    static func fromEnvironment() -> TestServer? {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["WATCH_TEST_SERVER_URL"], let user = env["WATCH_TEST_SERVER_USER"], let password = env["WATCH_TEST_SERVER_PASS"] else { return nil }
        return TestServer(url: url, user: user, password: password)
    }

    /// The server's three smallest books, as a shelf.
    @MainActor
    static func shelf(auth: AuthStore) async -> [WatchShelfBook] {
        let service = LibraryService(client: auth.client)
        guard let libraries = try? await service.libraries(), let library = libraries.first(where: { !$0.isPodcast }),
              let page = try? await service.itemsPage(libraryId: library.id, limit: 3, page: 0, sort: "size", desc: false) else { return [] }
        return page.results.map {
            WatchShelfBook(id: $0.id, title: $0.title, author: $0.authorName, duration: $0.duration, position: 0, isFinished: false,
                           place: .inProgress, chapters: [])
        }
    }
}
#endif
