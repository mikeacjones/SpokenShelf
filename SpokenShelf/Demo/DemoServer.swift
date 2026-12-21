import Foundation
import ShelfCore
import ShelfPhoneCore

/// An in-process AudiobookShelf 2.38 server for the demo library.
///
/// `DemoURLProtocol` hands it every request for `DemoMode.host`; it answers
/// from the bundled fixtures with the same JSON shapes the real server sends.
/// Progress, bookmarks and playback sessions are kept in memory behind a
/// lock, so a write is visible to later reads in the same process.
///
/// AVPlayer and background `URLSession`s never consult custom URL protocols,
/// so audio for those goes through `localFileURL(for:)` instead.
enum DemoServer {
    static let catalog = DemoCatalog.load()
    private static let store = DemoStore(DemoState(catalog: catalog))

    // MARK: - Public API

    /// Inserts the demo protocol first in `configuration.protocolClasses`.
    /// It only claims requests for the demo host, so other requests on the
    /// same session are unaffected.
    static func register(in configuration: URLSessionConfiguration) {
        var classes = configuration.protocolClasses ?? []
        classes.removeAll { ObjectIdentifier($0) == ObjectIdentifier(DemoURLProtocol.self) }
        classes.insert(DemoURLProtocol.self, at: 0)
        configuration.protocolClasses = classes
    }

    /// Restores progress, bookmarks and sessions to the fixture state.
    static func reset() {
        store.write { $0 = DemoState(catalog: catalog) }
        DemoCovers.clearCache()
    }

    /// The bundled audio file behind a demo track, content or download URL:
    /// `/api/items/:id/file/:ino`, `/api/items/:id/file/:ino/download` and
    /// `/public/session/:id/track/:index`. Nil for any other URL.
    static func localFileURL(for url: URL) -> URL? {
        guard DemoMode.isDemoURL(url) else { return nil }
        return audioFile(segments: segments(of: url))
    }

    // MARK: - Routing

    struct Request: Sendable {
        let method: String
        let segments: [String]
        let query: [String: String]
        let headers: [String: String]
        let body: Data?

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        func int(_ name: String) -> Int? { query[name].flatMap { Int($0) } }

        func flag(_ name: String) -> Bool {
            guard let v = query[name]?.lowercased() else { return false }
            return v == "1" || v == "true"
        }

        var jsonObject: [String: Any]? {
            body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }

        var jsonArray: [[String: Any]]? {
            body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
        }
    }

    private typealias Handler = @Sendable (Request, [String]) -> DemoResponse

    /// Routes in match order; `:x` captures a path segment.
    private static let routeTable: [(String, String, Handler)] = {
        let entries: [(String, String, Handler)] = [
            ("GET", "ping", { _, _ in .json(["success": true]) }),
            ("GET", "status", { _, _ in status() }),
            ("POST", "login", { r, _ in login(r) }),
            ("POST", "auth/refresh", { r, _ in refresh(r) }),
            ("POST", "logout", { _, _ in .ok }),
            ("GET", "api/items/:id/cover", { _, p in cover(p[0]) }),

            ("GET", "api/libraries", { _, _ in libraries() }),
            ("GET", "api/libraries/:id/items", { r, p in libraryItems(r, p[0]) }),
            ("GET", "api/libraries/:id/collections", { r, p in lists(r, p[0], playlists: false) }),
            ("GET", "api/libraries/:id/playlists", { r, p in lists(r, p[0], playlists: true) }),
            ("POST", "api/playlists", { r, _ in createList(r, playlist: true) }),
            ("PATCH", "api/playlists/:id", { r, p in updateList(r, p[0], playlist: true) }),
            ("DELETE", "api/playlists/:id", { _, p in deleteList(p[0], playlist: true) }),
            ("GET", "api/libraries/:id/filterdata", { _, p in filterData(p[0]) }),
            ("GET", "api/libraries/:id/search", { r, p in search(r, p[0]) }),

            ("GET", "api/items/:id", { r, p in item(r, p[0]) }),
            ("POST", "api/items/:id/play", { r, p in play(r, p[0]) }),

            ("GET", "api/me", { _, _ in me() }),
            ("GET", "api/me/progress", { _, _ in allProgress() }),
            ("PATCH", "api/me/progress/batch/update", { r, _ in batchProgress(r) }),
            ("PATCH", "api/me/progress/:id", { r, p in updateProgress(r, p[0]) }),
            ("GET", "api/me/series/:id/remove-from-continue-listening", { _, p in hideSeries(p[0], hidden: true) }),
            ("POST", "api/me/item/:id/bookmark", { r, p in createBookmark(r, p[0]) }),
            ("PATCH", "api/me/item/:id/bookmark", { r, p in updateBookmark(r, p[0]) }),
            ("DELETE", "api/me/item/:id/bookmark/:time", { _, p in deleteBookmark(p[0], time: p[1]) }),

            ("POST", "api/session/local-all", { r, _ in syncLocalAll(r) }),
            ("POST", "api/session/:id/sync", { r, p in syncSession(r, p[0], closing: false) }),
            ("POST", "api/session/:id/close", { r, p in syncSession(r, p[0], closing: true) }),
        ]
        #if DEBUG
        let debugEntries: [(String, String, Handler)] = [
            ("GET", "public/session/:sid/track/:index", { r, _ in serveAudio(r) }),
            ("GET", "api/libraries/:id", { _, p in library(p[0]) }),
            ("GET", "api/libraries/:id/authors", { _, p in authors(p[0]) }),
            ("GET", "api/libraries/:id/narrators", { _, p in narrators(p[0]) }),
            ("POST", "api/collections", { r, _ in createList(r, playlist: false) }),
            ("PATCH", "api/collections/:id", { r, p in updateList(r, p[0], playlist: false) }),
            ("DELETE", "api/collections/:id", { _, p in deleteList(p[0], playlist: false) }),
            ("PATCH", "api/items/:id/media", { r, p in updateMedia(r, p[0]) }),
            ("GET", "api/search/providers", { _, _ in matchProviders() }),
            ("GET", "api/search/books", { r, _ in searchBooks(r) }),
            ("GET", "api/items/:id/file/:ino", { r, _ in serveAudio(r) }),
            ("GET", "api/items/:id/file/:ino/download", { r, _ in serveAudio(r) }),
            ("GET", "api/me/progress/:id", { _, p in progress(p[0]) }),
            ("DELETE", "api/me/progress/:id", { _, p in deleteProgress(p[0]) }),
            ("GET", "api/me/progress/:id/remove-from-continue-listening", { _, p in hideProgress(p[0]) }),
            ("GET", "api/me/items-in-progress", { r, _ in itemsInProgress(r) }),
            ("GET", "api/me/series/:id/readd-to-continue-listening", { _, p in hideSeries(p[0], hidden: false) }),
            ("GET", "api/me/bookmarks", { _, _ in bookmarks() }),
            ("POST", "api/session/local", { r, _ in syncLocal(r) }),
        ]
        return entries + debugEntries
        #else
        return entries
        #endif
    }()

