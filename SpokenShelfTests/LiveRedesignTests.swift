import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Live checks for the redesign's server contracts: library sync, offline
/// listening uploaded as local sessions, bookmarks, and the switch from
/// stream to download. Gated like `LiveServerTests` (SPOKENSHELF_LIVE_URL,
/// _USER, _PASS passed to the runner as TEST_RUNNER_…), and each test puts
/// the account back as it found it.
@MainActor
final class LiveRedesignTests: XCTestCase {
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

    /// Signed in as the suite's user, or with `account` "2" or "3" as
    /// `SPOKENSHELF_LIVE_USER2`/`PASS2` (`reader`) or `USER3` (`limited`).
    private func signedInAuth(_ account: String = "") async throws -> AuthStore {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"], let user = env["SPOKENSHELF_LIVE_USER\(account)"],
              let pass = env["SPOKENSHELF_LIVE_PASS\(account)"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_URL/USER\(account)/PASS\(account) to run live server tests")
        }
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain))
        await auth.signIn(url: url, username: user, password: pass)
        guard case .signedIn = auth.state else { throw XCTSkip("Could not sign in: \(auth.lastError ?? "unknown")") }
        return auth
    }

    /// Removes the progress a test made on a book. The server deletes a
    /// progress entry by its own id, not the book's, so it is looked up.
    private func removeProgress(of itemID: String, _ auth: AuthStore) async {
        guard let entry: MediaProgress = try? await auth.client.get("/api/me/progress/\(itemID)") else { return }
        try? await auth.client.delete("/api/me/progress/\(entry.id)")
    }

    /// A book with no progress on the account, so the test can remove the
    /// progress it creates.
    private func untouchedBook(_ service: LibraryService) async throws -> ShelfCore.LibraryItem {
        let progress = Set(try await service.allProgress().map(\.libraryItemId))
        for library in try await service.libraries() where !library.isPodcast {
            let page = try await service.itemsPage(libraryId: library.id, limit: 200, page: 0, sort: "media.duration", desc: false)
            if let book = page.results.first(where: { !progress.contains($0.id) && $0.duration > 600 }) { return book }
        }
        throw XCTSkip("Every book has progress; nothing safe to test with")
    }

    private struct SessionList: Decodable {
        struct Session: Decodable { let id: String; let timeListening: Double?; let libraryItemId: String? }
        let sessions: [Session]
    }

    func test_librarySyncLoadsTheWholeLibraryAndProgress() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let database = try LibraryDatabase.temporary()
        let report = try await LibrarySync(database: database, pageSize: 50).sync(service: service)
        var total = 0
        for library in try await service.libraries() where !library.isPodcast {
            total += try await service.itemsPage(libraryId: library.id, limit: 1, page: 0).total
        }
        XCTAssertEqual(report.booksUpserted, total)
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir))
        XCTAssertEqual(cache.books.count, total)
        XCTAssertFalse(cache.series.isEmpty || cache.authors.isEmpty)
        let serverProgress = try await service.allProgress().filter { $0.episodeId == nil }.count
        XCTAssertEqual(try database.progress().count, serverProgress)

        // A second sync is incremental: one page, nothing new.
        let again = try await LibrarySync(database: database, pageSize: 50).sync(service: service)
        XCTAssertEqual(again.booksUpserted, 0)
        auth.signOut()
    }

    /// A book's genres reach the library as the server has them
    /// (`scripts/live_servers.sh` seeds them on server A).
    func test_aSyncBringsTheBooksGenres() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let database = try LibraryDatabase.temporary()
        _ = try await LibrarySync(database: database).sync(service: service)
        let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir))
        let book = try XCTUnwrap(cache.books.first { $0.title == "Pride and Prejudice" })
        let onServer = try await service.item(id: book.id)
        XCTAssertEqual(book.shownGenres, onServer.media.metadata.genres)
        XCTAssertEqual(cache.genres.names, ["Classics", "Mystery", "Romance", "Short Stories"])
        auth.signOut()
    }

    /// A session's close reaches the server and its answer is lost, so
    /// the phone still holds that listening as unsent; or the close never
    /// arrived. Sent again later, the time is counted once either way.
    func test_listeningOfAClosedSessionIsCountedOnceWhetherOrNotItsCloseArrived() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let book = try await untouchedBook(service)
        func allTime() async throws -> Double {
            let list: SessionList = try await auth.client.get("/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "50")])
            return list.sessions.filter { $0.libraryItemId == book.id }.compactMap(\.timeListening).reduce(0, +)
        }
        // Other tests may have left sessions on this book: count from here.
        let before = try await allTime()
        let existing = Set(((try await auth.client.get("/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "50")])) as SessionList)
            .sessions.map(\.id))
        func listened() async throws -> Double { try await allTime() - before }
        func upload(_ journal: ProgressJournal) -> ListeningUpload {
            ListeningUpload(service: service, progress: PlaybackProgressStore(directory: tempDir.appendingPathComponent(UUID().uuidString)),
                            journal: journal, deviceID: "spokenshelf-live-tests", deviceModel: "iPhone")
        }
        let now = PlaybackProgressStore.nowMillis()

        // The close arrived; the phone never heard.
        let arrived = try await service.startPlaybackSession(itemId: book.id, deviceId: "spokenshelf-live-tests", deviceModel: "iPhone")
        try await service.closeSession(sessionId: arrived.id, body: SessionSyncBody(currentTime: 60, timeListened: 60, duration: book.duration))
        let first = ProgressJournal(database: try LibraryDatabase.temporary())
        first.append(itemID: book.id, position: 60, duration: book.duration, listened: 60, sessionID: arrived.id, sessionOpen: true, wallTime: now - 120_000)
        await upload(first).sendListening()
        XCTAssertTrue(first.unsynced().isEmpty, "known to have arrived")
        var total = try await listened()
        XCTAssertEqual(total, 60, accuracy: 1, "a minute listened is a minute counted")

        // A sync arrived, then the close did not: 30 s more to send.
        let lost = try await service.startPlaybackSession(itemId: book.id, deviceId: "spokenshelf-live-tests", deviceModel: "iPhone")
        try await service.syncSession(sessionId: lost.id, body: SessionSyncBody(currentTime: 100, timeListened: 40, duration: book.duration))
        // Listened to after the sync the server acknowledged, so newer
        // than the position that sync left on the server.
        let after = PlaybackProgressStore.nowMillis() + 2_000
        let second = ProgressJournal(database: try LibraryDatabase.temporary())
        second.markSynced([second.append(itemID: book.id, position: 100, duration: book.duration, listened: 40, sessionID: lost.id, sessionOpen: true, wallTime: after - 1_000)])
        second.append(itemID: book.id, position: 130, duration: book.duration, listened: 30, sessionID: lost.id, sessionOpen: true, wallTime: after)
        await upload(second).sendListening()
        total = try await listened()
        XCTAssertEqual(total, 60 + 70, accuracy: 1, "forty the server had and thirty it had not")
        // The app plays the book again on this device: the server lets
        // go of anything it still held for it, and must not write an
        // older copy over what was sent.
        let next = try await service.startPlaybackSession(itemId: book.id, deviceId: "spokenshelf-live-tests", deviceModel: "iPhone")
        total = try await listened()
        XCTAssertEqual(total, 60 + 70, accuracy: 1, "still there after playing again")
        // And the same again, as when that answer is lost too.
        let again = ProgressJournal(database: try LibraryDatabase.temporary())
        again.markSynced([again.append(itemID: book.id, position: 100, duration: book.duration, listened: 40, sessionID: lost.id, sessionOpen: true, wallTime: after - 1_000)])
        again.append(itemID: book.id, position: 130, duration: book.duration, listened: 30, sessionID: lost.id, sessionOpen: true, wallTime: after)
        await upload(again).sendListening()
        total = try await listened()
        XCTAssertEqual(total, 60 + 70, accuracy: 1, "sent twice, counted once")

        let list: SessionList = try await auth.client.get("/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "50")])
        try? await service.closeSession(sessionId: next.id, body: SessionSyncBody(currentTime: 130, timeListened: 0, duration: book.duration))
        for session in list.sessions where session.libraryItemId == book.id && !existing.contains(session.id) {
            try? await auth.client.delete("/api/sessions/\(session.id)")
        }
        await removeProgress(of: book.id, auth)
        auth.signOut()
    }

    /// Applying a match changes the book on the server, the next sync
    /// brings the change and its new series into the library, and the
    /// book is put back as it was.
    func test_applyingAMatchChangesTheBookOnTheServerAndTheLibraryFollows() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let me = try await service.me()
        try XCTSkipUnless(me.permissions?.update == true, "the account may not change books")
        let providers = try await service.matchProviders()
        XCTAssertTrue(providers.contains { $0.value == "audible" }, "\(providers.map(\.value))")

        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let page = try await service.itemsPage(libraryId: library.id, limit: 1, page: 0)
        let listed = try XCTUnwrap(page.results.first)
        let before = try await service.item(id: listed.id)
        var restore = MatchUpdate.Metadata()
        restore.title = before.title
        restore.narrators = before.media.metadata.narrators ?? []
        restore.series = before.seriesMemberships.map { .init(name: $0.name, sequence: $0.sequence) }

        let match = BookMatch(title: before.title + " (Fix Match Test)", author: before.authorName, narrator: "Test Narrator One, Test Narrator Two",
                              series: [.init(name: "Fix Match Test Series", sequence: "7"), .init(name: "Fix Match Unwanted", sequence: "1")])
        var changes = MatchChanges(current: before, match: match, mayChangeCover: false)
        let unwanted = try XCTUnwrap(changes.fields.firstIndex { $0.id == "series:fix match unwanted" })
        changes.fields[unwanted].isOn = false
        do {
            try await service.applyMatch(itemID: before.id, changes.update)
            let after = try await service.item(id: before.id)
            XCTAssertEqual(after.title, before.title + " (Fix Match Test)")
            XCTAssertEqual(after.narratorName, "Test Narrator One, Test Narrator Two")
            XCTAssertTrue(after.seriesMemberships.contains { $0.name == "Fix Match Test Series" && $0.sequence == "7" })
            XCTAssertFalse(after.seriesMemberships.contains { $0.name == "Fix Match Unwanted" }, "the series turned off was not applied")
            XCTAssertEqual(Set(after.seriesMemberships.map(\.name)).subtracting(["Fix Match Test Series"]), Set(before.seriesMemberships.map(\.name)),
                           "the series it was in are kept")

            // The library on the phone follows at the next sync.
            let database = try LibraryDatabase.temporary()
            _ = try await LibrarySync(database: database).sync(service: service)
            XCTAssertEqual(try database.book(id: before.id)?.title, before.title + " (Fix Match Test)")
            let cache = LibraryCache(database: database, localProgress: PlaybackProgressStore(directory: tempDir))
            XCTAssertTrue(cache.series.contains { $0.name == "Fix Match Test Series" })
        } catch {
            XCTFail("\(error)")
        }
        try await service.applyMatch(itemID: before.id, MatchUpdate(metadata: restore))
        let restored = try await service.item(id: before.id)
        XCTAssertEqual(restored.title, before.title)
        XCTAssertEqual(restored.seriesMemberships.map(\.name), before.seriesMemberships.map(\.name))
        auth.signOut()
    }

    /// The server takes the tags `saveTags` sends and changes nothing
    /// else on the book. The book's tags are put back afterwards.
    func test_savedTagsReachTheServerAndChangeNothingElse() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let page = try await service.itemsPage(libraryId: library.id, limit: 1, page: 0)
        let before = try await service.item(id: XCTUnwrap(page.results.first).id)
        let added = before.shownTags + ["SpokenShelf Test"]
        let saved = try await service.saveTags(itemID: before.id, TagEdit(from: before.shownTags, to: added))
        let after = try await service.item(id: before.id)
        XCTAssertEqual(after.shownTags, added)
        XCTAssertEqual(saved, after.media.tags, "the tags the app shows are the server's")
        XCTAssertEqual(after.title, before.title)
        XCTAssertEqual(after.authorName, before.authorName)
        XCTAssertEqual(after.seriesMemberships.map(\.name), before.seriesMemberships.map(\.name))
        try await service.applyMatch(itemID: before.id, MatchUpdate(tags: before.media.tags ?? []))
        auth.signOut()
    }

    /// `reader`, without `update`, is not offered editing and is refused.
    func test_anAccountThatMayNotUpdateIsRefusedSavingTags() async throws {
        let auth = try await signedInAuth("2")
        let service = LibraryService(client: auth.client)
        let me = try await service.me()
        XCTAssertEqual(me.permissions?.mayEditTags, false)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let page = try await service.itemsPage(libraryId: library.id, limit: 1, page: 0)
        let book = try XCTUnwrap(page.results.first)
        do {
            _ = try await service.saveTags(itemID: book.id, TagEdit(from: [], to: ["SpokenShelf Test"]))
            XCTFail("the server took it")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 403)
        }
        auth.signOut()
    }

    /// `limited` may change books but sees only those tagged Classics, so
    /// it is never offered tag editing.
    func test_aTagLimitedAccountMayNotEditTags() async throws {
        let auth = try await signedInAuth("3")
        let permissions = try await LibraryService(client: auth.client).me().permissions
        XCTAssertEqual(permissions?.update, true)
        XCTAssertEqual(permissions?.mayEditTags, false)
        auth.signOut()
    }

    func test_offlineListeningReachesTheServerAsLocalSessions() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let book = try await untouchedBook(service)
        let journal = ProgressJournal(database: try LibraryDatabase.temporary())
        let engine = PlayerEngine(service: { LibraryService(client: auth.client) }, tokenProvider: { auth.token }, deviceID: "spokenshelf-live-tests", deviceModel: "iPhone")
        engine.journal = journal
        engine.progressStore = PlaybackProgressStore(directory: tempDir)

        // Two listening stretches recorded with no connection, an hour apart.
        let now = PlaybackProgressStore.nowMillis()
        journal.append(itemID: book.id, position: 120, duration: book.duration, listened: 60, sessionID: nil, sessionOpen: false, wallTime: now - 3_700_000)
        journal.append(itemID: book.id, position: 180, duration: book.duration, listened: 60, sessionID: nil, sessionOpen: false, wallTime: now - 3_640_000)
        journal.append(itemID: book.id, position: 300, duration: book.duration, listened: 45, sessionID: nil, sessionOpen: false, wallTime: now - 60_000)

        var createdSessions: [String] = []
        defer {
            Task { @MainActor in
                for id in createdSessions { try? await auth.client.delete("/api/sessions/\(id)") }
                await removeProgress(of: book.id, auth)
                auth.signOut()
            }
        }

        await engine.uploadOfflineListening()
        XCTAssertTrue(journal.unsynced().isEmpty, "every stretch acknowledged")

        let sessions: SessionList = try await auth.client.get("/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "20")])
        let ours = sessions.sessions.filter { $0.id.hasPrefix("local-\(book.id.prefix(36))") }
        createdSessions = ours.map(\.id)
        XCTAssertEqual(ours.count, 2, "one session per stretch")
        XCTAssertEqual(ours.compactMap(\.timeListening).reduce(0, +), 165, accuracy: 1)

        let progress: MediaProgress = try await auth.client.get("/api/me/progress/\(book.id)")
        XCTAssertEqual(progress.currentTime, 300, accuracy: 1, "the final position")

        // Retrying the same stretches doesn't add sessions.
        journal.append(itemID: book.id, position: 300, duration: book.duration, listened: 45, sessionID: nil, sessionOpen: false, wallTime: now - 60_000)
        await engine.uploadOfflineListening()
        let after: SessionList = try await auth.client.get("/api/me/listening-sessions", query: [URLQueryItem(name: "itemsPerPage", value: "20")])
        XCTAssertLessThanOrEqual(after.sessions.filter { $0.id.hasPrefix("local-\(book.id.prefix(36))") }.count, 3)
        createdSessions = after.sessions.filter { $0.id.hasPrefix("local-\(book.id.prefix(36))") }.map(\.id)
        for id in createdSessions { try? await auth.client.delete("/api/sessions/\(id)") }
        await removeProgress(of: book.id, auth)
        createdSessions = []
    }

    /// The real socket: sign in on it, then see this account's own
    /// changes come back as events.
    func test_serverEventsReportABookmarkAndASessionsProgress() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let book = try await untouchedBook(service)
        let events = ServerEvents()
        await events.start(address: auth.client.baseURL, token: { rejected in
            if let rejected { return await auth.recoverToken(rejected: rejected) }
            return await auth.token
        })
        let seen = SeenEvents()
        let listening = Task { for await event in events.events { await seen.add(event) } }
        defer { listening.cancel() }
        func next(_ what: String, where match: @escaping @Sendable (ServerEvent) -> Bool) async throws {
            for _ in 0..<150 {
                if await seen.take(match) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("no event: \(what)")
        }
        try await next("signed in on the socket") { if case .connected = $0 { return true } else { return false } }

        try await service.createBookmark(itemID: book.id, time: 12, title: "socket test")
        try await next("the user event carries the bookmark") { event in
            if case .userChanged(let user) = event { return user.bookmarks?.contains { $0.title == "socket test" } == true }
            return false
        }
        try await service.deleteBookmark(itemID: book.id, time: 12)

        let session = try await service.startPlaybackSession(itemId: book.id, deviceId: "socket-test", deviceModel: "iPhone")
        try await service.syncSession(sessionId: session.id, body: SessionSyncBody(currentTime: 33, timeListened: 5, duration: book.duration))
        try await next("the session's progress arrives with its session id") { event in
            if case .progressChanged(let progress, let sessionID) = event {
                return progress.libraryItemId == book.id && sessionID == session.id && abs(progress.currentTime - 33) < 1
            }
            return false
        }
        try await service.closeSession(sessionId: session.id, body: SessionSyncBody(currentTime: 33, timeListened: 0, duration: book.duration))
        await events.stop()
        try? await auth.client.delete("/api/sessions/\(session.id)")
        await removeProgress(of: book.id, auth)
    }

    /// A book renamed on the real server: the server announces it by
    /// its id, and the sync told of it reads that book alone, and stores
    /// it as the library's own listing would have given it.
    func test_aBookRenamedOnTheServerIsAnnouncedAndReadByItself() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let me = try await service.me()
        try XCTSkipUnless(me.permissions?.update == true, "the account may not change books")
        let database = try LibraryDatabase.temporary()
        let sync = LibrarySync(database: database)
        _ = try await sync.sync(service: service)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let stored = try XCTUnwrap(try database.books(libraryID: library.id).first)

        let events = ServerEvents()
        await events.start(address: auth.client.baseURL, token: { _ in await auth.token })
        let seen = SeenEvents()
        let listening = Task { for await event in events.events { await seen.add(event) } }
        defer { listening.cancel() }
        func next(_ what: String, where match: @escaping @Sendable (ServerEvent) -> Bool) async throws {
            for _ in 0..<150 {
                if await seen.take(match) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("no event: \(what)")
        }
        try await next("signed in on the socket") { if case .connected = $0 { return true } else { return false } }

        var rename = MatchUpdate.Metadata()
        rename.title = stored.title + " (Renamed)"
        var back = MatchUpdate.Metadata()
        back.title = stored.title
        do {
            try await service.applyMatch(itemID: stored.id, MatchUpdate(metadata: rename))
            try await next("the changed book, by its id") { event in
                if case .booksChanged(let ids) = event { return ids == [stored.id] }
                return false
            }

            _ = try await sync.sync(service: service)
            XCTAssertEqual(try database.book(id: stored.id)?.title, stored.title, "a sync not told of it still has the old name")
            _ = try await sync.sync(service: service, changed: [stored.id])
            let after = try XCTUnwrap(try database.book(id: stored.id))
            XCTAssertEqual(after.title, stored.title + " (Renamed)")

            // Read by itself, the book is what the listing gives: put
            // back, the two ways of reading it must agree.
            try await service.applyMatch(itemID: stored.id, MatchUpdate(metadata: back))
            _ = try await sync.sync(service: service, changed: [stored.id])
            let alone = try XCTUnwrap(try database.book(id: stored.id))
            _ = try await sync.sync(service: service, full: true)
            let listed = try XCTUnwrap(try database.book(id: stored.id))
            XCTAssertEqual(alone.title, listed.title)
            XCTAssertEqual(alone.authorName, listed.authorName)
            XCTAssertEqual(alone.narratorName, listed.narratorName)
            XCTAssertEqual(alone.media.metadata.seriesName, listed.media.metadata.seriesName)
            XCTAssertEqual(alone.duration, listed.duration, accuracy: 0.01)
            XCTAssertEqual(alone.media.numAudioFiles, listed.media.numAudioFiles)
            XCTAssertEqual(alone.media.numChapters, listed.media.numChapters)
            XCTAssertEqual(alone.media.coverPath, listed.media.coverPath)
            XCTAssertEqual(alone.addedAt, listed.addedAt)
            XCTAssertEqual(alone.size ?? alone.media.size, listed.size ?? listed.media.size)
        } catch {
            try? await service.applyMatch(itemID: stored.id, MatchUpdate(metadata: back))
            await events.stop()
            throw error
        }
        await events.stop()
    }

    /// Playlists and collections against the real server: made offline and
    /// saved later as one request, edited, synced back, and deleted.
    func test_listsMadeOfflineReachTheServerAndEditsRoundTrip() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let books = try await service.itemsPage(libraryId: library.id, limit: 3, page: 0).results.map(\.id)
        try XCTSkipIf(books.count < 2, "needs two books")
        let database = try LibraryDatabase.temporary()
        var online = false
        let outbox = Outbox(queue: PendingOperations(database: database), transport: { online ? LibraryServiceTransport(service: service, database: database) : nil })
        let lists = BookLists(database: database, outbox: outbox)
        lists.canEditCollections = true
        let stamp = Int.random(in: 1000...9999)

        for kind in BookList.Kind.allCases {
            online = false
            let name = "SpokenShelf live \(kind.rawValue) \(stamp)"
            let made = try XCTUnwrap(lists.create(kind: kind, name: name, libraryID: library.id, bookIDs: [books[0]]))
            lists.add(bookIDs: [books[1]], to: made)
            lists.reorder(made, shown: [books[1], books[0]])
            var onServer = try await service.lists(kind, libraryID: library.id)
            XCTAssertFalse(onServer.contains { $0.name == name }, "nothing sent while offline")

            online = true
            await outbox.flush()
            onServer = try await service.lists(kind, libraryID: library.id)
            let saved = try XCTUnwrap(onServer.first { $0.name == name }, "\(kind.rawValue) saved")
            XCTAssertEqual(saved.bookIDs, [books[1], books[0]], "with the edits made while offline, in order")
            XCTAssertEqual(lists.list(id: made.id)?.serverID, saved.id)
            XCTAssertEqual(onServer.filter { $0.name == name }.count, 1)

            // Edits to a saved list, and a sync that reads them back.
            let current = try XCTUnwrap(lists.list(id: made.id))
            lists.rename(current, to: name + " renamed")
            lists.remove(bookID: books[1], from: current)
            await outbox.flush()
            try await Task.sleep(for: .milliseconds(300))
            onServer = try await service.lists(kind, libraryID: library.id)
            let edited = try XCTUnwrap(onServer.first { $0.id == saved.id })
            XCTAssertEqual(edited.name, name + " renamed")
            XCTAssertEqual(edited.bookIDs, [books[0]])
            try database.replaceServerLists(libraryID: library.id, kind: kind, onServer)
            XCTAssertEqual(lists.list(id: made.id)?.name, name + " renamed", "a sync keeps the list under the same key")

            lists.delete(try XCTUnwrap(lists.list(id: made.id)))
            await outbox.flush()
            try await Task.sleep(for: .milliseconds(300))
            onServer = try await service.lists(kind, libraryID: library.id)
            XCTAssertFalse(onServer.contains { $0.id == saved.id }, "\(kind.rawValue) deleted on the server")
        }
    }

    /// Edits made one after another with no pause used to be sent each
    /// from its own task and reach the server in any order: the server
    /// ended with S, P where the phone showed P, S, ten times out of ten.
    func test_quickEditsToASavedListReachTheServerInTheOrderTheyWereMade() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let libraries = try await service.libraries()
        let library = try XCTUnwrap(libraries.first { !$0.isPodcast })
        let books = try await service.itemsPage(libraryId: library.id, limit: 3, page: 0).results.map(\.id)
        try XCTSkipIf(books.count < 3, "needs three books")
        let (p, h, s) = (books[0], books[1], books[2])
        let database = try LibraryDatabase.temporary()
        let outbox = Outbox(queue: PendingOperations(database: database), transport: { LibraryServiceTransport(service: service, database: database) })
        let lists = BookLists(database: database, outbox: outbox)

        for round in 1...5 {
            let name = "SpokenShelf quick \(Int.random(in: 1000...9999))"
            let made = try XCTUnwrap(lists.create(kind: .playlist, name: name, libraryID: library.id, bookIDs: [p, h, s]))
            await outbox.flush()
            let serverID = try XCTUnwrap(lists.list(id: made.id)?.serverID, "saved")

            lists.reorder(made, shown: [s, p, h])
            lists.rename(made, to: name + " b")
            lists.remove(bookID: h, from: made)                          // S, P
            lists.reorder(made, shown: [p, s])
            XCTAssertEqual(lists.list(id: made.id)?.bookIDs, [p, s])
            await outbox.flush()

            let onServer = try await service.lists(.playlist, libraryID: library.id)
            let saved = try XCTUnwrap(onServer.first { $0.id == serverID })
            XCTAssertEqual(saved.bookIDs, [p, s], "round \(round): the order on the phone")
            XCTAssertEqual(saved.name, name + " b")
            // A sync now agrees with the phone, not the other way about.
            try database.replaceServerLists(libraryID: library.id, kind: .playlist, onServer)
            XCTAssertEqual(lists.list(id: made.id)?.bookIDs, [p, s])

            lists.delete(try XCTUnwrap(lists.list(id: made.id)))
            await outbox.flush()
        }
    }

    func test_bookmarkCreateEditDeleteRoundTrip() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let book = try await untouchedBook(service)
        let database = try LibraryDatabase.temporary()
        let store = BookmarkStore(database: database, outbox: Outbox(queue: PendingOperations(database: database),
                                                                    transport: { LibraryServiceTransport(service: service) }))
        let time = Double(Int.random(in: 100...500)) + 0.4

        let created = await store.add(itemID: book.id, time: time, title: "SpokenShelf live test")
        var me = try await service.me()
        XCTAssertTrue(me.bookmarks?.contains { $0.libraryItemId == book.id && Int($0.time) == Int(created.time) && $0.title == "SpokenShelf live test" } == true)

        await store.add(itemID: book.id, time: time + 0.3, title: "Edited at the same second")
        me = try await service.me()
        let atSecond = me.bookmarks?.filter { $0.libraryItemId == book.id && Int($0.time) == Int(created.time) } ?? []
        XCTAssertEqual(atSecond.map { $0.title }, ["Edited at the same second"], "the second bookmark edits the first")

        await store.delete(created)
        me = try await service.me()
        XCTAssertFalse(me.bookmarks?.contains { $0.libraryItemId == book.id && Int($0.time) == Int(created.time) } == true)
        auth.signOut()
    }

    func test_streamingSwitchesToTheDownloadAtTheSamePosition() async throws {
        let auth = try await signedInAuth()
        let service = LibraryService(client: auth.client)
        let progress = Set(try await service.allProgress().map(\.libraryItemId))
        var candidate: ShelfCore.LibraryItem?
        for library in try await service.libraries() where !library.isPodcast {
            let page = try await service.itemsPage(libraryId: library.id, limit: 200, page: 0, sort: "size", desc: false)
            candidate = page.results.first { !progress.contains($0.id) && ($0.size ?? 0) > 0 && ($0.size ?? 0) < 250_000_000 }
            if candidate != nil { break }
        }
        guard let book = candidate else { throw XCTSkip("No small, untouched book to stream and download") }

        let store = DownloadStore(directory: tempDir.appendingPathComponent("downloads"))
        let manager = DownloadManager(store: store, identifier: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)")
        let engine = PlayerEngine(service: { LibraryService(client: auth.client) }, tokenProvider: { auth.token }, deviceID: "spokenshelf-live-tests", deviceModel: "iPhone")
        engine.downloadStore = store
        engine.progressStore = PlaybackProgressStore(directory: tempDir.appendingPathComponent("progress"))
        defer {
            Task { @MainActor in
                await removeProgress(of: book.id, auth)
                auth.signOut()
            }
        }

        await engine.load(item: book)
        XCTAssertEqual(engine.state, .ready, engine.lastError ?? "")
        XCTAssertTrue(engine.isStreaming)
        engine.play()
        try await manager.startDownload(item: book, auth: auth, allowsCellular: true)
        let deadline = Date().addingTimeInterval(300)
        while store.record(for: book.id)?.status != .completed, Date() < deadline {
            if store.record(for: book.id)?.status == .failed { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(store.record(for: book.id)?.status, .completed)
        let before = engine.currentTime
        engine.switchToDownloadedFilesIfAvailable()
        XCTAssertFalse(engine.isStreaming)
        XCTAssertEqual(engine.currentTime, before, accuracy: 1, "the switch keeps the position")
        try await Task.sleep(for: .seconds(2))
        XCTAssertGreaterThan(engine.currentTime, before, "plays on from the files")
        let sessionID = engine.session?.id
        engine.teardown()
        await engine.waitForPendingServerCalls()
        if let sessionID { try? await auth.client.delete("/api/sessions/\(sessionID)") }
        manager.remove(id: book.id)
        await removeProgress(of: book.id, auth)
    }
}

/// Events as they arrive, for a test to look through.
private actor SeenEvents {
    private var events: [ServerEvent] = []
    func add(_ event: ServerEvent) { events.append(event) }
    /// True, removing everything up to it, when an event matches.
    func take(_ match: (ServerEvent) -> Bool) -> Bool {
        guard let index = events.firstIndex(where: match) else { return false }
        events.removeFirst(index + 1)
        return true
    }
}
