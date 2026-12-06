import Foundation

/// What a progress bar for the loaded book covers: the current chapter or
/// the whole book. One setting, read by every surface that draws one.
public enum ScrubberScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case chapter, book
    public var id: String { rawValue }
    public var label: String { self == .chapter ? "Chapter" : "Whole Book" }
}

/// The range a progress bar covers and where the position sits in it. Pure,
/// so the "never leaves the chapter" rule is unit tested, and shared, so
/// the player and the mini player cannot disagree.
public struct ScrubberRange: Equatable, Sendable {
    public let start: Double
    public let end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    /// The current chapter by default; the whole book when that is the
    /// setting or the book has no chapters.
    public static func make(scope: ScrubberScope, chapter: BookChapter?, duration: Double) -> ScrubberRange {
        if scope == .chapter, let chapter, chapter.end > chapter.start {
            return ScrubberRange(start: chapter.start, end: min(chapter.end, max(duration, chapter.end)))
        }
        return ScrubberRange(start: 0, end: max(duration, 0))
    }

    public var length: Double { max(end - start, 0) }

    /// True when the range is less than the whole book.
    public func isPartOfBook(duration: Double) -> Bool { start > 0 || end < duration }

    public func fraction(of time: Double) -> Double {
        guard length > 0 else { return 0 }
        return min(max((time - start) / length, 0), 1)
    }

    /// A position for a fraction of the range, kept inside it: a drag can
    /// never cross into another chapter. The very end stays half a second
    /// short so the chapter itself is kept.
    public func time(at fraction: Double) -> Double {
        let raw = start + min(max(fraction, 0), 1) * length
        return min(max(raw, start), max(end - 0.5, start))
    }

    public func clamp(_ time: Double) -> Double { min(max(time, start), max(end - 0.5, start)) }
}
