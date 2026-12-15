import AVFoundation
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The demo server, exercised through a real `URLSession` with the demo
/// protocol registered, and decoded with the app's own model types.
final class DemoServerTests: XCTestCase {
    private let libraryID = DemoCatalog.bookLibraryID
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        DemoServer.reset()
        let config = URLSessionConfiguration.ephemeral
        DemoServer.register(in: config)
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        DemoServer.reset()
        super.tearDown()
    }

    private var client: APIClient {
        APIClient(baseURL: DemoMode.baseURL, token: "demo-access-test", session: session, decoder: JSONDecoder(), encoder: JSONEncoder())
    }

    private var service: LibraryService { LibraryService(client: client) }

    /// Sends a request to the demo host and returns status and body.
    private func send(_ method: String, _ path: String, json: Any? = nil, authorized: Bool = true, headers: [String: String] = [:]) async throws -> (Int, Data, HTTPURLResponse) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: DemoMode.baseURLString + path)))
        request.httpMethod = method
        if authorized { request.setValue("Bearer demo-access-test", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (http.statusCode, data, http)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Server and auth

    func test_pingStatusAndLogin() async throws {
        let (pingStatus, ping, _) = try await send("GET", "/ping", authorized: false)
        XCTAssertEqual(pingStatus, 200)
        XCTAssertEqual(try jsonObject(ping)["success"] as? Bool, true)

        let (_, status, _) = try await send("GET", "/status", authorized: false)
        XCTAssertEqual(try jsonObject(status)["serverVersion"] as? String, "2.38.0")

        let (code, data, _) = try await send(
            "POST", "/login",
            json: ["username": DemoMode.username, "password": DemoMode.password],
            authorized: false, headers: ["x-return-tokens": "true"]
        )
        XCTAssertEqual(code, 200)
        let login = try JSONDecoder().decode(LoginResponse.self, from: data)
        XCTAssertEqual(login.user.username, DemoMode.username)
        XCTAssertNotNil(login.user.accessToken)
        let refresh = try XCTUnwrap(login.user.refreshToken)

        let (refreshCode, refreshed, _) = try await send("POST", "/auth/refresh", json: [String: Any](), authorized: false, headers: ["x-refresh-token": refresh])
        XCTAssertEqual(refreshCode, 200)
        XCTAssertNotEqual(try JSONDecoder().decode(LoginResponse.self, from: refreshed).user.accessToken, login.user.accessToken)

        let (badCode, _, _) = try await send("POST", "/login", json: ["username": "demo", "password": "wrong"], authorized: false)
        XCTAssertEqual(badCode, 401)
        let (logoutCode, _, _) = try await send("POST", "/logout", json: [String: Any](), authorized: false, headers: ["x-refresh-token": refresh])
        XCTAssertEqual(logoutCode, 200)
    }

    func test_apiNeedsABearerTokenAndUnknownRoutesAre404JSON() async throws {
        let (unauthorized, _, _) = try await send("GET", "/api/me", authorized: false)
        XCTAssertEqual(unauthorized, 401)

        let (code, data, http) = try await send("GET", "/api/does-not-exist")
        XCTAssertEqual(code, 404)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8")
        XCTAssertNotNil(try jsonObject(data)["error"])

        let (missingItem, _, _) = try await send("GET", "/api/items/li-nope")
        XCTAssertEqual(missingItem, 404)
    }

    func test_requestsToOtherHostsAreNotClaimed() {
        XCTAssertTrue(DemoURLProtocol.canInit(with: URLRequest(url: URL(string: "https://demo.spokenshelf.invalid/ping")!)))
        XCTAssertFalse(DemoURLProtocol.canInit(with: URLRequest(url: URL(string: "https://example.com/ping")!)))
    }

    // MARK: - Library

    func test_librariesIncludeABookAndAPodcastLibrary() async throws {
        let libraries = try await service.libraries()
        XCTAssertEqual(libraries.map(\.mediaType), ["book", "podcast"])
        XCTAssertEqual(libraries.filter { !$0.isPodcast }.map(\.id), [libraryID])

        let podcastID = try XCTUnwrap(libraries.first(where: \.isPodcast)?.id)
        let podcastItems = try await service.itemsPage(libraryId: podcastID, limit: 100, page: 0)
        XCTAssertEqual(podcastItems.total, 0)
    }

    func test_itemsPageThroughTheWholeLibrary() async throws {
        var seen: [String] = []
        var page = 0
        while true {
            let resp = try await service.itemsPage(libraryId: libraryID, limit: 7, page: page, sort: "media.metadata.title", desc: false)
            XCTAssertEqual(resp.total, 40)
            XCTAssertEqual(resp.limit, 7)
            XCTAssertEqual(resp.page, page)
            if resp.results.isEmpty { break }
            XCTAssertLessThanOrEqual(resp.results.count, 7)
            seen += resp.results.map(\.id)
            page += 1
        }
        XCTAssertEqual(page, 6, "40 books in pages of 7 is 6 pages")
        XCTAssertEqual(seen.count, 40)
        XCTAssertEqual(Set(seen).count, 40, "no book appears on two pages")

        let all = try await service.itemsPage(libraryId: libraryID, limit: 0, page: 0, sort: "media.metadata.title", desc: false)
        XCTAssertEqual(all.results.count, 40, "limit 0 returns everything")
        XCTAssertEqual(all.results.map(\.id), seen, "pages concatenate to the unpaged order")
    }

    func test_itemsSortOrders() async throws {
        let byTitle = try await service.itemsPage(libraryId: libraryID, limit: 0, page: 0, sort: "media.metadata.title", desc: false).results.map(\.title)
        XCTAssertEqual(byTitle.first, "A Christmas Carol")
        XCTAssertEqual(byTitle, byTitle.sorted { $0.compare($1, options: [.caseInsensitive, .diacriticInsensitive, .numeric]) == .orderedAscending })

        let desc = try await service.itemsPage(libraryId: libraryID, limit: 0, page: 0, sort: "media.metadata.title", desc: true).results.map(\.title)
        XCTAssertEqual(desc, byTitle.reversed())

        let newest = try await service.itemsPage(libraryId: libraryID, limit: 3, page: 0).results
        XCTAssertEqual(newest.first?.id, "li-a-christmas-carol")
        XCTAssertEqual(newest.map(\.addedAt), newest.map(\.addedAt).sorted(by: >))

        let byAuthor = try await service.itemsPage(libraryId: libraryID, limit: 0, page: 0, sort: "media.metadata.authorName", desc: false).results
        XCTAssertEqual(byAuthor.first?.authorName, "Agatha Christie")

        let byDuration = try await service.itemsPage(libraryId: libraryID, limit: 0, page: 0, sort: "media.duration", desc: false).results.map(\.duration)
        XCTAssertEqual(byDuration, byDuration.sorted())

        // As the real server: "updatedAt" is not an order it knows, and
        // it answers in its default one, by title.
        let byUpdate = try await service.itemsPage(libraryId: libraryID, limit: 0, page: 0, sort: "updatedAt", desc: false).results.map(\.title)
        XCTAssertEqual(byUpdate, byTitle)
    }

    func test_minifiedItemsCarryTheListingFields() async throws {
        let (_, data, _) = try await send("GET", "/api/libraries/\(libraryID)/items?limit=40&minified=1")
        let resp = try JSONDecoder().decode(PagedLibraryItemsResponse.self, from: data)
        let emile = try XCTUnwrap(resp.results.first { $0.id == "li-emile" })
        XCTAssertEqual(emile.title, "Émile, or On Education")
        let woggle = try XCTUnwrap(resp.results.first { $0.id == "li-the-woggle-bug-book" })
        XCTAssertEqual(woggle.seriesName, "Oz #2.5")
        XCTAssertTrue(woggle.coverAvailable)
        XCTAssertEqual(resp.results.first { $0.id == "li-emma" }?.shownTags, ["Book Club", "To Listen"])
        XCTAssertEqual(woggle.shownTags, [])

        let raw = try XCTUnwrap(try jsonObject(data)["results"] as? [[String: Any]])
        let metadata = try XCTUnwrap((raw.first { $0["id"] as? String == "li-the-time-machine" }?["media"] as? [String: Any])?["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["titleIgnorePrefix"] as? String, "Time Machine, The")
        XCTAssertEqual(metadata["authorNameLF"] as? String, "Wells, H. G.")
    }

    /// Without `-demo-editing` the demo user may not change books.
    func test_tagsCannotBeChangedWithoutEditing() async throws {
        let (status, _, _) = try await send("PATCH", "/api/items/li-emma/media", json: ["tags": ["Changed"]])
        XCTAssertEqual(status, 403)
        let emma = try await service.item(id: "li-emma")
        XCTAssertEqual(emma.shownTags, ["Book Club", "To Listen"])
    }

    func test_collectionsAuthorsNarratorsAndFilterData() async throws {
        let collections = try await service.lists(.collection, libraryID: libraryID)
        XCTAssertEqual(collections.count, 2)
        XCTAssertTrue(collections.allSatisfy { $0.bookIDs.count >= 5 })

        let (_, authorsData, _) = try await send("GET", "/api/libraries/\(libraryID)/authors")
        let authors = try XCTUnwrap(try jsonObject(authorsData)["authors"] as? [[String: Any]])
        let doyle = try XCTUnwrap(authors.first { $0["name"] as? String == "Arthur Conan Doyle" })
        XCTAssertEqual(doyle["numBooks"] as? Int, 6)

        let (_, narratorsData, _) = try await send("GET", "/api/libraries/\(libraryID)/narrators")
        let narrators = try XCTUnwrap(try jsonObject(narratorsData)["narrators"] as? [[String: Any]])
        XCTAssertTrue(narrators.contains { $0["name"] as? String == "LibriVox Volunteers" })

        let (_, filterData, _) = try await send("GET", "/api/libraries/\(libraryID)/filterdata")
        let filter = try jsonObject(filterData)
        XCTAssertEqual(filter["bookCount"] as? Int, 40)
        XCTAssertFalse((filter["genres"] as? [String] ?? []).isEmpty)
    }

    func test_searchFoldsCaseAndDiacritics() async throws {
        let (_, data, _) = try await send("GET", "/api/libraries/\(libraryID)/search?q=MISERABLES&limit=5")
        let result = try jsonObject(data)
        let books = try XCTUnwrap(result["book"] as? [[String: Any]])
        XCTAssertEqual(books.count, 1)
        let item = try JSONDecoder().decode(LibraryItem.self, from: JSONSerialization.data(withJSONObject: books[0]["libraryItem"]!))
        XCTAssertEqual(item.title, "Les Misérables")

        let (_, holmesData, _) = try await send("GET", "/api/libraries/\(libraryID)/search?q=holmes&limit=3")
        let holmes = try jsonObject(holmesData)
        XCTAssertEqual((holmes["book"] as? [Any])?.count, 3, "limit caps the books")
        XCTAssertEqual(((holmes["series"] as? [[String: Any]])?.first?["series"] as? [String: Any])?["name"] as? String, "Sherlock Holmes")
    }

    // MARK: - Items and playback

    func test_expandedMultiFileItemHasTwoTracksAndChaptersAcrossThem() async throws {
        let expanded = try await service.expandedItem(id: "li-the-adventures-of-sherlock-holmes")
        let tracks = try XCTUnwrap(expanded.media.tracks)
        XCTAssertEqual(tracks.map(\.index), [1, 2])
        XCTAssertEqual(tracks[1].startOffset ?? 0, tracks[0].duration, accuracy: 0.001)
        let duration = try XCTUnwrap(expanded.media.duration)
        XCTAssertEqual(duration, tracks[0].duration + tracks[1].duration, accuracy: 0.001)
        let chapters = try XCTUnwrap(expanded.media.chapters)
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters.last?.end ?? 0, duration, accuracy: 0.001)
        XCTAssertTrue(chapters.contains { $0.start < tracks[0].duration && $0.end > tracks[0].duration }, "a chapter spans the file boundary")
        XCTAssertEqual(tracks[0].fileExtension, "m4a")

        let plain = try await service.item(id: "li-emma", expanded: false)
        XCTAssertEqual(plain.title, "Emma")
    }

    func test_everyBookIsPlayable() async throws {
        for book in DemoServer.catalog.books {
            let expanded = try await service.expandedItem(id: book.id)
            let tracks = try XCTUnwrap(expanded.media.tracks, book.id)
            XCTAssertFalse(tracks.isEmpty, book.id)
            XCTAssertFalse(expanded.media.chapters?.isEmpty ?? true, book.id)
            for track in tracks {
                let url = try XCTUnwrap(service.contentURL(for: track))
                let local = try XCTUnwrap(DemoServer.localFileURL(for: url), book.id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: local.path), book.id)
            }
        }
    }

    func test_playbackSessionDecodesAndResumesFromProgress() async throws {
        let session = try await service.startPlaybackSession(itemId: "li-the-adventures-of-sherlock-holmes", deviceId: "test-device", deviceModel: "iPhone")
        XCTAssertEqual(session.libraryItemId, "li-the-adventures-of-sherlock-holmes")
        XCTAssertEqual(session.playMethod, PlaybackSession.directPlay)
        XCTAssertEqual(session.audioTracks.count, 2)
        XCTAssertEqual(session.currentTime ?? 0, 152, accuracy: 0.001)
        XCTAssertEqual(session.serverVersion, "2.38.0")

        // The token-free track URL the app builds for 2.22+ servers maps too.
        let publicURL = try XCTUnwrap(service.publicTrackURL(for: session.audioTracks[1], in: session))
        XCTAssertEqual(DemoServer.localFileURL(for: publicURL)?.lastPathComponent, "demo-audio-pride-and-prejudice.m4a")

        try await service.syncSession(sessionId: session.id, body: SessionSyncBody(currentTime: 200, timeListened: 48, duration: session.duration))
        var me = try await service.me()
        XCTAssertEqual(me.progressByItem["li-the-adventures-of-sherlock-holmes"]?.currentTime ?? 0, 200, accuracy: 0.001)

        try await service.closeSession(sessionId: session.id, body: SessionSyncBody(currentTime: session.duration, timeListened: 10, duration: session.duration))
        me = try await service.me()
        XCTAssertEqual(me.progressByItem["li-the-adventures-of-sherlock-holmes"]?.isFinished, true, "closing at the end finishes the book")

        let (closedAgain, _, _) = try await send("POST", "/api/session/\(session.id)/sync", json: ["currentTime": 1])
        XCTAssertEqual(closedAgain, 404, "a closed session is gone")
    }

    func test_localSessionsSync() async throws {
        let (code, _, _) = try await send("POST", "/api/session/local", json: ["id": "local-1", "libraryItemId": "li-emma", "currentTime": 42.0, "duration": 120.0])
        XCTAssertEqual(code, 200)
        let (allCode, data, _) = try await send("POST", "/api/session/local-all", json: ["sessions": [
            ["id": "local-2", "libraryItemId": "li-dracula", "currentTime": 12.0, "duration": 131.0],
            ["id": "local-3", "libraryItemId": "li-nope", "currentTime": 1.0, "duration": 1.0],
        ]])
        XCTAssertEqual(allCode, 200)
        let results = try XCTUnwrap(try jsonObject(data)["results"] as? [[String: Any]])
        XCTAssertEqual(results.map { $0["success"] as? Bool }, [true, false])

        let me = try await service.me()
        XCTAssertEqual(me.progressByItem["li-emma"]?.currentTime ?? 0, 42, accuracy: 0.001)
        XCTAssertEqual(me.progressByItem["li-dracula"]?.currentTime ?? 0, 12, accuracy: 0.001)
    }

    // MARK: - Progress and bookmarks

    func test_meReturnsFixtureProgressAndBookmarks() async throws {
        let me = try await service.me()
        XCTAssertEqual(me.username, DemoMode.username)
        let progress = me.progressByItem
        XCTAssertEqual(progress.count, 4)
        XCTAssertEqual(progress.values.filter(\.isFinished).count, 2)
        XCTAssertEqual(progress["li-pride-and-prejudice"]?.currentTime ?? 0, 96.5, accuracy: 0.001)

        let (_, data, _) = try await send("GET", "/api/me")
        XCTAssertEqual((try jsonObject(data)["bookmarks"] as? [Any])?.count, 2)

        let (_, inProgressData, _) = try await send("GET", "/api/me/items-in-progress")
        let items = try XCTUnwrap(try jsonObject(inProgressData)["libraryItems"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["id"] as? String }, ["li-pride-and-prejudice", "li-the-adventures-of-sherlock-holmes"])
    }

    func test_progressWriteIsVisibleToLaterReads() async throws {
        try await service.updateProgress(itemId: "li-persuasion", update: MediaProgressUpdate(duration: 120.0, currentTime: 60, progress: nil, isFinished: false))
        var me = try await service.me()
        let p = try XCTUnwrap(me.progressByItem["li-persuasion"])
        XCTAssertEqual(p.currentTime, 60, accuracy: 0.001)
        XCTAssertEqual(p.progress, 60 / 120.0, accuracy: 0.0001)

        let (_, data, _) = try await send("GET", "/api/me/progress/li-persuasion")
        XCTAssertEqual(try JSONDecoder().decode(MediaProgress.self, from: data).currentTime, 60, accuracy: 0.001)

        let (batchCode, _, _) = try await send("PATCH", "/api/me/progress/batch/update", json: [
            ["libraryItemId": "li-persuasion", "isFinished": true],
            ["libraryItemId": "li-dracula", "currentTime": 30, "duration": 131.082449],
        ])
        XCTAssertEqual(batchCode, 200)
        me = try await service.me()
        XCTAssertEqual(me.progressByItem["li-persuasion"]?.isFinished, true)
        XCTAssertEqual(me.progressByItem["li-persuasion"]?.progress, 1)
        XCTAssertEqual(me.progressByItem["li-dracula"]?.currentTime ?? 0, 30, accuracy: 0.001)

        DemoServer.reset()
        me = try await service.me()
        XCTAssertNil(me.progressByItem["li-persuasion"], "reset restores the fixture state")
    }

    func test_bookmarkCreateEditDelete() async throws {
        let path = "/api/me/item/li-emma/bookmark"
        let (createCode, created, _) = try await send("POST", path, json: ["time": 75.5, "title": "Harriet"])
        XCTAssertEqual(createCode, 200)
        XCTAssertEqual(try jsonObject(created)["title"] as? String, "Harriet")

        let (editCode, edited, _) = try await send("PATCH", path, json: ["time": 75.5, "title": "Harriet Smith"])
        XCTAssertEqual(editCode, 200)
        XCTAssertEqual(try jsonObject(edited)["title"] as? String, "Harriet Smith")

        var (_, list, _) = try await send("GET", "/api/me/bookmarks")
        var bookmarks = try XCTUnwrap(try jsonObject(list)["bookmarks"] as? [[String: Any]])
        XCTAssertEqual(bookmarks.filter { $0["libraryItemId"] as? String == "li-emma" }.compactMap { $0["title"] as? String }, ["Harriet Smith"])

        let (deleteCode, _, _) = try await send("DELETE", "\(path)/75.5")
        XCTAssertEqual(deleteCode, 200)
        (_, list, _) = try await send("GET", "/api/me/bookmarks")
        bookmarks = try XCTUnwrap(try jsonObject(list)["bookmarks"] as? [[String: Any]])
        XCTAssertFalse(bookmarks.contains { $0["libraryItemId"] as? String == "li-emma" })

        let (missingCode, _, _) = try await send("DELETE", "\(path)/75.5")
        XCTAssertEqual(missingCode, 404)
        let (missingEdit, _, _) = try await send("PATCH", path, json: ["time": 75.5, "title": "x"])
        XCTAssertEqual(missingEdit, 404)
    }

    // MARK: - Files

    func test_localFileURLMapping() throws {
        let base = DemoMode.baseURLString
        let book = try XCTUnwrap(DemoServer.catalog.book(id: "li-the-adventures-of-sherlock-holmes"))
        let files = DemoServer.catalog.files(of: book)
        XCTAssertEqual(
            DemoServer.localFileURL(for: URL(string: "\(base)/api/items/\(book.id)/file/\(files[0].ino)")!)?.lastPathComponent,
            "demo-audio-pride-and-prejudice.m4a"
        )
        XCTAssertEqual(
            DemoServer.localFileURL(for: URL(string: "\(base)/api/items/\(book.id)/file/\(files[1].ino)/download")!)?.lastPathComponent,
            "demo-audio-pride-and-prejudice.m4a"
        )
        XCTAssertNil(DemoServer.localFileURL(for: URL(string: "\(base)/api/items/\(book.id)/file/999999")!))
        XCTAssertNil(DemoServer.localFileURL(for: URL(string: "\(base)/api/items/\(book.id)/cover")!))
        XCTAssertNil(DemoServer.localFileURL(for: URL(string: "https://example.com/api/items/\(book.id)/file/\(files[0].ino)")!))
    }

    func test_trackDownloadServesTheAudioBytesAndRanges() async throws {
        let book = try XCTUnwrap(DemoServer.catalog.book(id: "li-pride-and-prejudice"))
        let file = try XCTUnwrap(DemoServer.catalog.files(of: book).first)
        let path = "/api/items/\(book.id)/file/\(file.ino)"
        let local = try XCTUnwrap(DemoServer.localFileURL(for: URL(string: DemoMode.baseURLString + path)!))
        let expected = try Data(contentsOf: local)

        let (code, data, http) = try await send("GET", path)
        XCTAssertEqual(code, 200)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), "audio/mp4")
        XCTAssertEqual(data, expected)

        let (rangeCode, slice, _) = try await send("GET", path, headers: ["Range": "bytes=100-199"])
        XCTAssertEqual(rangeCode, 206)
        XCTAssertEqual(slice, expected.subdata(in: 100..<200))

        let (downloadURL, response) = try await session.download(for: {
            var r = URLRequest(url: URL(string: DemoMode.baseURLString + path + "/download")!)
            r.setValue("Bearer demo-access-test", forHTTPHeaderField: "Authorization")
            return r
        }())
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: downloadURL), expected)
    }

    func test_bundledAudioDurationsMatchTheCatalog() async throws {
        for (key, source) in DemoServer.catalog.audio {
            let url = try XCTUnwrap(DemoServer.catalog.audioURL(key: key), key)
            let duration = try await AVURLAsset(url: url).load(.duration).seconds
            XCTAssertEqual(duration, source.duration, accuracy: 0.5, key)
        }
    }

    func test_everyBookHasACover() async throws {
        // Drawn, not bundled: every book's is a real picture, the same
        // each time, and no two books' are the same.
        var seen = Set<Data>()
        for book in DemoServer.catalog.books {
            let data = DemoCovers.jpeg(for: book)
            XCTAssertNotNil(UIImage(data: data), book.id)
            XCTAssertEqual(data, DemoCovers.jpeg(for: book), book.id)
            XCTAssertTrue(seen.insert(data).inserted, book.id)
        }
        XCTAssertNil(DemoCatalog.bundle.urls(forResourcesWithExtension: "jpg", subdirectory: nil)?.first { $0.lastPathComponent.hasPrefix("demo-cover-") },
                     "no cover files in the bundle")
        let coverURL = try XCTUnwrap(service.coverURL(itemId: "li-emile"))
        var request = URLRequest(url: coverURL.appending(queryItems: [URLQueryItem(name: "width", value: "400"), URLQueryItem(name: "format", value: "jpeg")]))
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "covers need no token")
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(image.size.width * image.scale, 600)
        XCTAssertEqual(image.size.height * image.scale, 600, "square, as covers are shown")
    }

    func test_fixturesStayUnderTheSizeBudget() throws {
        let bundle = DemoCatalog.bundle
        let urls = try FileManager.default.contentsOfDirectory(at: bundle.bundleURL, includingPropertiesForKeys: [.fileSizeKey])
        let demoFiles = urls.filter { $0.lastPathComponent.hasPrefix("demo-") }
        // One clip and the catalogue. The demo is there to try the app
        // with, and should cost the people who never open it very little.
        XCTAssertEqual(Set(demoFiles.map(\.lastPathComponent)), ["demo-audio-pride-and-prejudice.m4a", "demo-catalog.json"])
        XCTAssertFalse(urls.contains { $0.pathExtension == "md" }, "notes for readers of the repository stay out of the bundle")
        let total = try demoFiles.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        XCTAssertGreaterThan(total, 0)
        XCTAssertLessThan(total, 600 * 1024, "demo fixtures add \(total) bytes")
    }

    func test_catalogCoversTheRequiredVariety() {
        let catalog = DemoServer.catalog
        XCTAssertEqual(catalog.books.count, 40)
        XCTAssertTrue(catalog.books.contains { $0.title.hasPrefix("The ") })
        XCTAssertTrue(catalog.books.contains { $0.title.contains("'") })
        XCTAssertTrue(catalog.books.contains { $0.title.unicodeScalars.contains { !$0.isASCII } })
        XCTAssertTrue(catalog.books.contains { $0.audio.count == 2 })
        XCTAssertTrue(catalog.books.contains { $0.series.contains { $0.sequence.contains(".") } })
        XCTAssertTrue(catalog.allAuthors().filter { $0.books.count > 1 }.count >= 5)
        XCTAssertEqual(catalog.collections.count, 2)
    }
}
