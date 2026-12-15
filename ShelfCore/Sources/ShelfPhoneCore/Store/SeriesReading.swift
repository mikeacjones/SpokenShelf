import Foundation
import ShelfCore

/// Where a listener is in one series, and what comes next. Every rule
/// about series order lives here: the series page, Home's Continue Series,
/// "continue to the next book", the next-in-series download and the bulk
/// actions all ask this, so they cannot disagree.
///
/// It is built from the series, the books the cache still has, and the
/// listener's progress. A member whose book is no longer in the cache (it
/// was removed from the server) is left out: it cannot be played, so it is
/// never "next" and is not counted.
public struct SeriesReading {
    public enum State: Equatable { case notStarted, inProgress, finished }

    public let seriesID: String
    /// The series' books that can be played, in reading order.
    public let books: [LibraryItem]
    /// Each book's sequence label ("1", "2.5"), by book id.
    public let sequences: [String: String]
    private let progress: [String: MediaProgress]

    public init(series: SeriesEntry, books present: [LibraryItem], progress: [String: MediaProgress]) {
        let byID = Dictionary(present.filter(\.isPlayableAudiobook).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        seriesID = series.id
        books = series.books.compactMap { byID[$0.bookID] }
        var labels: [String: String] = [:]
        for (index, member) in series.books.enumerated() where byID[member.bookID] != nil {
            labels[member.bookID] = member.sequence ?? "\(index + 1)"
        }
        sequences = labels
        self.progress = progress.filter { byID[$0.key] != nil }
    }

    // MARK: State of one book

    public func isFinished(_ book: LibraryItem) -> Bool { progress[book.id]?.isFinished == true }

    /// Begun and not finished.
    public func isStarted(_ book: LibraryItem) -> Bool { progress[book.id]?.isStarted == true }

    // MARK: What comes next

    /// The book to play next: one already started, else the first that is
    /// not finished; nil when every book is finished.
    public var next: LibraryItem? {
        books.first(where: isStarted) ?? books.first { !isFinished($0) }
    }

    public var nextIsStarted: Bool { next.map(isStarted) ?? false }

    /// The first unfinished book after the given one, for carrying on when
    /// it ends. Nil when the book is not in this series or nothing follows.
    public func next(after bookID: String) -> LibraryItem? {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return nil }
        return books[(index + 1)...].first { !isFinished($0) }
    }

    /// The first book not begun at all: what Home offers under Continue
    /// Series, where a started book appears under Continue instead.
    public var firstUnstarted: LibraryItem? {
        books.first { !isFinished($0) && !isStarted($0) }
    }

    /// When the listener last finished a book of this series; nil if never.
    public var lastFinishedAt: Int64? {
        books.compactMap { book -> Int64? in
            guard let p = progress[book.id], p.isFinished else { return nil }
            return p.finishedAt ?? p.lastUpdate
        }.max()
    }

    /// Books still to hear, in listening order: the next one first, then
    /// every later unfinished book, then earlier unfinished ones (a book
    /// that was skipped is not lost, it comes last).
    public var remaining: [LibraryItem] {
        let unfinished = books.filter { !isFinished($0) }
        guard let next, let start = unfinished.firstIndex(where: { $0.id == next.id }) else { return unfinished }
        return Array(unfinished[start...] + unfinished[..<start])
    }

    /// The first `limit` remaining books that are not on the device yet
    /// (complete or already downloading).
    public func toDownload(limit: Int? = nil, hasDownload: (String) -> Bool) -> [LibraryItem] {
        let missing = remaining.filter { !hasDownload($0.id) }
        return limit.map { Array(missing.prefix($0)) } ?? missing
    }

    /// The remaining books not already queued, and not the one loaded in
    /// the player (it is playing, not waiting).
    public func toQueue(queued: (String) -> Bool, loadedID: String?) -> [LibraryItem] {
        remaining.filter { !queued($0.id) && $0.id != loadedID }
    }

    // MARK: Summary

    public var total: Int { books.count }
    public var finished: Int { books.filter(isFinished).count }

    public var state: State {
        if total > 0, finished == total { return .finished }
        return finished > 0 || nextIsStarted ? .inProgress : .notStarted
    }

    public var fractionFinished: Double { total > 0 ? Double(finished) / Double(total) : 0 }

    /// Every book's length, in seconds.
    public var totalDuration: Double { books.reduce(0) { $0 + max($1.duration, 0) } }

    /// What is left to hear: unfinished books, less what has been heard.
    public var remainingDuration: Double {
        books.reduce(0) { sum, book in
            guard let p = progress[book.id] else { return sum + max(book.duration, 0) }
            return p.isFinished ? sum : sum + max(book.duration - p.currentTime, 0)
        }
    }

    /// The one author every book shares, or nil when they differ.
    public var author: String? {
        let authors = Set(books.map(\.authorName).filter { !$0.isEmpty })
        return authors.count == 1 ? authors.first : nil
    }

    /// "9 books · 104h".
    public var facts: String {
        let count = total == 1 ? "1 book" : "\(total) books"
        return totalDuration >= 60 ? "\(count) · \(TimeFormat.short(totalDuration))" : count
    }

    /// "4 of 9 finished · 31h left", or "All 9 finished".
    public var progressLine: String {
        switch state {
        case .finished: return total == 1 ? "Finished" : "All \(total) finished"
        case .notStarted: return "Not started"
        case .inProgress:
            let left = remainingDuration >= 60 ? " · \(TimeFormat.left(remainingDuration))" : ""
            return "\(finished) of \(total) finished\(left)"
        }
    }
}

extension LibraryCache {
    /// The listener's place in a series, from what the cache holds now.
    public func reading(of series: SeriesEntry) -> SeriesReading {
        SeriesReading(series: series, books: series.books.compactMap { book(id: $0.bookID) }, progress: progress)
    }

    /// The book after `itemID` in the first of its series that has one.
    public func nextInSeries(after itemID: String) -> LibraryItem? {
        for series in series where series.books.contains(where: { $0.bookID == itemID }) {
            if let next = reading(of: series).next(after: itemID) { return next }
        }
        return nil
    }
}
