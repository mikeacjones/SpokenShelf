import Foundation

/// The phone's loaded book as the watch's Now Playing screen shows it:
/// the player state joined with the book's chapters from the shelf, and
/// the readings a screen needs at a given moment. Nil when the phone has
/// no book loaded.
public struct RemoteNowPlaying: Equatable, Sendable {
    public let state: PhonePlayerState
    public let bookID: String
    /// Empty when the phone did not send chapters for this book.
    public let chapters: [BookChapter]

    public init?(player: PhonePlayerState?, shelf: WatchShelf) {
        guard let player, let bookID = player.bookID else { return nil }
        self.state = player
        self.bookID = bookID
        self.chapters = shelf.books.first { $0.id == bookID }?.chapters ?? []
    }

    public func position(at now: Date) -> Double { state.position(at: now) }

    public func chapter(at now: Date) -> BookChapter? {
        chapters.chapter(at: position(at: now))
    }

    /// The stretch the progress bar covers, by the same rule and setting
    /// as the phone's: the current chapter, or the whole book when that is
    /// the setting or there are no chapters.
    public func span(at now: Date) -> (start: Double, end: Double) {
        let range = ScrubberRange.make(scope: state.progressScope, chapter: chapter(at: now), duration: state.duration)
        return (range.start, range.end)
    }

    /// The scope the phone last asked for, remembered on the watch so its
    /// own player (a book played with the phone away) covers the same.
    public enum RememberedScope {
        private static let key = "watch.progressScope"
        public static func remember(_ scope: ScrubberScope?, defaults: UserDefaults = .standard) {
            guard let scope, defaults.string(forKey: key) != scope.rawValue else { return }
            defaults.set(scope.rawValue, forKey: key)
        }
        public static func current(defaults: UserDefaults = .standard) -> ScrubberScope {
            defaults.string(forKey: key).flatMap(ScrubberScope.init(rawValue:)) ?? .chapter
        }
    }

    /// True when the bar covers a chapter and not the whole book.
    public func coversChapter(at now: Date) -> Bool {
        let span = span(at: now)
        return ScrubberRange(start: span.start, end: span.end).isPartOfBook(duration: state.duration)
    }

    /// 0 to 1 through `span`.
    public func progress(at now: Date) -> Double {
        let span = span(at: now)
        guard span.end > span.start else { return 0 }
        return min(max((position(at: now) - span.start) / (span.end - span.start), 0), 1)
    }

    /// Seconds into `span`.
    public func elapsed(at now: Date) -> Double {
        max(position(at: now) - span(at: now).start, 0)
    }

    /// Seconds of audio left in `span`.
    public func remaining(at now: Date) -> Double {
        max(span(at: now).end - position(at: now), 0)
    }

    /// What is left as the watch shows it: at the speed the phone gave
    /// when its Show Time at Playback Speed is on.
    public func timeLeft(at now: Date) -> Double {
        PhonePlayerState.shown(remaining(at: now), at: state.timeRate)
    }

    /// "Sleep in 12 min", "Sleep at end of chapter", or nil when off.
    public func sleepTimerLabel(at now: Date) -> String? {
        state.sleepTimer.label(at: now, chaptersLeft: state.sleepChaptersLeft)
    }

    public var isSleepTimerOn: Bool { state.sleepTimer != .off }

    /// The jump that can still be taken back at `now`.
    public func undo(at now: Date) -> PhonePlayerState.Undo? {
        guard let undo = state.undo, undo.expires > now else { return nil }
        return undo
    }
}

extension PhonePlayerState.SleepTimer {
    /// A player's own timer as the watch shows one: the phone's, sent
    /// over the link, or that of the watch's own player.
    public init(_ mode: ShelfCore.SleepTimer.Mode) {
        self = switch mode {
        case .off: .off
        case .duration(let deadline, _): .until(deadline)
        case .chapters: .endOfChapter
        case .endOfBook: .endOfBook
        }
    }

    /// "Sleep in 12 min", "Sleep at end of chapter", or nil when off.
    public func label(at now: Date, chaptersLeft: Int?) -> String? {
        switch self {
        case .off: return nil
        case .until(let deadline):
            let left = deadline.timeIntervalSince(now)
            guard left > 0 else { return nil }
            return left < 60 ? "Sleep in under a minute" : "Sleep in \(Int((left / 60).rounded(.up))) min"
        case .endOfChapter:
            guard let chaptersLeft, chaptersLeft > 1 else { return "Sleep at end of chapter" }
            return "Sleep after \(chaptersLeft) chapters"
        case .endOfBook: return "Sleep at end of book"
        }
    }
}
