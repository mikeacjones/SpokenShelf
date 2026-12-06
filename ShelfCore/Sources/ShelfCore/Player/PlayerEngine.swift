import Foundation
import AVFoundation
import Observation

@Observable
@MainActor
public final class PlayerEngine {
    public enum State: Equatable {
        case idle
        case loading
        case ready
        case playing
        case paused
        case failed(String)
    }

    // MARK: - Observable state
    //
    // Observation tracks each property separately, so a view that reads
    // `loadedItem` is not invalidated by the twice-a-second `currentTime`.
    // Keep `currentTime` reads in leaf views.

    public private(set) var state: State = .idle
    public private(set) var loadedItem: LibraryItem?
    public private(set) var session: PlaybackSession?
    public private(set) var chapters: [BookChapter] = []
    public private(set) var duration: Double = 0
    public private(set) var currentTime: Double = 0
    public private(set) var rate: Float = 1.0
    public private(set) var coverURL: URL?
    public private(set) var lastError: String?
    /// True while the audio comes from the server rather than a download.
    public private(set) var isStreaming = false
    public private(set) var voiceBoost = false

    public var isPlaying: Bool { state == .playing }
    public var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    public var currentChapter: BookChapter? {
        Self.chapter(at: currentTime, in: chapters)
    }

    public var currentChapterIndex: Int? {
        guard let current = currentChapter else { return nil }
        return chapters.firstIndex(of: current)
    }

    /// Book time left: seconds of audio from here to the end.
    public var bookTimeLeft: Double { max(duration - currentTime, 0) }

    /// Time left in the book at the current speed.
    public var timeLeftInBook: Double { max(duration - currentTime, 0) / Double(max(rate, 0.1)) }

    public nonisolated static func chapter(at time: Double, in chapters: [BookChapter]) -> BookChapter? {
        chapters.chapter(at: time)
    }

    // MARK: - Dependencies

    private let service: @MainActor () -> LibraryService
    private let tokenProvider: @MainActor () -> String?
    private let deviceID: String
    public var downloadStore: DownloadStore?
    public var progressStore = PlaybackProgressStore()
    @ObservationIgnored public var journal: ProgressJournal?
    @ObservationIgnored public var history: PositionHistory?
    @ObservationIgnored public var speeds: SpeedStore?
    @ObservationIgnored public var sleepTimer: SleepTimer? {
        didSet { sleepTimer?.host = self }
    }
    /// Extra request headers for streams (the server's custom headers).
    @ObservationIgnored public var extraHeaders: @MainActor () -> [String: String] = { [:] }
    /// Maps a stream URL to a local file, for the demo library.
    @ObservationIgnored public var localURLResolver: (@Sendable (URL) -> URL?)?
    /// Chapters from the library cache, for a downloaded book whose record
    /// predates chapter caching.
    @ObservationIgnored public var cachedChapters: (@MainActor (String) -> [BookChapter]?)?
    /// Where a book never played here last stood as this device heard
    /// (the library on the phone, the shelf on the watch), so that with
    /// the server out of reach it does not start, and then sync, at 0:00.
    /// Nil when this device knows nothing of where the book stands.
    @ObservationIgnored public var knownPlace: (@MainActor (String) -> Double?)?
    @ObservationIgnored public var pauseMarker = PauseMarker()
    /// When the listener (or the sleep timer they set) last paused. Nil
    /// after a pause the system made: an interruption, or headphones or a
    /// car going away.
    public private(set) var pausedByListenerAt: Date?
    /// The sound `playSleepChime` plays; the app supplies it from its
    /// bundle. Nil (as on the watch) means no chime.
    @ObservationIgnored public var sleepChimeURL: URL?
    @ObservationIgnored private var sleepChime: AVAudioPlayer?
    @ObservationIgnored public var smartRewindEnabled = true
    @ObservationIgnored public var defaultSpeed: Float = 1.0
    @ObservationIgnored public var rememberSpeedPerBook = true

    /// Seconds the skip buttons move by. Back and forward are separate.
    public var skipBackInterval: Double = 15
    public var skipForwardInterval: Double = 30

    /// Called after a book has been loaded for streaming (not from a
    /// download). The app uses it for auto-download.
    @ObservationIgnored public var onStreamingLoad: ((LibraryItem) -> Void)?
    /// Called when the last file of a book plays to its end.
    @ObservationIgnored public var onBookFinished: ((LibraryItem) -> Void)?
    /// Called whenever a position is saved locally.
    @ObservationIgnored public var onPositionSaved: ((String) -> Void)?
    /// The loaded book was asked to play, by its id.
    @ObservationIgnored public var onPlay: ((String) -> Void)?
    /// Called on each time tick while playing (about twice a second).
    @ObservationIgnored public var onTick: (() -> Void)?
    @ObservationIgnored public private(set) var nowPlaying: NowPlayingPublishing?

    // MARK: - AVFoundation

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failureObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObserver: NSKeyValueObservation?

    /// One audio file positioned on the book's timeline. `currentTime`,
    /// `duration`, chapters and seeking are all in book time; the player
    /// itself only ever holds one file.
    private struct Track {
        let url: URL
        let headers: [String: String]
        let startOffset: Double
        let duration: Double
        let isLocal: Bool
    }

    @ObservationIgnored private var tracks: [Track] = []
    @ObservationIgnored private var trackIndex = 0
    /// True between swapping the player's file and the seek into it
    /// landing, so time-observer ticks from the old position are ignored.
    @ObservationIgnored private var isSwitchingTrack = false
    /// Counts file swaps, so a seek completion from an earlier swap can't
    /// clear the flag for a later one.
    @ObservationIgnored private var switchGeneration = 0
    @ObservationIgnored private var fadeVolume: Float = 1

    /// Whether `session` is still open on the server and should receive
    /// sync and close calls.
    @ObservationIgnored private var sessionIsOpen = false
    /// Not private, so that a test can make a session old.
    @ObservationIgnored var sessionOpenedAt: Date?
    /// Playback time accumulated since the last journal entry.
    @ObservationIgnored private var listenedSinceEntry: Double = 0
    @ObservationIgnored private var lastTick: Date?
    @ObservationIgnored private var lastRecoveryAttempt: Date?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var saveLoopTask: Task<Void, Never>?
    @ObservationIgnored private var saveCount = 0
    /// The one sync allowed in flight, and whether another was asked for
    /// while it ran. See `requestSync`.
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var syncRequested = false
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    /// A book restored at launch whose session opens on first play.
    @ObservationIgnored private var needsLoadOnPlay = false
    @ObservationIgnored private var sessionTask: Task<Void, Never>?
    /// The last pause was caused by a seek or chapter change: no smart
    /// rewind on the next resume.
    @ObservationIgnored private var suppressNextRewind = false
    /// A book loaded from its files, or taken up again, plays before the
    /// server has said where it stands. Until it has, or cannot be
    /// reached, or the listener chooses a place, the place is a guess and
    /// is not saved: saved, it would be newer than the server's and sent
    /// over it.
    private struct Unsettled {
        /// Only the task that began a hold ends it: one begun before a
        /// place was chosen read the server before that place was sent.
        let id = UUID()
        let loadedAt: Double
        /// Loaded at no place the server ever gave (no record here, no
        /// known place): held even when the server cannot be reached,
        /// and asked again at each save, as a place counted from it is
        /// worth nothing beside the server's.
        var guessed = false
        var openFailed = false
        /// Skips and chapter steps, made again from where the server
        /// says the book stands.
        var moves: [(Double) -> Double?] = []
        var saveAsked = false
        /// The end was reached playing, finished once the hold settles.
        var endedPlaying = false
    }
    @ObservationIgnored private var unsettled: Unsettled?