    private static let routes: [(method: String, pattern: [String], handler: Handler)] = routeTable.map {
        (method: $0.0, pattern: $0.1.split(separator: "/").map(String.init), handler: $0.2)
    }

    private static func segments(of url: URL) -> [String] {
        url.path.split(separator: "/").map(String.init)
    }

    private static func match(_ pattern: [String], _ segments: [String]) -> [String]? {
        guard pattern.count == segments.count else { return nil }
        var captures: [String] = []
        for (p, s) in zip(pattern, segments) {
            if p.hasPrefix(":") {
                captures.append(s)
            } else if p != s {
                return nil
            }
        }
        return captures
    }

    /// Answers one request. Called by `DemoURLProtocol` on a URL-loading
    /// thread; safe to call from any thread.
    static func respond(to urlRequest: URLRequest, body: Data?) -> DemoResponse {
        guard let url = urlRequest.url else { return .notFoundJSON("") }
        var query: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        let request = Request(
            method: (urlRequest.httpMethod ?? "GET").uppercased(),
            segments: segments(of: url),
            query: query,
            headers: urlRequest.allHTTPHeaderFields ?? [:],
            body: body
        )
        for route in routes where route.method == request.method || (route.method == "GET" && request.method == "HEAD") {
            guard let captures = match(route.pattern, request.segments) else { continue }
            if request.segments.first == "api", !isCover(request), !isAuthorized(request) {
                return .text("Unauthorized", status: 401)
            }
            return route.handler(request, captures)
        }
        return .notFoundJSON("\(request.method) \(url.path)")
    }

    private static func isCover(_ r: Request) -> Bool {
        r.segments.count == 4 && r.segments[1] == "items" && r.segments[3] == "cover"
    }

    /// Any bearer token is accepted (the demo has one user), but a request
    /// with none is refused like on a real server.
    private static func isAuthorized(_ r: Request) -> Bool {
        if let auth = r.header("Authorization"), auth.hasPrefix("Bearer "), auth.count > "Bearer ".count { return true }
        return r.query["token"]?.isEmpty == false
    }

    private static var now: Int64 { Date().demoMillis }

    // MARK: - Server and auth

    private static func status() -> DemoResponse {
        .json([
            "app": "audiobookshelf",
            "serverVersion": DemoCatalog.serverVersion,
            "isInit": true,
            "language": "en-us",
            "authMethods": ["local"],
            "authFormData": ["authLoginCustomMessage": ""],
        ])
    }

    private static func login(_ r: Request) -> DemoResponse {
        let body = r.jsonObject ?? [:]
        let username = (body["username"] as? String) ?? ""
        let password = (body["password"] as? String) ?? ""
        guard username.caseInsensitiveCompare(DemoMode.username) == .orderedSame, password == DemoMode.password else {
            return .text("Unauthorized", status: 401)
        }
        let includeRefresh = r.header("x-return-tokens")?.lowercased() == "true"
        return loginResponse(includeRefresh: includeRefresh)
    }

    private static func refresh(_ r: Request) -> DemoResponse {
        guard let token = r.header("x-refresh-token"), token.hasPrefix("demo-refresh-") else {
            return .text("Unauthorized", status: 401)
        }
        return loginResponse(includeRefresh: true)
    }

    private static func loginResponse(includeRefresh: Bool) -> DemoResponse {
        let (user, serial) = store.write { state -> ([String: Any], Int) in
            let serial = state.nextSerial()
            return (userJSON(state), serial)
        }
        var u = user
        u["accessToken"] = "demo-access-\(serial)"
        if includeRefresh { u["refreshToken"] = "demo-refresh-\(serial)" }
        return .json([
            "user": u,
            "userDefaultLibraryId": DemoCatalog.bookLibraryID,
            "serverSettings": serverSettings(),
            "ereaderDevices": [Any](),
            "Source": "docker",
        ])
    }

