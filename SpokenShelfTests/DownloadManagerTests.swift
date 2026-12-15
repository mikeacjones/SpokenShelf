import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Drives `DownloadManager` through a fake transport, standing in for the
/// background `URLSession` that `URLProtocol` stubs can't reach.
@MainActor
final class FakeDownloadTransport: DownloadTransport {
    struct Started {
        let id: Int
        let request: URLRequest
        let resumeData: Data?
        let tag: TaskTag
        let notBefore: Date
    }

    var onEvent: (@MainActor (DownloadTransportEvent) -> Void)?
    var authorization: (@MainActor (_ taskID: Int, _ tag: String) async -> String?)?
    private(set) var started: [Started] = []
    private(set) var active: [Int: TaskTag] = [:]
    private(set) var maxActive = 0
    private(set) var cancelled: [Int] = []
    var existing: [DownloadTransportTask] = []
    private var nextID: Int
    private let staging: URL

    init(staging: URL, firstID: Int = 100) {
        self.staging = staging
        self.nextID = firstID
    }

    func start(_ request: URLRequest, resumeData: Data?, tag: String, notBefore: Date) -> Int {
        nextID += 1
        let parsed = TaskTag(tag)!
        started.append(Started(id: nextID, request: request, resumeData: resumeData, tag: parsed, notBefore: notBefore))
        active[nextID] = parsed
        maxActive = max(maxActive, active.count)
        return nextID
    }

    func cancel(taskID: Int, producingResumeData: Bool, completion: @escaping @MainActor (Data?) -> Void) {
        active.removeValue(forKey: taskID)
        cancelled.append(taskID)
        let data = producingResumeData ? Data("resume-\(taskID)".utf8) : nil
        Task { @MainActor in completion(data) }
    }

    func existingTasks(_ completion: @escaping @MainActor ([DownloadTransportTask]) -> Void) {
        for task in existing { active[task.id] = TaskTag(task.tag) }
        let tasks = existing
        Task { @MainActor in completion(tasks) }
    }

    // MARK: Driving events

    /// Lets a transfer go, asking for its header as the system does.
    func letGo(_ id: Int) async -> String? {
        guard let tag = active[id] else { return nil }
        return await authorization?(id, tag.encoded)
    }

    func task(for recordID: String, part: Int) -> Int? {
        active.first { $0.value.recordID == recordID && $0.value.partIndex == part }?.key
    }

    func progress(_ id: Int, written: Int64, expected: Int64? = nil) {
        guard let tag = active[id] else { return }
        onEvent?(.progress(taskID: id, tag: tag.encoded, written: written, expected: expected))
    }

    /// - Parameter spare: room set aside past the file's end, as APFS
    ///   leaves on a file that came in slowly.
    func finish(_ id: Int, bytes: Int, status: Int = 200, expected: Int64? = nil, mimeType: String? = nil, spare: Int = 0) {
        guard let tag = active.removeValue(forKey: id) else { return }
        let file = staging.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try? Data(repeating: 0x61, count: bytes).write(to: file)
        if spare > 0 {
            let descriptor = open(file.path, O_RDWR)
            var room = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: off_t(spare), fst_bytesalloc: 0)
            _ = fcntl(descriptor, F_PREALLOCATE, &room)
            close(descriptor)
        }
        onEvent?(.finished(taskID: id, tag: tag.encoded, file: file, statusCode: status, expectedBytes: expected, mimeType: mimeType))
    }

    func fail(_ id: Int, code: Int = NSURLErrorNetworkConnectionLost, resumeData: Data? = nil) {
        guard let tag = active.removeValue(forKey: id) else { return }
        let failure = DownloadTransportFailure(domain: NSURLErrorDomain, code: code, message: "error \(code)")
        onEvent?(.failed(taskID: id, tag: tag.encoded, failure: failure, resumeData: resumeData))
    }
}

@MainActor
private final class Calls {
    var rejected: [String?] = []
    var answer: CheckedContinuation<String?, Never>?
    var answers: [CheckedContinuation<String?, Never>] = []
}