    public init(
        service: @escaping @MainActor () -> LibraryService,
        tokenProvider: @escaping @MainActor () -> String?,
        deviceID: String,
        lifecycle: AppLifecycle? = nil
    ) {
        self.service = service
        self.tokenProvider = tokenProvider
        self.deviceID = deviceID
        observeSystemEvents(lifecycle: lifecycle)
    }

    public func attach(nowPlaying: NowPlayingPublishing) {
        self.nowPlaying = nowPlaying
        nowPlaying.bind(to: self)
    }

    // MARK: - System events

    private func observeSystemEvents(lifecycle: AppLifecycle?) {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { @Sendable [weak self] note in
            // Read the payload here: `Notification` can't cross to the main actor.
            let info = note.userInfo
            let type = (info?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = AVAudioSession.InterruptionOptions(rawValue: info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            Task { @MainActor in self?.handleInterruption(type: type, options: options) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { @Sendable [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            Task { @MainActor in self?.handleRouteChange(reason) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { @Sendable [weak self] _ in
            Task { @MainActor in self?.rebuildAfterMediaServicesReset() }
        })
        guard let lifecycle else { return }
        observers.append(center.addObserver(forName: lifecycle.didBecomeActive, object: nil, queue: .main) { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, self.loadedItem != nil else { return }
                if self.isPlaying { AudioSession.configureForPlayback() }
                self.sleepTimer?.tick()
                self.nowPlaying?.refreshMetadata()
            }
        })
        observers.append(center.addObserver(forName: lifecycle.didEnterBackground, object: nil, queue: .main) { @Sendable [weak self] _ in
            Task { @MainActor in self?.saveNow() }
        })
        if let willTerminate = lifecycle.willTerminate {
            observers.append(center.addObserver(forName: willTerminate, object: nil, queue: .main) { @Sendable [weak self] _ in
                // Delivered on the main thread; save synchronously, before the
                // process goes.
                MainActor.assumeIsolated { self?.saveNow() }
            })
        }
    }

    private func handleInterruption(type: AVAudioSession.InterruptionType?, options: AVAudioSession.InterruptionOptions) {
        guard let type else { return }
        switch type {
        case .began:
            // The system paused us. Reflect that so the UI isn't showing
            // Pause while nothing plays, and remember when, for smart
            // rewind.
            if state == .playing {
                state = .paused
                // A call or an alarm paused it, not the listener.
                pausedByListenerAt = nil
                stopSaveLoop()
                markPaused()
                saveLocal()
                nowPlaying?.refreshElapsed()
            }
        case .ended:
            if options.contains(.shouldResume), loadedItem != nil {
                AudioSession.configureForPlayback()
                play()
            }
        @unknown default:
            break
        }
    }

    /// Headphones unplugged or a Bluetooth device gone: pause, and save the
    /// position at that moment.
    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason?) {
        guard reason == .oldDeviceUnavailable, isPlaying else {
            if reason != nil, loadedItem != nil { saveLocal() }
            return
        }
        pause()
        // The device going away paused it, not the listener.
        pausedByListenerAt = nil
    }

    /// The media server restarted: every AVPlayer is dead. Rebuild at the
    /// current position and carry on in the same state.
    private func rebuildAfterMediaServicesReset() {
        guard loadedItem != nil, !tracks.isEmpty else { return }
        let wasPlaying = isPlaying
        let position = currentTime
        AudioSession.configureForPlayback()
        configurePlayer(tracks: tracks, startTime: position)
        if wasPlaying { play() } else { state = .paused }
        nowPlaying?.refreshMetadata()
    }

    // MARK: - Loading

    /// Loads a book. A downloaded book starts from its files at once and
    /// opens the server session in the background; a streamed one waits
    /// for the session.
    public func load(item: LibraryItem) async {
        // A position the sleep timer remembered belongs to the last book.
        sleepTimer?.playerDidSeek()
        if loadedItem?.id == item.id, !needsLoadOnPlay {
            switch state {
            case .idle, .failed: break
            default: return
            }
        }
        needsLoadOnPlay = false
        let heardAt = currentTime
        closeSession()
        // Opened again, the same book stays held, and its new session
        // settles the hold as the check would have. Another book's
        // hold, and what was heard under it, are not this one's.
        if loadedItem?.id != item.id {
            unsettled = nil
            listenedSinceEntry = 0
        }
        sessionTask?.cancel()
        state = .loading
        loadedItem = item
        loadedIsMarkedPlayed = progressStore.record(for: item.id)?.isFinished == true
        lastError = nil
        session = nil
        duration = Self.sane(item.duration) ?? 0
        currentTime = Self.sane(localPosition(for: item.id) ?? 0) ?? 0
        coverURL = service().coverURL(itemId: item.id)
        applyStoredSpeed(for: item.id)
        voiceBoost = speeds?.voiceBoost(for: item.id) ?? false
        AudioSession.configureForPlayback()
        nowPlaying?.refreshMetadata()

        if let local = downloadStore?.localTracks(for: item.id) {
            chapters = downloadStore?.chapters(for: item.id).nonEmpty ?? cachedChapters?(item.id) ?? []
            isStreaming = false
            unsettled = Unsettled(loadedAt: currentTime, guessed: progressStore.record(for: item.id) == nil && knownPlace?(item.id) == nil)
            configurePlayer(tracks: Self.tracks(from: local), startTime: currentTime)
            state = .ready
            nowPlaying?.refreshMetadata()
            sessionTask = Task { [weak self] in await self?.openSessionInBackground(for: item) }
            return
        }

        chapters = []
        do {
            await syncPendingProgress()
            let svc = service()
            async let chaptersCall = svc.chapters(itemId: item.id)
            async let sessionCall = svc.startPlaybackSession(itemId: item.id, deviceId: deviceID)
            let (chs, sess) = try await (chaptersCall, sessionCall)
            guard loadedItem?.id == item.id else { return }
            adopt(session: sess)
            chapters = chs.isEmpty ? (sess.chapters ?? []) : chs
            duration = Self.sane(sess.duration).flatMap { $0 > 0 ? $0 : nil } ?? Self.sane(item.duration) ?? 0
            let local = progressStore.record(for: item.id)
            let server = sess.copy.flatMap { serverStands($0, readAfterSending: true) ? $0.currentTime : nil }
            if unsettled != nil {
                currentTime = min(heardAt, duration)
            } else {
                if let local, let server { history?.record(itemID: item.id, from: local.currentTime, to: server, cause: .sync) }
                currentTime = min(Self.sane(server ?? local?.currentTime ?? 0) ?? 0, duration)
            }

            let streaming = try configurePlayer(session: sess, service: svc, startTime: currentTime)
            isStreaming = streaming
            state = .ready
            nowPlaying?.refreshMetadata()
            if streaming { onStreamingLoad?(item) }
            await settle(unsettled?.id, at: sess.copy)
        } catch {
            guard loadedItem?.id == item.id else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            state = .failed(message)
            lastError = message
        }
    }

    /// Restores the last book at launch, paused and ready, without a
    /// network call. A downloaded book gets its player now; either opens
    /// its session on the first play, where the server says where the
    /// book stands now.
    public func restore(item: LibraryItem, chapters cachedChapters: [BookChapter]) {
        guard loadedItem == nil else { return }
        loadedItem = item
        loadedIsMarkedPlayed = progressStore.record(for: item.id)?.isFinished == true
        duration = Self.sane(item.duration) ?? 0
        currentTime = Self.sane(localPosition(for: item.id) ?? 0) ?? 0
        coverURL = service().coverURL(itemId: item.id)
        applyStoredSpeed(for: item.id)
        voiceBoost = speeds?.voiceBoost(for: item.id) ?? false
        if let local = downloadStore?.localTracks(for: item.id) {
            chapters = downloadStore?.chapters(for: item.id).nonEmpty ?? cachedChapters
            isStreaming = false
            configurePlayer(tracks: Self.tracks(from: local), startTime: currentTime)
        } else {
            chapters = cachedChapters
            isStreaming = true
        }
        needsLoadOnPlay = true
        state = .paused
        nowPlaying?.refreshMetadata()
    }

    private func adopt(session sess: PlaybackSession) {
        session = sess
        sessionIsOpen = true
        sessionOpenedAt = Date()
    }

    /// For a book playing from its files: open the server session so
    /// listening time reaches the server, and take the server's position
    /// if another device moved it on (offering the local one back).
    private func openSessionInBackground(for item: LibraryItem) async {
        let hold = unsettled?.id
        await syncPendingProgress()
        let sess: PlaybackSession?
        // A server that says no (the book gone, or not this listener's)
        // has no place for it to protect; one that cannot answer may.
        var refused = false
        do {
            sess = try await service().startPlaybackSession(itemId: item.id, deviceId: deviceID)
        } catch {
            sess = nil
            refused = (error as? APIError)?.isRejection == true
        }
        guard loadedItem?.id == item.id, !Task.isCancelled else { return }
        if let sess {
            adopt(session: sess)
            if chapters.isEmpty, let chs = sess.chapters, !chs.isEmpty { chapters = chs }
            await settle(hold, at: sess.copy)
        } else if let wait = unsettled, wait.id == hold, wait.guessed, !refused {
            unsettled?.openFailed = true
        } else {
            await settle(hold, at: nil)
        }
    }

    /// A book taken up again: another device may have moved it on since.
    private func checkPlace(of item: LibraryItem, hold: UUID) async {
        await syncPendingProgress()
        let copy = try? await service().me().progressByItem[item.id]
        guard loadedItem?.id == item.id, !Task.isCancelled else { return }
        // A finished copy is not followed: the listener is playing it again.
        await settle(hold, at: copy?.isFinished == true ? nil : copy)
    }

    /// Ends the hold where the server says the book stands. Taken even
    /// while playing; compared with the place the hold began at, so that
    /// what played meanwhile is not taken back when that place was right.
    private func settle(_ hold: UUID?, at server: MediaProgress?) async {
        guard let wait = unsettled, wait.id == hold else { return }
        unsettled = nil
        if let server, let place = settledPlace(server, under: wait) {
            seek(to: place, cause: progressStore.record(for: server.libraryItemId) == nil ? .reload : .sync)
        }
        // At the end, stopped there under the hold: finished now, as the
        // end of a book is. Not a book opened at the end it finished at.
        if currentTime >= duration, !isPlaying, !loadedIsMarkedPlayed { return await handleTrackEnded(playing: wait.endedPlaying) }
        if wait.saveAsked { requestSync() }
    }

    /// Where a held book stands once the server has said: nil where the
    /// server's place is no news (it is not the one the hold began at,
    /// nor this device's own word), and the player's place stands; else
    /// the server's, with each move made under the hold made again from
    /// where the one before left it, within the book. `settle` and the
    /// close of a held session both ask here.
    private func settledPlace(_ server: MediaProgress, under wait: Unsettled) -> Double? {
        guard serverStands(server, readAfterSending: true), abs(server.currentTime - wait.loadedAt) > 1 else { return nil }
        return wait.moves.reduce(server.currentTime) { inBook($1($0) ?? $0) }
    }

    private func serverStands(_ server: MediaProgress, readAfterSending: Bool = false) -> Bool {
        ProgressVerdict(ours: progressStore.record(for: server.libraryItemId), theirs: server,
                        isLateWord: progressStore.isLateWord(server), readAfterSending: readAfterSending) == .theirs
    }

    private func localPosition(for itemID: String) -> Double? {
        progressStore.record(for: itemID)?.currentTime ?? knownPlace?(itemID)
    }

    /// Builds the track list for a session and starts the player on it.
    /// Returns true when the audio will be streamed rather than read from a
    /// download.
    @discardableResult
    private func configurePlayer(session: PlaybackSession, service: LibraryService, startTime: Double?) throws -> Bool {
        guard !session.audioTracks.isEmpty else {
            throw PlayerError.noAudioTracks
        }

        if let itemID = loadedItem?.id, let local = downloadStore?.localTracks(for: itemID) {
            configurePlayer(tracks: Self.tracks(from: local), startTime: startTime)
            return false
        }

        var built: [Track] = []
        var offset = 0.0
        let extra = extraHeaders()
        for track in session.audioTracks.sorted(by: { $0.index < $1.index }) {
            var url: URL
            var headers = extra
            if let publicURL = service.publicTrackURL(for: track, in: session) {
                // Tied to the open session, so it keeps working after the
                // access token expires mid-book.
                url = publicURL
            } else if let authed = service.contentURL(for: track) {
                url = authed
                if let token = tokenProvider(), !token.isEmpty {
                    headers["Authorization"] = "Bearer \(token)"
                }
            } else {
                throw PlayerError.invalidTrackURL
            }
            var isLocal = false
            if let resolved = localURLResolver?(url) {
                url = resolved
                headers = [:]
                isLocal = true
            }
            // Offsets and durations are server data: keep only values that
            // can sit on a timeline.
            let length = Self.sane(track.duration) ?? 0
            let start = track.startOffset.flatMap(Self.sane) ?? offset
            built.append(Track(url: url, headers: headers, startOffset: start, duration: length, isLocal: isLocal))
            offset = start + length
        }
        configurePlayer(tracks: built.sorted { $0.startOffset < $1.startOffset }, startTime: startTime)
        // Server audio, even when the demo serves it from the bundle: it
        // isn't a download, so auto-download and the switch to downloaded
        // files apply.
        return true
    }

    private static func tracks(from local: [LocalTrack]) -> [Track] {
        local
            .map { Track(url: $0.url, headers: [:], startOffset: sane($0.startOffset) ?? 0, duration: sane($0.duration) ?? 0, isLocal: true) }
            .sorted { $0.startOffset < $1.startOffset }
    }

    /// A time that is finite, non-negative and small enough for `CMTime`
    /// (about 485 million years at timescale 600), or nil.
    private static func sane(_ seconds: Double) -> Double? {
        seconds.isFinite && seconds >= 0 && seconds < 1e12 ? seconds : nil
    }

    private func configurePlayer(tracks newTracks: [Track], startTime: Double?) {
        cleanUpPlayer()
        tracks = newTracks
        let newPlayer = AVPlayer()
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        newPlayer.volume = fadeVolume
        player = newPlayer
        observeTime(on: newPlayer)
        loadTrack(containing: startTime ?? 0, autoplay: false)
    }

    /// Index of the file that holds book-time `time`.
    private func trackIndex(containing time: Double) -> Int {
        tracks.lastIndex(where: { time >= $0.startOffset }) ?? 0
    }

    /// Puts the file holding book-time `time` into the player and seeks to
    /// the matching position inside it.
    private func loadTrack(containing time: Double, autoplay: Bool) {
        guard let player, !tracks.isEmpty else { return }
        let time = Self.sane(time) ?? 0
        let index = trackIndex(containing: time)
        let track = tracks[index]
        trackIndex = index

        let options: [String: Any]? = track.headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": track.headers]
        let playerItem = AVPlayerItem(asset: AVURLAsset(url: track.url, options: options))
        playerItem.audioTimePitchAlgorithm = .timeDomain
        observe(playerItem)
        isSwitchingTrack = true
        switchGeneration += 1
        let generation = switchGeneration
        player.replaceCurrentItem(with: playerItem)
        applyVoiceBoost(to: playerItem)

        let local = max(time - track.startOffset, 0)
        // As in `seek`: exact, and held at the target until played past.
        seekTarget = time
        if local > 0 {
            player.seek(to: CMTime(seconds: local, preferredTimescale: 1_000_000), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, self.switchGeneration == generation else { return }
                    self.isSwitchingTrack = false
                }
            }
        } else {
            isSwitchingTrack = false
        }
        if autoplay { player.rate = rate }
    }

    private func observeTime(on player: AVPlayer) {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { @Sendable [weak self] time in
            let seconds = time.seconds
            Task { @MainActor in
                self?.tick(itemTime: seconds)
            }
        }
    }

    /// Seeks the player has been asked for and has not finished. While
    /// there is one, the time observer can still report the position from
    /// before it, which would put `currentTime` back for a moment: the
    /// sleep timer then saw playback "cross" a chapter end that was only
    /// jumped over.
    /// The newest such seek and when it was asked for. A seek that never
    /// reports back stops holding ticks off after two seconds.
    @ObservationIgnored private var seekInFlight: (number: Int, at: Date)?
    @ObservationIgnored private var seekNumber = 0
    /// Where the last seek within a file was sent, in book time.
    @ObservationIgnored private var seekTarget: Double?
    private var isSeekInFlight: Bool {
        guard let seekInFlight else { return false }
        return Date().timeIntervalSince(seekInFlight.at) < 2
    }

    private func tick(itemTime: Double) {
        accumulateListeningTime()
        guard !isSwitchingTrack, !isSeekInFlight, itemTime.isFinite, tracks.indices.contains(trackIndex) else { return }
        let previousChapterIndex = currentChapterIndex
        var time = tracks[trackIndex].startOffset + itemTime
        // The player may settle a few thousandths short of where it was
        // sent. Until it has played past that point, it is at it.
        if let target = seekTarget {
            if time < target, target - time < 0.05 { time = target } else { seekTarget = nil }
        }
        currentTime = time
        if isPlaying, player?.timeControlStatus == .playing { PerfSignpost.endResume() }
        sleepTimer?.tick()
        onTick?()
        if previousChapterIndex != currentChapterIndex {
            nowPlaying?.refreshMetadata()
            elapsedPublished = nil
        } else {
            publishElapsedIfItHasDrifted()
        }
    }

    /// What Now Playing was last told from a tick, and when.
    @ObservationIgnored private var elapsedPublished: (at: Date, position: Double, rate: Float, state: State)?

    /// The lock screen counts on by itself from the place, the speed and
    /// the moment it was last given. Told again at every tick, twice a
    /// second for as long as a book plays with the screen off, it was
    /// given the same answer thousands of times an hour. It is told
    /// when where the player is has come apart from what it would have
    /// counted to (a stall, a jump), when the speed or the state has
    /// changed, and every quarter of a minute regardless.
    private func publishElapsedIfItHasDrifted() {
        let now = Date()
        if let last = elapsedPublished, last.rate == rate, last.state == state {
            let since = now.timeIntervalSince(last.at)
            let counted = last.position + (state == .playing ? since * Double(rate) : 0)
            if abs(counted - currentTime) < 1, since < 15 { return }
        }
        elapsedPublished = (now, currentTime, rate, state)
        nowPlaying?.refreshElapsed()
    }

    /// Adds the wall-clock time since the last tick to the listening total.
    /// Gaps longer than a couple of ticks (a stall, a suspended app) are
    /// not counted.
    private func accumulateListeningTime() {
        let now = Date()
        defer { lastTick = isPlaying ? now : nil }
        guard isPlaying, let lastTick else { return }
        let delta = now.timeIntervalSince(lastTick)
        if delta > 0, delta < 2 { listenedSinceEntry += delta }
    }

    private func observe(_ item: AVPlayerItem) {
        removeItemObservers()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { @Sendable [weak self] _ in
            Task { @MainActor in
                await self?.handleTrackEnded()
            }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { @Sendable [weak self] _ in
            Task { @MainActor in
                await self?.recoverFromPlaybackFailure()
            }
        }
        // A file the server refuses outright never starts, so it never
        // fails to play to its end: only its status says so. Standing
        // paused it is left as it is, and `play` opens it again.
        statusObserver = item.observe(\.status) { @Sendable [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.isPlaying, item.status == .failed, item === self.player?.currentItem else { return }
                await self.recoverFromPlaybackFailure()
            }
        }
    }

    private func handleTrackEnded(playing: Bool? = nil) async {
        let next = trackIndex + 1
        if tracks.indices.contains(next) {
            let boundary = tracks[next].startOffset
            if sleepTimer?.shouldStop(atBookTime: boundary) == true {
                // End-of-chapter timer at a file boundary: stop here rather
                // than starting the next file.
                currentTime = boundary
                loadTrack(containing: boundary, autoplay: false)
                sleepTimer?.fire()
                return
            }
            // More files in this book: carry straight on into the next one.
            currentTime = boundary
            loadTrack(containing: currentTime, autoplay: isPlaying)
            return
        }
        let wasPlaying = playing ?? isPlaying
        state = .paused
        currentTime = duration
        // A held place ran out: whether the book is finished is settled
        // once the server says where it stands (`settle`).
        guard unsettled == nil else {
            unsettled?.endedPlaying = wasPlaying
            return stopSaveLoop()
        }
        loadedIsMarkedPlayed = true
        stopSaveLoop()
        nowPlaying?.refreshElapsed()
        if sleepTimer?.mode == .endOfBook || sleepTimer?.shouldStop(atBookTime: duration) == true {
            sleepTimer?.fire()
        }
        await syncTask?.value
        await syncProgress(finished: true)
        if wasPlaying, let item = loadedItem { onBookFinished?(item) }
    }

    /// A stream died mid-file, typically because the URL stopped being
    /// valid (expired token on an older server, or the server restarted and
    /// forgot the session). Open a fresh session and resume where we were,
    /// at most once every 30 seconds so a dead server can't cause a loop.
    private func recoverFromPlaybackFailure() async {
        // One failure can be told twice, by the notification and by the
        // file's status: the second finds the book being opened again.
        guard let item = loadedItem, state != .loading else { return }
        let wasPlaying = isPlaying
        if let last = lastRecoveryAttempt, Date().timeIntervalSince(last) < 30 {
            stopSaveLoop()
            state = .failed("Playback stopped unexpectedly")
            lastError = "Playback stopped unexpectedly"
            return
        }
        lastRecoveryAttempt = Date()
        stopSaveLoop()
        // Saved as pending so `load` resumes here rather than at the
        // server's slightly older position; not while held, as a place
        // the server has yet to confirm. `load` ends the hold, and its
        // session says where the book stands.
        if unsettled == nil {
            progressStore.save(itemId: item.id, duration: duration, currentTime: currentTime, isFinished: false, pendingSync: true)
        }
        state = .idle
        await load(item: item)
        if wasPlaying, state == .ready { play(applyingSmartRewind: false) }
    }

    private func removeItemObservers() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil
        failureObserver = nil
        statusObserver = nil
    }

    private func cleanUpPlayer() {
        if let observer = timeObserver, let player {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil
        removeItemObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        tracks = []
        trackIndex = 0
        isSwitchingTrack = false
        lastTick = nil
    }

    /// A download of the loaded book finished: move playback onto the files
    /// at the current position. Not a jump, so no history entry.
    public func switchToDownloadedFilesIfAvailable() {
        guard isStreaming, let item = loadedItem, let local = downloadStore?.localTracks(for: item.id) else { return }
        let wasPlaying = isPlaying
        let position = currentTime
        configurePlayer(tracks: Self.tracks(from: local), startTime: position)
        isStreaming = false
        if wasPlaying {
            player?.rate = rate
            lastTick = Date()
        }
        if chapters.isEmpty { chapters = downloadStore?.chapters(for: item.id) ?? [] }
    }

    // MARK: - Transport

    public func play() {
        play(applyingSmartRewind: true)
    }

    public func play(applyingSmartRewind: Bool) {
        // Playing a book again is the listener's word that it is not
        // done with after all. Said at once: what is saved for the book
        // until now is "finished, at the end", and left to be sent it
        // would be taken for where the book stands. The server takes a
        // place that is not the end as the book being in progress again.
        if loadedIsMarkedPlayed {
            loadedIsMarkedPlayed = false
            saveLocal()
            requestSync()
        }
        if let id = loadedItem?.id { onPlay?(id) }
        pausedByListenerAt = nil
        if needsLoadOnPlay, let item = loadedItem {
            state = .loading
            Task {
                await load(item: item)
                if state == .ready { play(applyingSmartRewind: applyingSmartRewind) }
            }
            return
        }
        // A file that failed while it stood paused (refused by the server,
        // or a download that cannot be played), or a stream whose server
        // session has surely expired (the server closes idle sessions after
        // 36 hours), is reopened first: playing on, the failed file would
        // stand silent as "playing" and never be told failed again.
        if state != .playing, let item = loadedItem, player?.currentItem?.status == .failed
            || isStreaming && sessionOpenedAt.map({ Date().timeIntervalSince($0) > 12 * 3600 }) == true {
            needsLoadOnPlay = true
            // As of when it was saved: stamped now, this old place was
            // newer than another device's since. Not while held.
            if unsettled == nil {
                progressStore.save(itemId: item.id, duration: duration, currentTime: currentTime, isFinished: false, pendingSync: true,
                                   updatedAt: progressStore.record(for: item.id)?.updatedAt ?? PlaybackProgressStore.nowMillis())
            }
            return play(applyingSmartRewind: applyingSmartRewind)
        }
        guard let player, let item = loadedItem else { return }
        // After the sleep timer stopped playback it decides where to
        // resume; the rewind for a long pause is not added to its own.
        let placedBySleepTimer = sleepTimer?.playerWillResume() ?? false
        if applyingSmartRewind, !placedBySleepTimer { applySmartRewind(itemID: item.id) }
        pauseMarker.clear()
        suppressNextRewind = false
        AudioSession.configureForPlayback()
        player.rate = rate
        state = .playing
        lastTick = Date()
        startSaveLoop()
        if unsettled == nil {
            // Against the place saved, whose copy on the server is not
            // news. Against the place playing, that copy undid the rewind
            // for a long pause, and a play pressed while playing went back
            // to the last save.
            let hold = Unsettled(loadedAt: progressStore.record(for: item.id)?.currentTime ?? currentTime)
            unsettled = hold
            sessionTask = Task { [weak self] in await self?.checkPlace(of: item, hold: hold.id) }
        }
        nowPlaying?.refreshMetadata()
    }

    private func applySmartRewind(itemID: String) {
        guard smartRewindEnabled, !suppressNextRewind, let pausedAt = pauseMarker.pausedAt(itemID: itemID) else { return }
        let target = SmartRewind.resumePosition(from: currentTime, pausedFor: Date().timeIntervalSince(pausedAt), chapters: chapters)
        if target < currentTime { seek(to: target, cause: .smartRewind) }
    }

    public func pause() {
        player?.pause()
        if state == .playing {
            state = .paused
            pausedByListenerAt = Date()
        }
        markPaused()
        stopSaveLoop()
        requestSync()
        nowPlaying?.refreshElapsed()
    }

    private func markPaused() {
        if let item = loadedItem { pauseMarker.set(itemID: item.id, at: Date()) }
    }

    public func togglePlay() { isPlaying ? pause() : play() }

    /// Moves the position (`move(to:cause:)`). A place the listener
    /// chooses stands over the server's, so it settles the place.
    public func seek(to seconds: Double, cause: SeekCause = .scrub) {
        if cause.isRecordable { unsettled = nil }
        move(to: seconds, cause: cause)
    }

    /// Moves the position. Every move except natural playback comes through
    /// here with its cause, so jumps of more than a minute are recorded in
    /// the position history and can be undone.
    private func move(to seconds: Double, cause: SeekCause) {
        // NaN and infinities reach here from arithmetic on bad server data
        // or an odd lock-screen event; a CMTime built from one makes
        // AVPlayer throw.
        guard seconds.isFinite else { return }
        let from = currentTime
        let clamped = inBook(seconds)
        currentTime = clamped
        if let item = loadedItem {
            // An undo is recorded too, so the undo can itself be undone.
            history?.record(itemID: item.id, from: from, to: clamped, cause: cause)
        }
        if cause != .smartRewind && !isPlaying { suppressNextRewind = true }
        sleepTimer?.playerDidSeek()
        if !tracks.isEmpty, trackIndex(containing: clamped) != trackIndex {
            loadTrack(containing: clamped, autoplay: isPlaying)
        } else {
            let local = clamped - (tracks.indices.contains(trackIndex) ? tracks[trackIndex].startOffset : 0)
            if let player {
                seekNumber += 1
                let number = seekNumber
                seekInFlight = (number, Date())
                // Microseconds, not 1/600 s: at 600 a jump to a chapter
                // starting at 74.952 s landed at 74.9517 s, still inside
                // the chapter before, and playback then "crossed" into
                // the chapter it had been sent to.
                seekTarget = clamped
                player.seek(to: CMTime(seconds: max(local, 0), preferredTimescale: 1_000_000), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.seekInFlight?.number == number else { return }
                        self.seekInFlight = nil
                    }
                }
            }
        }
        if cause != .smartRewind {
            saveLocal()
            requestSync()
        }
        nowPlaying?.refreshElapsed()
    }

    /// Takes the position back to where a history entry left from.
    public func undo(_ entry: PositionHistoryEntry) {
        guard loadedItem?.id == entry.itemID else { return }
        history?.dismissOffer()
        seek(to: entry.from, cause: .undo)
    }

    public func skipForward(seconds: Double? = nil, cause: SeekCause = .skip) {
        skip(by: seconds ?? skipForwardInterval, cause: cause)
    }

    public func skipBackward(seconds: Double? = nil, cause: SeekCause = .skip) {
        skip(by: -(seconds ?? skipBackInterval), cause: cause)
    }

    private func skip(by seconds: Double, cause: SeekCause) {
        step(cause: cause) { $0 + seconds }
    }

    /// A move counted from where the book stands. Made before the server
    /// has said where that is, it is made again from there once it has.
    private func step(cause: SeekCause, _ target: @escaping (Double) -> Double?) {
        guard let to = target(currentTime) else { return }
        unsettled?.moves.append(target)
        move(to: to, cause: cause)
    }

    private func inBook(_ time: Double) -> Double { min(max(time, 0), max(duration, 0)) }

    public func seekToChapter(_ chapter: BookChapter) { seek(to: chapter.start, cause: .chapter) }

    public func nextChapter(cause: SeekCause = .chapter) {
        step(cause: cause) { [chapters] time in
            chapters.firstIndex { $0.start > time }.map { chapters[$0].start }
        }
    }

    /// To the start of the current chapter, or the previous one when within
    /// three seconds of the start.
    public func previousChapter(cause: SeekCause = .chapter) {
        step(cause: cause) { [chapters] time in
            guard let chapter = chapters.chapter(at: time), let index = chapters.firstIndex(of: chapter) else { return nil }
            return time - chapter.start > 3 || index == 0 ? chapter.start : chapters[index - 1].start
        }
    }

    public static let rateOptions: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    public func cycleRate() {
        let ordered = Self.rateOptions
        let idx = ordered.firstIndex(where: { abs($0 - rate) < 0.001 }) ?? 1
        let next = ordered[(idx + 1) % ordered.count]
        setRate(next)
    }

    public func setRate(_ newRate: Float) {
        let clamped = Float(PlaybackSpeed.clamp(Double(newRate)))
        rate = clamped
        if isPlaying { player?.rate = clamped }
        if let item = loadedItem, rememberSpeedPerBook { speeds?.setSpeed(clamped, for: item.id) }
        nowPlaying?.refreshElapsed()
    }

    private func applyStoredSpeed(for itemID: String) {
        let stored = rememberSpeedPerBook ? speeds?.speed(for: itemID) : nil
        rate = stored ?? defaultSpeed
    }

    public func setVoiceBoost(_ enabled: Bool) {
        voiceBoost = enabled
        if let item = loadedItem { speeds?.setVoiceBoost(enabled, for: item.id) }
        if let current = player?.currentItem { applyVoiceBoost(to: current) }
    }

    private func applyVoiceBoost(to item: AVPlayerItem) {
        let enabled = voiceBoost
        let isHLS = tracks.indices.contains(trackIndex) && tracks[trackIndex].url.pathExtension.lowercased() == "m3u8"
        guard enabled, !isHLS else {
            item.audioMix = nil
            return
        }
        Task { [weak item] in
            guard let item else { return }
            let mix = await VoiceBoost.audioMix(for: item.asset)
            await MainActor.run {
                if self.voiceBoost { item.audioMix = mix }
            }
        }
    }

    // MARK: - Saving and sync

    /// While playing: save locally every 15 seconds and report to the
    /// server every 30.
    private func startSaveLoop() {
        saveLoopTask?.cancel()
        saveLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled else { return }
                self.saveLocal()
                self.saveCount += 1
                if self.saveCount % 2 == 0 { self.requestSync() }
            }
        }
    }

    private func stopSaveLoop() {
        saveLoopTask?.cancel()
        saveLoopTask = nil
    }

    /// Writes the position locally: the progress record (pending until the
    /// server acknowledges it) and a journal entry with the listening time
    /// since the previous one. Synchronous, so it is safe in
    /// `applicationWillTerminate`.
    public func saveNow() {
        accumulateListeningTime()
        saveLocal()
    }

    /// The listener marked the loaded book as played. It stops, and
    /// until it is played again every save of its place says finished:
    /// the player otherwise saves where it stands, as unfinished, on the
    /// pause and every few seconds while playing, and that newer record
    /// undid the mark a moment after it was made.
    public func loadedBookWasMarkedPlayed() {
        guard loadedItem != nil else { return }
        loadedIsMarkedPlayed = true
        if isPlaying { pause() }
    }

    /// And marked as unplayed: its saves say unfinished again.
    public func loadedBookWasMarkedUnplayed() {
        loadedIsMarkedPlayed = false
    }

    /// Also set by a book played to its end, and by a book loaded or
    /// restored whose record says finished: else its next save, of the
    /// same place, said unfinished and put it back on Home.
    @ObservationIgnored private var loadedIsMarkedPlayed = false

    @discardableResult
    private func saveLocal(finished: Bool = false) -> PlaybackProgressRecord? {
        guard let item = loadedItem, duration > 0 else { return nil }
        guard unsettled == nil else {
            unsettled?.saveAsked = true
            if unsettled?.openFailed == true {
                unsettled?.openFailed = false
                sessionTask = Task { [weak self] in await self?.openSessionInBackground(for: item) }
            }
            return nil
        }
        let finished = finished || loadedIsMarkedPlayed
        // Nothing heard and nothing moved since what is saved: saving it
        // again says nothing new, and used to cost a write of three
        // files, a newer stamp on an old place, and a request to the
        // server at the next sync, each time the app left the screen
        // with a book standing paused.
        if listenedSinceEntry == 0, let saved = progressStore.record(for: item.id), saved.isFinished == finished,
           abs(saved.currentTime - (finished ? duration : currentTime)) < 0.01, abs(saved.duration - duration) < 0.01 {
            return saved
        }
        let record = progressStore.save(
            itemId: item.id,
            duration: duration,
            currentTime: finished ? duration : currentTime,
            isFinished: finished,
            pendingSync: true
        )
        journal?.append(
            itemID: item.id, position: record.currentTime, duration: record.duration, listened: listenedSinceEntry,
            sessionID: sessionIsOpen ? session?.id : nil, sessionOpen: sessionIsOpen, isFinished: finished,
            wallTime: record.updatedAt
        )
        listenedSinceEntry = 0
        onPositionSaved?(item.id)
        return record
    }

    /// Asks for the current position to be reported, keeping at most one
    /// request in flight. Scrubbing calls `seek` many times a second; a
    /// request per call queues up dozens that reach the server out of
    /// order and keep landing after playback has stopped. Requests made
    /// while one is running collapse into a single follow-up that sends
    /// the latest position.
    private func requestSync() {
        syncRequested = true
        guard syncTask == nil else { return }
        syncTask = Task { [weak self] in
            while let self, self.syncRequested {
                self.syncRequested = false
                await self.syncProgress(finished: false)
            }
            self?.syncTask = nil
        }
    }

    /// Waits for the position sync and session close that are under way.
    /// The app never needs this; tests use it to know the server is quiet.
    public func waitForPendingServerCalls() async {
        await sessionTask?.value
        await syncTask?.value
        await closeTask?.value
    }

    /// Reports the position to the server. With an open playback session
    /// that is a session sync carrying the listening time of every journal
    /// entry it hasn't acknowledged yet; without one, a plain progress
    /// update, and the journal's offline stretches go up as local
    /// sessions. Entries are marked synced only after a 2xx.
    private func syncProgress(finished: Bool) async {
        guard let item = loadedItem, duration > 0, let record = saveLocal(finished: finished) else { return }
        // A place already sent, with nothing heard since: nothing to say.
        guard record.pendingSync || journal?.unsynced(itemID: item.id).isEmpty == false else { return }
        let svc = service()
        // Its upload's token check holds for the whole report.
        let upload = self.upload
        do {
            var sessionSynced = false
            if let session, sessionIsOpen, unansweredSessionID == session.id {
                // The last report got no answer. Before anything is
                // sent again the server is asked what it has; with no
                // word from it this throws, and nothing is sent.
                if try await Self.markAlreadyCounted(sessionID: session.id, itemID: item.id, journal: journal, service: svc) {
                    unansweredSessionID = nil
                } else if self.session?.id == session.id {
                    sessionIsOpen = false
                    unansweredSessionID = nil
                }
            }
            // A session sync sets the place too, stamped when the server
            // takes it: landing after a place chosen since, it is this
            // device's late word, not another device's move.
            progressStore.noteSent(itemId: item.id, place: record.currentTime)
            if let session, sessionIsOpen {
                let pending = journal?.unsynced(itemID: item.id).filter { $0.sessionID == session.id } ?? []
                let listened = pending.reduce(0) { $0 + $1.listened }
                do {
                    try await svc.syncSession(
                        sessionId: session.id,
                        body: SessionSyncBody(currentTime: record.currentTime, timeListened: listened, duration: record.duration)
                    )
                    journal?.markSynced(pending.map(\.seq))
                    sessionSynced = true
                } catch APIError.http(let status, _) where status == 404 {
                    // The server closed the session (stale, or restarted).
                    // Its entries go up as a local session instead.
                    sessionIsOpen = false
                } catch APIError.transport(let underlying) {
                    // No answer: the server may have counted the time or
                    // not. Sent again as it is, it would be counted twice.
                    if listened > 0 { unansweredSessionID = session.id }
                    throw APIError.transport(underlying: underlying)
                }
            }
            if !sessionSynced {
                await upload.sendListening()
            }
            // On a session sync the server decides "finished" from the
            // library's thresholds, so reaching the end is also sent
            // explicitly.
            guard upload.mayContinue() else { return }
            if !sessionSynced || finished {
                try await svc.updateProgress(itemId: item.id, update: record.update)
            }
            guard upload.mayContinue() else { return }
            if let now = progressStore.record(for: item.id), now.updatedAt != record.updatedAt {
                // A newer place was saved, and maybe sent, while this one
                // was on its way: this one may have landed after it and
                // taken the server back, so it goes again, to land last.
                progressStore.noteSent(itemId: item.id, place: now.currentTime)
                try await svc.updateProgress(itemId: item.id, update: now.update)
            } else {
                progressStore.markSynced(itemId: item.id)
                onPositionSaved?(item.id)
            }
        } catch {
            DiagnosticsLog.shared.record("Progress sync failed: \(error.localizedDescription)")
        }
    }

    /// The session whose last report got no answer, so that the server
    /// may hold listening this device does not know it took.
    @ObservationIgnored private var unansweredSessionID: String?

    /// After a report that got no answer: asks the server how much
    /// listening it has for the session and marks the entries it has
    /// counted already (`ProgressJournal.alreadyCounted`), so the next
    /// report carries only the rest. Throws when the server gives no
    /// word.
    ///
    /// - Returns: false when the server no longer has the session open;
    ///   its entries then go up as a closed session's, which is compared
    ///   with the server's record the same way.
    private static func markAlreadyCounted(sessionID: String, itemID: String, journal: ProgressJournal?, service: LibraryService) async throws -> Bool {
        guard let journal else { return true }
        do {
            let held = try await service.openSession(id: sessionID).timeListening ?? 0
            let waiting = journal.unsynced(itemID: itemID).filter { $0.sessionID == sessionID }.sorted { $0.seq < $1.seq }
            let counted = ProgressJournal.alreadyCounted(waiting, held: held, acknowledged: journal.acknowledgedListening(sessionID: sessionID))
            journal.markSynced(counted.map(\.seq))
            return true
        } catch APIError.http(let status, _) where status == 404 {
            return false
        }
    }

    /// Listening this player has saved and the server has not heard
    /// of, sent with what only the player knows: the session still
    /// open, the book loaded, and where to move if the server's copy
    /// turns out to be the newer.
    private var upload: ListeningUpload {
        var upload = ListeningUpload(service: service(), progress: progressStore, journal: journal, history: history, deviceID: deviceID)
        upload.liveSessionID = { [weak self] in self?.sessionIsOpen == true ? self?.session?.id : nil }
        upload.loadedItem = { [weak self] in self?.loadedItem }
        upload.serverWasNewer = { [weak self] server in
            guard let self, server.libraryItemId == self.loadedItem?.id, !self.isPlaying else { return }
            self.follow(server)
        }
        upload.positionSaved = { [weak self] id in self?.onPositionSaved?(id) }
        // Only with the token it began with: the watch follows the phone
        // to another account, and what is left waits for its own.
        let token = tokenProvider()
        upload.mayContinue = { [tokenProvider] in tokenProvider() == token }
        return upload
    }

    /// Sends every unacknowledged journal stretch that no live session
    /// covers, so time listened offline reaches the server.
    public func uploadOfflineListening() async {
        await upload.sendListening()
    }

    /// Closes the open playback session, sending the final position and
    /// the listening time it hasn't acknowledged. Fire-and-forget: the
    /// caller is moving on to another book or shutting the player down.
    private func closeSession() {
        guard let session, sessionIsOpen, let item = loadedItem else { return }
        let held = unsettled
        if held == nil { saveLocal() }
        sessionIsOpen = false
        let position = currentTime
        let length = duration
        // Heard under a hold, and so in no journal entry yet.
        let heard = held == nil ? 0 : listenedSinceEntry
        if held != nil { listenedSinceEntry = 0 }
        let svc = service()
        let journal = journal
        let store = progressStore
        // After any sync still in flight, so the close carries the final
        // position and is the last thing the server hears.
        syncRequested = false
        let inFlight = syncTask
        let earlier = closeTask
        closeTask = Task { [weak self] in
            // After the close before it, which is cancelled with this one:
            // a sign-out drops every close still on its way.
            await withTaskCancellationHandler { await earlier?.value } onCancel: { earlier?.cancel() }
            await inFlight?.value
            // Signed out (`teardown(signingOut:)`): nothing of the account
            // is kept, or sent to whoever signs in next. Asked again after
            // each wait.
            guard !Task.isCancelled else { return }
            // A close sets the book's place. Held, it is the one the hold
            // would settle on, and where it has settled since, that.
            var place = position
            if let held {
                if let copy = try? await svc.me().progressByItem[item.id], let settled = self?.settledPlace(copy, under: held) { place = settled }
                if let settled = self?.placeSettled(after: held.id, of: item.id) { place = settled }
                guard !Task.isCancelled else { return }
                // Saved, and heard, here before anything is sent, as a
                // close without a hold saves: failed, said back or never
                // sent, the close leaves the book where it was going to
                // send it, and its listening.
                store.save(itemId: item.id, duration: length, currentTime: place, isFinished: false, pendingSync: true)
                journal?.append(itemID: item.id, position: place, duration: length, listened: heard, sessionID: session.id, sessionOpen: true)
                store.noteSent(itemId: item.id, place: place)
                self?.onPositionSaved?(item.id)
            }
            do {
                if self?.unansweredSessionID == session.id {
                    let open = try await Self.markAlreadyCounted(sessionID: session.id, itemID: item.id, journal: journal, service: svc)
                    if self?.unansweredSessionID == session.id { self?.unansweredSessionID = nil }
                    guard open else { return }
                }
                // Read only now: the sync that was in flight has marked
                // what it sent, and counted here as well it would be
                // sent, and added, a second time.
                let pending = journal?.unsynced(itemID: item.id).filter { $0.sessionID == session.id } ?? []
                guard !Task.isCancelled else { return }
                let body = SessionCloseBody(currentTime: place, timeListened: pending.reduce(0) { $0 + $1.listened }, duration: length)
                try await svc.closeSession(sessionId: session.id, body: body)
                journal?.markSynced(pending.map(\.seq))
            } catch {
                // Left unsynced: the entries go up later as a local session.
            }
        }
    }

    private func placeSettled(after hold: UUID, of itemID: String) -> Double? {
        loadedItem?.id == itemID && unsettled?.id != hold ? progressStore.record(for: itemID)?.currentTime : nil
    }

    /// Uploads local progress the server hasn't acknowledged. When the
    /// server has newer progress from another device, it wins, and the
    /// local position is kept in the position history so it can be
    /// reached again.
    public func syncPendingProgress() async {
        await upload.send()
    }

    /// Another device moved the loaded book: go there, when nothing is
    /// playing here and this device has no newer or unsent position of its
    /// own. Recorded in the position history, so it can be taken back.
    public func adopt(serverProgress server: MediaProgress) {
        guard let item = loadedItem, server.libraryItemId == item.id, state != .loading, !isPlaying, unsettled == nil,
              serverStands(server), !(server.isFinished && loadedIsMarkedPlayed) else { return }
        if !server.isFinished {
            guard abs(server.currentTime - currentTime) > 1 else { return loadedIsMarkedPlayed = false }
            history?.record(itemID: item.id, from: currentTime, to: server.currentTime, cause: .sync, offerUndo: true)
        }
        progressStore.save(serverProgress: server)
        follow(server)
        onPositionSaved?(item.id)
    }

    /// The player takes the server's copy of the loaded book. For a
    /// finished copy it stays where it is, marked played, so that playing
    /// again carries on from the place the listener knows. Any other copy
    /// takes the mark off before the move, or the move would be saved as
    /// "finished, at the end" and undo what the other device did.
    private func follow(_ server: MediaProgress) {
        loadedIsMarkedPlayed = server.isFinished
        guard !server.isFinished, abs(server.currentTime - currentTime) > 1 else { return }
        seek(to: server.currentTime, cause: .reload)
    }

    /// The loaded book as the library now has it: renamed, matched, or
    /// given a new cover on the server. The player shows it so, on
    /// screen and on the lock screen; nothing about playback changes.
    public func loadedBookChanged(_ item: LibraryItem) {
        guard let loaded = loadedItem, loaded.id == item.id, loaded != item else { return }
        loadedItem = item
        nowPlaying?.refreshMetadata()
    }

    // MARK: - Teardown

    /// - Parameter signingOut: the account is signing out or being
    ///   removed, its data erased: the session's closes and the check of
    ///   a book played again, still on their way, keep and send nothing.
    ///   Switched away from, an account stays signed in and its close goes.
    public func teardown(signingOut: Bool = false) {
        syncRequested = false
        stopSaveLoop()
        sleepTimer?.cancel()
        closeSession()
        if signingOut {
            closeTask?.cancel()
            sessionTask?.cancel()
        }
        cleanUpPlayer()
        nowPlaying?.clear()
        AudioSession.deactivate()
        state = .idle
        loadedItem = nil
        unsettled = nil
        listenedSinceEntry = 0
        loadedIsMarkedPlayed = false
        session = nil
        chapters = []
        currentTime = 0
        duration = 0
        needsLoadOnPlay = false
    }
}

// MARK: - Sleep timer host

extension PlayerEngine: SleepTimerHost {
    public var playbackRate: Float { rate }
    public func chapterEnd(after count: Int) -> Double? {
        guard let index = currentChapterIndex, !chapters.isEmpty else { return nil }
        return chapters[min(index + max(count, 0), chapters.count - 1)].end
    }