    private static func serverSettings() -> [String: Any] {
        [
            "id": "server-settings",
            "scannerFindCovers": false,
            "scannerParseSubtitle": false,
            "storeCoverWithItem": false,
            "storeMetadataWithItem": false,
            "metadataFileFormat": "json",
            "homeBookshelfView": 1,
            "bookshelfView": 1,
            "sortingIgnorePrefix": false,
            "sortingPrefixes": ["the", "a"],
            "chromecastEnabled": false,
            "dateFormat": "MM/dd/yyyy",
            "timeFormat": "HH:mm",
            "language": "en-us",
            "logLevel": 2,
            "version": DemoCatalog.serverVersion,
            "buildNumber": 1,
            "authLoginCustomMessage": NSNull(),
            "authActiveAuthMethods": ["local"],
            "timeZone": "UTC",
        ]
    }

    private static func userJSON(_ state: DemoState) -> [String: Any] {
        let user = catalog.user
        return [
            "id": user.id,
            "username": user.username,
            "email": NSNull(),
            "type": "user",
            "token": "demo-legacy-token",
            "mediaProgress": state.progress.values.sorted { $0.lastUpdate > $1.lastUpdate }.map { $0.json(userID: user.id) },
            "seriesHideFromContinueListening": state.hiddenSeries,
            "bookmarks": state.bookmarks.map(\.json),
            "isActive": true,
            "isLocked": false,
            "lastSeen": now,
            "createdAt": user.createdAt.demoMillis,
            "permissions": [
                "download": true, "update": allowsEditing, "delete": false, "upload": false,
                "accessAllLibraries": true, "accessAllTags": true, "accessExplicitContent": true,
            ],
            "librariesAccessible": [String](),
            "itemTagsSelected": [String](),
            "hasOpenIDLink": false,
        ]
    }

    // MARK: - Libraries

    private static func libraries() -> DemoResponse {
        .json(["libraries": catalog.libraries.map(catalog.libraryJSON)])
    }

    private static func findLibrary(_ id: String) -> DemoCatalog.Library? {
        catalog.libraries.first { $0.id == id }
    }

    #if DEBUG
    private static func library(_ id: String) -> DemoResponse {
        guard let lib = findLibrary(id) else { return .notFound }
        return .json(catalog.libraryJSON(lib))
    }
    #endif

    /// Books of a library: all of them for the book library, none for the
    /// podcast library.
    private static func books(in library: DemoCatalog.Library) -> [DemoCatalog.Book] {
        library.mediaType == "book" ? catalog.books : []
    }

    private static func compare(_ a: String, _ b: String) -> ComparisonResult {
        a.compare(b, options: [.caseInsensitive, .diacriticInsensitive, .numeric])
    }

    private static func libraryItems(_ r: Request, _ libraryID: String) -> DemoResponse {
        guard let lib = findLibrary(libraryID) else { return .notFound }
        let limit = max(0, r.int("limit") ?? 0)
        let page = max(0, r.int("page") ?? 0)
        let sort = r.query["sort"]
        let desc = r.flag("desc")
        var list = books(in: lib)
        #if DEBUG
        let filter = r.query["filter"].flatMap { $0.isEmpty ? nil : $0 }
        let progress = store.read { $0.progress }
        if let filter { list = list.filter { matches($0, filter: filter, progress: progress) } }
        #endif
        list = sorted(list, by: sort ?? "media.metadata.title", descending: desc)

        let total = list.count
        let pageItems: ArraySlice<DemoCatalog.Book>
        if limit > 0 {
            let start = min(page * limit, total)
            pageItems = list[start..<min(start + limit, total)]
        } else {
            pageItems = list[...]
        }
        #if DEBUG
        let results = pageItems.map { retitled(catalog.minifiedItem($0), id: $0.id) }
        #else
        let results = pageItems.map { catalog.minifiedItem($0) }
        #endif
        var json: [String: Any] = [
            "results": results,
            "total": total,
            "limit": limit,
            "page": page,
            "sortDesc": desc,
            "mediaType": lib.mediaType,
            "minified": r.flag("minified"),
            "collapseseries": false,
            "include": r.query["include"] ?? "",
            "offset": page * limit,
        ]
        if let sort { json["sortBy"] = sort }
        #if DEBUG
        if let filter { json["filterBy"] = filter }
        #endif
        return .json(json)
    }

    private static func sorted(_ list: [DemoCatalog.Book], by sort: String, descending: Bool) -> [DemoCatalog.Book] {
        func key(_ b: DemoCatalog.Book) -> (String?, Double?) {
            switch sort {
            case "media.metadata.authorName": return (b.authors.joined(separator: ", "), nil)
            case "media.metadata.authorNameLF": return (b.authors.map(DemoCatalog.lastFirst).joined(separator: ", "), nil)
            case "media.metadata.publishedYear": return (nil, Double(b.year) ?? 0)
            case "addedAt", "birthtimeMs", "mtimeMs": return (nil, Double(b.addedAt.demoMillis))
            // No "updatedAt": the real server does not order by it, and
            // answers such a request in an order of its own (here, by
            // title). The stand-in must not be kinder than the server.
            case "media.duration": return (nil, catalog.duration(of: b))
            case "size": return (nil, Double(catalog.size(of: b)))
            default: return (b.title, nil)
            }
        }
        let result = list.sorted { a, b in
            let (ka, kb) = (key(a), key(b))
            if let sa = ka.0, let sb = kb.0, compare(sa, sb) != .orderedSame {
                return compare(sa, sb) == .orderedAscending
            }
            if let da = ka.1, let db = kb.1, da != db { return da < db }
            return compare(a.title, b.title) == .orderedAscending
        }
        return descending ? result.reversed() : result
    }

