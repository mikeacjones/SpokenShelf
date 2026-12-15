import Foundation

public struct MediaProgress: Decodable, Hashable, Identifiable, Sendable {
    public let id: String
    public let libraryItemId: String
    public let episodeId: String?
    public var duration: Double
    public var progress: Double
    public var currentTime: Double
    public var isFinished: Bool
    public var hideFromContinueListening: Bool?
    public var lastUpdate: Int64?
    public var startedAt: Int64?
    public var finishedAt: Int64?

    public init(
        id: String,
        libraryItemId: String,
        episodeId: String?,
        duration: Double,
        progress: Double,
        currentTime: Double,
        isFinished: Bool,
        hideFromContinueListening: Bool? = nil,
        lastUpdate: Int64? = nil,
        startedAt: Int64? = nil,
        finishedAt: Int64? = nil
    ) {
        self.id = id
        self.libraryItemId = libraryItemId
        self.episodeId = episodeId
        self.duration = duration
        self.progress = progress
        self.currentTime = currentTime
        self.isFinished = isFinished
        self.hideFromContinueListening = hideFromContinueListening
        self.lastUpdate = lastUpdate
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    /// AudiobookShelf sometimes reports `progress = 0` even when `currentTime`
    /// has advanced into the book (e.g. on items first synced from another
    /// client). Derive progress from time/duration as a fallback so the UI
    /// doesn't claim a book is unstarted when it isn't.
    ///
    /// Where the length is known the place itself is what counts, not
    /// the server's stored fraction: the server keeps the old fraction
    /// when a part-played book is put back to its start (it changes it
    /// only when a finished book is unfinished), and a book marked
    /// unplayed went on showing a third heard, at 0:00.
    public var effectiveProgress: Double {
        if isFinished { return 1 }
        if duration > 0 { return min(max(currentTime / duration, 0), 1) }
        return min(max(progress, 0), 1)
    }

    /// Begun and not finished: what Continue Listening, the In Progress
    /// filter and a series' next book go by.
    public var isStarted: Bool { !isFinished && (effectiveProgress > 0 || currentTime > 0) }
}

/// Payload to PATCH /api/me/progress/:libraryItemId
public struct MediaProgressUpdate: Codable, Equatable, Sendable {
    public var duration: Double?
    public var currentTime: Double?
    public var progress: Double?
    public var isFinished: Bool?
    public var hideFromContinueListening: Bool?

    public init(
        duration: Double? = nil,
        currentTime: Double? = nil,
        progress: Double? = nil,
        isFinished: Bool? = nil,
        hideFromContinueListening: Bool? = nil
    ) {
        self.duration = duration
        self.currentTime = currentTime
        self.progress = progress
        self.isFinished = isFinished
        self.hideFromContinueListening = hideFromContinueListening
    }
}

public struct MediaProgressListResponse: Decodable, Sendable {
    public let mediaProgress: [MediaProgress]
}

/// One element of `PATCH /api/me/progress/batch/update`.
public struct MediaProgressBatchUpdate: Encodable, Sendable {
    public let libraryItemId: String
    public var duration: Double?
    public var currentTime: Double?
    public var progress: Double?
    public var isFinished: Bool?
}
