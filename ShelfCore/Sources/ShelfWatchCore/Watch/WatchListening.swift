import AVFoundation
import CryptoKit
import Foundation
import Observation
@_exported import ShelfCore

/// Listening on the watch itself: books downloaded straight from the
/// server and played with the phone left behind.
///
/// It is the same download manager, player, progress store and listening
/// journal the iPhone app uses, put together for a device that holds a
/// few books rather than a library. A book is known here only by its id,
/// from the watch shelf; its details and files come from the server with
/// the watch's own session. Listening is recorded in the journal and sent
/// when the server can next be reached, as the phone does for listening
/// done offline.
@Observable
@MainActor
public final class WatchListening {
    public let downloads: DownloadStore
    public let downloadManager: DownloadManager
    public let player: PlayerEngine
    public let sleepTimer = SleepTimer()
    public let log: DeviceLog
    /// Why the last download or play request did not happen, for the
    /// screen that asked.
    public private(set) var lastError: String?
    /// The limit on the watch's books and what happens to finished ones.
    public var storagePolicy: WatchStoragePolicy {
        didSet {
            guard storagePolicy != oldValue else { return }
            forgetRefusals()
            storagePolicy.save(in: defaults)
            log.record("Storage: limit \(WatchStorageReport.limitName(storagePolicy.limitBytes)), finished books \(storagePolicy.removesFinished ? "removed" : "kept")")
        }
    }
    @ObservationIgnored private let defaults: UserDefaults
    /// Room set aside for downloads that have been allowed and have no
    /// record yet, by book.
    @ObservationIgnored private var reserved: [String: Int64] = [:]