    #if DEBUG
    /// `filter` is `group.value`, where value is base64 of the
    /// URI-encoded id or name, as the web client sends it.
    private static func matches(_ book: DemoCatalog.Book, filter: String, progress: [String: DemoState.Progress]) -> Bool {
        guard let dot = filter.firstIndex(of: ".") else { return true }
        let group = String(filter[..<dot])
        let raw = String(filter[filter.index(after: dot)...])
        let value = Data(base64Encoded: raw).flatMap { String(data: $0, encoding: .utf8) }.map { $0.removingPercentEncoding ?? $0 } ?? raw
        switch group {
        case "authors": return book.authors.contains { DemoCatalog.authorID($0) == value }
        case "series":
            if value == "no-series" { return book.series.isEmpty }
            return book.series.contains { DemoCatalog.seriesID($0.name) == value }
        case "narrators": return book.narrators.contains(value)
        case "genres": return book.genres.contains(value)
        case "progress":
            let p = progress[book.id]
            switch value {
            case "finished": return p?.isFinished == true
            case "not-finished": return p?.isFinished != true
            case "in-progress": return p.map { !$0.isFinished && $0.currentTime > 0 } ?? false
            case "not-started": return p == nil
            default: return true
            }
        default: return true
        }
    }

    private static func authors(_ libraryID: String) -> DemoResponse {
        guard let lib = findLibrary(libraryID) else { return .notFound }
        let all = lib.mediaType == "book" ? catalog.allAuthors() : []
        return .json(["authors": all
            .sorted { compare($0.name, $1.name) == .orderedAscending }
            .map { catalog.authorJSON(name: $0.name, books: $0.books) }])
    }

    private static func narrators(_ libraryID: String) -> DemoResponse {
        guard let lib = findLibrary(libraryID) else { return .notFound }
        let all = lib.mediaType == "book" ? catalog.allNarrators() : []
        return .json(["narrators": all
            .sorted { compare($0.name, $1.name) == .orderedAscending }
            .map { ["id": DemoCatalog.narratorID($0.name), "name": $0.name, "numBooks": $0.books.count] }])
    }
    #endif

    // MARK: Playlists and collections

    /// The demo user may not edit the library, as most accounts may not:
    /// collections are read-only, playlists are their own.
    private static let mayEditCollections = false

    private static func listJSON(_ list: DemoState.BookList) -> [String: Any] {
        let books = list.books.compactMap { catalog.book(id: $0) }
        var object: [String: Any] = [
            "id": list.id, "libraryId": list.libraryId, "name": list.name, "description": list.description ?? NSNull(),
            "lastUpdate": list.createdAt, "createdAt": list.createdAt,
        ]
        if list.isPlaylist {
            object["userId"] = catalog.user.id
            object["items"] = books.map { ["libraryItemId": $0.id, "episodeId": NSNull(), "libraryItem": catalog.minifiedItem($0)] }
        } else {
            object["cover"] = NSNull()
            object["coverFullPath"] = NSNull()
            object["books"] = books.map { catalog.minifiedItem($0) }
        }
        return object
    }

    private static func lists(_ r: Request, _ libraryID: String, playlists: Bool) -> DemoResponse {
        guard findLibrary(libraryID) != nil else { return .notFound }
        let list = store.read { $0.lists.filter { $0.libraryId == libraryID && $0.isPlaylist == playlists } }
        return .json([
            "results": list.map(listJSON),
            "total": list.count,
            "limit": max(0, r.int("limit") ?? 0),
            "page": max(0, r.int("page") ?? 0),
            "sortDesc": false,
            "minified": r.flag("minified"),
            "include": r.query["include"] ?? "",
        ])
    }

    /// The books named in a create or update body: `items` for a playlist,
    /// `books` for a collection. Nil when the body does not say.
    private static func books(in body: [String: Any], playlist: Bool) -> [String]? {
        playlist ? (body["items"] as? [[String: Any]])?.compactMap { $0["libraryItemId"] as? String } : body["books"] as? [String]
    }

    private static func createList(_ r: Request, playlist: Bool) -> DemoResponse {
        guard playlist || mayEditCollections else { return .text("Forbidden", status: 403) }
        let body = r.jsonObject ?? [:]
        guard let libraryID = body["libraryId"] as? String, findLibrary(libraryID) != nil, let name = body["name"] as? String, !name.isEmpty else {
            return .text(playlist ? "Invalid playlist data" : "Invalid collection data", status: 400)
        }
        let named = books(in: body, playlist: playlist) ?? []
        guard named.allSatisfy({ catalog.book(id: $0) != nil }) else {
            return .text(playlist ? "Invalid playlist data. Invalid items" : "Invalid collection data. Invalid books", status: 400)
        }
        if !playlist, named.isEmpty { return .text("Invalid collection data. No books", status: 400) }
        let created = now
        let list = store.write { state -> DemoState.BookList in
            let list = DemoState.BookList(id: "\(playlist ? "pl" : "col")-demo-\(state.nextSerial())", isPlaylist: playlist, libraryId: libraryID,
                                          name: name, description: body["description"] as? String, books: named, createdAt: created)
            state.lists.append(list)
            return list
        }
        return .json(listJSON(list))
    }

