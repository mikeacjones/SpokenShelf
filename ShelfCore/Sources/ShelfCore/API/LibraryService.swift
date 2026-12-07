import Foundation

public struct LibraryService: Sendable {
    public let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    public func me() async throws -> MeResponse {
        try await client.get("/api/me")
    }

    public func libraries() async throws -> [Library] {
        let resp: LibrariesResponse = try await client.get("/api/libraries")
        return resp.libraries.sorted { ($0.displayOrder ?? 0) < ($1.displayOrder ?? 0) }
    }

    /// One page of a library's items, minified (no chapters or files).
    /// Newest added first unless asked otherwise. `sort` must be a key
    /// the server orders by ("addedAt", "media.metadata.title",
    /// "media.duration" and a few more); for one it does not know, such
    /// as "updatedAt", it answers in an order of its own.
    public func itemsPage(libraryId: String, limit: Int, page: Int, sort: String = "addedAt", desc: Bool = true) async throws -> PagedLibraryItemsResponse {
        try await client.get(
            "/api/libraries/\(libraryId)/items",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "sort", value: sort),
                URLQueryItem(name: "desc", value: desc ? "1" : "0"),
                URLQueryItem(name: "minified", value: "1"),
            ]
        )
    }

    /// Series, author and narrator names for a library, without the books
    /// the `/series` endpoint embeds.
    public func filterData(libraryId: String) async throws -> LibraryFilterData {
        try await client.get("/api/libraries/\(libraryId)/filterdata")
    }

    /// Every progress entry for the signed-in user.
    public func allProgress() async throws -> [MediaProgress] {
        let resp: MediaProgressListResponse = try await client.get("/api/me/progress")
        return resp.mediaProgress
    }

    public func search(libraryId: String, query: String) async throws -> LibrarySearchResponse {
        try await client.get(
            "/api/libraries/\(libraryId)/search",
            query: [URLQueryItem(name: "q", value: query), URLQueryItem(name: "limit", value: "12")]
        )
    }

    public func batchUpdateProgress(_ updates: [MediaProgressBatchUpdate]) async throws {
        _ = try await client.patch("/api/me/progress/batch/update", body: updates) as EmptyResponse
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

    public func item(id: String, expanded: Bool = true) async throws -> LibraryItem {
        try await client.get("/api/items/\(id)", query: expanded ? [URLQueryItem(name: "expanded", value: "1")] : [])
    }

    public func expandedItem(id: String) async throws -> ExpandedItemResponse {
        try await client.get(
            "/api/items/\(id)",
            query: [URLQueryItem(name: "expanded", value: "1")]
        )
    }

    public func chapters(itemId: String) async throws -> [BookChapter] {
        let resp = try await expandedItem(id: itemId)
        return resp.media.chapters ?? []
    }

    public func startPlaybackSession(itemId: String, deviceId: String, forceTranscode: Bool = false) async throws -> PlaybackSession {
        try await client.post("/api/items/\(itemId)/play", body: StartSessionRequest.ios(deviceId: deviceId, forceTranscode: forceTranscode))
    }

    public func updateProgress(itemId: String, update: MediaProgressUpdate) async throws {
        _ = try await client.patch("/api/me/progress/\(itemId)", body: update) as EmptyResponse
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

    /// Listening recorded without a live session (offline), as sessions.
    public func uploadLocalSessions(_ sessions: [LocalSessionPayload]) async throws -> LocalSessionsResponse {
        try await client.post("/api/session/local-all", body: LocalSessionsRequest(sessions: sessions))
    }

    /// The user's most recent listening sessions as the server holds
    /// them, newest first.
    public func recentSessions() async throws -> [ServerSession] {
        let response: ServerSessionsResponse = try await client.get(
            "/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "50")]
        )
        return response.sessions
    }

    /// A playback session the server still has open, with the listening
    /// time it has counted for it. 404 once it is closed.
    public func openSession(id: String) async throws -> ServerSession {
        try await client.get("/api/session/\(id)")
    }

    public func closeSession(sessionId: String, body: SessionCloseBody) async throws {
        _ = try await client.post("/api/session/\(sessionId)/close", body: body) as EmptyResponse
    }

    public func syncSession(sessionId: String, body: SessionSyncBody) async throws {
        _ = try await client.post("/api/session/\(sessionId)/sync", body: body) as EmptyResponse
    }

    /// Builds the cover URL. The server serves covers without
    /// authentication, so the URL carries no token: that keeps the token out
    /// of logs and keeps the URL stable as a cache key across token refreshes.
    public func coverURL(itemId: String) -> URL? {
        try? client.url("/api/items/\(itemId)/cover")
    }

    /// Builds a book's cover URL from a server base URL, or `nil` when the
    /// server reports no cover (`!item.coverAvailable`). Carries a
    /// deterministic `ts` freshness token from server metadata so cover
    /// updates invalidate caches everywhere without tokens in the URL.
    public static func coverURL(for item: LibraryItem, base: URL?) -> URL? {
        guard let token = item.coverToken, let base else { return nil }
        return ServerConfig.url(
            joining: "/api/items/\(item.id)/cover",
            query: [URLQueryItem(name: "ts", value: token)],
            to: base
        )
    }

    /// Builds a book's cover URL for this service's server, or `nil` when
    /// the server reports no cover.
    public func coverURL(for item: LibraryItem) -> URL? {
        Self.coverURL(for: item, base: client.baseURL)
    }

    /// Absolute URL for a track's `contentUrl`. Needs an `Authorization`
    /// header to fetch.
    public func contentURL(for track: AudioTrack) -> URL? {
        try? client.url(track.contentUrl)
    }

    /// Token-free URL for a direct-play track of an open playback session
    /// (`GET /public/session/:id/track/:index`, AudiobookShelf 2.22.0+). It
    /// stays valid for as long as the session is open, so a stream outlives
    /// the one-hour access token. Nil when the session can't be served this
    /// way (older server, or a transcode whose `contentUrl` is an HLS
    /// playlist).
    public func publicTrackURL(for track: AudioTrack, in session: PlaybackSession) -> URL? {
        guard session.playMethod == PlaybackSession.directPlay,
              ServerVersion.isAtLeast(session.serverVersion, major: 2, minor: 22)
        else { return nil }
        return try? client.url("/public/session/\(session.id)/track/\(track.index)")
    }
}

public enum ServerVersion: Sendable {
    public static func isAtLeast(_ version: String?, major: Int, minor: Int) -> Bool {
        guard let version else { return false }
        let parts = version.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        guard parts.count >= 2 else { return false }
        return (parts[0], parts[1]) >= (major, minor)
    }
}

public struct SessionSyncBody: Encodable, Sendable {
    public let currentTime: Double
    public let timeListened: Double
    public let duration: Double

    public init(currentTime: Double, timeListened: Double, duration: Double) {
        self.currentTime = currentTime
        self.timeListened = timeListened
        self.duration = duration
    }
}

public struct SessionCloseBody: Encodable, Sendable {
    public let currentTime: Double
    public let timeListened: Double
    public let duration: Double

    public init(currentTime: Double, timeListened: Double, duration: Double) {
        self.currentTime = currentTime
        self.timeListened = timeListened
        self.duration = duration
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
