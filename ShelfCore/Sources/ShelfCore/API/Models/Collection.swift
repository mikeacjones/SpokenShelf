import Foundation

/// `/api/libraries/:id/collections` returns a paginated envelope with the
/// collections in `results`.
public struct CollectionsResponse: Decodable, Sendable {
    public let results: [AbsCollection]
}

/// Named "AbsCollection" to avoid colliding with Swift.Collection.
public struct AbsCollection: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    public let books: [LibraryItem]?
    public let createdAt: Int64?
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