    @ObservationIgnored public let auth: AuthStore
    @ObservationIgnored private let directory: URL
    /// The account whose saved positions and journal the player has.
    @ObservationIgnored private var account: String?
    /// When each download started and how far it had got when last
    /// logged, for the speed lines in the log.
    @ObservationIgnored private var transfers: [String: (started: Date, loggedQuarter: Int)] = [:]
    @ObservationIgnored private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    /// - Parameters:
    ///   - directory: Holds the downloads, and each account's saved
    ///     positions and journal database, each in its own folder.
    ///   - lifecycle: The app's lifecycle notifications, so positions are
    ///     saved when it goes to the background.
    ///   - transport: The network side of downloads; a background
    ///     `URLSession` by default.
    ///   - localSourceProvider: Maps a file's address to a local file, for
    ///     the demo library.
    public init(
        auth: AuthStore,
        directory: URL,
        deviceID: String,
        lifecycle: AppLifecycle? = nil,
        sessionIdentifier: String = DownloadManager.sessionIdentifier,
        transport: DownloadTransport? = nil,
        localSourceProvider: (@Sendable (URL) -> URL?)? = nil,
        log: DeviceLog? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.auth = auth
        self.directory = directory
        self.defaults = defaults
        storagePolicy = WatchStoragePolicy.saved(in: defaults)
        dropped = defaults.dictionary(forKey: Self.droppedKey) as? [String: Int] ?? [:]
        wantedByPhone = defaults.dictionary(forKey: Self.wantedKey) as? [String: Int] ?? [:]
        self.log = log ?? DeviceLog()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        downloads = DownloadStore(directory: directory.appendingPathComponent("Downloads", isDirectory: true))
        downloadManager = DownloadManager(store: downloads, identifier: sessionIdentifier, transport: transport, localSourceProvider: localSourceProvider)
        player = PlayerEngine(
            service: { LibraryService(client: auth.client) },
            tokenProvider: { auth.token },
            deviceID: deviceID,
            deviceModel: "Watch",
            lifecycle: lifecycle
        )
        player.downloadStore = downloads
        player.localURLResolver = localSourceProvider
        // As on the phone: nothing of an account signed out (or replaced
        // by another the phone lends) is kept or sent after it, and the
        // new one's stores are in place before its token is.
        auth.onAccountChange = { [weak self] in
            self?.player.teardown(signingOut: true)
            self?.followAccount()
        }
        player.speeds = SpeedStore(defaults: defaults)
        player.sleepTimer = sleepTimer
        player.extraHeaders = { auth.serverStore.customHeaders }
        downloadManager.extraHeaders = { auth.serverStore.customHeaders }
        downloadManager.serverBaseURL = { auth.serverStore.config.baseURL }
        downloadManager.refreshToken = { rejected in await auth.recoverToken(rejected: rejected) }
        observeAudioRoute()
        player.onBookFinished = { [weak self] item in self?.removeFinished([item.id], includingLoaded: true) }
        followAccount()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Account

    /// Puts the player on the saved positions and journal of the account
    /// the watch is signed in to: each account has its own, as on the
    /// phone, so listening heard as one is never sent as another's.
    private func followAccount() {
        let config = auth.serverStore.config
        // Written as the phone names an account (`AppModel.accountIdentity`),
        // so one account typed another way is still the one account.
        let address = config.url.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
        let key = SHA256.hash(data: Data("\(address)\n\(config.username.lowercased())".utf8)).map { String(format: "%02x", $0) }.joined()
        guard key != account else { return }
        account = key
        let folder = directory.appendingPathComponent("Accounts/\(key)", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // 1.1.2 kept one store for every account, in `directory`
            // itself. The first account opened here takes it: the one
            // the watch is signed in to when this build first launches.
            for name in ["PlaybackProgress", "library.sqlite", "library.sqlite-wal", "library.sqlite-shm"] {
                try? fm.moveItem(at: directory.appendingPathComponent(name), to: folder.appendingPathComponent(name))
            }
        }
        player.progressStore = PlaybackProgressStore(directory: folder.appendingPathComponent("PlaybackProgress", isDirectory: true))
        let database = try? LibraryDatabase(url: folder.appendingPathComponent("library.sqlite"))
        player.journal = database.map(ProgressJournal.init(database:))
        player.history = database.map { PositionHistory(database: $0) }
    }

    // MARK: Storage

    /// What is on this watch now: every download, done or under way, with
    /// the room it takes or has reserved, and how far one under way has
    /// got.
    public var storageReport: WatchStorageReport {
        // A download that failed here is answered as a refusal, with why,
        // of the asking it was, or of none (0) when the listener started
        // it here: the phone offers Retry and Cancel, and a new asking
        // resumes it (`carryOutOnce`).
        let failed = downloads.records.values.compactMap { record -> (String, WatchStorageReport.Refusal)? in
            guard record.status == .failed else { return nil }
            return (record.id, .init(asked: wantedByPhone[record.id] ?? 0, reason: record.lastError ?? "The download failed"))
        }
        return WatchStorageReport(
            books: downloads.records.values.map { record in
                let done = record.status == .completed
                return .init(id: record.id, title: record.title,
                             bytes: done ? record.downloadedBytes : max(record.totalBytes ?? 0, record.downloadedBytes),
                             isComplete: done, progress: record.isActive ? record.progress : nil)
            },
            policy: storagePolicy,
            // A turn-down is of a book that is not here: once the listener
            // has started it on the watch, its download speaks for it.
            refused: refused.filter { downloads.record(for: $0.key) == nil }.merging(failed) { $1 },
            dropped: dropped,
            carriedOut: carriedOutRevision
        )
    }

    // MARK: What the phone asked for

    /// Books the phone asked for that could not be taken, with why.
    public private(set) var refused: [String: WatchStorageReport.Refusal] = [:]
    /// Books the phone asked for that were then taken off the watch here
    /// (by hand, or as finished), each with the asking it was. That
    /// asking is not carried out again; the phone is told, and stops
    /// asking unless it asks anew.
    public private(set) var dropped: [String: Int] = [:]
    /// The revision of the phone's requests last carried out in full.
    public private(set) var carriedOutRevision = 0
    /// What the phone wants, by book, with each asking's number. Kept, so
    /// that a book removed here just after launch is still known to have
    /// been asked for.
    @ObservationIgnored private var wantedByPhone: [String: Int] = [:]
    @ObservationIgnored private var isCarryingOut = false
    @ObservationIgnored private var waiting: WatchRequests?
    private static let droppedKey = "watch.requests.dropped"
    private static let wantedKey = "watch.requests.wanted"
    private static let policySetAtKey = "watch.requests.policySetAt"
    /// Books seen on this watch while not finished.
    private static let seenUnfinishedKey = "watch.storage.seenUnfinished"

    /// Brings the watch into line with what the phone asked for: takes
    /// off what it wants off, and starts the download of each book it
    /// wants on, each allowed only if it fits under the limit with what
    /// is already here or on its way. A book that cannot be taken is
    /// noted with the reason, against the asking it was, and that asking
    /// is not tried again until room is made or the limit is raised.
    /// Safe to call often and while it is running: the newest requests
    /// are carried out when the run under way is done.
    public func carryOut(_ requests: WatchRequests) async {
        waiting = requests
        guard !isCarryingOut else { return }
        isCarryingOut = true
        defer { isCarryingOut = false }
        while let next = waiting {
            waiting = nil
            await carryOutOnce(next)
        }
    }

    private func carryOutOnce(_ requests: WatchRequests) async {
        let wanted = Dictionary(requests.wanted.map { ($0.id, $0.asked) }, uniquingKeysWith: { _, later in later })
        // Asked anew for a book whose download failed here: the phone's
        // Retry.
        let retried = requests.wanted.filter { downloads.record(for: $0.id)?.status == .failed && wantedByPhone[$0.id] != $0.asked }
        // Remembered for as long as the book is here, not only while
        // these requests ask for it: the phone may be on another account
        // for now, and a book taken off here meanwhile must still be
        // known as one the first account asked for when it returns.
        var known = wantedByPhone.filter { downloads.record(for: $0.key) != nil }
        known.merge(wanted) { _, current in current }
        if known != wantedByPhone {
            wantedByPhone = known
            defaults.set(known, forKey: Self.wantedKey)
        }
        // A policy set on the phone that this watch has not taken yet
        // becomes its own. One it has taken is not taken again: a choice
        // made here since then stands.
        if let policy = requests.policy, let setAt = requests.policySetAt, setAt != defaults.integer(forKey: Self.policySetAtKey) {
            defaults.set(setAt, forKey: Self.policySetAtKey)
            storagePolicy = policy
        }
        // An answer is about one asking: once the phone asks no more, or
        // asks anew, it is forgotten.
        let stillRefused = refused.filter { wanted[$0.key] == $0.value.asked }
        if stillRefused.count != refused.count { refused = stillRefused }
        for id in requests.unwanted where downloads.record(for: id) != nil {
            log.record("Removed, asked by the phone: \(downloads.record(for: id)?.title ?? id)")
            removeDownload(bookID: id, askedByPhone: true)
        }
        // Without a sign-in nothing can be fetched; the requests are not
        // counted as carried out, and are when there is one.
        guard case .signedIn = auth.state else { return }
        for book in retried { await download(bookID: book.id) }
        for book in requests.wanted
        where downloads.record(for: book.id) == nil && refused[book.id]?.asked != book.asked && dropped[book.id] != book.asked {
            log.record("Asked for by the phone: \(book.title)")
            await download(bookID: book.id)
            if downloads.record(for: book.id) == nil {
                refused[book.id] = .init(asked: book.asked, reason: lastError ?? "Couldn't be downloaded")
            }
        }
        if carriedOutRevision != requests.revision { carriedOutRevision = requests.revision }
    }

    /// Lets refused books be tried again: room was made or the limit
    /// changed.
    private func forgetRefusals() {
        if !refused.isEmpty { refused = [:] }
    }

    private func noteDropped(_ id: String, asked: Int) {
        var next = dropped
        next[id] = asked
        // Not without end: the oldest answers the phone has long had.
        if next.count > 200 { next = next.filter { wantedByPhone[$0.key] != nil || $0.key == id } }
        dropped = next
        defaults.set(next, forKey: Self.droppedKey)
    }

    /// Takes finished books off the watch when the policy says to. A book
    /// loaded in the watch's player stays unless it has just played to
    /// its end (`includingLoaded`).
    ///
    /// Only a book that became finished while it was on the watch. One
    /// that was already finished when it was put here (sent from the
    /// phone to hear again, say) was put here on purpose and stays: the
    /// watch must have seen it here and unfinished before a finish
    /// counts. A book played to its end on the watch itself always does.
    public func removeFinished(_ finished: Set<String>, includingLoaded: Bool = false) {
        let records = downloads.records.values
        let previous = defaults.stringArray(forKey: Self.seenUnfinishedKey) ?? []
        var seen = Set(previous).intersection(records.map(\.id))
        if includingLoaded { seen.formUnion(finished) }
        let downloaded = records.filter { $0.status == .completed && seen.contains($0.id) }.map(\.id)
        // Noted after choosing: a book seen unfinished at this check can
        // be removed at a later one, once it has been finished.
        seen.formUnion(records.map(\.id).filter { !finished.contains($0) })
        let updated = Array(seen).sorted()
        if updated != previous {
            defaults.set(updated, forKey: Self.seenUnfinishedKey)
        }
        let loaded = includingLoaded ? nil : player.loadedItem?.id
        for id in storagePolicy.booksToRemove(finished: finished, downloaded: downloaded, loaded: loaded) {
            log.record("Removed, finished: \(downloads.record(for: id)?.title ?? id)")
            removeDownload(bookID: id)
        }
    }

    // MARK: Downloads

    public enum BookState: Equatable, Sendable {
        case notDownloaded
        /// 0 to 1.
        case downloading(progress: Double)
        case paused
        case failed(String)
        case downloaded
    }

    public func state(of bookID: String) -> BookState {
        guard let record = downloads.record(for: bookID) else { return .notDownloaded }
        switch record.status {
        case .completed: return .downloaded
        case .paused: return .paused
        case .failed: return .failed(record.lastError ?? "The download failed")
        default:
            let total = record.totalBytes ?? 0
            return .downloading(progress: total > 0 ? min(Double(record.downloadedBytes) / Double(total), 1) : 0)
        }
    }

    /// Downloads a shelf book to this watch, over Wi-Fi only. Needs the
    /// watch's own sign-in; the phone is not involved.
    public func download(bookID: String) async {
        lastError = nil
        if let record = downloads.record(for: bookID), record.isResumable {
            log.record("Download resumed: \(record.title)")
            transfers[bookID] = (Date(), 0)
            downloadManager.resume(id: bookID)
            return
        }
        guard downloads.record(for: bookID) == nil else { return }
        do {
            // The expanded form: the plain one leaves out the book's length
            // and size, and a book with no length never reports progress.
            let item = try await LibraryService(client: auth.client).item(id: bookID, expanded: true)
            let size = item.size ?? item.media.size ?? 0
            if size > 0, downloads.isLowStorage(forBytes: size) {
                lastError = "Not enough space on this watch"
                log.record("Download refused, low storage: \(item.title) needs \(WatchStorageReport.size(size))")
                return
            }
            // Room is set aside here, with no wait between the check and
            // the note of it, so two downloads started together cannot
            // each see room that only one of them can have.
            let aside = reserved.filter { downloads.record(for: $0.key) == nil }.values.reduce(0, +)
            if storagePolicy.refuses(adding: size, used: storageReport.usedBytes + aside) {
                lastError = "Over the watch's limit of \(WatchStorageReport.limitName(storagePolicy.limitBytes)). Remove a book from the watch or raise its limit."
                log.record("Download refused, over the limit: \(item.title) needs \(WatchStorageReport.size(size)), \(storageReport.summary) used")
                return
            }
            reserved[bookID] = size
            defer { reserved[bookID] = nil }
            log.record("Download started: \(item.title), \(size > 0 ? WatchStorageReport.size(size) : "size unknown")")
            transfers[bookID] = (Date(), 0)
            try await downloadManager.startDownload(item: item, auth: auth, allowsCellular: false)
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log.record("Download could not start: \(lastError ?? "")")
        }
    }

    /// - Parameter askedByPhone: false when the watch itself decided
    ///   (the listener removed it here, or it was finished): if the phone
    ///   had asked for the book, it is then not fetched again.
    public func removeDownload(bookID: String, askedByPhone: Bool = false) {
        if player.loadedItem?.id == bookID {
            player.pause()
            player.teardown()
        }
        downloadManager.remove(id: bookID)
        transfers[bookID] = nil
        if !askedByPhone, let asked = wantedByPhone[bookID] { noteDropped(bookID, asked: asked) }
        // Room has been made: a book refused for want of it may fit now.
        forgetRefusals()
    }

    /// Call when the download store changes: writes transfer milestones
    /// to the log (each quarter, the finish with its average speed, a
    /// failure with its reason).
    public func downloadsChanged() {
        for (id, transfer) in transfers {
            guard let record = downloads.record(for: id) else { transfers[id] = nil; continue }
            let elapsed = max(Date().timeIntervalSince(transfer.started), 0.001)
            switch record.status {
            case .completed:
                let bytes = record.downloadedBytes
                log.record("Download finished: \(record.title), \(WatchStorageReport.size(bytes)) in \(Int(elapsed)) s, \(WatchStorageReport.size(Int64(Double(bytes) / elapsed)))/s")
                transfers[id] = nil
            case .failed:
                log.record("Download failed: \(record.title): \(record.lastError ?? "no reason given")")
                transfers[id] = nil
            default:
                guard let total = record.totalBytes, total > 0 else { continue }
                let quarter = Int(Double(record.downloadedBytes) / Double(total) * 4)
                if quarter > transfer.loggedQuarter, quarter < 4 {
                    transfers[id]?.loggedQuarter = quarter
                    log.record("Download \(quarter * 25)%: \(record.title), \(Int(elapsed)) s in")
                }
            }
        }
    }

    // MARK: Playback

    /// Plays a downloaded book on this watch. Returns false, with
    /// `lastError` set, when it cannot: the book is not here, or the
    /// listener cancelled when asked where to play.
    ///
    /// - Parameter speed: The phone's speed for the book, used until
    ///   one is chosen for it on the watch.
    @discardableResult
    public func play(bookID: String, speed: Double? = nil) async -> Bool {
        lastError = nil
        guard downloads.isComplete(bookID), let item = downloads.cachedItem(for: bookID) else {
            lastError = "This book isn't on the watch"
            return false
        }
        guard await AudioSession.activate() else {
            lastError = "No headphones connected"
            log.record("Playback not started: the audio session did not activate")
            return false
        }
        if player.loadedItem?.id != bookID {
            player.defaultSpeed = Float(speed ?? 1)
            await player.load(item: item)
        }
        player.play()
        log.record("Playing \(item.title) at \(TimeFormat.clock(player.currentTime)) through \(Self.route())")
        return true
    }

    public func pause() {
        guard player.isPlaying else { return }
        player.pause()
        log.record("Paused at \(TimeFormat.clock(player.currentTime))")
    }

    /// Sends listening recorded on the watch to the server, when it can
    /// be reached. Safe to call often.
    public func syncListening() async {
        guard auth.hasStoredSession else { return }
        await player.syncPendingProgress()
    }

    // MARK: Audio route

    private func observeAudioRoute() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { @Sendable [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            Task { @MainActor in
                guard let self, self.player.loadedItem != nil else { return }
                self.log.record("Audio route changed (\(Self.describe(reason))): now \(Self.route()); \(self.player.isPlaying ? "playing" : "not playing")")
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { @Sendable [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            Task { @MainActor in
                guard let self, self.player.loadedItem != nil else { return }
                self.log.record("Audio interruption \(began ? "began" : "ended")")
            }
        })
    }

    private static func route() -> String {
        let names = AudioSession.outputNames
        return names.isEmpty ? "no output" : names.joined(separator: ", ")
    }

    private static func describe(_ reason: AVAudioSession.RouteChangeReason?) -> String {
        switch reason {
        case .newDeviceAvailable: "new device"
        case .oldDeviceUnavailable: "device gone"
        case .categoryChange: "category change"
        case .override: "override"
        case .wakeFromSleep: "wake from sleep"
        case .noSuitableRouteForCategory: "no suitable route"
        case .routeConfigurationChange: "configuration change"
        default: "unknown"
        }
    }
}
