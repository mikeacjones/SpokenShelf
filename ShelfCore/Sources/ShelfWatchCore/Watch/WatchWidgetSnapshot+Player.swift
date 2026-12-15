import Foundation
import ShelfCore

// What the watch app makes a snapshot from. Apart from the snapshot
// itself, so that the widget, which only reads one, compiles that file
// alone and not the rest of ShelfCore with it.
extension WatchWidgetSnapshot {
    /// A book at `position` of `duration` seconds, playing at `rate`
    /// (book seconds a second), its time shown at `timeRate` (as
    /// `PhonePlayerState.shown`).
    public init(bookID: String, title: String, author: String, position: Double, duration: Double, isPlaying: Bool,
                rate: Double = 1, timeRate: Double? = nil, asOf: Date = Date()) {
        let duration = duration.isFinite ? max(duration, 0) : 0
        let position = position.isFinite ? min(max(position, 0), duration) : 0
        let rate = rate.isFinite && rate > 0 ? rate : 1
        self.init(bookID: bookID, title: title, author: author, progress: duration > 0 ? position / duration : 0,
                  timeLeft: PhonePlayerState.shown(duration - position, at: timeRate), isPlaying: isPlaying, asOf: asOf,
                  progressPerSecond: duration > 0 ? rate / duration : 0, timeLeftPerSecond: PhonePlayerState.shown(rate, at: timeRate))
    }

    /// The phone's player, as the watch last heard of it.
    public init(phone: PhonePlayerState?, at now: Date = Date()) {
        guard let phone, let bookID = phone.bookID, phone.duration > 0 else {
            self = .empty
            return
        }
        self.init(bookID: bookID, title: phone.title, author: phone.author, position: phone.position(at: now), duration: phone.duration,
                  isPlaying: phone.isPlaying, rate: Double(phone.rate), timeRate: phone.timeRate, asOf: now)
    }
}
