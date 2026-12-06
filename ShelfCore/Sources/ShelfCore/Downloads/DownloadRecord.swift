import Foundation

public struct DownloadRecord: Codable, Identifiable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        case queued, downloading, paused, completed, failed
    }

    public let id: String               // LibraryItem id
    public var title: String
    public var author: String
    public var duration: Double
    public var fileName: String         // first (or only) audio file, relative to downloads dir
    public var remoteURL: String        // URL the first file was pulled from; never carries a token
    public var totalBytes: Int64?
    public var downloadedBytes: Int64
    public var status: Status
    public var lastError: String?
    public var startedAt: Date
    public var completedAt: Date?
    public var cachedItem: LibraryItem?
    public var chapters: [BookChapter]?
    /// One entry per audio file. Records written by this version always
    /// have parts, including single-file books. Nil only in records written
    /// before multi-file downloads existed.
    public var parts: [DownloadPart]?
    /// Whether the files may come over cellular. Nil in older records,
    /// which is treated as Wi-Fi only.
    public var allowsCellular: Bool?
    /// When the downloaded book was last played, for the storage screen.
    public var lastPlayedAt: Date?
    /// The highest progress shown so far. `progress` never reports less,
    /// so a retry that restarts a file from zero doesn't move it backwards.
    public var progressHighWater: Double?

    public init(
        id: String,
        title: String,
        author: String,
        duration: Double,
        fileName: String,
        remoteURL: String,
        totalBytes: Int64?,
        downloadedBytes: Int64,
        status: Status,
        lastError: String?,
        startedAt: Date,
        completedAt: Date?,
        cachedItem: LibraryItem? = nil,
        chapters: [BookChapter]? = nil,
        parts: [DownloadPart]? = nil,
        allowsCellular: Bool? = nil,
        lastPlayedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.duration = duration
        self.fileName = fileName
        self.remoteURL = remoteURL
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.status = status
        self.lastError = lastError
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.cachedItem = cachedItem
        self.chapters = chapters
        self.parts = parts
        self.allowsCellular = allowsCellular
        self.lastPlayedAt = lastPlayedAt
    }

    /// Every audio file of the book in playback order. A record without
    /// parts is one part spanning the whole duration.
    public var resolvedParts: [DownloadPart] {
        if let parts, !parts.isEmpty { return parts.sorted { $0.startOffset < $1.startOffset } }
        return [
            DownloadPart(
                index: 0,
                fileName: fileName,
                startOffset: 0,
                duration: duration,
                totalBytes: totalBytes,
                downloadedBytes: downloadedBytes,
                state: status == .completed ? .complete : .queued,
                remoteURL: remoteURL.isEmpty ? nil : remoteURL
            )
        ]
    }

    public var isActive: Bool { status == .downloading || status == .queued }

    public var isResumable: Bool { status == .paused || status == .failed }

    /// Recomputes the byte totals from the parts and raises the progress
    /// high-water mark. The total stays nil until every part has a size,
    /// so progress is never overstated.
    public mutating func recomputeBytes() {
        guard let parts, !parts.isEmpty else { return }
        downloadedBytes = parts.reduce(0) { $0 &+ $1.downloadedBytes }
        let totals = parts.compactMap(\.totalBytes)
        totalBytes = totals.count == parts.count ? totals.reduce(0, &+) : nil
        let raw = rawProgress
        if raw > (progressHighWater ?? 0) { progressHighWater = raw }
    }

    /// On the device or on its way there. A download that failed or was
    /// paused is neither: wherever books are offered for download it is
    /// offered again, and choosing it carries on from what it has.
    public var isHereOrComing: Bool { status != .failed && status != .paused }

    /// Fraction of the book on disk, 0...1. Exactly 1 once completed, and
    /// never lower than a value already reported.
    public var progress: Double {
        if status == .completed { return 1 }
        let value = max(rawProgress, progressHighWater ?? 0)
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    private var rawProgress: Double {
        if let total = totalBytes, total > 0 {
            let value = Double(downloadedBytes) / Double(total)
            return value.isFinite ? min(max(value, 0), 1) : 0
        }
        if let parts, !parts.isEmpty {
            return Double(parts.filter(\.isComplete).count) / Double(parts.count)
        }
        return 0
    }
}

public struct DownloadPart: Codable, Hashable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Waiting for a free download slot (or for a retry's backoff).
        case queued
        /// A transfer is in flight.
        case downloading
        /// The file is in the downloads folder.
        case complete
        /// The file could not be fetched; the book failed with it.
        case failed
    }

    /// The server's track index, used to match a finished task to its part.
    public let index: Int
    public var fileName: String
    /// Where this file starts on the book's timeline, in seconds.
    public var startOffset: Double
    public var duration: Double
    /// Size used for progress: the server's size when known up front,
    /// otherwise what the transfer reports.
    public var totalBytes: Int64?
    /// Bytes shown as downloaded. Only grows while the book downloads.
    public var downloadedBytes: Int64
    public var state: State
    /// Token-free URL to fetch the file from. Nil only in old records.
    public var remoteURL: String?
    /// The server's size for the file (`metadata.size` of the expanded
    /// item's track). A received file of another size is treated as a
    /// failed transfer.
    public var expectedBytes: Int64?
    /// Failed attempts so far, for the retry limit.
    public var attempts: Int

    public var isComplete: Bool {
        get { state == .complete }
        set {
            if newValue { state = .complete } else if state == .complete { state = .queued }
        }
    }

    public init(
        index: Int,
        fileName: String,
        startOffset: Double,
        duration: Double,
        totalBytes: Int64?,
        downloadedBytes: Int64,
        state: State,
        remoteURL: String? = nil,
        expectedBytes: Int64? = nil,
        attempts: Int = 0
    ) {
        self.index = index
        self.fileName = fileName
        self.startOffset = startOffset
        self.duration = duration
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.state = state
        self.remoteURL = remoteURL
        self.expectedBytes = expectedBytes
        self.attempts = attempts
    }

    private enum CodingKeys: String, CodingKey {
        case index, fileName, startOffset, duration, totalBytes, downloadedBytes
        case state, remoteURL, expectedBytes, attempts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        fileName = try c.decode(String.self, forKey: .fileName)
        startOffset = try c.decode(Double.self, forKey: .startOffset)
        duration = try c.decode(Double.self, forKey: .duration)
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes)
        downloadedBytes = try c.decode(Int64.self, forKey: .downloadedBytes)
        state = try c.decode(State.self, forKey: .state)
        remoteURL = try c.decodeIfPresent(String.self, forKey: .remoteURL)
        expectedBytes = try c.decodeIfPresent(Int64.self, forKey: .expectedBytes)
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(index, forKey: .index)
        try c.encode(fileName, forKey: .fileName)
        try c.encode(startOffset, forKey: .startOffset)
        try c.encode(duration, forKey: .duration)
        try c.encodeIfPresent(totalBytes, forKey: .totalBytes)
        try c.encode(downloadedBytes, forKey: .downloadedBytes)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(remoteURL, forKey: .remoteURL)
        try c.encodeIfPresent(expectedBytes, forKey: .expectedBytes)
        try c.encode(attempts, forKey: .attempts)
    }
}

/// A downloaded audio file positioned on the book's timeline.
public struct LocalTrack: Hashable {
    public let url: URL
    public let startOffset: Double
    public let duration: Double
}
