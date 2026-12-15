import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Hostile and broken inputs: a server that misbehaves, local files that
/// were tampered with, and callers racing each other. Everything here runs
/// against the stubbed `OfflineURLProtocol`.

// MARK: - Auth under a misbehaving server

@MainActor
final class AdversarialAuthTests: XCTestCase {
    override func tearDown() async throws {
        OfflineURLProtocol.reset()
    }

    private func makeAuth(access: String? = "access-old", refresh: String? = "refresh-1", password: String? = nil) throws -> (AuthStore, Keychain) {
        let keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        try keychain.set("https://offline.example.com", for: Keychain.Key.serverURL)
        try keychain.set("mjones", for: Keychain.Key.username)
        if let access { try keychain.set(access, for: Keychain.Key.accessToken) }
        if let refresh { try keychain.set(refresh, for: Keychain.Key.refreshToken) }
        if let password { try keychain.set(password, for: Keychain.Key.password) }
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain), clientFactory: offlineClient)
        auth.state = .signedIn(user: AuthUser(id: "user-1", username: "mjones", type: nil))
        return (auth, keychain)
    }

    private nonisolated static func tokens(access: String, refresh: String) -> Data {
        Data(#"{"user": {"id": "user-1", "username": "mjones", "accessToken": "\#(access)", "refreshToken": "\#(refresh)"}}"#.utf8)
    }

    private nonisolated static let me = Data(#"{"id": "user-1", "username": "mjones"}"#.utf8)

    private func requests(to path: String) -> Int {
        OfflineURLProtocol.receivedRequests.filter { $0.url?.path == path }.count
    }

    func test_manyConcurrentRequestsBehindADeadTokenRefreshExactlyOnce() async throws {
        let (auth, keychain) = try makeAuth()
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/auth/refresh":
                // A rotated refresh token is single-use: a second refresh
                // with the old one would be rejected by a real server.
                guard request.value(forHTTPHeaderField: "x-refresh-token") == "refresh-1" else { return (401, Data()) }
                Thread.sleep(forTimeInterval: 0.05)
                return (200, Self.tokens(access: "access-new", refresh: "refresh-2"))
            default:
                let ok = request.value(forHTTPHeaderField: "Authorization") == "Bearer access-new"
                return ok ? (200, Self.me) : (401, Data())
            }
        }
        let client = auth.client

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<25 {
                group.addTask { let _: AuthUser = try await client.get("/api/me") }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(requests(to: "/auth/refresh"), 1)
        XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-2")
        XCTAssertEqual(auth.state, .signedIn(user: AuthUser(id: "user-1", username: "mjones", type: nil)))
    }

    func test_serverThatRejectsTheFreshTokenToo_isRetriedOnceNotForever() async throws {
        let (auth, _) = try makeAuth()
        OfflineURLProtocol.handler = { request in
            request.url?.path == "/auth/refresh" ? (200, Self.tokens(access: "access-new", refresh: "refresh-2")) : (401, Data())
        }

        do {
            let _: AuthUser = try await auth.client.get("/api/me")
            XCTFail("Expected a 401")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 401)
        }

        XCTAssertEqual(requests(to: "/api/me"), 2, "original request plus one retry")
        XCTAssertEqual(requests(to: "/auth/refresh"), 1)
    }

    func test_refreshOutageDoesNotSignTheUserOutOrDropTokens() async throws {
        for failure in [500, 502, 429] {
            OfflineURLProtocol.reset()
            let (auth, keychain) = try makeAuth()
            OfflineURLProtocol.handler = { request in
                request.url?.path == "/auth/refresh" ? (failure, Data("upstream down".utf8)) : (401, Data())
            }

            let _: AuthUser? = try? await auth.client.get("/api/me")

            XCTAssertNotEqual(auth.state, .signedOut, "HTTP \(failure) from refresh is not a rejection")
            XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-1")
        }
    }

    func test_refreshNetworkFailureKeepsTheSession() async throws {
        let (auth, keychain) = try makeAuth()
        // No handler and no status: every request fails at the transport.
        let _: AuthUser? = try? await auth.client.get("/api/me")
        XCTAssertNotEqual(auth.state, .signedOut)
        XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-1")
    }

    func test_garbageRefreshResponsesAreNotTreatedAsTokens() async throws {
        let bodies = [
            "",
            "<html>502 Bad Gateway</html>",
            "{}",
            #"{"user": {"id": "u", "username": "mjones"}}"#,
            #"{"user": {"id": "u", "username": "mjones", "accessToken": "", "refreshToken": ""}}"#,
            #"{"user": {"id": "u", "username": "mjones", "accessToken": null, "token": null}}"#,
            #"{"user": {"id": 5, "username": ["x"], "accessToken": {"a": 1}}}"#,
        ]
        for body in bodies {
            OfflineURLProtocol.reset()
            let (auth, keychain) = try makeAuth()
            OfflineURLProtocol.handler = { request in
                request.url?.path == "/auth/refresh" ? (200, Data(body.utf8)) : (401, Data())
            }

            let _: AuthUser? = try? await auth.client.get("/api/me")

            XCTAssertEqual(auth.token, "access-old", "body: \(body)")
            XCTAssertEqual(keychain.get(Keychain.Key.refreshToken), "refresh-1", "body: \(body)")
            XCTAssertLessThanOrEqual(requests(to: "/api/me"), 1, "nothing to retry with, body: \(body)")
        }
    }

    func test_signOutDuringARefreshIsNotUndoneWhenTheRefreshLands() async throws {
        let (auth, keychain) = try makeAuth(password: "hunter2")
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/auth/refresh":
                Thread.sleep(forTimeInterval: 0.3)
                return (200, Self.tokens(access: "access-new", refresh: "refresh-2"))
            case "/logout": return (200, Data("{}".utf8))
            default: return (401, Data())
            }
        }
        let client = auth.client
        let inFlight = Task { let _: AuthUser? = try? await client.get("/api/me") }
        for _ in 0..<100 where requests(to: "/auth/refresh") == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(requests(to: "/auth/refresh"), 1, "refresh should be in flight")

        auth.signOut()
        await inFlight.value

        XCTAssertEqual(auth.state, .signedOut)
        XCTAssertNil(auth.token, "a refresh that finishes after sign-out must not restore the session")
        XCTAssertNil(keychain.get(Keychain.Key.refreshToken))
        XCTAssertNil(keychain.get(Keychain.Key.password))
    }

    func test_loginResponseWithoutAnyTokenFailsCleanly() async throws {
        let (auth, keychain) = try makeAuth(access: nil, refresh: nil)
        auth.state = .signedOut
        OfflineURLProtocol.handler = { _ in (200, Data(#"{"user": {"id": "u", "username": "mjones"}}"#.utf8)) }

        await auth.signIn(url: "https://offline.example.com", username: "mjones", password: "pw")

        XCTAssertEqual(auth.state, .signedOut)
        XCTAssertNotNil(auth.lastError)
        XCTAssertNil(auth.token)
        XCTAssertNil(keychain.get(Keychain.Key.refreshToken))
    }

    func test_failedSignInDoesNotLeaveAUsableSessionBehind() async throws {
        let (auth, _) = try makeAuth(access: nil, refresh: nil)
        auth.state = .signedOut
        OfflineURLProtocol.handler = { _ in (401, Data("Unauthorized".utf8)) }

        await auth.signIn(url: "https://offline.example.com", username: "mjones", password: "wrong")

        XCTAssertEqual(auth.state, .signedOut)
        XCTAssertNil(auth.token)
    }

    func test_tokenIsOnlyEverSentToTheConfiguredHost() throws {
        let client = APIClient.default(config: ServerConfig(url: "https://audiobooks.example.com", username: "u"), token: "tok")
        let service = LibraryService(client: client)
        let hostile = [
            "https://evil.example/steal",
            "//evil.example/steal",
            "/\\evil.example/steal",
            "@evil.example/steal",
            "/api/items/../../../../etc/passwd",
            "/api/items/x?token=1#frag",
            "",
        ]
        for contentUrl in hostile {
            let json = #"{"index": 1, "duration": 1, "contentUrl": \#(String(data: try JSONEncoder().encode(contentUrl), encoding: .utf8)!)}"#
            let track = try JSONDecoder().decode(AudioTrack.self, from: Data(json.utf8))
            if let url = service.contentURL(for: track) {
                XCTAssertEqual(url.host, "audiobooks.example.com", "contentUrl: \(contentUrl)")
                XCTAssertEqual(url.scheme, "https", "contentUrl: \(contentUrl)")
                XCTAssertNil(url.user, "contentUrl: \(contentUrl)")
            }
        }
    }
}

// MARK: - Hostile names and tampered download metadata

@MainActor
final class AdversarialDownloadTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func item(id: String, title: String) throws -> ShelfCore.LibraryItem {
        let object: [String: Any] = [
            "id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0,
            "media": ["id": "m", "metadata": ["title": title]],
        ]
        return try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func test_fileNamesFromHostileTitlesAndIDsStayInsideTheDownloadsFolder() throws {
        let titles = [
            "../../../Library/Preferences/evil", "..", ".", "/", "////", "\\..\\..", "a/b\\c:d*e?f\"g<h>i|j",
            String(repeating: "long title ", count: 200), String(repeating: "🎧", count: 300),
            "", "   ", "\n\t\0", ".hidden", "name\u{202E}3pm.exe", "con", "title\r\nSet-Cookie: x",
        ]
        let ids = ["abcdef123456", "../../etc", "a/b/c/d/e", "", "..", "\0\0\0", "id with spaces"]
        let exts = ["m4b", "../../x", "mp3/../../y", "", ".", String(repeating: "x", count: 500), "m4b\0.sh"]
        let root = tempDir.standardizedFileURL.path
        for title in titles {
            for id in ids {
                for ext in exts {
                    for part in [nil, 7] as [Int?] {
                        let name = DownloadManager.makeFileName(for: try item(id: id, title: title), ext: ext, part: part)
                        let context = "title=\(title.prefix(20).debugDescription) id=\(id.debugDescription) ext=\(ext.prefix(12).debugDescription)"
                        XCTAssertFalse(name.contains("/"), context)
                        XCTAssertFalse(name.contains("\0"), context)
                        XCTAssertFalse(name.isEmpty || name == "." || name == "..", context)
                        XCTAssertFalse(name.hasPrefix("."), "no hidden files: \(context)")
                        XCTAssertLessThanOrEqual(name.utf8.count, 255, "fits a file name: \(context)")
                        let resolved = tempDir.appendingPathComponent(name).standardizedFileURL
                        XCTAssertEqual(resolved.deletingLastPathComponent().path, root, context)
                    }
                }
            }
        }
    }

    func test_hostileNamesCanActuallyBeWrittenToDisk() throws {
        let cases: [(String, String, String)] = [
            (String(repeating: "🎧", count: 300), "abcdef123456", "m4b"),
            ("../../escape", "../../etc", "../../x"),
            ("", "", ""),
        ]
        for (title, id, ext) in cases {
            let name = DownloadManager.makeFileName(for: try item(id: id, title: title), ext: ext, part: 12)
            let url = tempDir.appendingPathComponent(name)
            XCTAssertNoThrow(try Data("x".utf8).write(to: url), name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func test_trackExtensionFromServerMetadataIsSanitised() throws {
        let cases: [(String?, String?, String)] = [
            (".mp3", nil, "mp3"), ("MP3", nil, "mp3"), ("../../../x", nil, "x"), ("/", "audio/mpeg", "mp3"),
            ("", "audio/flac", "flac"), (nil, nil, "m4b"), (".m4b/../../evil.sh", nil, "m4bevils"),
            (String(repeating: "z", count: 100), nil, String(repeating: "z", count: 8)), ("\0", nil, "m4b"),
        ]
        for (ext, mime, expected) in cases {
            var object: [String: Any] = ["index": 1, "duration": 1, "contentUrl": "/x"]
            if let ext { object["metadata"] = ["ext": ext] }
            if let mime { object["mimeType"] = mime }
            let track = try JSONDecoder().decode(AudioTrack.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(track.fileExtension, expected, "ext=\(String(describing: ext))")
        }
    }

    /// `downloads.json` sits in a folder the user can edit from the Files
    /// app, so its contents are untrusted when read back.
    func test_tamperedMetadataCannotReachFilesOutsideTheDownloadsFolder() throws {
        let downloads = tempDir.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let victim = tempDir.appendingPathComponent("victim.txt")
        try Data("keep me".utf8).write(to: victim)
        try Data("inside".utf8).write(to: downloads.appendingPathComponent("victim.txt"))

        let tampered = """
        [{
          "id": "evil", "title": "t", "author": "a", "duration": 10,
          "fileName": "../victim.txt", "remoteURL": "https://x/y?token=leak",
          "downloadedBytes": 1, "status": "completed", "startedAt": 0,
          "parts": [
            {"index": 1, "fileName": "../victim.txt", "startOffset": 0, "duration": 5, "downloadedBytes": 1, "state": "complete"},
            {"index": 2, "fileName": "/etc/hosts", "startOffset": 5, "duration": 5, "downloadedBytes": 1, "state": "complete"}
          ]
        }]
        """
        try Data(tampered.utf8).write(to: downloads.appendingPathComponent("downloads.json"))

        let store = DownloadStore(directory: downloads)
        let record = try XCTUnwrap(store.record(for: "evil"))
        let root = downloads.standardizedFileURL.path
        for part in record.resolvedParts {
            XCTAssertEqual(store.localURL(for: part).standardizedFileURL.deletingLastPathComponent().path, root)
        }
        XCTAssertEqual(store.localURL(for: record).standardizedFileURL.deletingLastPathComponent().path, root)
        for track in store.localTracks(for: "evil") ?? [] {
            XCTAssertEqual(track.url.standardizedFileURL.deletingLastPathComponent().path, root)
        }

        store.remove(id: "evil")

        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "keep me", "a file outside the folder survives removal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/etc/hosts"))
    }

    func test_corruptOrHostileMetadataFilesLoadWithoutCrashing() throws {
        let payloads = [
            "", "null", "{}", "[", "[null]", "[[]]", "not json at all", String(repeating: "[", count: 5_000),
            #"[{"id": "a"}]"#,
            #"[{"id":"dup","title":"1","author":"","duration":1,"fileName":"a","remoteURL":"","downloadedBytes":0,"status":"completed","startedAt":0},{"id":"dup","title":"2","author":"","duration":1,"fileName":"b","remoteURL":"","downloadedBytes":0,"status":"completed","startedAt":0}]"#,
            #"[{"id":"x","title":"t","author":"","duration":-5,"fileName":"","remoteURL":"::::","downloadedBytes":-9,"totalBytes":0,"status":"completed","startedAt":0,"parts":[]}]"#,
            #"[{"id":"x","title":"t","author":"","duration":1e308,"fileName":"a","remoteURL":"","downloadedBytes":9223372036854775807,"totalBytes":1,"status":"nonsense","startedAt":0}]"#,
        ]
        for (i, payload) in payloads.enumerated() {
            let dir = tempDir.appendingPathComponent("case-\(i)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(payload.utf8).write(to: dir.appendingPathComponent("downloads.json"))
            let store = DownloadStore(directory: dir)
            for record in store.records.values {
                XCTAssertTrue((0...1).contains(record.progress), "progress stays a fraction")
                _ = store.localTracks(for: record.id)
                _ = store.isComplete(record.id)
                store.remove(id: record.id)
            }
            let progress = PlaybackProgressStore(directory: dir)
            try Data(payload.utf8).write(to: dir.appendingPathComponent("playback-progress.json"))
            _ = PlaybackProgressStore(directory: dir).pendingRecords
            _ = progress.records
        }
    }

    func test_taskTagRejectsGarbage() {
        for garbage in ["", "|", "||", "abc|", "abc|x", "abc|1.5", "|5", "abc|99999999999999999999999", "abc| 1"] {
            if let tag = TaskTag(garbage) {
                XCTAssertFalse(tag.recordID.isEmpty, garbage)
            }
        }
        XCTAssertNil(TaskTag("abc|"))
        XCTAssertNil(TaskTag("abc|x"))
        XCTAssertNil(TaskTag("|5"), "an empty record id matches nothing")
    }
}

// MARK: - Player fed nonsense

@MainActor
final class AdversarialPlayerTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        OfflineURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private nonisolated static let book = Data("""
    {"id": "book-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0,
     "media": {"id": "m1", "metadata": {"title": "Book"}, "duration": 100, "chapters": []}}
    """.utf8)

    private func engine(sessionJSON: String) async throws -> PlayerEngine {
        let session = Data(sessionJSON.utf8)
        OfflineURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/items/book-1": return (200, Self.book)
            case "/api/items/book-1/play": return (200, session)
            default: return (200, Data("{}".utf8))
            }
        }
        let service = LibraryService(client: offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t"))
        let engine = PlayerEngine(service: { service }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent(UUID().uuidString))
        let item = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: Self.book)
        await engine.load(item: item)
        return engine
    }

    private func session(tracks: String, duration: String = "100", currentTime: String = "0") -> String {
        #"{"id": "s1", "libraryItemId": "book-1", "displayTitle": "B", "duration": \#(duration), "playMethod": 0, "serverVersion": "2.38.0", "currentTime": \#(currentTime), "audioTracks": [\#(tracks)]}"#
    }

    func test_seekingToNonFiniteOrAbsurdTimesNeverCrashesAndStaysInRange() async throws {
        let engine = try await engine(sessionJSON: session(tracks: """
        {"index": 1, "duration": 60, "contentUrl": "/a", "startOffset": 0},
        {"index": 2, "duration": 40, "contentUrl": "/b", "startOffset": 60}
        """))
        XCTAssertEqual(engine.state, .ready)
        for target in [Double.nan, .infinity, -.infinity, -1, -1e300, 1e300, .greatestFiniteMagnitude, .leastNonzeroMagnitude, 59.9999999, 60, 100, 100.0001] {
            engine.seek(to: target)
            XCTAssertTrue(engine.currentTime.isFinite, "seek(to: \(target))")
            XCTAssertTrue((0...100).contains(engine.currentTime), "seek(to: \(target)) -> \(engine.currentTime)")
            XCTAssertTrue((0...1).contains(engine.progress))
        }
        engine.skipForwardInterval = .infinity
        engine.skipBackInterval = -.infinity
        engine.skipForward()
        engine.skipBackward()
        engine.skipForward(seconds: .nan)
        XCTAssertTrue(engine.currentTime.isFinite)
        engine.teardown()
    }

    func test_nonsenseTrackListsFromTheServerDoNotCrash() async throws {
        let trackLists = [
            // Out of order, duplicated indexes, overlapping offsets.
            #"{"index": 2, "duration": 40, "contentUrl": "/b", "startOffset": 60}, {"index": 2, "duration": 40, "contentUrl": "/b", "startOffset": 60}, {"index": 1, "duration": 60, "contentUrl": "/a", "startOffset": 0}"#,
            // Negative and zero durations, offsets beyond the book.
            #"{"index": 1, "duration": -60, "contentUrl": "/a", "startOffset": -500}, {"index": 2, "duration": 0, "contentUrl": "/b", "startOffset": 1e12}"#,
            // No offsets at all, absurd durations.
            #"{"index": 1, "duration": 1e300, "contentUrl": "/a"}, {"index": 2, "duration": 1e300, "contentUrl": "/b"}"#,
            // Empty and hostile content URLs.
            #"{"index": 1, "duration": 60, "contentUrl": ""}, {"index": -7, "duration": 40, "contentUrl": "https://evil.example/x"}"#,
            // First file does not start at zero.
            #"{"index": 1, "duration": 60, "contentUrl": "/a", "startOffset": 30}"#,
        ]
        for tracks in trackLists {
            for (duration, currentTime) in [("100", "0"), ("0", "50"), ("-1", "-10"), ("1e300", "1e299")] {
                let engine = try await engine(sessionJSON: session(tracks: tracks, duration: duration, currentTime: currentTime))
                XCTAssertTrue(engine.currentTime.isFinite)
                for target in [0, 30, 59.99, 60, 75, 1e9, -5, Double.nan] {
                    engine.seek(to: target)
                    XCTAssertTrue(engine.currentTime.isFinite && engine.currentTime >= 0, "tracks=\(tracks.prefix(40)) seek=\(target)")
                }
                engine.play()
                engine.pause()
                engine.teardown()
            }
        }
    }

    func test_sessionWithNoTracksFailsWithAMessageInsteadOfCrashing() async throws {
        let engine = try await engine(sessionJSON: session(tracks: ""))
        guard case .failed = engine.state else { return XCTFail("Expected a failed state, got \(engine.state)") }
        engine.play()
        engine.seek(to: 10)
        engine.teardown()
    }

    func test_malformedSessionResponsesFailCleanly() async throws {
        for body in ["", "[]", "null", #"{"id": "s1"}"#, #"{"id": 1, "audioTracks": "none"}"#, "<html>nginx</html>"] {
            let engine = try await engine(sessionJSON: body)
            guard case .failed = engine.state else { return XCTFail("Expected failure for body \(body), got \(engine.state)") }
            engine.teardown()
        }
    }

    func test_loadingOtherBooksAndTearingDownMidLoadLeavesAConsistentPlayer() async throws {
        let engine = try await engine(sessionJSON: session(tracks: #"{"index": 1, "duration": 100, "contentUrl": "/a", "startOffset": 0}"#))
        let item = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: Self.book)
        // Re-entrant loads, transport calls and a teardown, all interleaved.
        async let a: Void = engine.load(item: item)
        engine.teardown()
        async let b: Void = engine.load(item: item)
        engine.play()
        engine.seek(to: 40)
        engine.pause()
        _ = await (a, b)
        engine.teardown()
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.loadedItem)
        XCTAssertEqual(engine.currentTime, 0)
        engine.play()
        engine.seek(to: 5)
        XCTAssertEqual(engine.state, .idle, "transport on a torn-down player does nothing")
    }

    func test_serverVersionStringsFromAnUntrustedServer() {
        for version in ["", ".", "..", "v2.38.0", "2", "abc.def", "-1.-1", "2.x", " 2.38", "99999999999999999999999.1", "２.３８.０", "2.22\n"] {
            _ = ServerVersion.isAtLeast(version, major: 2, minor: 22)
        }
        XCTAssertFalse(ServerVersion.isAtLeast("v2.38.0", major: 2, minor: 22), "unparseable means not supported")
        XCTAssertFalse(ServerVersion.isAtLeast("99999999999999999999999.1", major: 2, minor: 22))
        XCTAssertFalse(ServerVersion.isAtLeast("-3.50", major: 2, minor: 22))
    }
}

// MARK: - Text and model decoding

final class AdversarialParsingTests: XCTestCase {
    func test_htmlStrippingHandlesPathologicalInputQuickly() {
        let inputs = [
            String(repeating: "<", count: 200_000),
            String(repeating: "<p>", count: 50_000),
            String(repeating: "<br>", count: 100_000),
            String(repeating: "&amp;", count: 100_000),
            "<" + String(repeating: "a", count: 500_000),
            String(repeating: "\n", count: 300_000),
            "<script>alert(1)</script>&lt;script&gt;",
        ]
        let start = Date()
        for input in inputs {
            let output = HTMLText.plainText(from: input)
            XCTAssertFalse(output.contains("\n\n\n"))
        }
        TestClock.assertNotRunaway(since: start, "HTML stripping blew up on hostile descriptions")
    }

    func test_duplicateAndMalformedProgressEntriesDoNotCrashTheLookup() throws {
        let json = #"{"id": "u", "username": "m", "mediaProgress": [{"id": "1", "libraryItemId": "x", "duration": 1, "progress": 5, "currentTime": -3, "isFinished": false}, {"id": "2", "libraryItemId": "x", "duration": 0, "progress": -1, "currentTime": 1e300, "isFinished": false}]}"#
        let me = try JSONDecoder().decode(MeResponse.self, from: Data(json.utf8))
        XCTAssertEqual(me.progressByItem.count, 1)
        for progress in me.mediaProgress ?? [] {
            XCTAssertTrue((0...1).contains(progress.effectiveProgress))
        }
    }
}

// MARK: - Covers

/// Cover preloading against a server that misbehaves: it must never crash,
/// hang, or leave something that is not an image in the cache.
@MainActor
final class AdversarialCoverTests: XCTestCase {
    private var host: String!

    override func setUp() async throws {
        // A fresh host per test keeps the shared cache's entries apart.
        host = "covers-\(UUID().uuidString.lowercased()).test"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineURLProtocol.self]
        CoverImageCache.shared.session = URLSession(configuration: config)
    }

    override func tearDown() async throws {
        OfflineURLProtocol.reset()
        CoverImageCache.shared.session = .shared
    }

    private func request(_ name: String, maxPixel: CGFloat = 300) -> CoverRequest {
        CoverRequest(url: URL(string: "https://\(host!)/api/items/\(name)/cover?width=400&format=webp")!, maxPixel: maxPixel)
    }

    private static let png: Data = {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }()

    func test_garbageEmptyAndErrorResponsesAreNeverCached() async {
        let png = Self.png
        OfflineURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.contains("good") { return (200, png) }
            if path.contains("html") { return (200, Data("<html>Sign in</html>".utf8)) }
            if path.contains("empty") { return (200, Data()) }
            if path.contains("truncated") { return (200, png.prefix(40)) }
            if path.contains("error-with-image") { return (500, png) }
            return (404, Data("Not found".utf8))
        }
        let names = ["good", "html", "empty", "truncated", "error-with-image", "missing"]
        await CoverImageCache.shared.preload(names.map { request($0) })?.value

        XCTAssertNotNil(CoverImageCache.shared.memoryHit(request("good").url))
        for name in names.dropFirst() {
            XCTAssertNil(CoverImageCache.shared.memoryHit(request(name).url), "\(name) must not be cached")
            // Nor on disk: a later load must ask the server again, not decode junk.
            XCTAssertNil(CoverImageCache.shared.cached(request(name).url), "\(name) must not be on disk")
        }
    }

    func test_duplicateAndRepeatedRequestsFetchEachCoverOnce() async {
        let png = Self.png
        OfflineURLProtocol.handler = { _ in (200, png) }
        let requests = (0..<10).map { request("book-\($0)") }

        let first = CoverImageCache.shared.preload(requests + requests)
        // A second batch while the first is in flight joins the same loads.
        let second = CoverImageCache.shared.preload(requests)
        async let view = CoverImageCache.shared.load(requests[9].url, maxPixel: 300)
        await first?.value
        await second?.value
        let fromView = await view

        XCTAssertNotNil(fromView)
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.filter { $0.url?.host == host }.count, 10)
        XCTAssertNil(CoverImageCache.shared.preload(requests), "nothing left to load")
    }

    /// That this test returns at all is the check: a preload that hung on
    /// a dead server would never finish. No time limit is asserted; a CI
    /// machine took 23 seconds over what takes 20 ms on a laptop.
    func test_anOfflineServerFailsEveryCoverAndFinishes() async {
        // No handler and no status: every request fails as offline.
        let requests = (0..<6).map { request("offline-\($0)") }
        await CoverImageCache.shared.preload(requests)?.value
        XCTAssertTrue(requests.allSatisfy { CoverImageCache.shared.memoryHit($0.url) == nil })
    }

    func test_anOversizedImageIsDecodedAtTheRequestedSize() async throws {
        let huge = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 2400), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }()).jpegData(withCompressionQuality: 0.5) { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2400, height: 2400))
        }
        OfflineURLProtocol.handler = { _ in (200, huge) }
        let request = request("huge", maxPixel: 240)
        await CoverImageCache.shared.preload([request])?.value
        let image = try XCTUnwrap(CoverImageCache.shared.memoryHit(request.url))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height) * image.scale, 240)
    }

    func test_notFoundCoverIsSuppressedAcrossSizesAndPreloadsUntilMetadataChanges() async {
        let png = Self.png
        OfflineURLProtocol.handler = { request in
            if request.url?.query?.contains("ts=v2") == true { return (200, png) }
            return (404, Data("Not found".utf8))
        }
        let v1Grid = URL(string: "https://\(host!)/api/items/missing-404/cover?ts=v1&width=400&format=webp")!
        let v1Detail = URL(string: "https://\(host!)/api/items/missing-404/cover?ts=v1&width=900&format=webp")!
        let v1Plain = URL(string: "https://\(host!)/api/items/missing-404/cover?ts=v1")!
        let v1Shelf = CoverRequest(url: URL(string: "https://\(host!)/api/items/missing-404/cover?ts=v1&width=240&format=webp")!, maxPixel: 240)
        let v2Grid = URL(string: "https://\(host!)/api/items/missing-404/cover?ts=v2&width=400&format=webp")!

        let first = await CoverImageCache.shared.load(v1Grid, maxPixel: 400)
        XCTAssertNil(first)

        // Repeated loads at the same size, other sizes, plain URL, and preload must not hit the server again.
        let again = await CoverImageCache.shared.load(v1Grid, maxPixel: 400)
        let detail = await CoverImageCache.shared.load(v1Detail, maxPixel: 900)
        let plain = await CoverImageCache.shared.load(v1Plain, maxPixel: 1200)
        XCTAssertNil(again)
        XCTAssertNil(detail)
        XCTAssertNil(plain)
        XCTAssertNil(CoverImageCache.shared.preload([v1Shelf]), "preload skips known-404 covers")
        let v1Hits = OfflineURLProtocol.receivedRequests.filter { $0.url?.host == host && $0.url?.query?.contains("ts=v1") == true }
        XCTAssertEqual(v1Hits.count, 1, "a 404 cover must only be requested once during the session")

        // A new cover freshness token from server metadata bypasses the negative cache and loads the new cover.
        let updated = await CoverImageCache.shared.load(v2Grid, maxPixel: 400)
        XCTAssertNotNil(updated)
    }

    func test_transientServerErrorsAreNotNegativelyCached() async {
        let png = Self.png
        let attempts = NSLock()
        nonisolated(unsafe) var count = 0
        OfflineURLProtocol.handler = { _ in
            let attempt = attempts.withLock { count += 1; return count }
            return attempt == 1 ? (500, Data("Server error".utf8)) : (200, png)
        }
        let url = URL(string: "https://\(host!)/api/items/flaky/cover?ts=v1&width=400&format=webp")!
        let first = await CoverImageCache.shared.load(url, maxPixel: 400)
        let second = await CoverImageCache.shared.load(url, maxPixel: 400)
        XCTAssertNil(first)
        XCTAssertNotNil(second, "HTTP 500 must not suppress later retries")
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.filter { $0.url?.host == host }.count, 2)
    }

    func test_removeAllClearsNotFoundSuppression() async {
        let png = Self.png
        nonisolated(unsafe) var allow = false
        OfflineURLProtocol.handler = { _ in allow ? (200, png) : (404, Data()) }
        let url = URL(string: "https://\(host!)/api/items/reset-404/cover?ts=v1&width=400&format=webp")!

        let first = await CoverImageCache.shared.load(url, maxPixel: 400)
        XCTAssertNil(first)
        allow = true
        let suppressed = await CoverImageCache.shared.load(url, maxPixel: 400)
        XCTAssertNil(suppressed, "still suppressed before removeAll")
        CoverImageCache.shared.removeAll()
        let recovered = await CoverImageCache.shared.load(url, maxPixel: 400)
        XCTAssertNotNil(recovered, "removeAll clears 404 suppression")
    }
}
