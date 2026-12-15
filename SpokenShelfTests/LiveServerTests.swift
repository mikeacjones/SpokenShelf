import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// End-to-end checks against a real AudiobookShelf server: sign-in, token
/// refresh, streaming a multi-file book across a file boundary, progress
/// sync, and a download. They exercise the real `AVPlayer` and background
/// `URLSession`, which the stubbed unit tests can't.
///
/// Skipped unless credentials are supplied. With `xcodebuild`, pass them to
/// the test runner as `TEST_RUNNER_SPOKENSHELF_LIVE_URL`,
/// `TEST_RUNNER_SPOKENSHELF_LIVE_USER` and `TEST_RUNNER_SPOKENSHELF_LIVE_PASS`.
///
/// The playback tests move the account's position in one book and put it
/// back afterwards.
///
/// AudiobookShelf rate-limits its auth endpoints (40 requests per 10 minutes
/// per address by default) and a full run makes about 20, so two runs close
/// together can lock sign-in out for a few minutes. When that happens the
/// tests skip rather than fail.
@MainActor
final class LiveServerTests: XCTestCase {
    private struct Creds {
        let url: String
        let user: String
        let pass: String
    }

    private var tempDir: URL!
    private var keychain: Keychain!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        keychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken,
                    Keychain.Key.serverURL, Keychain.Key.username, Keychain.Key.password] {
            keychain.delete(key)
        }
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func creds() throws -> Creds {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"],
              let user = env["SPOKENSHELF_LIVE_USER"],
              let pass = env["SPOKENSHELF_LIVE_PASS"]
        else { throw XCTSkip("Set SPOKENSHELF_LIVE_URL/USER/PASS to run live server tests") }
        return Creds(url: url, user: user, pass: pass)
    }

    private func signedInAuth() async throws -> AuthStore {
        let creds = try creds()
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain))
        await auth.signIn(url: creds.url, username: creds.user, password: creds.pass)
        guard case .signedIn = auth.state else {
            throw XCTSkip("Could not sign in to the live server: \(auth.lastError ?? "unknown error")")
        }
        return auth
    }

    private func wait(
        _ what: String,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line,
        until condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("Timed out waiting for \(what)", file: file, line: line)
        throw CancellationError()
    }

    private func allBooks(_ service: LibraryService) async throws -> [ShelfCore.LibraryItem] {
        var books: [ShelfCore.LibraryItem] = []
        for library in try await service.libraries() where library.mediaType == "book" {
            books += try await service.itemsPage(libraryId: library.id, limit: 500, page: 0, sort: "media.metadata.title", desc: false).results
        }
        return books
    }

    // MARK: - Auth

    func test_signInStoresTokensAndAnExpiredAccessTokenIsRefreshed() async throws {
        let auth = try await signedInAuth()
        let firstAccess = try XCTUnwrap(auth.token)
        let firstRefresh = try XCTUnwrap(keychain.get(Keychain.Key.refreshToken), "server should return a refresh token")

        // Make the stored access token unusable, as if it had expired.
        try keychain.set("not.a.valid-token", for: Keychain.Key.accessToken)
        let me: MeResponse = try await auth.client.get("/api/me")

        XCTAssertFalse(me.username.isEmpty)
        let newAccess = try XCTUnwrap(auth.token)
        XCTAssertNotEqual(newAccess, "not.a.valid-token")
        XCTAssertNotEqual(newAccess, firstAccess)
        XCTAssertNotEqual(keychain.get(Keychain.Key.refreshToken), firstRefresh, "refresh token is rotated on use")

        // Concurrent requests behind one dead token share a single refresh.
        try keychain.set("not.a.valid-token", for: Keychain.Key.accessToken)
        let client = auth.client
        async let a: MeResponse = client.get("/api/me")
        async let b: MeResponse = client.get("/api/me")
        async let c: LibrariesResponse = client.get("/api/libraries")
        _ = try await (a, b, c)

        auth.signOut()
        XCTAssertEqual(auth.state, .signedOut)
    }

    // MARK: - Single sign-on

    /// Signed in through server A's OpenID provider by the app's own flow.
    /// Only the browser is stood in for: the provider signs its one user
    /// in without a page, so following its redirects to the app's
    /// callback is what a person's sign-in would do.
    private func singleSignOnAuth() async throws -> AuthStore {
        let creds = try creds()
        guard let user = ProcessInfo.processInfo.environment["SPOKENSHELF_LIVE_SSO_USER"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_SSO_USER to run single sign-on tests")
        }
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain))
        let offered = await auth.serverAuthOptions(url: creds.url).allowsOpenID
        XCTAssertTrue(offered, "the server lists OpenID")
        let browser = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        await auth.signInWithOpenID(url: creds.url) { page in
            var next = page
            while next.scheme != OpenIDSignIn.callbackScheme {
                let (_, response) = try await browser.data(from: next)
                let location = try XCTUnwrap((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), "\(next)")
                next = try XCTUnwrap(URL(string: location, relativeTo: next)).absoluteURL
            }
            return next
        }
        guard case .signedIn(let signedIn) = auth.state else {
            XCTFail("single sign-on failed: \(auth.lastError ?? "")")
            throw CancellationError()
        }
        XCTAssertEqual(signedIn.username, user)
        return auth
    }

    func test_singleSignOnSignsInAndItsTokenIsRefreshed() async throws {
        let auth = try await singleSignOnAuth()
        let me: MeResponse = try await auth.client.get("/api/me")
        let firstRefresh = try XCTUnwrap(keychain.get(Keychain.Key.refreshToken))

        try keychain.set("not.a.valid-token", for: Keychain.Key.accessToken)
        let again: MeResponse = try await auth.client.get("/api/me")
        XCTAssertEqual(again.id, me.id)
        XCTAssertNotEqual(keychain.get(Keychain.Key.refreshToken), firstRefresh, "renewed with the refresh token")
        auth.signOut()
    }

    /// The phone's side of lending to the watch, and the watch's use of
    /// what it lends; the link between them is not part of it.
    func test_singleSignOnAccountLendsTheWatchATokenAndRenewsTheOneRefused() async throws {
        let phone = try await singleSignOnAuth()
        let suite = "live-lend-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let lending = await WatchAccount.lentToken(auth: phone, isDemo: false, refused: nil, defaults: defaults)
        let lent = try XCTUnwrap(lending)
        let watchKeychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)")
        defer {
            for key in [Keychain.Key.accessToken, Keychain.Key.serverURL, Keychain.Key.username] { watchKeychain.delete(key) }
        }
        let watch = AuthStore(keychain: watchKeychain, serverStore: ServerConfigStore(keychain: watchKeychain))
        await watch.adoptLentSession(url: lent.serverURL, username: lent.username, token: lent.accessToken)
        guard case .signedIn = watch.state else { return XCTFail("the lent token was not accepted: \(watch.lastError ?? "")") }

        let renewed = await WatchAccount.lentToken(auth: phone, isDemo: false, refused: WatchLentToken.fingerprint(of: lent.accessToken), defaults: defaults)
        let token = try XCTUnwrap(renewed?.accessToken, "the phone renews the refused token")
        XCTAssertNotEqual(token, lent.accessToken)
        watch.acceptLentToken(token)
        let me: MeResponse = try await watch.client.get("/api/me")
        XCTAssertEqual(me.username, lent.username)
        phone.signOut()
    }

    func test_coverLoadsWithoutAToken() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let books = try await allBooks(service)
        let book = try XCTUnwrap(books.first(where: \.coverAvailable))
        let url = try XCTUnwrap(service.coverURL(itemId: book.id))
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertNotNil(UIImage(data: data))
    }

    /// The preloader's URLs (resized WebP, as the grid asks for them)
    /// against the real server: books with a cover end up in memory, a
    /// book without one fails quietly, and the batch finishes.
    func test_preloadingCoversFillsTheCacheAndSurvivesMissingCovers() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let books = try await allBooks(service)
        let base = try XCTUnwrap(auth.serverStore.config.baseURL)
        LibraryService.coverBase = base
        defer { LibraryService.coverBase = nil }
        let cache = CoverImageCache.shared
        cache.removeAll()
        cache.session = .shared

        var requests = books.compactMap { CoverRequest(item: $0, width: 190, scale: 3) }
        XCTAssertEqual(requests.count, books.count)
        // A book that does not exist, twice, and every real request twice.
        let ghost = CoverRequest(url: try XCTUnwrap(CoverURL.url(base: base.appendingPathComponent("api/items/no-such-book/cover"), width: 190)), maxPixel: 570)
        requests += [ghost, ghost] + requests

        await cache.preload(requests)?.value

        for book in books {
            let request = try XCTUnwrap(CoverRequest(item: book, width: 190, scale: 3))
            if book.coverAvailable {
                let image = try XCTUnwrap(cache.memoryHit(request.url), "\(book.title) should be preloaded")
                XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 570, "decoded at the displayed size")
            }
        }
        XCTAssertTrue(books.contains(where: \.coverAvailable), "the server needs at least one book with a cover")
        XCTAssertNil(cache.memoryHit(ghost.url))
        // Everything is in memory now, so a second pass has nothing to do.
        XCTAssertNil(cache.preload(requests.filter { $0 != ghost }.filter { cache.memoryHit($0.url) != nil }))
    }

    // MARK: - Playback

    func test_multiFileBookPlaysAcrossAFileBoundaryAndSyncsProgress() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        guard let book = try await allBooks(service).first(where: { ($0.media.numAudioFiles ?? 0) > 1 }) else {
            throw XCTSkip("No multi-file book on this server")
        }
        let expanded = try await service.expandedItem(id: book.id)
        let tracks = try XCTUnwrap(expanded.media.tracks).sorted { $0.index < $1.index }
        let boundary = try XCTUnwrap(tracks.dropFirst().first?.startOffset)
        let original = try await service.me().progressByItem[book.id]

        let engine = PlayerEngine(
            service: { LibraryService(client: auth.client) },
            tokenProvider: { auth.token },
            deviceID: "spokenshelf-live-tests",
            deviceModel: "iPhone"
        )
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))

        do {
            await engine.load(item: book)
            XCTAssertEqual(engine.state, .ready, engine.lastError ?? "")
            XCTAssertEqual(engine.duration, tracks.reduce(0) { $0 + $1.duration }, accuracy: 5, "duration covers every file")

            // Starts and advances in the first file.
            engine.seek(to: 5)
            engine.play()
            try await wait("playback to advance in the first file", timeout: 30) { engine.currentTime > 7 }

            // Plays through the end of the first file into the second.
            engine.seek(to: boundary - 3)
            try await wait("playback to cross into the second file", timeout: 40) { engine.currentTime > boundary + 2 }
            XCTAssertTrue(engine.isPlaying)

            // Seeks backwards across the boundary and forwards deep into the book.
            engine.seek(to: boundary - 20)
            try await wait("playback to resume in the first file", timeout: 30) {
                engine.currentTime > boundary - 19 && engine.currentTime < boundary
            }
            let deep = boundary + 120
            engine.seek(to: deep)
            try await wait("playback to resume after a forward seek", timeout: 30) { engine.currentTime > deep + 2 }

            // Pausing syncs the position to the server through the session.
            engine.pause()
            let position = engine.currentTime
            var synced: Double?
            for _ in 0..<40 {
                synced = try await service.me().progressByItem[book.id]?.currentTime
                if let synced, abs(synced - position) < 3 { break }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            XCTAssertEqual(try XCTUnwrap(synced), position, accuracy: 3, "server has the paused position")
        } catch {
            engine.teardown()
            await engine.waitForPendingServerCalls()
            await restore(original, for: book, service: service, client: auth.client)
            throw error
        }

        engine.teardown()
        await engine.waitForPendingServerCalls()
        await restore(original, for: book, service: service, client: auth.client)
        auth.signOut()
    }

    /// Puts the account's progress for `book` back to what it was.
    private func restore(_ original: MediaProgress?, for book: ShelfCore.LibraryItem, service: LibraryService, client: APIClient) async {
        do {
            if let original {
                try await service.updateProgress(
                    itemId: book.id,
                    update: MediaProgressUpdate(
                        duration: original.duration,
                        currentTime: original.currentTime,
                        progress: original.progress,
                        isFinished: original.isFinished,
                        hideFromContinueListening: original.hideFromContinueListening
                    )
                )
            } else if let created = try await service.me().progressByItem[book.id] {
                try await client.delete("/api/me/progress/\(created.id)")
            }
            // Nothing may arrive late and undo the restore.
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let after = try await service.me().progressByItem[book.id]
            XCTAssertEqual(after?.id, original?.id, "progress record is the one that was there before")
            XCTAssertEqual(after?.currentTime ?? 0, original?.currentTime ?? 0, accuracy: 0.5, "position was put back")
        } catch {
            XCTFail("Could not restore progress for \(book.id): \(error)")
        }
    }

    // MARK: - Downloads

    func test_smallestBookDownloadsAndIsPlayableOffline() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let candidates = try await allBooks(service).filter { ($0.size ?? $0.media.size ?? 0) > 0 }
        guard let book = candidates.min(by: { ($0.size ?? $0.media.size ?? 0) < ($1.size ?? $1.media.size ?? 0) }),
              (book.size ?? book.media.size ?? .max) < 400 * 1024 * 1024
        else { throw XCTSkip("No book under 400 MB to download") }

        let store = DownloadStore(directory: tempDir.appendingPathComponent("downloads"))
        let manager = DownloadManager(store: store, identifier: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        try await manager.startDownload(item: book, auth: auth, allowsCellular: true)

        try await wait("the download to finish", timeout: 300) {
            let status = store.record(for: book.id)?.status
            return status == .completed || status == .failed
        }
        let record = try XCTUnwrap(store.record(for: book.id))
        XCTAssertEqual(record.status, .completed, record.lastError ?? "")
        XCTAssertFalse(record.remoteURL.contains("token"))
        let tracks = try XCTUnwrap(store.localTracks(for: book.id))
        XCTAssertEqual(tracks.count, max(book.media.numAudioFiles ?? 1, 1))

        // The downloaded files play with no session and no network calls.
        let engine = PlayerEngine(
            service: { LibraryService(client: APIClient.default(config: ServerConfig(url: "https://invalid.invalid", username: ""), token: nil)) },
            tokenProvider: { nil },
            deviceID: "spokenshelf-live-tests",
            deviceModel: "iPhone"
        )
        engine.downloadStore = store
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("offline-progress"))
        await engine.load(item: book)
        XCTAssertEqual(engine.state, .ready, engine.lastError ?? "")
        engine.play()
        try await wait("offline playback to advance", timeout: 30) { engine.currentTime > 2 }
        engine.teardown()

        manager.remove(id: book.id)
        XCTAssertNil(store.record(for: book.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tracks[0].url.path))
        auth.signOut()
    }

    /// Reproduces stale `metadata.size` against a real Audiobookshelf server:
    /// the cached size passed to `DownloadManager` is off by 138,539 bytes
    /// compared to the actual file served on disk, and the download must
    /// still complete cleanly and play offline.
    func test_downloadWithStaleMetadataSizeCompletesAndPlaysOffline() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let candidates = try await allBooks(service).filter { ($0.size ?? $0.media.size ?? 0) > 0 }
        guard let book = candidates.min(by: { ($0.size ?? $0.media.size ?? 0) < ($1.size ?? $1.media.size ?? 0) }),
              (book.size ?? book.media.size ?? .max) < 600 * 1024 * 1024
        else { throw XCTSkip("No book under 600 MB to download") }

        let expanded = try await service.expandedItem(id: book.id)
        let tracks = try XCTUnwrap(expanded.media.tracks).sorted { $0.index < $1.index }
        guard !tracks.isEmpty else { throw XCTSkip("Book has no tracks") }

        var offset = 0.0
        let parts: [DownloadManager.PartRequest] = try tracks.enumerated().map { position, track in
            let url = try XCTUnwrap(service.contentURL(for: track))
            let fileName = tracks.count == 1
                ? DownloadManager.makeFileName(for: book, ext: track.fileExtension)
                : DownloadManager.makeFileName(for: book, ext: track.fileExtension, part: position + 1)
            let start = track.startOffset ?? offset
            offset = start + track.duration
            let actualSize = track.metadata?.size ?? 0
            // Simulate stale database metadata larger than the actual file on disk.
            let staleSize: Int64? = actualSize > 0 ? actualSize + 138_539 : nil
            return DownloadManager.PartRequest(
                index: track.index,
                url: url,
                fileName: fileName,
                startOffset: start,
                duration: track.duration,
                expectedBytes: staleSize
            )
        }

        let store = DownloadStore(directory: tempDir.appendingPathComponent("downloads-stale"))
        let manager = DownloadManager(store: store, identifier: "tv.cruzjones.spokenshelf.tests.stale.\(UUID().uuidString)")
        manager.start(item: book, parts: parts, token: auth.token, allowsCellular: true, chapters: expanded.media.chapters)

        try await wait("the stale-metadata download to finish", timeout: 300) {
            let status = store.record(for: book.id)?.status
            return status == .completed || status == .failed
        }
        let record = try XCTUnwrap(store.record(for: book.id))
        XCTAssertEqual(record.status, .completed, record.lastError ?? "")
        let expectedTotal = tracks.compactMap { $0.metadata?.size }.reduce(Int64(0), +)
        if expectedTotal > 0 {
            XCTAssertEqual(record.totalBytes, expectedTotal)
            XCTAssertEqual(record.downloadedBytes, expectedTotal)
        }
        let localTracks = try XCTUnwrap(store.localTracks(for: book.id))
        XCTAssertEqual(localTracks.count, tracks.count)

        let engine = PlayerEngine(
            service: { LibraryService(client: APIClient.default(config: ServerConfig(url: "https://invalid.invalid", username: ""), token: nil)) },
            tokenProvider: { nil },
            deviceID: "spokenshelf-live-tests",
            deviceModel: "iPhone"
        )
        engine.downloadStore = store
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("offline-progress-stale"))
        await engine.load(item: book)
        XCTAssertEqual(engine.state, .ready, engine.lastError ?? "")
        engine.play()
        try await wait("offline playback to advance", timeout: 30) { engine.currentTime > 2 }
        engine.teardown()

        manager.remove(id: book.id)
        auth.signOut()
    }

    // MARK: - Adversarial

    /// The watch signs in with the same account as the phone and keeps
    /// its own session. The server replaces a refresh token each time it
    /// is used, so this is what has to hold for two devices: neither
    /// one's refresh ends the other's session.
    func test_twoSessionsOnOneAccountRefreshWithoutSigningEachOtherOut() async throws {
        let phone = try await signedInAuth()
        let creds = try creds()
        let watchKeychain = Keychain(service: "tv.cruzjones.spokenshelf.tests.watch.\(UUID().uuidString)")
        defer {
            for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                        Keychain.Key.username, Keychain.Key.password] { watchKeychain.delete(key) }
        }
        let watch = AuthStore(keychain: watchKeychain, serverStore: ServerConfigStore(keychain: watchKeychain))
        await watch.signIn(url: creds.url, username: creds.user, password: creds.pass)
        guard case .signedIn = watch.state else { return XCTFail("the second session could not sign in: \(watch.lastError ?? "")") }
        XCTAssertNotEqual(watchKeychain.get(Keychain.Key.refreshToken), keychain.get(Keychain.Key.refreshToken), "each session has its own refresh token")
        // No saved password: only the refresh token can recover a session,
        // so a refresh that the other device broke would fail here.
        watchKeychain.delete(Keychain.Key.password)
        keychain.delete(Keychain.Key.password)

        // The watch's access token expires and it refreshes.
        try watchKeychain.set("not.a.valid-token", for: Keychain.Key.accessToken)
        let fromWatch: MeResponse = try await watch.client.get("/api/me")
        XCTAssertFalse(fromWatch.username.isEmpty)

        // The phone is still signed in, and can refresh too.
        let fromPhone: MeResponse = try await phone.client.get("/api/me")
        XCTAssertEqual(fromPhone.id, fromWatch.id)
        try keychain.set("not.a.valid-token", for: Keychain.Key.accessToken)
        let afterPhoneRefresh: MeResponse = try await phone.client.get("/api/me")
        XCTAssertEqual(afterPhoneRefresh.id, fromWatch.id)

        // And the phone's refresh did not end the watch's session.
        try watchKeychain.set("not.a.valid-token", for: Keychain.Key.accessToken)
        let watchAgain: MeResponse = try await watch.client.get("/api/me")
        XCTAssertEqual(watchAgain.id, fromWatch.id)

        watch.signOut()
        phone.signOut()
    }

    /// An account that is not the one on screen: listening saved in its
    /// own stores while its server was out of reach goes up from there,
    /// with its own sign-in, and a second session sees it.
    func test_listeningSavedForAnAccountNotOnScreenReachesItsServer() async throws {
        let creds = try creds()
        let observer = try await signedInAuth()
        let service = LibraryService(client: observer.client)
        let before = try await service.allProgress()
        let untouched = Set(before.map(\.libraryItemId))
        guard let book = try await allBooks(service).first(where: { !untouched.contains($0.id) && $0.duration > 120 }) else {
            throw XCTSkip("needs a book with no progress")
        }

        let environment = AccountEnvironment.live(id: "test-\(UUID().uuidString)")
        defer { environment.eraseEverything() }
        let auth = environment.auth()
        await auth.signIn(url: creds.url, username: creds.user, password: creds.pass)
        guard case .signedIn = auth.state else { throw XCTSkip("could not sign the second account in: \(auth.lastError ?? "")") }
        let askedWithNothing = await InactiveAccountUpload.send(environment)
        XCTAssertFalse(askedWithNothing, "nothing saved, so its server is not asked")

        // Listened to with the server out of reach: a minute, to 1:17.
        let journal = ProgressJournal(database: try LibraryDatabase(url: environment.databaseURL))
        let now = PlaybackProgressStore.nowMillis()
        journal.append(itemID: book.id, position: 47, duration: book.duration, listened: 30, sessionID: nil, sessionOpen: false, wallTime: now - 150_000)
        journal.append(itemID: book.id, position: 77, duration: book.duration, listened: 30, sessionID: nil, sessionOpen: false, wallTime: now - 120_000)
        // Saved a moment ago, it would be left for next time: the
        // account's player may still be closing its session.
        let fresh = journal.append(itemID: book.id, position: 78, duration: book.duration, listened: 1, sessionID: nil, sessionOpen: false, wallTime: now)
        let askedTooSoon = await InactiveAccountUpload.send(environment)
        XCTAssertFalse(askedTooSoon, "listening saved this minute waits")
        journal.markSynced([fresh])

        let asked = await InactiveAccountUpload.send(environment)
        XCTAssertTrue(asked)

        let after = try await service.allProgress().first { $0.libraryItemId == book.id }
        XCTAssertEqual(after?.currentTime ?? -1, 77, accuracy: 0.5, "the other session sees where the listening got to")
        XCTAssertTrue(journal.unsynced().isEmpty)
        let askedAgain = await InactiveAccountUpload.send(environment)
        XCTAssertFalse(askedAgain, "and it is not sent again")

        if let id = after?.id { try? await observer.client.delete("/api/me/progress/\(id)") }
        auth.signOut()
        observer.signOut()
    }

    func test_wrongPasswordIsRejectedAndLeavesNoSession() async throws {
        let creds = try creds()
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain))
        await auth.signIn(url: creds.url, username: creds.user, password: "definitely-not-the-password")
        guard case .signedIn = auth.state else {
            XCTAssertNotNil(auth.lastError)
            XCTAssertNil(auth.token)
            XCTAssertNil(keychain.get(Keychain.Key.refreshToken))
            return
        }
        XCTFail("Signed in with a wrong password")
    }

    func test_unreachableServerFailsSignInWithAnErrorNotAHang() async throws {
        _ = try creds()
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain))
        let started = Date()
        await auth.signIn(url: "https://no-such-host.invalid", username: "u", password: "p")
        XCTAssertNotNil(auth.lastError)
        XCTAssertNil(auth.token)
        XCTAssertLessThan(Date().timeIntervalSince(started), 30)
        for garbage in ["", "   ", "http://", "https://[::1"] {
            await auth.signIn(url: garbage, username: "u", password: "p")
            XCTAssertNil(auth.token, "url: \(garbage)")
            guard case .signedIn = auth.state else { continue }
            XCTFail("Signed in to \(garbage)")
        }
    }

    func test_revokedTokensRecoverWithThePasswordAndSignOutWithoutIt() async throws {
        // With the password saved, forged tokens are replaced silently.
        let auth = try await signedInAuth()
        try keychain.set("forged.access.token", for: Keychain.Key.accessToken)
        try keychain.set("forged.refresh.token", for: Keychain.Key.refreshToken)
        let me: MeResponse = try await auth.client.get("/api/me")
        XCTAssertFalse(me.username.isEmpty)
        XCTAssertNotEqual(keychain.get(Keychain.Key.refreshToken), "forged.refresh.token")
        guard case .signedIn = auth.state else { return XCTFail("Session should have recovered") }

        // Without it, the server's rejection ends the session.
        keychain.delete(Keychain.Key.password)
        try keychain.set("forged.access.token", for: Keychain.Key.accessToken)
        try keychain.set("forged.refresh.token", for: Keychain.Key.refreshToken)
        do {
            let _: MeResponse = try await auth.client.get("/api/me")
            XCTFail("Forged tokens were accepted")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 401)
        }
        XCTAssertEqual(auth.state, .signedOut)
        XCTAssertNil(auth.token)
    }

    /// Marked played while loaded, moved about in, then played: on a
    /// real server the mark comes back as "finished, at the end", and
    /// the book must end up in progress where the listener played it.
    func test_playAfterMarkingTheLoadedBookPlayedIsInProgressOnTheServerFromThere() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let books = try await allBooks(service)
        let book = try XCTUnwrap(books.max { $0.duration < $1.duration })
        let original = try await service.me().progressByItem[book.id]
        let engine = PlayerEngine(
            service: { LibraryService(client: auth.client) },
            tokenProvider: { auth.token },
            deviceID: "spokenshelf-live-tests",
            deviceModel: "iPhone"
        )
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))

        do {
            await engine.load(item: book)
            XCTAssertEqual(engine.state, .ready, engine.lastError ?? "")
            engine.play()
            try await wait("playback to start", timeout: 30) { engine.isPlaying && engine.currentTime > 1 }

            // As the app marks a book played: the player is told, and the
            // server is, by a request of its own that here arrives after
            // the player's last save, so the server's copy is the later.
            engine.loadedBookWasMarkedPlayed()
            engine.seek(to: 40)
            await engine.waitForPendingServerCalls()
            try await service.updateProgress(itemId: book.id, update: MediaProgressUpdate(
                duration: engine.duration, currentTime: engine.duration, progress: 1, isFinished: true))
            let markedOnServer = try await service.me().progressByItem[book.id]
            let marked = try XCTUnwrap(markedOnServer)
            XCTAssertTrue(marked.isFinished, "moving about in a book marked played leaves it played")
            let saved = try XCTUnwrap(engine.progressStore.record(for: book.id))
            XCTAssertGreaterThan(marked.lastUpdate ?? 0, saved.updatedAt, "the case being tested: the server's copy is the later")

            // The mark as the server now has it, pushed back to the app.
            engine.adopt(serverProgress: marked)
            await engine.syncPendingProgress()
            XCTAssertEqual(engine.currentTime, 40, accuracy: 1, "the player is not taken to the end")

            engine.play()
            try await wait("playback to carry on from there", timeout: 30) { engine.currentTime > 42 }
            XCTAssertLessThan(engine.currentTime, 60)
            engine.pause()
            await engine.waitForPendingServerCalls()
            let afterOnServer = try await service.me().progressByItem[book.id]
            let after = try XCTUnwrap(afterOnServer)
            XCTAssertFalse(after.isFinished, "played again, it is a book in progress")
            XCTAssertEqual(after.currentTime, engine.currentTime, accuracy: 3)

            // The same said with no session to carry it, as after
            // listening offline: a place sent for a book the server has
            // as finished must leave it in progress at that place. Sent
            // with "not finished" beside it, the server put it at nought.
            try await service.updateProgress(itemId: book.id, update: MediaProgressUpdate(
                duration: engine.duration, currentTime: engine.duration, progress: 1, isFinished: true))
            let heardOffline = PlaybackProgressRecord(itemId: book.id, duration: engine.duration, currentTime: 45, progress: 45 / engine.duration,
                                                      isFinished: false, updatedAt: PlaybackProgressStore.nowMillis(), pendingSync: true)
            try await service.updateProgress(itemId: book.id, update: heardOffline.update)
            let offlineOnServer = try await service.me().progressByItem[book.id]
            let offline = try XCTUnwrap(offlineOnServer)
            XCTAssertFalse(offline.isFinished)
            XCTAssertEqual(offline.currentTime, 45, accuracy: 0.5)
        } catch {
            engine.teardown()
            await engine.waitForPendingServerCalls()
            await restore(original, for: book, service: service, client: auth.client)
            throw error
        }
        engine.teardown()
        await engine.waitForPendingServerCalls()
        await restore(original, for: book, service: service, client: auth.client)
        auth.signOut()
    }

    /// A day and a half away from a book that was streaming: the server
    /// has closed its playback session, so the address the audio came
    /// from is dead, and the access token has run out. Play brings the
    /// audio back, from the same place, with nothing for the listener to see.
    func test_playAfterTheSessionWasClosedAndTheTokenRanOutCarriesOnFromTheSamePlace() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        guard let book = try await allBooks(service).first(where: { ($0.media.numAudioFiles ?? 0) > 0 }) else {
            throw XCTSkip("No book with audio on this server")
        }
        let original = try await service.me().progressByItem[book.id]
        // A device of its own: the server lets go of a device's open
        // session when the device starts another, as other tests do.
        let engine = PlayerEngine(service: { LibraryService(client: auth.client) }, tokenProvider: { auth.token }, deviceID: "spokenshelf-live-resume", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))
        engine.smartRewindEnabled = false

        do {
            await engine.load(item: book)
            XCTAssertEqual(engine.state, .ready, engine.lastError ?? "")
            engine.seek(to: 40)
            engine.play()
            try await wait("playback to start", timeout: 30) { engine.isPlaying && engine.currentTime > 41 }
            engine.pause()
            await engine.waitForPendingServerCalls()
            let old = try XCTUnwrap(engine.session)

            try await service.closeSession(sessionId: old.id, body: SessionSyncBody(currentTime: engine.currentTime, timeListened: 0, duration: engine.duration))
            let dead = try XCTUnwrap(old.audioTracks.first.flatMap { service.publicTrackURL(for: $0, in: old) })
            let (_, answer) = try await URLSession.shared.data(from: dead)
            XCTAssertEqual((answer as? HTTPURLResponse)?.statusCode, 404, "the case being tested: the address of the audio is dead")
            try keychain.set("not.a.valid-token", for: Keychain.Key.accessToken)
            engine.sessionOpenedAt = Date().addingTimeInterval(-36 * 3600)

            let place = engine.currentTime
            engine.play()
            try await wait("the book to be heard again", timeout: 60) { engine.isPlaying && engine.currentTime > place + 2 }
            XCTAssertLessThan(engine.currentTime, place + 20, "from the same place")
            XCTAssertNil(engine.lastError)
            XCTAssertNotEqual(engine.session?.id, old.id, "in a session of its own")
        } catch {
            engine.teardown()
            await engine.waitForPendingServerCalls()
            await restore(original, for: book, service: service, client: auth.client)
            throw error
        }
        engine.teardown()
        await engine.waitForPendingServerCalls()
        await restore(original, for: book, service: service, client: auth.client)
        auth.signOut()
    }

    func test_seekAndTransportStormAcrossFilesEndsAtTheRightPositionStillPlaying() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        guard let book = try await allBooks(service).first(where: { ($0.media.numAudioFiles ?? 0) > 2 }) else {
            throw XCTSkip("No book with three or more files on this server")
        }
        let expanded = try await service.expandedItem(id: book.id)
        let tracks = try XCTUnwrap(expanded.media.tracks).sorted { $0.index < $1.index }
        let original = try await service.me().progressByItem[book.id]
        let engine = PlayerEngine(
            service: { LibraryService(client: auth.client) },
            tokenProvider: { auth.token },
            deviceID: "spokenshelf-live-tests",
            deviceModel: "iPhone"
        )
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))

        do {
            await engine.load(item: book)
            XCTAssertEqual(engine.state, .ready, engine.lastError ?? "")
            engine.play()

            // Hammer it: seeks landing in different files with no time to
            // settle, mixed with pauses, plays, rate changes and skips.
            var generator = SystemRandomNumberGenerator()
            for step in 0..<60 {
                let track = tracks[Int.random(in: 0..<min(tracks.count, 6), using: &generator)]
                let start = track.startOffset ?? 0
                engine.seek(to: start + Double.random(in: 0..<max(track.duration - 1, 1), using: &generator))
                switch step % 6 {
                case 0: engine.pause()
                case 1: engine.play()
                case 2: engine.skipForward()
                case 3: engine.skipBackward()
                case 4: engine.cycleRate()
                default: engine.togglePlay()
                }
                if step % 10 == 0 { try await Task.sleep(nanoseconds: 30_000_000) }
            }

            // The last instruction wins: playing, in the third file.
            engine.setRate(1.0)
            let target = (tracks[2].startOffset ?? 0) + 42
            engine.seek(to: target)
            engine.play()
            try await wait("playback to settle and advance after the storm", timeout: 45) {
                engine.currentTime > target + 3
            }
            XCTAssertLessThan(engine.currentTime, target + 30, "position follows the last seek, not an earlier one")
            XCTAssertTrue(engine.isPlaying)

            // Position keeps moving at roughly real time: no stale file is
            // feeding the clock.
            let before = engine.currentTime
            try await Task.sleep(nanoseconds: 3_000_000_000)
            XCTAssertEqual(engine.currentTime - before, 3, accuracy: 1.5)
        } catch {
            engine.teardown()
            await engine.waitForPendingServerCalls()
            await restore(original, for: book, service: service, client: auth.client)
            throw error
        }
        engine.teardown()
        await engine.waitForPendingServerCalls()
        await restore(original, for: book, service: service, client: auth.client)
        auth.signOut()
    }

    func test_cancelledAndUnauthorisedDownloadsLeaveNoFilesBehind() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let books = try await allBooks(service)
        let dir = tempDir.appendingPathComponent("downloads")
        let store = DownloadStore(directory: dir)
        let manager = DownloadManager(store: store, identifier: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        func audioFiles() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0 != "downloads.json" }
        }

        // Start the largest book twice in a row, then cancel straight away.
        let big = try XCTUnwrap(books.max(by: { ($0.size ?? 0) < ($1.size ?? 0) }))
        try await manager.startDownload(item: big, auth: auth, allowsCellular: true)
        try await manager.startDownload(item: big, auth: auth, allowsCellular: true)
        try await Task.sleep(nanoseconds: 500_000_000)
        manager.cancel(id: big.id)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(store.record(for: big.id)?.status, .paused)
        XCTAssertEqual(try audioFiles(), [], "a cancelled download leaves nothing in the folder")
        XCTAssertNil(store.localTracks(for: big.id))
        manager.remove(id: big.id)

        // A download the server refuses must fail, not save the error body
        // as an audio file.
        let small = try XCTUnwrap(books.min(by: { ($0.size ?? .max) < ($1.size ?? .max) }))
        let expanded = try await service.expandedItem(id: small.id)
        let track = try XCTUnwrap(expanded.media.tracks?.first)
        let url = try XCTUnwrap(service.contentURL(for: track))
        manager.start(
            item: small,
            parts: [.init(index: track.index, url: url, fileName: "refused.m4b", startOffset: 0, duration: track.duration)],
            token: "forged.access.token",
            allowsCellular: true
        )
        try await wait("the refused download to fail", timeout: 60) { store.record(for: small.id)?.status == .failed }
        XCTAssertEqual(try audioFiles(), [])
        XCTAssertNil(store.localTracks(for: small.id))
        manager.remove(id: small.id)
        auth.signOut()
    }
}
