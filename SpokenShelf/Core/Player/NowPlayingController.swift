import Foundation
import MediaPlayer
import ShelfCore
import UIKit

enum NowPlayingPublisherFactory {
    /// The NowPlaying framework on iOS 27 and watchOS 27 and later,
    /// MediaPlayer before.
    @MainActor
    static func make(artwork: NowPlayingArtworkLoader) -> NowPlayingPublishing {
        if #available(iOS 27, watchOS 27, *) {
            return NowPlayingFrameworkPublisher(artwork: artwork)
        }
        return MediaPlayerPublisher(artwork: artwork)
    }
}

/// MediaPlayer-based publisher for iOS 26 and watchOS 26.
@MainActor
final class MediaPlayerPublisher: NowPlayingPublishing {
    private weak var player: PlayerEngine?
    private var policy = RemoteControlPolicy()
    private let artwork: NowPlayingArtworkLoader

    init(artwork: NowPlayingArtworkLoader) {
        self.artwork = artwork
        setupCommands()
        apply(policy)
    }

    func bind(to player: PlayerEngine) {
        self.player = player
    }

    /// Commands that aren't allowed are disabled *and* lose their target,
    /// so the lock screen and Control Center draw no control for them; a
    /// position command without a target makes the progress bar read-only.
    func apply(_ policy: RemoteControlPolicy) {
        self.policy = policy
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: policy.skipForward)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: policy.skipBack)]
        configure(center.skipForwardCommand, enabled: policy.allowsSkip) { [weak self] _ in
            guard let self else { return }
            RemoteCommandActions.skipForward(self.player, policy: self.policy)
        }
        configure(center.skipBackwardCommand, enabled: policy.allowsSkip) { [weak self] _ in
            guard let self else { return }
            RemoteCommandActions.skipBackward(self.player, policy: self.policy)
        }
        configure(center.nextTrackCommand, enabled: policy.allowsTrackCommands) { [weak self] _ in
            guard let self else { return }
            RemoteCommandActions.next(self.player, policy: self.policy)
        }
        configure(center.previousTrackCommand, enabled: policy.allowsTrackCommands) { [weak self] _ in
            guard let self else { return }
            RemoteCommandActions.previous(self.player, policy: self.policy)
        }
        configure(center.changePlaybackPositionCommand, enabled: policy.allowsScrubbing) { [weak self] event in
            guard let self, let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return }
            RemoteCommandActions.seek(self.player, to: position, policy: self.policy)
        }
        // Seek-forward/backward (press and hold) would move the position
        // with no undo; never offered.
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
        center.changePlaybackRateCommand.isEnabled = false
        refreshMetadata()
    }

    /// Replaces a command's target. The handler is `@Sendable` and hops to
    /// the main actor itself: the system doesn't promise to call it on the
    /// main thread, and an inherited-isolation closure would trap in
    /// Swift 6 when called from another queue.
    private func configure(
        _ command: MPRemoteCommand,
        enabled: Bool,
        action: @escaping @MainActor (MPRemoteCommandEvent) -> Void
    ) {
        command.removeTarget(nil)
        command.isEnabled = enabled
        guard enabled else { return }
        command.addTarget { @Sendable event in
            nonisolated(unsafe) let event = event
            Task { @MainActor in action(event) }
            return .success
        }
    }

    private func setupCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in RemoteCommandActions.play(self?.player) }
            return .success
        }
        center.pauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in RemoteCommandActions.pause(self?.player) }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in RemoteCommandActions.toggle(self?.player) }
            return .success
        }
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
    }

    func refreshMetadata() {
        guard let player, let item = player.loadedItem else { return }
        artwork.load(bookID: item.id, url: player.coverURL) { [weak self] in self?.refreshMetadata() }

        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = item.title
        info[MPMediaItemPropertyArtist] = item.authorName
        info[MPMediaItemPropertyAlbumTitle] = item.seriesName ?? item.title
        if let narrator = item.narratorName { info[MPMediaItemPropertyComposer] = narrator }
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        info[MPMediaItemPropertyMediaType] = MPMediaType.audioBook.rawValue
        info[MPNowPlayingInfoPropertyExternalContentIdentifier] = item.id
        info[MPMediaItemPropertyPlaybackDuration] = player.duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? Double(player.rate) : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(player.rate)
        if let index = player.currentChapterIndex {
            info[MPNowPlayingInfoPropertyChapterNumber] = index
            info[MPNowPlayingInfoPropertyChapterCount] = player.chapters.count
        }
        if let image = artwork.image {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        publish(playing: player.isPlaying)
    }

    /// watchOS has no playback state to set: there the audio session
    /// says whether the app is playing.
    private func publish(playing: Bool?) {
        #if !os(watchOS)
        MPNowPlayingInfoCenter.default().playbackState = playing.map { $0 ? .playing : .paused } ?? .stopped
        #endif
    }

    func refreshElapsed() {
        guard let player else { return }
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo, info[MPMediaItemPropertyTitle] != nil else {
            return refreshMetadata()
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? Double(player.rate) : 0.0
        if let index = player.currentChapterIndex {
            info[MPNowPlayingInfoPropertyChapterNumber] = index
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        publish(playing: player.isPlaying)
    }

    func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        publish(playing: nil)
        artwork.reset()
    }
}

/// The cover for the Now Playing surfaces: one per book, from where the
/// app keeps covers when it is there (offline included): the cover cache
/// on the phone, the covers the phone sent for the shelf on the watch.
///
/// A cover belongs to the book, not to the address it was fetched from:
/// when the server's address changes (home network to away) the cover in
/// hand is kept. A fetch that fails is tried again, a few times with
/// longer waits, and again whenever the surfaces are next refreshed; it
/// used to be tried once per address and never again, which left the
/// lock screen without artwork until the book changed.
@MainActor
final class NowPlayingArtworkLoader {
    private(set) var image: UIImage?
    /// Freshness token (`ts`) of the current cover URL, if any. Changes when
    /// the book's cover is updated on the server, while staying identical
    /// across server address switches (home LAN <-> remote).
    private(set) var version: String?
    private var bookID: String?
    private var task: Task<Void, Never>?
    private let cached: @MainActor (URL) -> UIImage?
    private let fetch: @MainActor (URL) async -> UIImage?
    /// The waits between tries of one fetch that keeps failing.
    var retryDelays: [Duration] = [.seconds(3), .seconds(10), .seconds(30), .seconds(120)]

    init(cached: @escaping @MainActor (URL) -> UIImage?, fetch: @escaping @MainActor (URL) async -> UIImage?) {
        self.cached = cached
        self.fetch = fetch
    }

    /// Where the cover is fetched from now. Each try reads it afresh, so
    /// a change of address while tries are pending is followed.
    private var url: URL?
    /// Which run of tries is the current one: a run that was cancelled
    /// and wakes later must not take itself for it.
    private var run = 0

    /// Makes sure the cover of `bookID` is loaded or being loaded.
    /// `onLoad` is called when one arrives later.
    func load(bookID newID: String?, url newURL: URL?, onLoad: @escaping @MainActor () -> Void) {
        let newVersion = Self.coverVersion(of: newURL)
        let coverRemoved = newURL == nil && (image != nil || task != nil)
        let versionChanged = newID == bookID && newURL != nil && newVersion != version && (image != nil || url != nil)
        if newID != bookID || coverRemoved || versionChanged {
            task?.cancel()
            task = nil
            run += 1
            image = nil
            bookID = newID
            version = newVersion
        } else if version == nil {
            version = newVersion
        }
        url = newURL
        // Have it, or fetching it, or nowhere to fetch it from.
        guard image == nil, task == nil, let newURL, let newID else { return }
        if let hit = cached(newURL) {
            image = hit
            version = newVersion
            return
        }
        run += 1
        let thisRun = run
        task = Task { [weak self] in
            var waits = (self?.retryDelays ?? [])[...]
            while !Task.isCancelled {
                guard let address = self?.url else { break }
                let loaded = await self?.fetch(address)
                guard let self, !Task.isCancelled, self.run == thisRun else { return }
                if let loaded {
                    self.image = loaded
                    self.task = nil
                    onLoad()
                    return
                }
                guard let wait = waits.popFirst() else { break }
                try? await Task.sleep(for: wait)
            }
            // Given up for now; the next refresh starts again.
            if let self, self.run == thisRun { self.task = nil }
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        run += 1
        bookID = nil
        url = nil
        version = nil
        image = nil
    }

    private static func coverVersion(of url: URL?) -> String? {
        guard let url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        return items.first(where: { $0.name == "ts" })?.value
    }
}
