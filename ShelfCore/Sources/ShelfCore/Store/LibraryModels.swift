import Foundation

/// A series as the cache holds it: its books in reading order.
public struct SeriesEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let libraryId: String
    public let name: String
    public let nameIgnorePrefix: String?
    public let addedAt: Int64?
    public var books: [SeriesBook]
}

public struct SeriesBook: Hashable, Sendable {
    public let bookID: String
    public let sequence: String?
}

public struct AuthorEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let libraryId: String
    public let name: String
    public let lastFirst: String?
    public let numBooks: Int
}

public struct CollectionEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let libraryId: String
    public let name: String
    public let description: String?
    public let bookIDs: [String]
}

/// Narrators aren't server entities; they are derived from the books.
public struct NarratorEntry: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let bookIDs: [String]
}

/// The parts of the expanded item the list endpoints leave out.
public struct ItemDetails: Codable, Hashable, Sendable {
    public let itemId: String
    public let chapters: [BookChapter]
    public let tracks: [AudioTrack]
    public let fetchedAt: Date

    public init(itemId: String, chapters: [BookChapter], tracks: [AudioTrack], fetchedAt: Date) {
        self.itemId = itemId
        self.chapters = chapters
        self.tracks = tracks
        self.fetchedAt = fetchedAt
    }
}

/// Where a library's incremental sync has got to.
public struct LibrarySyncState: Hashable, Sendable {
    public let libraryId: String
    /// The newest `updatedAt` seen in a completed sync.
    public var cursor: Int64
    /// When every item id was last compared against the server.
    public var lastFullReconcile: Date?
    /// False until the first full load finishes.
    public var isComplete: Bool
}

/// Everything the screens draw from, read in one go at launch.
public struct LibrarySnapshot: Sendable {
    public var libraries: [Library] = []
    public var books: [LibraryItem] = []
    public var series: [SeriesEntry] = []
    public var authors: [AuthorEntry] = []
    public var collections: [CollectionEntry] = []
    public var progress: [String: MediaProgress] = [:]
    public var syncStates: [String: LibrarySyncState] = [:]
}
