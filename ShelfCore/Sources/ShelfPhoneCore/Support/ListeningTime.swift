import Foundation
import ShelfCore

/// How long a stretch of a book will take to hear. With the setting on, a
/// duration is divided by the speed the book is played at; off, it is the
/// book's own time.
///
/// Only durations go through here: time left, a chapter's or a book's
/// length. A position (elapsed time, a bookmark, where a chapter starts)
/// is an address in the book and never does, so it reads the same at any
/// speed and on every device.
public struct ListeningTime: Sendable {
    private let isOn: @MainActor () -> Bool
    private let speed: @MainActor (String?) -> Float

    /// `speed` answers for a book id: the player's rate for the loaded
    /// book, the speed remembered for another, else the default.
    public init(isOn: @escaping @MainActor () -> Bool, speed: @escaping @MainActor (String?) -> Float) {
        self.isOn = isOn
        self.speed = speed
    }

    /// Durations as the book's own time.
    public static let bookTime = ListeningTime(isOn: { false }, speed: { _ in 1 })

    /// The speed durations of this book are divided by: 1 when off.
    @MainActor
    public func rate(for itemID: String?) -> Float {
        guard isOn() else { return 1 }
        let rate = speed(itemID)
        return rate.isFinite && rate > 0.1 ? rate : 1
    }

    @MainActor
    public func duration(_ bookSeconds: Double, itemID: String?) -> Double {
        bookSeconds / Double(rate(for: itemID))
    }

    /// "at 1.5×" when this book's durations are being shown adjusted, so a
    /// number is never mistaken for book time; nil otherwise.
    @MainActor
    public func note(for itemID: String?) -> String? {
        let rate = rate(for: itemID)
        return abs(rate - 1) < 0.005 ? nil : "at \(TimeFormat.speed(rate))"
    }
}
