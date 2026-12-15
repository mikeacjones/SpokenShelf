import Foundation
import ShelfCore

extension LibraryService {
    /// Series, author and narrator names for a library, without the books
    /// the `/series` endpoint embeds.
    public func filterData(libraryId: String) async throws -> LibraryFilterData {
        try await client.get("/api/libraries/\(libraryId)/filterdata")
    }

    public func search(libraryId: String, query: String) async throws -> LibrarySearchResponse {
        try await client.get(
            "/api/libraries/\(libraryId)/search",
            query: [URLQueryItem(name: "q", value: query), URLQueryItem(name: "limit", value: "12")]
        )
    }

    // MARK: Lists (playlists and collections)

    /// A library's playlists (this user's) or collections (everyone's).
    public func lists(_ kind: BookList.Kind, libraryID: String) async throws -> [ServerList] {
        switch kind {
        case .collection:
            var all: [ServerList] = []
            var seenIDs = Set<String>()
            var page = 0
            var fetched = 0
            let pageSize = 100
            while true {
                try Task.checkCancellation()
                let response: CollectionsResponse = try await client.get(
                    "/api/libraries/\(libraryID)/collections",
                    query: [
                        URLQueryItem(name: "minified", value: "1"),
                        URLQueryItem(name: "limit", value: String(pageSize)),
                        URLQueryItem(name: "page", value: String(page)),
                    ]
                )
                let fresh = response.results.filter { seenIDs.insert($0.id).inserted }
                all.append(contentsOf: fresh.map(\.serverList))
                fetched += response.rawCount
                guard let total = response.total,
                      response.rawCount > 0,
                      fetched < total,
                      !fresh.isEmpty,
                      response.page.map({ $0 == page }) ?? true
                else { break }
                page += 1
            }
            return all
        case .playlist:
            let response: PlaylistsResponse = try await client.get("/api/libraries/\(libraryID)/playlists")
            return response.results.map(\.serverList)
        }
    }

    /// The server refuses a collection with no books; a playlist is made
    /// with at least one too.
    public func createList(_ kind: BookList.Kind, libraryID: String, name: String, bookIDs: [String]) async throws -> ServerList {
        switch kind {
        case .collection:
            let made: AbsCollection = try await client.post("/api/collections", body: CollectionBody(libraryId: libraryID, name: name, books: bookIDs))
            return made.serverList
        case .playlist:
            let made: AbsPlaylist = try await client.post("/api/playlists", body: PlaylistBody(libraryId: libraryID, name: name, items: bookIDs.map(PlaylistBody.Item.init)))
            return made.serverList
        }
    }

    /// Renames a list, replaces its books in order, or both.
    public func updateList(_ kind: BookList.Kind, id: String, name: String?, bookIDs: [String]?) async throws {
        switch kind {
        case .collection:
            let _: EmptyResponse = try await client.patch("/api/collections/\(id)", body: CollectionBody(libraryId: nil, name: name, books: bookIDs))
        case .playlist:
            let _: EmptyResponse = try await client.patch("/api/playlists/\(id)", body: PlaylistBody(libraryId: nil, name: name, items: bookIDs?.map(PlaylistBody.Item.init)))
        }
    }

    /// Makes a list on the server hold exactly these books in this order.
    /// The server's update request renames and reorders but leaves in
    /// place any book it is not told about, so books are taken out and put
    /// in with their own requests first, by comparing with what the server
    /// has now. Safe to repeat.
    public func setBooks(of kind: BookList.Kind, id: String, libraryID: String, to bookIDs: [String]) async throws {
        let current = try await lists(kind, libraryID: libraryID).first { $0.id == id }?.bookIDs ?? []
        let wanted = Set(bookIDs), have = Set(current)
        let gone = current.filter { !wanted.contains($0) }
        let new = bookIDs.filter { !have.contains($0) }
        // Additions first: the server deletes a playlist the moment it is
        // empty, and removing first can empty one that is about to be
        // given other books.
        switch kind {
        case .collection:
            if !new.isEmpty { let _: EmptyResponse = try await client.post("/api/collections/\(id)/batch/add", body: CollectionBody(libraryId: nil, name: nil, books: new)) }
            if !gone.isEmpty { let _: EmptyResponse = try await client.post("/api/collections/\(id)/batch/remove", body: CollectionBody(libraryId: nil, name: nil, books: gone)) }
        case .playlist:
            if !new.isEmpty { let _: EmptyResponse = try await client.post("/api/playlists/\(id)/batch/add", body: PlaylistBody(libraryId: nil, name: nil, items: new.map(PlaylistBody.Item.init))) }
            if !gone.isEmpty { let _: EmptyResponse = try await client.post("/api/playlists/\(id)/batch/remove", body: PlaylistBody(libraryId: nil, name: nil, items: gone.map(PlaylistBody.Item.init))) }
        }
        // And the order, when it is not already right.
        if current.filter(wanted.contains) + new != bookIDs {
            try await updateList(kind, id: id, name: nil, bookIDs: bookIDs)
        }
    }

