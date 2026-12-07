import Foundation

/// `/api/libraries/:id/collections` returns a paginated envelope with the
/// collections in `results`.
public struct CollectionsResponse: Decodable, Sendable {
    public let results: [AbsCollection]
    public let total: Int?
    public let limit: Int?
    public let page: Int?
    /// Total elements in the server's `results` array before skipping any
    /// malformed collection entries, so pagination knows how many slots the
    /// server returned.
    let rawCount: Int

    private enum CodingKeys: String, CodingKey {
        case results, total, limit, page
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = try container.decode([Lenient<AbsCollection>].self, forKey: .results)
        self.rawCount = decoded.count
        let valid = decoded.compactMap(\.value)
        if rawCount > 0, valid.isEmpty {
            throw DecodingError.dataCorruptedError(
                forKey: .results,
                in: container,
                debugDescription: "All \(rawCount) collection entries failed to decode"
            )
        }
        self.results = valid
        self.total = try container.decodeIfPresent(Int.self, forKey: .total)
        self.limit = try container.decodeIfPresent(Int.self, forKey: .limit)
        self.page = try container.decodeIfPresent(Int.self, forKey: .page)
    }
}

/// Named "AbsCollection" to avoid colliding with Swift.Collection.
public struct AbsCollection: Decodable, Identifiable, Hashable, Sendable {
    public struct BookRef: Decodable, Hashable, Sendable {
        public let id: String
    }

    public let id: String
    public let name: String
    public let description: String?
    public let books: [BookRef]?
    public let createdAt: Int64?

    private enum CodingKeys: String, CodingKey {
        case id, name, description, books, createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.books = try container.decodeIfPresent([Lenient<BookRef>].self, forKey: .books)?.compactMap(\.value)
        self.createdAt = try container.decodeIfPresent(Int64.self, forKey: .createdAt)
    }

    var serverList: ServerList {
        ServerList(id: id, name: name, description: description,
                   bookIDs: (books ?? []).map(\.id), createdAt: createdAt)
    }
}

private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

/// `/api/libraries/:id/playlists`: the signed-in user's playlists.
public struct PlaylistsResponse: Decodable, Sendable {
    public let results: [AbsPlaylist]
}

public struct AbsPlaylist: Decodable, Identifiable, Sendable {
    public struct Item: Decodable, Sendable {
        public let libraryItemId: String
        /// Set for a podcast episode, which this app does not show.
        public let episodeId: String?
    }

    public let id: String
    public let name: String
    public let description: String?
    public let items: [Item]?
    public let createdAt: Int64?

    var serverList: ServerList {
        ServerList(id: id, name: name, description: description,
                   bookIDs: (items ?? []).filter { $0.episodeId == nil }.map(\.libraryItemId), createdAt: createdAt)
    }
}