    private static func updateList(_ r: Request, _ id: String, playlist: Bool) -> DemoResponse {
        guard playlist || mayEditCollections else { return .text("Forbidden", status: 403) }
        let body = r.jsonObject ?? [:]
        let named = books(in: body, playlist: playlist)
        if let named, !named.allSatisfy({ catalog.book(id: $0) != nil }) { return .text("Invalid items", status: 400) }
        let updated = store.write { state -> DemoState.BookList? in
            guard let index = state.lists.firstIndex(where: { $0.id == id && $0.isPlaylist == playlist }) else { return nil }
            if let name = body["name"] as? String, !name.isEmpty { state.lists[index].name = name }
            if let named { state.lists[index].books = named }
            return state.lists[index]
        }
        guard let updated else { return .text(playlist ? "Playlist not found" : "Collection not found", status: 404) }
        return .json(listJSON(updated))
    }

    private static func deleteList(_ id: String, playlist: Bool) -> DemoResponse {
        guard playlist || mayEditCollections else { return .text("Forbidden", status: 403) }
        let found = store.write { state -> Bool in
            guard let index = state.lists.firstIndex(where: { $0.id == id && $0.isPlaylist == playlist }) else { return false }
            state.lists.remove(at: index)
            return true
        }
        return found ? .json(["success": true]) : .notFound
    }

    private static func filterData(_ libraryID: String) -> DemoResponse {
        guard let lib = findLibrary(libraryID) else { return .notFound }
        let list = books(in: lib)
        let isBook = lib.mediaType == "book"
        let authors = isBook ? catalog.allAuthors() : []
        let series = isBook ? catalog.allSeries() : []
        let narrators = isBook ? catalog.allNarrators() : []
        let decades = Set(list.compactMap { Int($0.year) }.map { String($0 / 10 * 10) })
        return .json([
            "authors": authors.sorted { compare($0.name, $1.name) == .orderedAscending }.map { ["id": DemoCatalog.authorID($0.name), "name": $0.name] },
            "genres": Set(list.flatMap(\.genres)).sorted(),
            "tags": Set(list.flatMap(\.tags)).sorted(),
            "series": series.sorted { compare($0.name, $1.name) == .orderedAscending }.map { ["id": DemoCatalog.seriesID($0.name), "name": $0.name] },
            "narrators": narrators.map(\.name).sorted(),
            "languages": list.isEmpty ? [String]() : ["English"],
            "publishers": Set(list.map(\.publisher)).sorted(),
            "publishedDecades": decades.sorted(),
            "bookCount": list.count,
            "authorCount": authors.count,
            "seriesCount": series.count,
            "podcastCount": 0,
            "numIssues": 0,
            "loadedAt": now,
        ])
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func search(_ r: Request, _ libraryID: String) -> DemoResponse {
        guard let lib = findLibrary(libraryID) else { return .notFound }
        let q = fold((r.query["q"] ?? "").trimmingCharacters(in: .whitespaces))
        let limit = max(1, r.int("limit") ?? 12)
        guard !q.isEmpty, lib.mediaType == "book" else {
            return .json(["book": [Any](), "narrators": [Any](), "tags": [Any](), "genres": [Any](), "series": [Any](), "authors": [Any]()])
        }
        let books = catalog.books.filter { b in
            ([b.title, b.subtitle ?? ""] + b.authors + b.narrators + b.series.map(\.name)).contains { fold($0).contains(q) }
        }
        let series = catalog.allSeries().filter { fold($0.name).contains(q) }
        let authors = catalog.allAuthors().filter { fold($0.name).contains(q) }
        let narrators = catalog.allNarrators().filter { fold($0.name).contains(q) }
        let genres = Dictionary(grouping: catalog.books.flatMap(\.genres).filter { fold($0).contains(q) }, by: { $0 })
        return .json([
            "book": books.prefix(limit).map { ["libraryItem": catalog.fullItem($0, expanded: true)] },
            "narrators": narrators.prefix(limit).map { ["name": $0.name, "numBooks": $0.books.count] },
            "tags": [Any](),
            "genres": genres.keys.sorted().prefix(limit).map { ["name": $0, "numItems": genres[$0]?.count ?? 0] },
            "series": series.prefix(limit).map {
                ["series": catalog.seriesJSON(name: $0.name, books: $0.books),
                 "books": $0.books.map { catalog.minifiedItem($0.book) }]
            },
            "authors": authors.prefix(limit).map { catalog.authorJSON(name: $0.name, books: $0.books) },
        ])
    }

    // MARK: - Items and audio

    private static func item(_ r: Request, _ id: String) -> DemoResponse {
        guard let book = catalog.book(id: id) else { return .notFound }
        #if DEBUG
        var json = retitled(catalog.fullItem(book, expanded: r.flag("expanded")), id: id)
        #else
        var json = catalog.fullItem(book, expanded: r.flag("expanded"))
        #endif
        if (r.query["include"] ?? "").split(separator: ",").contains("progress"),
           let p = store.read({ $0.progress[id] }) {
            json["userMediaProgress"] = p.json(userID: catalog.user.id)
        }
        return .json(json)
    }

    // MARK: - Fixing a match

    /// Whether the demo user may change books (`-demo-editing`).
    private static var allowsEditing: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-demo-editing")
        #else
        false
        #endif
    }