    public func deleteList(_ kind: BookList.Kind, id: String) async throws {
        try await client.delete(kind == .collection ? "/api/collections/\(id)" : "/api/playlists/\(id)")
    }

    /// Hides an entire series from the Continue Series shelf for the current
    /// user. Returns the updated user (we ignore the body).
    public func removeSeriesFromContinueListening(seriesId: String) async throws {
        _ = try await client.get("/api/me/series/\(seriesId)/remove-from-continue-listening") as EmptyResponse
    }

    // MARK: Bookmarks (keyed by book and whole-second time)

    public func createBookmark(itemID: String, time: Double, title: String) async throws {
        _ = try await client.post("/api/me/item/\(itemID)/bookmark", body: BookmarkBody(time: time, title: title)) as EmptyResponse
    }

    public func updateBookmark(itemID: String, time: Double, title: String) async throws {
        _ = try await client.patch("/api/me/item/\(itemID)/bookmark", body: BookmarkBody(time: time, title: title)) as EmptyResponse
    }

    public func deleteBookmark(itemID: String, time: Double) async throws {
        try await client.delete("/api/me/item/\(itemID)/bookmark/\(Int(time))")
    }

    // MARK: Fixing a book's match

    /// The sources the server can search for a book's details.
    public func matchProviders() async throws -> [MatchProvider] {
        let response: MatchProvidersResponse = try await client.get("/api/search/providers")
        return response.providers.books ?? []
    }

    /// Searches a provider for a book. The server does the asking; this
    /// can take several seconds.
    public func searchMatches(title: String, author: String, provider: String, itemID: String) async throws -> [BookMatch] {
        try await client.getPatiently("/api/search/books", query: [
            URLQueryItem(name: "title", value: title), URLQueryItem(name: "author", value: author),
            URLQueryItem(name: "provider", value: provider), URLQueryItem(name: "id", value: itemID),
        ])
    }

    /// Changes a book's details on the server. Needs the account's
    /// permission to update items, and to upload when a cover is set.
    public func applyMatch(itemID: String, _ update: MatchUpdate) async throws {
        struct Answer: Decodable { let updated: Bool? }
        let _: Answer = try await client.patch("/api/items/\(itemID)/media", body: update)
    }

    /// Puts tag changes onto the book as the server has it now and sends
    /// the result once. The server replaces the whole list, so sending a
    /// list built from the library's copy would undo tags added elsewhere
    /// since. Nothing is sent if the book cannot be read, or if the
    /// changes leave its tags as they are. Returns the book's tags as the
    /// server now has them.
    public func saveTags(itemID: String, _ edit: TagEdit) async throws -> [String] {
        let fresh = try await item(id: itemID).media.tags ?? []
        let merged = edit.merged(onto: fresh)
        guard merged != fresh else { return fresh }
        try await applyMatch(itemID: itemID, MatchUpdate(tags: merged))
        return merged
    }
}

public struct BookmarkBody: Encodable, Sendable {
    public let time: Double
    public let title: String
}

struct CollectionBody: Encodable, Sendable {
    let libraryId: String?
    let name: String?
    let books: [String]?
}

struct PlaylistBody: Encodable, Sendable {
    struct Item: Encodable, Sendable {
        let libraryItemId: String
        init(_ id: String) { libraryItemId = id }
    }

    let libraryId: String?
    let name: String?
    let items: [Item]?
}