    public func sleepTimerPause() { pause() }
    public func sleepTimerResume() { play(applyingSmartRewind: false) }

    public func playSleepChime() {
        guard let url = sleepChimeURL, let chime = try? AVAudioPlayer(contentsOf: url) else { return }
        // In the playback session that is already active, at a fixed
        // level: it never changes the system volume.
        chime.volume = 0.6
        chime.play()
        sleepChime = chime
    }

    public func setFadeVolume(_ volume: Float) {
        fadeVolume = min(max(volume, 0), 1)
        player?.volume = fadeVolume
    }
}

private extension PlaybackSession {
    /// The server's copy of the book's place, as of the session opening.
    var copy: MediaProgress? {
        currentTime.map { MediaProgress(id: id, libraryItemId: libraryItemId, episodeId: nil, duration: duration, progress: 0,
                                        currentTime: $0, isFinished: false, lastUpdate: startedAt) }
    }
}

public enum PlayerError: LocalizedError {
    case noAudioTracks
    case invalidTrackURL

    public var errorDescription: String? {
        switch self {
        case .noAudioTracks: return "No audio tracks in playback session"
        case .invalidTrackURL: return "Audio track URL is invalid"
        }
    }
}

extension Array {
    public var nonEmpty: Self? { isEmpty ? nil : self }
}