    #if DEBUG
    /// A book's JSON with the title a match gave it and the tags an edit
    /// gave it, if either was applied.
    private static func retitled(_ item: [String: Any], id: String) -> [String: Any] {
        let (title, tags) = store.read { ($0.titles[id], $0.tags[id]) }
        guard title != nil || tags != nil, var media = item["media"] as? [String: Any],
              var metadata = media["metadata"] as? [String: Any] else { return item }
        if let title { metadata["title"] = title }
        if let tags { media["tags"] = tags }
        media["metadata"] = metadata
        var item = item
        item["media"] = media
        return item
    }

    private static func matchProviders() -> DemoResponse {
        .json(["providers": ["books": [["value": "audible", "text": "Audible.com"], ["value": "google", "text": "Google Books"]]]])
    }

    /// Two made-up results for whatever was asked: the same book under a
    /// fuller title in two series, and another edition.
    private static func searchBooks(_ r: Request) -> DemoResponse {
        let title = r.query["title"] ?? ""
        let author = r.query["author"] ?? ""
        guard !title.isEmpty else { return .json([Any]()) }
        return .json([
            ["title": title, "author": author, "narrator": "Ben Voice", "publishedYear": "2009", "duration": 184, "matchConfidence": 0.62, "series": NSNull()],
            [
                "title": "\(title): The Complete Edition", "author": author, "narrator": "Ada Reader", "publishedYear": 2021,
                "publisher": "Demo Audio", "description": "<p>A matched description.</p>", "asin": "B0DEMO0001", "duration": 478,
                "matchConfidence": 0.96, "genres": ["Classics"], "series": [["series": "Collected Works", "sequence": "1"], ["series": "Collected Works: Novels", "sequence": "1"]],
            ],
        ])
    }

    private static func updateMedia(_ r: Request, _ id: String) -> DemoResponse {
        guard allowsEditing else { return .text("Forbidden", status: 403) }
        guard catalog.book(id: id) != nil else { return .notFound }
        let metadata = (r.jsonObject?["metadata"] as? [String: Any]) ?? [:]
        if let title = metadata["title"] as? String { store.write { $0.titles[id] = title } }
        if let tags = r.jsonObject?["tags"] as? [String] { store.write { $0.tags[id] = tags } }
        return .json(["updated": true])
    }
    #endif

    private static func cover(_ id: String) -> DemoResponse {
        // A copy of a book made for another account ("id~account") has
        // the book's own cover.
        guard let book = catalog.book(id: id.components(separatedBy: "~").first ?? id) else { return .notFound }
        let data = DemoCovers.jpeg(for: book)
        return DemoResponse(status: 200, headers: ["Content-Type": "image/jpeg", "Content-Length": String(data.count)], body: data)
    }

    /// Resolves the audio paths the server hands out to a bundled file.
    private static func audioFile(segments s: [String]) -> URL? {
        if s.count >= 5, s[0] == "api", s[1] == "items", s[3] == "file",
           s.count == 5 || (s.count == 6 && s[5] == "download"),
           let book = catalog.book(id: s[2]),
           let file = catalog.files(of: book).first(where: { $0.ino == s[4] }),
           let url = catalog.audioURL(key: file.key) {
            return url
        }
        if s.count == 5, s[0] == "public", s[1] == "session", s[3] == "track",
           let index = Int(s[4]),
           let itemID = store.read({ $0.sessions[s[2]]?.libraryItemId }),
           let book = catalog.book(id: itemID),
           let file = catalog.files(of: book).first(where: { $0.index == index }),
           let url = catalog.audioURL(key: file.key) {
            return url
        }
        return nil
    }

