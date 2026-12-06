import Foundation

/// What the lock screen's two side buttons do.
public enum LockScreenButtons: String, CaseIterable, Identifiable, Sendable {
    case skip, chapters, none
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .skip: "Skip"
        case .chapters: "Chapters"
        case .none: "None"
        }
    }
}

/// What a double or triple press on headphones does.
public enum HeadphonePresses: String, CaseIterable, Identifiable, Sendable {
    case skip, chapters
    public var id: String { rawValue }
    public var label: String { self == .skip ? "Skip" : "Chapters" }
}

/// What the lock screen, Control Center, CarPlay and remotes may do. Built
/// from the settings and the player lock.
public struct RemoteControlPolicy: Equatable, Sendable {
    public var scrubbing: Bool
    public var buttons: LockScreenButtons
    public var headphonePresses: HeadphonePresses
    /// The master switch, or the player lock: play/pause only.
    public var playPauseOnly: Bool
    public var skipBack: Double
    public var skipForward: Double

    public init(
        scrubbing: Bool = false,
        buttons: LockScreenButtons = .skip,
        headphonePresses: HeadphonePresses = .skip,
        playPauseOnly: Bool = false,
        skipBack: Double = 15,
        skipForward: Double = 30
    ) {
        self.scrubbing = scrubbing
        self.buttons = buttons
        self.headphonePresses = headphonePresses
        self.playPauseOnly = playPauseOnly
        self.skipBack = skipBack
        self.skipForward = skipForward
    }

    public var allowsSkip: Bool { !playPauseOnly && buttons == .skip }
    /// Next/previous track commands. They carry headphone double and
    /// triple presses, and show on the lock screen when skip is off.
    public var allowsTrackCommands: Bool { !playPauseOnly && buttons != .none }
    public var allowsScrubbing: Bool { !playPauseOnly && scrubbing }
    /// What next/previous do: chapters on the lock screen in Chapters
    /// mode; otherwise what the headphone setting says.
    public var trackCommandsMoveByChapter: Bool { buttons == .chapters || headphonePresses == .chapters }
}

/// Publishes the loaded book to the system's Now Playing surface and
/// routes remote commands back. Exactly one implementation is active in a
/// process: Apple documents that the iOS 27 NowPlaying framework must not
/// be mixed with MPNowPlayingInfoCenter and MPRemoteCommandCenter.
@MainActor
public protocol NowPlayingPublishing: AnyObject {
    func bind(to player: PlayerEngine)
    func apply(_ policy: RemoteControlPolicy)
    func refreshMetadata()
    func refreshElapsed()
    func clear()
}

/// Remote commands shared by both publishers, so they behave the same.
@MainActor
public enum RemoteCommandActions {
    public static func play(_ player: PlayerEngine?) { player?.play() }
    public static func pause(_ player: PlayerEngine?) { player?.pause() }
    public static func toggle(_ player: PlayerEngine?) { player?.togglePlay() }

    public static func skipForward(_ player: PlayerEngine?, policy: RemoteControlPolicy) {
        guard policy.allowsSkip else { return }
        player?.skipForward(cause: .lockScreen)
    }

    public static func skipBackward(_ player: PlayerEngine?, policy: RemoteControlPolicy) {
        guard policy.allowsSkip else { return }
        player?.skipBackward(cause: .lockScreen)
    }

    public static func next(_ player: PlayerEngine?, policy: RemoteControlPolicy) {
        guard policy.allowsTrackCommands else { return }
        if policy.trackCommandsMoveByChapter { player?.nextChapter(cause: .headphones) }
        else { player?.skipForward(cause: .headphones) }
    }

    public static func previous(_ player: PlayerEngine?, policy: RemoteControlPolicy) {
        guard policy.allowsTrackCommands else { return }
        if policy.trackCommandsMoveByChapter { player?.previousChapter(cause: .headphones) }
        else { player?.skipBackward(cause: .headphones) }
    }

    public static func seek(_ player: PlayerEngine?, to position: Double, policy: RemoteControlPolicy) {
        guard policy.allowsScrubbing else { return }
        player?.seek(to: position, cause: .lockScreen)
    }
}
