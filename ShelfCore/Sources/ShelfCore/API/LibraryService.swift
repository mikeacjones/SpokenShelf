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

    /// Every progress entry for the signed-in user.
    public func allProgress() async throws -> [MediaProgress] {
        let resp: MediaProgressListResponse = try await client.get("/api/me/progress")
        return resp.mediaProgress
    }

    public func batchUpdateProgress(_ updates: [MediaProgressBatchUpdate]) async throws {
        _ = try await client.patch("/api/me/progress/batch/update", body: updates) as EmptyResponse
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

    public func startPlaybackSession(itemId: String, deviceId: String, deviceModel: String, forceTranscode: Bool = false) async throws -> PlaybackSession {
        try await client.post("/api/items/\(itemId)/play", body: StartSessionRequest.ios(deviceId: deviceId, deviceModel: deviceModel, forceTranscode: forceTranscode))
    }

    public func updateProgress(itemId: String, update: MediaProgressUpdate) async throws {
        _ = try await client.patch("/api/me/progress/\(itemId)", body: update) as EmptyResponse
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

    public func closeSession(sessionId: String, body: SessionSyncBody) async throws {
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