    #if DEBUG
    /// Serves a bundled audio file, honouring a single `Range: bytes=a-b`.
    private static func serveAudio(_ r: Request) -> DemoResponse {
        guard let file = audioFile(segments: r.segments), let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            return .notFound
        }
        var headers = ["Content-Type": "audio/mp4", "Accept-Ranges": "bytes"]
        if let range = r.header("Range"), range.hasPrefix("bytes=") {
            let parts = range.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                let total = data.count
                var start = Int(parts[0]) ?? 0
                var end = Int(parts[1]) ?? (total - 1)
                if parts[0].isEmpty, let suffix = Int(parts[1]) {
                    start = max(0, total - suffix)
                    end = total - 1
                }
                end = min(end, total - 1)
                guard start <= end, start < total else {
                    return DemoResponse(status: 416, headers: ["Content-Range": "bytes */\(total)"], body: Data())
                }
                headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                headers["Content-Length"] = String(end - start + 1)
                return DemoResponse(status: 206, headers: headers, body: data.subdata(in: start..<(end + 1)))
            }
        }
        headers["Content-Length"] = String(data.count)
        return DemoResponse(status: 200, headers: headers, body: r.method == "HEAD" ? Data() : data)
    }
    #endif

    private static func play(_ r: Request, _ id: String) -> DemoResponse {
        guard let book = catalog.book(id: id) else { return .notFound }
        let startedAt = now
        let (sessionID, current) = store.write { state -> (String, Double) in
            let sid = "play-demo-\(state.nextSerial())"
            state.sessions[sid] = .init(id: sid, libraryItemId: id, startedAt: startedAt)
            let p = state.progress[id]
            return (sid, p.map { $0.isFinished ? 0 : $0.currentTime } ?? 0)
        }
        let files = catalog.files(of: book)
        let full = catalog.fullItem(book, expanded: true)
        let metadata: Any = (full["media"] as? [String: Any])?["metadata"] ?? [String: Any]()
        let device = (r.jsonObject?["deviceInfo"] as? [String: Any]) ?? [:]
        let date = Date()
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(identifier: "UTC")
        day.dateFormat = "yyyy-MM-dd"
        let dateString = day.string(from: date)
        day.dateFormat = "EEEE"
        return .json([
            "id": sessionID,
            "userId": catalog.user.id,
            "libraryId": DemoCatalog.bookLibraryID,
            "libraryItemId": book.id,
            "bookId": "media-\(book.id)",
            "episodeId": NSNull(),
            "mediaType": "book",
            "mediaMetadata": metadata,
            "chapters": catalog.chaptersJSON(book),
            "displayTitle": book.title,
            "displayAuthor": book.authors.joined(separator: ", "),
            "coverPath": catalog.coverPath(of: book),
            "duration": catalog.duration(of: book),
            "playMethod": 0,
            "mediaPlayer": (r.jsonObject?["mediaPlayer"] as? String) ?? "unknown",
            "deviceInfo": [
                "id": "dev-demo",
                "userId": catalog.user.id,
                "deviceId": device["deviceId"] ?? "demo-device",
                "ipAddress": "127.0.0.1",
                "clientVersion": device["clientVersion"] ?? "",
                "manufacturer": device["manufacturer"] ?? "",
                "model": device["model"] ?? "",
                "clientName": device["clientName"] ?? "",
                "deviceName": "\(device["manufacturer"] ?? "") \(device["model"] ?? "")",
            ] as [String: Any],
            "serverVersion": DemoCatalog.serverVersion,
            "date": dateString,
            "dayOfWeek": day.string(from: date),
            "timeListening": 0,
            "startTime": current,
            "currentTime": current,
            "startedAt": startedAt,
            "updatedAt": startedAt,
            "audioTracks": files.map { catalog.trackJSON(book, $0) },
            "libraryItem": full,
        ])
    }

    // MARK: - Progress

    private static func me() -> DemoResponse {
        .json(store.read { userJSON($0) })
    }

    private static func allProgress() -> DemoResponse {
        let userID = catalog.user.id
        return .json(["mediaProgress": store.read { $0.progress.values.sorted { $0.lastUpdate > $1.lastUpdate } }.map { $0.json(userID: userID) }])
    }

    #if DEBUG
    private static func progress(_ id: String) -> DemoResponse {
        guard let p = store.read({ $0.progress[id] }) else { return .notFound }
        return .json(p.json(userID: catalog.user.id))
    }
    #endif

    private static func double(_ v: Any?) -> Double? {
        // A JSON true or false, and not a number that happens to be 0
        // or 1: to Swift every such number "is Bool", and with that
        // test a place of 0 was dropped, so a book marked unplayed
        // stayed where it was on the demo server.
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func bool(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return nil
    }

    private static func apply(_ payload: [String: Any], itemID: String, at time: Int64) {
        guard let book = catalog.book(id: itemID) else { return }
        let bookDuration = catalog.duration(of: book)
        let duration = double(payload["duration"])
        let currentTime = double(payload["currentTime"])
        let progress = double(payload["progress"])
        let isFinished = bool(payload["isFinished"])
        let hide = bool(payload["hideFromContinueListening"])
        store.write {
            $0.applyProgress(itemID: itemID, bookDuration: bookDuration, duration: duration, currentTime: currentTime,
                             progress: progress, isFinished: isFinished, hideFromContinueListening: hide, now: time)
        }
    }

    private static func updateProgress(_ r: Request, _ id: String) -> DemoResponse {
        guard catalog.book(id: id) != nil else { return .notFound }
        apply(r.jsonObject ?? [:], itemID: id, at: now)
        return .ok
    }

    private static func batchProgress(_ r: Request) -> DemoResponse {
        guard let updates = r.jsonArray else { return .text("Invalid request body", status: 400) }
        let time = now
        for update in updates {
            if let id = update["libraryItemId"] as? String { apply(update, itemID: id, at: time) }
        }
        return .ok
    }

    #if DEBUG
    private static func deleteProgress(_ id: String) -> DemoResponse {
        store.write { _ = $0.progress.removeValue(forKey: id) }
        return .ok
    }

    private static func hideProgress(_ id: String) -> DemoResponse {
        let user = store.write { state -> [String: Any] in
            state.progress[id]?.hideFromContinueListening = true
            return userJSON(state)
        }
        return .json(user)
    }

    private static func itemsInProgress(_ r: Request) -> DemoResponse {
        let limit = max(1, r.int("limit") ?? 25)
        let list = store.read { state in
            state.progress.values
                .filter { !$0.isFinished && !$0.hideFromContinueListening && ($0.currentTime > 0 || $0.progress > 0) }
                .sorted { $0.lastUpdate > $1.lastUpdate }
        }
        let items: [[String: Any]] = list.prefix(limit).compactMap { p in
            guard let book = catalog.book(id: p.libraryItemId) else { return nil }
            var item = catalog.minifiedItem(book)
            item["progressLastUpdate"] = p.lastUpdate
            return item
        }
        return .json(["libraryItems": items])
    }
    #endif

    private static func hideSeries(_ id: String, hidden: Bool) -> DemoResponse {
        let user = store.write { state -> [String: Any] in
            state.hiddenSeries.removeAll { $0 == id }
            if hidden { state.hiddenSeries.append(id) }
            return userJSON(state)
        }
        return .json(user)
    }

    // MARK: - Bookmarks

    #if DEBUG
    private static func bookmarks() -> DemoResponse {
        .json(["bookmarks": store.read { $0.bookmarks.map(\.json) }])
    }
    #endif

    private static func sameTime(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }

    private static func createBookmark(_ r: Request, _ id: String) -> DemoResponse {
        guard catalog.book(id: id) != nil else { return .notFound }
        let body = r.jsonObject ?? [:]
        guard let time = double(body["time"]) else { return .text("Invalid time", status: 400) }
        let title = (body["title"] as? String) ?? ""
        let created = now
        let bookmark = store.write { state -> DemoState.Bookmark in
            if let i = state.bookmarks.firstIndex(where: { $0.libraryItemId == id && sameTime($0.time, time) }) {
                state.bookmarks[i].title = title
                return state.bookmarks[i]
            }
            let b = DemoState.Bookmark(libraryItemId: id, title: title, time: time, createdAt: created)
            state.bookmarks.append(b)
            return b
        }
        return .json(bookmark.json)
    }

    private static func updateBookmark(_ r: Request, _ id: String) -> DemoResponse {
        let body = r.jsonObject ?? [:]
        guard let time = double(body["time"]) else { return .text("Invalid time", status: 400) }
        let title = (body["title"] as? String) ?? ""
        let updated = store.write { state -> DemoState.Bookmark? in
            guard let i = state.bookmarks.firstIndex(where: { $0.libraryItemId == id && sameTime($0.time, time) }) else { return nil }
            state.bookmarks[i].title = title
            return state.bookmarks[i]
        }
        guard let updated else { return .text("Bookmark not found", status: 404) }
        return .json(updated.json)
    }

    private static func deleteBookmark(_ id: String, time: String) -> DemoResponse {
        guard let t = Double(time) else { return .text("Invalid time", status: 400) }
        let removed = store.write { state -> Bool in
            let before = state.bookmarks.count
            state.bookmarks.removeAll { $0.libraryItemId == id && sameTime($0.time, t) }
            return state.bookmarks.count != before
        }
        return removed ? .ok : .text("Bookmark not found", status: 404)
    }

    // MARK: - Sessions

    /// Applies a session position to the item's progress. Reaching the last
    /// second of the book marks it finished.
    private static func applySession(itemID: String, currentTime: Double?, duration: Double?) {
        guard let currentTime, let book = catalog.book(id: itemID) else { return }
        let total = (duration ?? 0) > 0 ? duration! : catalog.duration(of: book)
        var payload: [String: Any] = ["currentTime": currentTime, "duration": total]
        if total > 0, currentTime >= total - 1 { payload["isFinished"] = true }
        apply(payload, itemID: itemID, at: now)
    }

    private static func syncSession(_ r: Request, _ id: String, closing: Bool) -> DemoResponse {
        guard let session = store.read({ $0.sessions[id] }) else { return .notFound }
        let body = r.jsonObject ?? [:]
        applySession(itemID: session.libraryItemId, currentTime: double(body["currentTime"]), duration: double(body["duration"]))
        if closing { store.write { _ = $0.sessions.removeValue(forKey: id) } }
        return .ok
    }

    #if DEBUG
    private static func syncLocal(_ r: Request) -> DemoResponse {
        guard let body = r.jsonObject, let itemID = body["libraryItemId"] as? String, catalog.book(id: itemID) != nil else {
            return .notFound
        }
        applySession(itemID: itemID, currentTime: double(body["currentTime"]), duration: double(body["duration"]))
        return .ok
    }
    #endif

    private static func syncLocalAll(_ r: Request) -> DemoResponse {
        let sessions = (r.jsonObject?["sessions"] as? [[String: Any]]) ?? []
        let results: [[String: Any]] = sessions.map { s in
            let id = (s["id"] as? String) ?? ""
            guard let itemID = s["libraryItemId"] as? String, catalog.book(id: itemID) != nil else {
                return ["id": id, "success": false, "error": "Library item not found"]
            }
            applySession(itemID: itemID, currentTime: double(s["currentTime"]), duration: double(s["duration"]))
            return ["id": id, "success": true, "progressSynced": true]
        }
        return .json(["results": results])
    }
}