@MainActor
final class DownloadManagerTests: XCTestCase {
    private var tempDir: URL!
    private var store: DownloadStore!
    private var transport: FakeDownloadTransport!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = DownloadStore(directory: tempDir.appendingPathComponent("Downloads"))
        transport = FakeDownloadTransport(staging: tempDir.appendingPathComponent("staging"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private func makeManager(
        refreshToken: (@MainActor (String?) async -> String?)? = nil,
        localSource: (@Sendable (URL) -> URL?)? = nil
    ) async -> DownloadManager {
        let manager = DownloadManager(
            store: store,
            transport: transport,
            refreshToken: refreshToken,
            localSourceProvider: localSource,
            retryDelay: { _ in 0 },
            relaunchGrace: 0
        )
        // Let the relaunch adoption finish.
        await settle()
        return manager
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func waitUntil(
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(2)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for \(what)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func item(_ id: String) throws -> ShelfCore.LibraryItem {
        let object: [String: Any] = [
            "id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0,
            "media": ["id": "m-\(id)", "metadata": ["title": "Book"], "duration": 100],
        ]
        return try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func parts(_ id: String, count: Int, size: Int64? = 100) -> [DownloadManager.PartRequest] {
        (1...count).map { n in
            DownloadManager.PartRequest(
                index: n,
                url: URL(string: "https://example.com/api/items/\(id)/file/\(n)")!,
                fileName: "\(id)-\(n).mp3",
                startOffset: Double(n - 1) * 10,
                duration: 10,
                expectedBytes: size
            )
        }
    }

    private func start(_ manager: DownloadManager, _ id: String, parts count: Int, size: Int64? = 100, token: String? = "token-1") throws {
        manager.start(item: try item(id), parts: parts(id, count: count, size: size), token: token, allowsCellular: false)
    }

    private func onlyTask(_ id: String, part: Int = 1, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        try XCTUnwrap(transport.task(for: id, part: part), "no transfer for \(id) part \(part)", file: file, line: line)
    }

    // MARK: Custom headers

    func test_customHeadersGoOnDownloadRequestsNotInTheURL() async throws {
        let manager = await makeManager()
        manager.extraHeaders = { ["X-Proxy-Key": "secret-value"] }
        try start(manager, "hdr", parts: 1)
        let request = try XCTUnwrap(transport.started.last?.request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Proxy-Key"), "secret-value")
        XCTAssertFalse(request.url!.absoluteString.contains("secret-value"))
        XCTAssertFalse(request.url!.absoluteString.contains("token"))
    }

    // MARK: Resume

    func test_pauseThenResumeContinuesFromResumeData() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1)
        let first = try onlyTask("book")
        transport.progress(first, written: 40, expected: 100)
        XCTAssertEqual(store.record(for: "book")?.progress ?? 0, 0.4, accuracy: 0.001)

        manager.pause(id: "book")
        XCTAssertEqual(store.record(for: "book")?.status, .paused)
        XCTAssertEqual(transport.cancelled, [first])
        await waitUntil("resume data saved") { store.resumeData(recordID: "book", partIndex: 1) != nil }
        XCTAssertEqual(store.record(for: "book")?.progress ?? 0, 0.4, accuracy: 0.001, "pause keeps partial progress")
        let onDisk = try String(contentsOf: store.metadataURL, encoding: .utf8)
        XCTAssertFalse(onDisk.contains("resume-\(first)"), "resume data is not in downloads.json")

        manager.resume(id: "book")
        let second = try onlyTask("book")
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(transport.started.last?.resumeData, Data("resume-\(first)".utf8), "resumed from resume data, not from zero")
        transport.progress(second, written: 70)
        transport.finish(second, bytes: 100)
        XCTAssertEqual(store.record(for: "book")?.status, .completed)
        XCTAssertTrue(store.isComplete("book"))
        XCTAssertNil(store.resumeData(recordID: "book", partIndex: 1), "resume data is cleaned up after success")
    }

    /// Signed out and in again between the pause and the resume: the
    /// transfer goes on with the new sign-in's token, not the one it
    /// began with.
    func test_resumeCarriesTheTokenItIsGivenNotTheOneItBeganWith() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 2, token: "before-sign-out")
        XCTAssertEqual(transport.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer before-sign-out")
        manager.pause(id: "book")
        await waitUntil("paused") { manager.activeTransferCount == 0 }
        let startedBefore = transport.started.count

        manager.resume(id: "book", token: "after-sign-in")
        await waitUntil("resumed") { self.transport.started.count == startedBefore + 2 }
        for started in transport.started.suffix(2) {
            XCTAssertEqual(started.request.value(forHTTPHeaderField: "Authorization"), "Bearer after-sign-in")
        }

        // With none given, as before: the one it has.
        manager.pause(id: "book")
        await waitUntil("paused again") { manager.activeTransferCount == 0 }
        manager.resume(id: "book")
        await waitUntil("resumed again") { self.transport.started.count == startedBefore + 4 }
        XCTAssertEqual(transport.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer after-sign-in")
    }

    /// Paused because the sign-in is ending: nothing that holds its
    /// token is kept, and the file that was part-way starts again.
    func test_pausedForASignOutKeepsNoResumeDataAndStartsThePartAgain() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 2, token: "before-sign-out")
        let first = try onlyTask("book", part: 1)
        transport.finish(first, bytes: 100)
        let second = try onlyTask("book", part: 2)
        transport.progress(second, written: 40, expected: 100)

        manager.pause(id: "book", keepingResumeData: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(store.resumeData(recordID: "book", partIndex: 2))
        XCTAssertEqual(store.record(for: "book")?.status, .paused)
        XCTAssertEqual(store.record(for: "book")?.resolvedParts.map(\.state), [.complete, .queued], "the finished file stays")
        XCTAssertEqual(store.record(for: "book")?.downloadedBytes, 100, "the part-way file counts for nothing now")

        manager.resume(id: "book", token: "after-sign-in")
        let again = try XCTUnwrap(transport.started.last)
        XCTAssertNil(again.resumeData)
        XCTAssertEqual(again.request.value(forHTTPHeaderField: "Authorization"), "Bearer after-sign-in")
        XCTAssertEqual(again.tag.partIndex, 2)
    }

    /// A download the listener paused, with the sign-in ending later.
    func test_aPausedDownloadForgetsItsSignIn() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1, token: "before-sign-out")
        let task = try onlyTask("book")
        transport.progress(task, written: 40, expected: 100)
        manager.pause(id: "book")
        await waitUntil("resume data saved") { self.store.resumeData(recordID: "book", partIndex: 1) != nil }

        manager.forgetSignIn(id: "book")
        XCTAssertNil(store.resumeData(recordID: "book", partIndex: 1))
        XCTAssertEqual(store.record(for: "book")?.downloadedBytes, 0)
        manager.resume(id: "book", token: "after-sign-in")
        XCTAssertNil(transport.started.last?.resumeData)
        XCTAssertEqual(transport.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer after-sign-in")
    }

    func test_failureResumeDataIsUsedForTheRetry() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1)
        let first = try onlyTask("book")
        transport.fail(first, code: NSURLErrorTimedOut, resumeData: Data("partial".utf8))
        await waitUntil("retry") { self.transport.started.count == 2 }
        XCTAssertEqual(transport.started.last?.resumeData, Data("partial".utf8))
        _ = manager
    }

