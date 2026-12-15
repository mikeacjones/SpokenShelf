import Foundation
import ShelfCore
import ShelfPhoneCore

/// What a demo user can change: progress, bookmarks, open sessions, tokens.
/// Lives in memory for the life of the process; `DemoServer.reset()` puts
/// it back to the fixture state.
struct DemoState: Sendable {
    struct Progress: Sendable {
        var libraryItemId: String
        var duration: Double
        var currentTime: Double
        var progress: Double
        var isFinished: Bool
        var hideFromContinueListening: Bool
        var startedAt: Int64
        var lastUpdate: Int64
        var finishedAt: Int64?
    }

    struct Bookmark: Sendable {
        var libraryItemId: String
        var title: String
        var time: Double
        var createdAt: Int64
    }

    struct Session: Sendable {
        var id: String
        var libraryItemId: String
        var startedAt: Int64
    }

    /// A playlist or a collection, as the server keeps one.
    struct BookList: Sendable {
        var id: String
        var isPlaylist: Bool
        var libraryId: String
        var name: String
        var description: String?
        var books: [String]
        var createdAt: Int64
    }

    var lists: [BookList] = []
    var progress: [String: Progress] = [:]
    var bookmarks: [Bookmark] = []
    var sessions: [String: Session] = [:]
    var hiddenSeries: [String] = []
    #if DEBUG
    /// Titles changed by applying a match, by book.
    var titles: [String: String] = [:]
    /// Tags changed by an edit, by book.
    var tags: [String: [String]] = [:]
    #endif
    var serial = 0

    init(catalog: DemoCatalog) {
        for p in catalog.initialProgress {
            guard let book = catalog.book(id: p.libraryItemId) else { continue }
            let duration = catalog.duration(of: book)
            progress[p.libraryItemId] = Progress(
                libraryItemId: p.libraryItemId,
                duration: duration,
                currentTime: p.currentTime,
                progress: p.isFinished ? 1 : (duration > 0 ? min(p.currentTime / duration, 1) : 0),
                isFinished: p.isFinished,
                hideFromContinueListening: false,
                startedAt: p.startedAt.demoMillis,
                lastUpdate: p.lastUpdate.demoMillis,
                finishedAt: p.isFinished ? p.lastUpdate.demoMillis : nil
            )
        }
        lists = catalog.collections.map {
            BookList(id: $0.id, isPlaylist: false, libraryId: $0.libraryId, name: $0.name, description: $0.description,
                     books: $0.books, createdAt: $0.createdAt.demoMillis)
        }
        bookmarks = catalog.initialBookmarks.map {
            Bookmark(libraryItemId: $0.libraryItemId, title: $0.title, time: $0.time, createdAt: $0.createdAt.demoMillis)
        }
    }

    mutating func nextSerial() -> Int {
        serial += 1
        return serial
    }

    /// Applies a progress payload the way the server does: fields present in
    /// the payload win, progress follows the position unless given, and
    /// finishing pins progress to 1.
    mutating func applyProgress(
        itemID: String,
        bookDuration: Double,
        duration: Double?,
        currentTime: Double?,
        progress newProgress: Double?,
        isFinished: Bool?,
        hideFromContinueListening: Bool?,
        now: Int64
    ) {
        var p = progress[itemID] ?? Progress(
            libraryItemId: itemID, duration: bookDuration, currentTime: 0, progress: 0,
            isFinished: false, hideFromContinueListening: false, startedAt: now, lastUpdate: now, finishedAt: nil
        )
        // As the real server (2.38): a place sent for a finished book,
        // with nothing said of finished, puts the book in progress
        // there; "not finished" said outright of a finished book starts
        // it over, at nought, whatever place came with it.
        let wasFinished = p.isFinished
        let moved = currentTime.map { abs($0 - p.currentTime) > 0.001 } ?? false
        if let duration, duration > 0 { p.duration = duration }
        if let currentTime { p.currentTime = max(0, currentTime) }
        // As the real server (2.38): a book put back to its start keeps
        // the fraction it had, whatever fraction is sent with it. Only
        // a finished book being unfinished resets it.
        let fractionBefore = p.progress
        if let newProgress {
            p.progress = min(max(newProgress, 0), 1)
        } else if currentTime != nil, p.duration > 0 {
            p.progress = min(p.currentTime / p.duration, 1)
        }
        if let currentTime, currentTime <= 0 { p.progress = fractionBefore }
        if let isFinished {
            if isFinished, !p.isFinished { p.finishedAt = now }
            if !isFinished { p.finishedAt = nil }
            p.isFinished = isFinished
            if wasFinished, !isFinished {
                p.currentTime = 0
                p.progress = 0
            }
        } else if wasFinished, moved, p.currentTime < p.duration - 10 {
            p.isFinished = false
            p.finishedAt = nil
        }
        if p.isFinished { p.progress = 1 }
        if let hideFromContinueListening { p.hideFromContinueListening = hideFromContinueListening }
        p.lastUpdate = now
        progress[itemID] = p
    }
}

extension DemoState.Progress {
    func json(userID: String) -> [String: Any] {
        [
            "id": "mp-\(libraryItemId)",
            "userId": userID,
            "libraryItemId": libraryItemId,
            "episodeId": NSNull(),
            "mediaItemId": "media-\(libraryItemId)",
            "mediaItemType": "book",
            "duration": duration,
            "progress": progress,
            "currentTime": currentTime,
            "isFinished": isFinished,
            "hideFromContinueListening": hideFromContinueListening,
            "ebookLocation": NSNull(),
            "ebookProgress": NSNull(),
            "lastUpdate": lastUpdate,
            "startedAt": startedAt,
            "finishedAt": finishedAt.map { $0 as Any } ?? NSNull(),
        ]
    }
}

extension DemoState.Bookmark {
    var json: [String: Any] {
        ["libraryItemId": libraryItemId, "title": title, "time": time, "createdAt": createdAt]
    }
}