/// One HTTP response from the demo server.
struct DemoResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func json(_ object: Any, status: Int = 200) -> DemoResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return DemoResponse(status: status, headers: ["Content-Type": "application/json; charset=utf-8", "Content-Length": String(data.count)], body: data)
    }

    static func text(_ text: String, status: Int = 200) -> DemoResponse {
        let data = Data(text.utf8)
        return DemoResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8", "Content-Length": String(data.count)], body: data)
    }

    /// `res.sendStatus(200)` on the real server.
    static let ok = text("OK")
    /// What the real server sends for a missing item, progress or session.
    static let notFound = text("Not Found", status: 404)

    /// For a route the demo server doesn't know.
    static func notFoundJSON(_ route: String) -> DemoResponse {
        json(["error": "Not Found", "route": route], status: 404)
    }
}

/// The demo server's mutable state behind a lock. `NSLock` rather than
/// `OSAllocatedUnfairLock` because route handlers return non-Sendable JSON
/// from inside the critical section.
final class DemoStore: @unchecked Sendable {
    private let lock = NSLock()
    private var state: DemoState

    init(_ state: DemoState) {
        self.state = state
    }

    func read<R>(_ body: (DemoState) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(state)
    }

    func write<R>(_ body: (inout DemoState) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }
}