    /// Persuasion, 1,374,529 bytes, took 2,113,536 on disk.
    func test_aDownloadedFileTakesNoMoreRoomThanItsLength() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1, size: 1_000_000)
        transport.finish(try onlyTask("book"), bytes: 1_000_000, spare: 700_000)
        let record = try XCTUnwrap(store.record(for: "book"))
        XCTAssertEqual(record.status, .completed)
        XCTAssertLessThan(store.bytesOnDisk(for: record), 1_100_000)
    }

    // MARK: Retry

    func test_aRetryIsHandedOverAtOnceToBeginAfterItsBackoff() async throws {
        let manager = await makeManager()
        manager.retryDelay = { _ in 30 }
        try start(manager, "book", parts: 1)
        transport.finish(try onlyTask("book"), bytes: 20, status: 503)
        XCTAssertEqual(transport.started.count, 2)
        XCTAssertEqual(try XCTUnwrap(transport.started.last).notBefore.timeIntervalSinceNow, 30, accuracy: 10)
    }

    func test_aTransferLetGoCarriesTheTokenAsItIsThen() async throws {
        let manager = await makeManager(refreshToken: { _ in "token-2" })
        try start(manager, "book", parts: 1, token: "token-1")
        let header = await transport.letGo(try onlyTask("book"))
        XCTAssertEqual(header, "Bearer token-2")
    }

    /// A sign-out stops the book while a transfer's token is still being
    /// fetched. The answer, arriving late, is the ended session's. The
    /// book holds no token of its own, as after a relaunch, so there is
    /// none whose going could show that the sign-in ended.
    func test_aTokenAnsweredAfterTheBookWasStoppedIsNotKept() async throws {
        let calls = Calls()
        let manager = await makeManager(refreshToken: { _ in await withCheckedContinuation { calls.answer = $0 } })
        try start(manager, "book", parts: 1, token: nil)
        let transfer = try onlyTask("book")
        let asked = Task { await self.transport.letGo(transfer) }
        await waitUntil("the token to be asked for") { calls.answer != nil }
        manager.pause(id: "book", keepingResumeData: false)
        calls.answer?.resume(returning: "old-session")
        _ = await asked.value
        manager.resume(id: "book")
        XCTAssertEqual(transport.started.dropFirst().map { $0.request.value(forHTTPHeaderField: "Authorization") }, [nil])
    }

    /// Stopped for a sign-out and taken up again with no token given, as
    /// the watch does, while the first transfer's token was fetched: its
    /// answer, the ended session's, came first and was kept, so the next
    /// transfer's answer was taken for one from another sign-in.
    func test_aTokenAnsweredToATransferStoppedMeanwhileIsNotKept() async throws {
        let calls = Calls()
        let manager = await makeManager(refreshToken: { _ in await withCheckedContinuation { calls.answers.append($0) } })
        try start(manager, "book", parts: 1, token: nil)
        let first = try onlyTask("book")
        let old = Task { await self.transport.letGo(first) }
        await waitUntil("the first transfer to ask") { calls.answers.count == 1 }
        manager.pause(id: "book", keepingResumeData: false)
        manager.resume(id: "book")
        let second = try onlyTask("book")
        let new = Task { await self.transport.letGo(second) }
        await waitUntil("the second transfer to ask") { calls.answers.count == 2 }
        calls.answers[0].resume(returning: "old-session")
        _ = await old.value
        calls.answers[1].resume(returning: "new-session")
        _ = await new.value
        transport.fail(second)
        XCTAssertEqual(transport.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer new-session")
    }

    /// After a relaunch a transfer can be let go before the manager has
    /// taken it back. Its token was not kept, so its 401 refreshed
    /// nothing and the retry was sent the token just refused.
    func test_aTokenAnsweredBeforeARelaunchedTransferIsTakenBackIsKept() async throws {
        let first = await makeManager()
        try start(first, "book", parts: 1, token: "token-1")
        let transfer = try onlyTask("book")
        let relaunched = FakeDownloadTransport(staging: tempDir.appendingPathComponent("staging"), firstID: 500)
        relaunched.existing = [DownloadTransportTask(id: transfer, tag: TaskTag(recordID: "book", partIndex: 1).encoded)]
        store = DownloadStore(directory: store.directory)
        transport = relaunched
        let manager = DownloadManager(store: store, transport: relaunched, refreshToken: { rejected in rejected == nil ? "token-1" : "token-2" },
                                      retryDelay: { _ in 0 }, relaunchGrace: 0)
        XCTAssertEqual(manager.activeTransferCount, 0, "taken back already")
        _ = await relaunched.letGo(transfer)
        await settle()
        relaunched.finish(transfer, bytes: 10, status: 401)
        await waitUntil("the part to start again") { relaunched.started.count == 1 }
        XCTAssertEqual(relaunched.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer token-2")
    }

    /// Another part's 401 refreshed the token while this transfer's was
    /// fetched. This one was sent the older token, so its own 401 would
    /// have refreshed the newer one, needlessly, a second time.
    func test_aTransferLetGoWhileAnotherPartRefreshedTheTokenCarriesTheRefreshedOne() async throws {
        let calls = Calls()
        let manager = await makeManager(refreshToken: { rejected in
            if rejected != nil { return "token-2" }
            return await withCheckedContinuation { calls.answer = $0 }
        })
        try start(manager, "book", parts: 2, token: "token-1")
        let first = try onlyTask("book", part: 1)
        let asked = Task { await self.transport.letGo(first) }
        await waitUntil("the token to be asked for") { calls.answer != nil }
        transport.finish(try onlyTask("book", part: 2), bytes: 10, status: 401)
        await waitUntil("the other part to start again") { self.transport.started.count == 3 }
        calls.answer?.resume(returning: "token-1")
        let header = await asked.value
        XCTAssertEqual(header, "Bearer token-2")
    }

    /// What a retry is sent with after `change` was made to the book while
    /// a transfer's token was being fetched, the answer being the token
    /// the book began with.
    private func retryHeader(began token: String, whileFetching change: (DownloadManager) throws -> Void) async throws -> String? {
        let calls = Calls()
        let manager = await makeManager(refreshToken: { _ in await withCheckedContinuation { calls.answer = $0 } })
        try start(manager, "book", parts: 1, token: token)
        let transfer = try onlyTask("book")
        let asked = Task { await self.transport.letGo(transfer) }
        await waitUntil("the token to be asked for") { calls.answer != nil }
        try change(manager)
        calls.answer?.resume(returning: token)
        _ = await asked.value
        let before = transport.started.count
        transport.fail(try onlyTask("book"))
        return transport.started.dropFirst(before).last?.request.value(forHTTPHeaderField: "Authorization")
    }

    /// Stopped for a sign-out and taken up under the next sign-in, all
    /// while the token was being fetched: the answer is the ended
    /// session's, and the book keeps the token it was taken up with.
    func test_aTokenAnsweredAfterTheBookWasResumedUnderANewSignInIsNotKept() async throws {
        let header = try await retryHeader(began: "old-session") { manager in
            manager.pause(id: "book", keepingResumeData: false)
            manager.resume(id: "book", token: "new-session")
        }
        XCTAssertEqual(header, "Bearer new-session")
    }

    func test_aTokenAnsweredAfterTheBookWasStartedAgainByAnotherAccountIsNotKept() async throws {
        let header = try await retryHeader(began: "account-a") { manager in
            manager.remove(id: "book")
            try self.start(manager, "book", parts: 1, token: "account-b")
        }
        XCTAssertEqual(header, "Bearer account-b")
    }

    func test_serverErrorTwiceThenSuccessCompletes() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1)
        transport.finish(try onlyTask("book"), bytes: 20, status: 500)
        await waitUntil("first retry") { self.transport.started.count == 2 }
        XCTAssertEqual(store.record(for: "book")?.status, .downloading)
        transport.finish(try onlyTask("book"), bytes: 20, status: 503)
        await waitUntil("second retry") { self.transport.started.count == 3 }
        transport.finish(try onlyTask("book"), bytes: 100)
        let record = try XCTUnwrap(store.record(for: "book"))
        XCTAssertEqual(record.status, .completed)
        XCTAssertNil(record.lastError)
        XCTAssertEqual(try Data(contentsOf: store.localURL(for: record.resolvedParts[0])).count, 100, "the error bodies were not saved")
        _ = manager
    }

    func test_tooManyRequestsAndTimeoutsAreRetried() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1)
        transport.finish(try onlyTask("book"), bytes: 5, status: 429)
        await waitUntil("retry after 429") { self.transport.started.count == 2 }
        transport.fail(try onlyTask("book"), code: NSURLErrorNotConnectedToInternet)
        await waitUntil("retry after offline") { self.transport.started.count == 3 }
        transport.finish(try onlyTask("book"), bytes: 100)
        XCTAssertEqual(store.record(for: "book")?.status, .completed)
        _ = manager
    }

    func test_givesUpAfterFiveRetriesAndLeavesNothingBehind() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 2)
        transport.finish(try onlyTask("book", part: 2), bytes: 100)
        for attempt in 1...6 {
            await waitUntil("attempt \(attempt)") { self.transport.task(for: "book", part: 1) != nil }
            transport.finish(try onlyTask("book"), bytes: 1, status: 502)
        }
        await settle()
        let record = try XCTUnwrap(store.record(for: "book"))
        XCTAssertEqual(record.status, .failed)
        XCTAssertTrue(record.lastError?.contains("502") ?? false, record.lastError ?? "")
        XCTAssertEqual(transport.started.count, 7, "one first try plus five retries for part 1, one for part 2")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0 != "downloads.json" }
        XCTAssertEqual(leftovers, [], "a failed book leaves nothing in the folder")
    }

    func test_unauthorizedRefreshesTheTokenOnce() async throws {
        let calls = Calls()
        let manager = await makeManager(refreshToken: { rejected in
            calls.rejected.append(rejected)
            return "token-2"
        })
        try start(manager, "book", parts: 1, token: "token-1")
        XCTAssertEqual(transport.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer token-1")
        transport.finish(try onlyTask("book"), bytes: 10, status: 401)
        await waitUntil("retry with new token") { self.transport.started.count == 2 }
        XCTAssertEqual(calls.rejected, ["token-1"])
        XCTAssertEqual(transport.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer token-2")

        transport.finish(try onlyTask("book"), bytes: 10, status: 401)
        await settle()
        let record = try XCTUnwrap(store.record(for: "book"))
        XCTAssertEqual(record.status, .failed, "a second 401 fails instead of looping")
        XCTAssertEqual(calls.rejected.count, 1)
        XCTAssertTrue(record.lastError?.contains("401") ?? false)
    }

    func test_unauthorizedWithoutRefreshFails() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1, token: "forged")
        transport.finish(try onlyTask("book"), bytes: 10, status: 401)
        XCTAssertEqual(store.record(for: "book")?.status, .failed)
    }

    func test_notFoundFailsTheBookClearly() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 3)
        transport.finish(try onlyTask("book", part: 1), bytes: 100)
        let second = try onlyTask("book", part: 2)
        let third = try onlyTask("book", part: 3)
        transport.finish(second, bytes: 30, status: 404)

        let record = try XCTUnwrap(store.record(for: "book"))
        XCTAssertEqual(record.status, .failed)
        XCTAssertEqual(record.lastError, "An audio file of this book is no longer on the server (HTTP 404)")
        XCTAssertTrue(transport.cancelled.contains(third), "the book's other transfers stop")
        XCTAssertEqual(transport.started.count, 3, "a 404 is not retried")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.localURL(for: record.resolvedParts[0]).path))
        _ = manager
    }

    // MARK: Concurrency

    func test_defaultTransportBoundsConcurrentTransfers() {
        let manager = DownloadManager(
            store: store,
            identifier: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)"
        )
        XCTAssertEqual(manager.maxConcurrentTransfers, URLSessionDownloadTransport.connectionsAtOnce)
    }

    private func trackMetadataWrites() -> () -> Int {
        var writes = 0
        store.writeMetadata = { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        }
        return { writes }
    }

    func test_manyTrackBookRunsBoundedTransfersAndAdvancesAsEachFinishes() async throws {
        let manager = await makeManager()
        try start(manager, "long", parts: 96)
        try start(manager, "next", parts: 2)
        XCTAssertEqual(manager.activeTransferCount, 3)
        XCTAssertEqual(transport.active.count, 3)
        XCTAssertEqual(transport.started.map(\.tag.partIndex), [1, 2, 3])
        XCTAssertEqual(store.record(for: "long")?.resolvedParts.filter { $0.state == .queued }.count, 93)
        XCTAssertEqual(store.record(for: "next")?.status, .queued)

        var completed = 0
        while let next = transport.active.keys.min() {
            transport.finish(next, bytes: 100)
            completed += 1
            XCTAssertLessThanOrEqual(manager.activeTransferCount, 3)
            XCTAssertLessThanOrEqual(transport.active.count, 3)
        }
        XCTAssertEqual(completed, 98)
        XCTAssertEqual(transport.maxActive, 3)
        XCTAssertEqual(transport.started.prefix(96).map(\.tag.partIndex), Array(1...96))
        XCTAssertEqual(store.record(for: "long")?.status, .completed)
        XCTAssertEqual(store.record(for: "next")?.status, .completed)
    }

    func test_enqueueingManyTrackBookPersistsOnce() async throws {
        let manager = await makeManager()
        let writeCount = trackMetadataWrites()
        let beforeStart = writeCount()
        try start(manager, "long", parts: 96)
        XCTAssertEqual(writeCount() - beforeStart, 1, "enqueueing a multi-track book writes downloads.json once")

        let reloaded = DownloadStore(directory: store.directory)
        let saved = try XCTUnwrap(reloaded.record(for: "long"))
        XCTAssertEqual(saved.status, .downloading)
        XCTAssertEqual(saved.resolvedParts.prefix(3).map(\.state), [.downloading, .downloading, .downloading])
        XCTAssertEqual(saved.resolvedParts.dropFirst(3).filter { $0.state == .queued }.count, 93)

        let beforeFinish = writeCount()
        transport.finish(try onlyTask("long", part: 1), bytes: 100)
        XCTAssertEqual(writeCount() - beforeFinish, 1, "finishing a track and starting the next writes once")

        let beforePause = writeCount()
        manager.pause(id: "long", keepingResumeData: false)
        XCTAssertEqual(writeCount() - beforePause, 1, "pausing writes once")

        let beforeResume = writeCount()
        manager.resume(id: "long")
        XCTAssertEqual(writeCount() - beforeResume, 1, "resuming a multi-track book writes once")
    }

    func test_pausingAndCancellingManyTrackBookLeavesNoStuckTasks() async throws {
        let manager = await makeManager()
        let writeCount = trackMetadataWrites()
        try start(manager, "long", parts: 96)
        try start(manager, "next", parts: 2)

        // Complete track 1 so tracks 2, 3, 4 are in flight and 5...96 are queued.
        transport.finish(try onlyTask("long", part: 1), bytes: 100)
        XCTAssertEqual(manager.activeTransferCount, 3)

        // Pause "long": its 3 active transfers stop and "next" immediately takes the freed slots.
        let beforePause = writeCount()
        manager.pause(id: "long")
        XCTAssertEqual(writeCount() - beforePause, 1, "pausing and promoting the next book writes once")
        await waitUntil("resume data saved for paused active tracks") {
            [2, 3, 4].allSatisfy { self.store.resumeData(recordID: "long", partIndex: $0) != nil }
        }
        XCTAssertEqual(store.record(for: "long")?.status, .paused)
        XCTAssertFalse(transport.active.values.contains { $0.recordID == "long" })
        XCTAssertEqual(store.record(for: "long")?.resolvedParts.filter { $0.state == .downloading }.count, 0)
        XCTAssertEqual(store.record(for: "next")?.status, .downloading)

        // Drain "next", then resume "long" and cancel it mid-flight (including immediately after pause).
        for id in Array(transport.active.keys) { transport.finish(id, bytes: 100) }
        XCTAssertEqual(store.record(for: "next")?.status, .completed)

        manager.resume(id: "long")
        XCTAssertEqual(manager.activeTransferCount, 3)
        let activeBeforeCancel = Set(transport.active.keys)

        let beforeCancel = writeCount()
        manager.cancel(id: "long")
        await settle()
        XCTAssertEqual(writeCount() - beforeCancel, 1, "cancelling writes once")
        XCTAssertEqual(manager.activeTransferCount, 0)
        XCTAssertTrue(transport.active.isEmpty, "no active transfers remain")
        XCTAssertTrue(activeBeforeCancel.isSubset(of: Set(transport.cancelled)), "every active transfer was cancelled")
        XCTAssertEqual(store.record(for: "long")?.status, .paused)
        XCTAssertEqual(store.record(for: "long")?.progress, 0)
        XCTAssertFalse(store.hasResumeData(recordID: "long"))
        XCTAssertEqual(store.record(for: "long")?.resolvedParts.filter { $0.state != .queued }.count, 0)
    }

    func test_pausingOneBookFreesItsSlotsForAnother() async throws {
        let manager = await makeManager()
        try start(manager, "a", parts: 3)
        try start(manager, "b", parts: 2)
        XCTAssertNil(transport.task(for: "b", part: 1))
        manager.pause(id: "a")
        await waitUntil("b starts") { self.transport.task(for: "b", part: 2) != nil }
        XCTAssertEqual(store.record(for: "b")?.status, .downloading)
    }

    // MARK: Integrity

    func test_truncatedFileIsDetectedAndRetried() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1, size: 100)
        transport.finish(try onlyTask("book"), bytes: 60)
        XCTAssertNotEqual(store.record(for: "book")?.status, .completed, "a short file is not a success")
        await waitUntil("retry") { self.transport.started.count == 2 }
        XCTAssertTrue(store.record(for: "book")?.lastError?.contains("60 of 100") ?? false)
        transport.finish(try onlyTask("book"), bytes: 100)
        XCTAssertEqual(store.record(for: "book")?.status, .completed)
        _ = manager
    }

    func test_responseSizeIsUsedWhenTheServerGaveNoSize() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1, size: nil)
        transport.finish(try onlyTask("book"), bytes: 50, expected: 80)
        await waitUntil("retry") { self.transport.started.count == 2 }
        transport.finish(try onlyTask("book"), bytes: 80, expected: 80)
        XCTAssertEqual(store.record(for: "book")?.status, .completed)
        _ = manager
    }

    /// Cached track metadata can go stale after an in-place edit on the server
    /// (e.g. re-tagging or embedding cover art without rescanning). When the
    /// HTTP response delivers the full length it promised, the download
    /// succeeds and updates its recorded size to match what arrived.
    func test_responseContentLengthOverridesStaleMetadataSize() async throws {
        let manager = await makeManager()
        // File shrank on disk since the last scan.
        try start(manager, "smaller", parts: 1, size: 1000)
        transport.finish(try onlyTask("smaller"), bytes: 860, expected: 860, mimeType: "audio/mp4")
        let smaller = try XCTUnwrap(store.record(for: "smaller"))
        XCTAssertEqual(smaller.status, .completed)
        XCTAssertEqual(smaller.totalBytes, 860)
        XCTAssertEqual(smaller.downloadedBytes, 860)

        // File grew on disk since the last scan.
        try start(manager, "larger", parts: 1, size: 1000)
        transport.finish(try onlyTask("larger"), bytes: 1200, expected: 1200, mimeType: "audio/mp4")
        let larger = try XCTUnwrap(store.record(for: "larger"))
        XCTAssertEqual(larger.status, .completed)
        XCTAssertEqual(larger.totalBytes, 1200)
        XCTAssertEqual(larger.downloadedBytes, 1200)
        _ = manager
    }

    func test_captivePortalHTMLOn200IsRetriedAndRejected() async throws {
        let manager = await makeManager()
        try start(manager, "portal", parts: 1, size: 1000)
        for attempt in 1...6 {
            await waitUntil("attempt \(attempt)") { self.transport.task(for: "portal", part: 1) != nil }
            transport.finish(try onlyTask("portal"), bytes: 120, expected: 120, mimeType: "text/html")
        }
        await settle()
        let record = try XCTUnwrap(store.record(for: "portal"))
        XCTAssertEqual(record.status, .failed)
        XCTAssertTrue(record.lastError?.contains("text/html") ?? false, record.lastError ?? "")
        XCTAssertNil(store.localTracks(for: "portal"))
        _ = manager
    }

    func test_emptyFileOn200IsRetriedAndRejected() async throws {
        let manager = await makeManager()
        try start(manager, "empty", parts: 1, size: 100)
        transport.finish(try onlyTask("empty"), bytes: 0, expected: nil, mimeType: "audio/mp4")
        await waitUntil("retry after empty") { self.transport.started.count == 2 }
        XCTAssertTrue(store.record(for: "empty")?.lastError?.contains("empty") ?? false)
        transport.finish(try onlyTask("empty"), bytes: 100, expected: 100, mimeType: "audio/mp4")
        XCTAssertEqual(store.record(for: "empty")?.status, .completed)
        _ = manager
    }

    func test_expectedFileSizeHandles200And206AndSkipsContentEncoded() throws {
        let url = URL(string: "https://example.com/file.m4b")!
        let ok200 = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "139954855"])
        XCTAssertEqual(URLSessionDownloadTransport.expectedFileSize(from: ok200), 139_954_855)

        let partial206 = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 1000-139954854/139954855", "Content-Length": "139953855"]
        )
        XCTAssertEqual(URLSessionDownloadTransport.expectedFileSize(from: partial206), 139_954_855)

        let gzipped = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "50000", "Content-Encoding": "gzip"]
        )
        XCTAssertNil(URLSessionDownloadTransport.expectedFileSize(from: gzipped))
    }

    // MARK: Progress

    func test_progressIsMonotonicAndExactlyOneAtTheEnd() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 2, size: 100)
        var samples: [Double] = []
        func sample() { samples.append(store.record(for: "book")?.progress ?? -1) }
        XCTAssertEqual(store.record(for: "book")?.totalBytes, 200, "total known up front from track sizes")
        sample()

        let a = try onlyTask("book", part: 1)
        let b = try onlyTask("book", part: 2)
        transport.progress(a, written: 50); sample()
        transport.progress(b, written: 80); sample()
        // Part 2 fails without resume data and starts again from zero.
        transport.fail(b, code: NSURLErrorNetworkConnectionLost)
        sample()
        await waitUntil("retry") { self.transport.task(for: "book", part: 2) != nil }
        let b2 = try onlyTask("book", part: 2)
        transport.progress(b2, written: 10); sample()
        transport.progress(a, written: 30); sample() // stale lower value
        transport.progress(b2, written: 90); sample()
        transport.finish(a, bytes: 100); sample()
        transport.finish(b2, bytes: 100); sample()

        for (previous, next) in zip(samples, samples.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next, previous, "progress went backwards: \(samples)")
        }
        XCTAssertEqual(samples.last, 1.0)
        XCTAssertEqual(store.record(for: "book")?.downloadedBytes, 200)
        _ = manager
    }

    func test_aBurstOfProgressReportsChangesTheStoreAFewTimes() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1, size: 1_000)
        let task = try onlyTask("book")
        var shown: [Int64] = []
        for written in 1...1_000 {
            transport.progress(task, written: Int64(written))
            let bytes = store.record(for: "book")?.downloadedBytes ?? 0
            if bytes != shown.last { shown.append(bytes) }
        }
        XCTAssertLessThan(shown.count, 10, "the store changed at \(shown.count) of 1,000 reports")
        _ = manager
    }

    /// Two files of a book reporting together: each file's bytes land,
    /// not only those of the file that reported first.
    func test_eachFileOfABookReportingTogetherHasItsBytesStored() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 2)
        transport.progress(try onlyTask("book", part: 1), written: 30)
        transport.progress(try onlyTask("book", part: 2), written: 40)
        await waitUntil("both files' bytes stored") { self.store.record(for: "book")?.downloadedBytes == 70 }
        _ = manager
    }

    /// A transfer that goes quiet after a report shows that report, not
    /// the one before it.
    func test_theLastReportBeforeASilenceIsStored() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1)
        let task = try onlyTask("book")
        transport.progress(task, written: 10)
        transport.progress(task, written: 50)
        await waitUntil("the last report stored") { self.store.record(for: "book")?.downloadedBytes == 50 }
        _ = manager
    }

    /// The first report after a resume, or after a cancel and a new
    /// start, is stored at once, whatever came just before.
    func test_theFirstReportAfterAResumeOrARestartIsStoredAtOnce() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1)
        transport.progress(try onlyTask("book"), written: 40)
        manager.pause(id: "book")
        manager.resume(id: "book")
        await waitUntil("resumed") { self.transport.task(for: "book", part: 1) != nil }
        transport.progress(try onlyTask("book"), written: 55)
        XCTAssertEqual(store.record(for: "book")?.downloadedBytes, 55, "after a resume")

        manager.cancel(id: "book")
        try start(manager, "book", parts: 1)
        transport.progress(try onlyTask("book"), written: 30)
        XCTAssertEqual(store.record(for: "book")?.downloadedBytes, 30, "after a cancel and a new start")
    }

    // MARK: In the background

    /// Reported from use: on cellular, downloads stopped once the app
    /// had been in the background a while, also while a book was
    /// playing. A transfer started in the background is one the system
    /// lets wait for Wi-Fi, and the manager started each next file as
    /// one finished. Handing every file over when the book is asked for
    /// leaves none to start later.
    func test_withNoLimitOfItsOwnEveryFileIsHandedOverWhenTheBookIsAskedFor() async throws {
        let manager = await makeManager()
        manager.maxConcurrentTransfers = .max
        try start(manager, "book", parts: 8)
        try start(manager, "other", parts: 4)
        XCTAssertEqual(transport.started.count, 12, "every file of both books is with the transport at once")
        XCTAssertFalse(store.records.values.flatMap(\.resolvedParts).contains { $0.state == .queued })

        // One finishes, as the system reports while the app is in the
        // background: nothing new has to be started.
        transport.finish(try onlyTask("book", part: 1), bytes: 100)
        XCTAssertEqual(transport.started.count, 12)
    }

    // MARK: Relaunch

    func test_relaunchAdoptsRunningTransfersAndStartsQueuedParts() async throws {
        let first = await makeManager()
        try start(first, "book", parts: 5)
        let running = transport.active
        XCTAssertEqual(running.count, 3)
        // Part 1 finishes, part 4 starts; then the app is killed.
        transport.finish(try onlyTask("book", part: 1), bytes: 100)
        XCTAssertEqual(store.record(for: "book")?.resolvedParts.map(\.state), [.complete, .downloading, .downloading, .downloading, .queued])

        // The relaunched app: same folder, the system still runs parts 2 and 3;
        // part 4's transfer was lost.
        let survivors = transport.active.filter { $0.value.partIndex != 4 }
        let relaunchedStore = DownloadStore(directory: store.directory)
        let relaunchedTransport = FakeDownloadTransport(staging: tempDir.appendingPathComponent("staging"), firstID: 500)
        relaunchedTransport.existing = survivors.map { DownloadTransportTask(id: $0.key, tag: $0.value.encoded) }
        store = relaunchedStore
        transport = relaunchedTransport
        let calls = Calls()
        let manager = await makeManager(refreshToken: { rejected in
            calls.rejected.append(rejected)
            return "token-after-launch"
        })

        await waitUntil("the free slot is used") { relaunchedTransport.started.count == 1 && manager.activeTransferCount == 3 }
        XCTAssertEqual(relaunchedTransport.started.map(\.tag.partIndex), [5], "adopted parts are not restarted; the queued part takes the free slot")
        XCTAssertNil(relaunchedTransport.started.first?.request.value(forHTTPHeaderField: "Authorization"), "no token survives a relaunch")
        XCTAssertEqual(relaunchedStore.record(for: "book")?.resolvedParts[3].state, .queued, "part 4 lost its transfer and is queued again")

        // Completions delivered for adopted transfers are accepted, and the
        // stranded part 4 starts in the freed slot.
        for id in survivors.keys { relaunchedTransport.finish(id, bytes: 100) }
        await waitUntil("part 4 restarts") { relaunchedTransport.task(for: "book", part: 4) != nil }
        // Part 4 needs a token now: 401, refresh, retry.
        relaunchedTransport.finish(try XCTUnwrap(relaunchedTransport.task(for: "book", part: 4)), bytes: 1, status: 401)
        await waitUntil("part 4 retried") { relaunchedTransport.task(for: "book", part: 4) != nil }
        XCTAssertEqual(calls.rejected, [nil])
        XCTAssertEqual(relaunchedTransport.started.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer token-after-launch")
        relaunchedTransport.finish(try XCTUnwrap(relaunchedTransport.task(for: "book", part: 4)), bytes: 100)
        relaunchedTransport.finish(try XCTUnwrap(relaunchedTransport.task(for: "book", part: 5)), bytes: 100)

        XCTAssertEqual(relaunchedStore.record(for: "book")?.status, .completed)
        XCTAssertEqual(relaunchedStore.localTracks(for: "book")?.count, 5, "a completed, playable book")
    }

    func test_relaunchRestartsPartsWhoseTransferVanished() async throws {
        let first = await makeManager()
        try start(first, "book", parts: 2)
        let relaunchedStore = DownloadStore(directory: store.directory)
        store = relaunchedStore
        transport = FakeDownloadTransport(staging: tempDir.appendingPathComponent("staging"), firstID: 500)
        let manager = await makeManager()
        await waitUntil("both parts restart") { self.transport.started.count == 2 }
        XCTAssertEqual(relaunchedStore.record(for: "book")?.status, .downloading)
        _ = manager
    }

    // MARK: Cancel and remove

    func test_cancelRemovesFilesAndResumeData() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 2)
        transport.finish(try onlyTask("book", part: 1), bytes: 100)
        manager.pause(id: "book")
        await waitUntil("resume data") { store.resumeData(recordID: "book", partIndex: 2) != nil }

        manager.cancel(id: "book")
        let record = try XCTUnwrap(store.record(for: "book"))
        XCTAssertEqual(record.status, .paused)
        XCTAssertEqual(record.progress, 0)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(names, ["downloads.json"], "cancel leaves nothing behind")

        manager.remove(id: "book")
        XCTAssertNil(store.record(for: "book"))
    }

    func test_resumeAfterFailureStartsAgain() async throws {
        let manager = await makeManager()
        try start(manager, "book", parts: 1)
        transport.finish(try onlyTask("book"), bytes: 1, status: 404)
        XCTAssertEqual(store.record(for: "book")?.status, .failed)
        manager.resume(id: "book")
        transport.finish(try onlyTask("book"), bytes: 100)
        XCTAssertEqual(store.record(for: "book")?.status, .completed)
    }

    // MARK: Server address changes

    func test_resumingPausedDownloadAfterServerAddressChangeUsesCurrentBaseURLAndDropsStaleResumeData() async throws {
        var baseURL = URL(string: "https://old.example.com/old-abs")!
        let manager = await makeManager()
        manager.serverBaseURL = { baseURL }
        let bookParts = [
            DownloadManager.PartRequest(
                index: 1,
                url: URL(string: "https://old.example.com/old-abs/api/items/book/file/1")!,
                fileName: "book-1.mp3",
                startOffset: 0,
                duration: 10,
                expectedBytes: 100
            ),
            DownloadManager.PartRequest(
                index: 2,
                url: URL(string: "https://old.example.com/old-abs/api/items/book/file/2")!,
                fileName: "book-2.mp3",
                startOffset: 10,
                duration: 10,
                expectedBytes: 100
            ),
        ]
        manager.start(item: try item("book"), parts: bookParts, token: "token-1", allowsCellular: false)
        transport.finish(try onlyTask("book", part: 1), bytes: 100)
        let second = try onlyTask("book", part: 2)
        transport.progress(second, written: 40, expected: 100)

        manager.pause(id: "book")
        await waitUntil("resume data saved") { self.store.resumeData(recordID: "book", partIndex: 2) != nil }

        // Server moved to a new host, port, and subdirectory prefix with trailing slash.
        baseURL = URL(string: "https://new.example.com:8443/books/")!
        manager.resume(id: "book", token: "token-2")

        let resumed = try XCTUnwrap(transport.started.last)
        XCTAssertEqual(resumed.tag.partIndex, 2)
        XCTAssertEqual(resumed.request.url?.absoluteString, "https://new.example.com:8443/books/api/items/book/file/2")
        XCTAssertNil(resumed.resumeData, "resume data embeds the old server URL and must be dropped when the address changes")
        XCTAssertEqual(resumed.request.value(forHTTPHeaderField: "Authorization"), "Bearer token-2")
        XCTAssertEqual(store.record(for: "book")?.resolvedParts[1].remoteURL, "https://new.example.com:8443/books/api/items/book/file/2")
    }

    func test_resumingFailedDownloadAfterServerAddressChangeUsesCurrentBaseURL() async throws {
        var baseURL = URL(string: "https://old.example.com/abs")!
        let manager = await makeManager()
        manager.serverBaseURL = { baseURL }
        let bookParts = [
            DownloadManager.PartRequest(
                index: 1,
                url: URL(string: "https://old.example.com/abs/api/items/book/file/track%201?foo=bar")!,
                fileName: "book-1.mp3",
                startOffset: 0,
                duration: 10,
                expectedBytes: 100
            ),
        ]
        manager.start(item: try item("book"), parts: bookParts, token: "token-1", allowsCellular: false)
        transport.finish(try onlyTask("book"), bytes: 1, status: 404)
        XCTAssertEqual(store.record(for: "book")?.status, .failed)

        // Subdirectory prefix removed on the new server address.
        baseURL = URL(string: "http://192.168.1.50:13378")!
        manager.resume(id: "book", token: "token-2")

        let retried = try XCTUnwrap(transport.started.last)
        XCTAssertEqual(retried.request.url?.absoluteString, "http://192.168.1.50:13378/api/items/book/file/track%201?foo=bar")
        XCTAssertEqual(store.record(for: "book")?.remoteURL, "http://192.168.1.50:13378/api/items/book/file/track%201?foo=bar")
        transport.finish(try onlyTask("book"), bytes: 100)
        XCTAssertEqual(store.record(for: "book")?.status, .completed)
    }

    // MARK: Local sources

    func test_localSourceIsCopiedInsteadOfDownloaded() async throws {
        let source = tempDir.appendingPathComponent("demo.mp3")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 321).write(to: source)
        let manager = await makeManager(localSource: { _ in source })
        // The track metadata's size doesn't apply to a bundled demo file.
        try start(manager, "demo", parts: 2, size: 999)
        await waitUntil("copied") { self.store.record(for: "demo")?.status == .completed }
        XCTAssertTrue(transport.started.isEmpty, "no network transfer")
        XCTAssertEqual(store.localTracks(for: "demo")?.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the source stays")
    }

    // MARK: Storage

    func test_lowStorageWhenFreeSpaceIsBelowBookPlusOneGigabyte() {
        let free: Int64 = 3_000_000_000
        let store = DownloadStore(directory: tempDir.appendingPathComponent("low"), freeSpaceProvider: { free })
        XCTAssertFalse(store.isLowStorage(forBytes: 1_900_000_000))
        XCTAssertTrue(store.isLowStorage(forBytes: 2_000_000_001))
        let unknown = DownloadStore(directory: tempDir.appendingPathComponent("unknown"), freeSpaceProvider: { nil })
        XCTAssertFalse(unknown.isLowStorage(forBytes: .max))
        XCTAssertNotNil(DownloadStore(directory: tempDir.appendingPathComponent("real")).freeSpace, "the simulator reports free space")
    }
}
