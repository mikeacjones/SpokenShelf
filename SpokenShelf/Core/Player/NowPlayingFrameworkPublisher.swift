import Foundation
import NowPlaying
import Observation
import ShelfCore
import UIKit

/// iOS and watchOS 27 publisher built on the NowPlaying framework: a `MediaSession`
/// whose model returns `BookContent` (with the chapter) and the list of
/// allowed commands. Leaving `.seekToPosition` out of the list is the
/// documented way to make the progress bar read-only.
@available(iOS 27, watchOS 27, *)
@MainActor
final class NowPlayingFrameworkPublisher: NowPlayingPublishing {
    @Observable
    @MainActor
    final class Model: MediaSessionRepresentable {
        let id = "spokenshelf.player"
        var content: (any MediaContentRepresentable)?
        var playbackSnapshot: MediaPlaybackSnapshot?
        var commands: [MediaCommand] = []
    }

    private weak var player: PlayerEngine?
    private var policy = RemoteControlPolicy()
    private let model = Model()
    private var session: MediaSession<Model>?
    private let artwork: NowPlayingArtworkLoader
    private var contentKey: String?

    init(artwork: NowPlayingArtworkLoader) {
        self.artwork = artwork
    }

    func bind(to player: PlayerEngine) {
        self.player = player
        if session == nil { session = MediaSession(model) }
        rebuildCommands()
    }

    func apply(_ policy: RemoteControlPolicy) {
        self.policy = policy
        rebuildCommands()
    }

    private func rebuildCommands() {
        var commands: [MediaCommand] = [
            .play { @Sendable [weak self] in await self?.run { RemoteCommandActions.play($0) } },
            .pause { @Sendable [weak self] in await self?.run { RemoteCommandActions.pause($0) } },
            .togglePlayPause { @Sendable [weak self] in await self?.run { RemoteCommandActions.toggle($0) } },
        ]
        let p = policy
        if p.allowsSkip {
            commands.append(.skipForward(preferredIntervals: [p.skipForward]) { @Sendable [weak self] _ in
                await self?.run { RemoteCommandActions.skipForward($0, policy: p) }
            })
            commands.append(.skipBackward(preferredIntervals: [p.skipBack]) { @Sendable [weak self] _ in
                await self?.run { RemoteCommandActions.skipBackward($0, policy: p) }
            })
        }
        if p.allowsTrackCommands {
            commands.append(.next { @Sendable [weak self] in await self?.run { RemoteCommandActions.next($0, policy: p) } })
            commands.append(.previous { @Sendable [weak self] in await self?.run { RemoteCommandActions.previous($0, policy: p) } })
        }
        if p.allowsScrubbing {
            commands.append(.seekToPosition { @Sendable [weak self] position in
                await self?.run { RemoteCommandActions.seek($0, to: position, policy: p) }
            })
        }
        model.commands = commands
    }

    private func run(_ action: @MainActor (PlayerEngine?) -> Void) {
        action(player)
    }

    func refreshMetadata() {
        guard let player, let item = player.loadedItem else { return }
        artwork.load(bookID: item.id, url: player.coverURL) { [weak self] in
            self?.contentKey = nil
            self?.refreshMetadata()
        }
        let chapter = player.currentChapterIndex.map { ($0 + 1, player.chapters.count) }
        let key = "\(item.id)|\(player.duration)|\(chapter.map { "\($0.0)/\($0.1)" } ?? "-")|\(artwork.image != nil)"
        if key != contentKey {
            contentKey = key
            var content = BookContent(
                id: item.id,
                title: item.title,
                authorName: item.authorName,
                narratorName: item.narratorName,
                duration: player.duration > 0 ? .finite(player.duration) : nil,
                artwork: artwork.image?.cgImage.map { cgImage in
                    let image = cgImage
                    return Artwork(id: "\(item.id)-cover") { _ in try ArtworkRepresentation(cgImage: image) }
                }
            )
            content.chapter = chapter
            model.content = content
        }
        refreshElapsed()
        if player.isPlaying, let session, !session.isApplicationPrimary {
            Task { try? await session.requestToBecomeApplicationPrimary() }
        }
    }

    func refreshElapsed() {
        guard let player else { return }
        let state: MediaPlaybackSnapshot.PlaybackState
        switch player.state {
        case .playing: state = .playing(rate: player.rate)
        case .loading: state = .buffering
        default: state = .paused
        }
        model.playbackSnapshot = MediaPlaybackSnapshot(
            state: state,
            defaultPlaybackRate: player.rate,
            elapsedTime: player.currentTime,
            timestamp: Date()
        )
    }

    func clear() {
        model.content = nil
        model.playbackSnapshot = MediaPlaybackSnapshot(state: .stopped)
        contentKey = nil
        artwork.reset()
    }
}
