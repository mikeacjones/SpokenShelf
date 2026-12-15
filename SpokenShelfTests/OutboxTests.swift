import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The outbox through its interface, with a transport that records what it
/// was asked to send and fails on demand. No network, no server stub.
@MainActor
final class OutboxTests: XCTestCase {
    /// The in-memory adapter at the outbox's seam.
    private final class RecordingTransport: OutboxTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [PendingOperation] = []
        private var _outcomes: [Error?] = []

        var sent: [PendingOperation] { lock.withLock { _sent } }

        /// Scripts the next deliveries, oldest first: an error fails that
        /// delivery, nil lets it through. Unscripted deliveries succeed.
        func script(_ outcomes: Error?...) { lock.withLock { _outcomes.append(contentsOf: outcomes) } }
        func fail(with errors: Error...) { lock.withLock { _outcomes.append(contentsOf: errors.map(Optional.some)) } }

        /// How long each delivery takes.
        var delay: Duration = .zero
        private var _inFlight = 0
        private var _mostAtOnce = 0
        /// The most deliveries that were ever under way together.
        var mostAtOnce: Int { lock.withLock { _mostAtOnce } }

        func perform(_ op: PendingOperation) async throws {
            lock.withLock { _inFlight += 1; _mostAtOnce = max(_mostAtOnce, _inFlight) }
            defer { lock.withLock { _inFlight -= 1 } }
            if delay > .zero { try? await Task.sleep(for: delay) }
            let failure: Error? = lock.withLock { _outcomes.isEmpty ? nil : _outcomes.removeFirst() }
            if let failure { throw failure }
            lock.withLock { _sent.append(op) }
        }
    }

    private var transport: RecordingTransport!
    private var reachable = true
    private var database: LibraryDatabase!

    override func setUp() async throws {
        transport = RecordingTransport()
        reachable = true
        database = try LibraryDatabase.temporary()
    }

    private func makeOutbox() -> Outbox {
        Outbox(queue: PendingOperations(database: database), transport: { [unowned self] in self.reachable ? self.transport : nil })
    }

    private func bookmark(_ n: Double) -> PendingOperation { .createBookmark(itemID: "b", time: n, title: "t\(Int(n))") }

    func test_aChangeIsSentAtOnceWhenTheServerCanBeReached() async {
        let outbox = makeOutbox()
        await outbox.submit(bookmark(1))?.value
        XCTAssertEqual(transport.sent, [bookmark(1)])
        XCTAssertEqual(outbox.waitingCount, 0)
    }

    func test_withNoWayToTheServerAChangeWaitsBeforeSubmitReturns() {
        reachable = false
        let outbox = makeOutbox()
        XCTAssertNil(outbox.submit(bookmark(1)), "nothing to wait for: it is already queued")
        XCTAssertEqual(outbox.waiting, [bookmark(1)])
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func test_whileAnythingWaitsANewChangeWaitsBehindIt() async {
        reachable = false
        let outbox = makeOutbox()
        outbox.submit(bookmark(1))
        reachable = true
        // The server is back. 2 goes behind 1 in the queue, and the queue
        // is sent from its head.
        await outbox.submit(bookmark(2))?.value
        XCTAssertEqual(transport.sent, [bookmark(1), bookmark(2)], "delivered in the order they were made")
        XCTAssertEqual(outbox.waitingCount, 0)
    }

    func test_aChangeThatFailsToArriveIsKept() async {
        let outbox = makeOutbox()
        transport.fail(with: URLError(.timedOut))
        await outbox.submit(bookmark(1))?.value
        XCTAssertEqual(outbox.waiting, [bookmark(1)])
        await outbox.flush()
        XCTAssertEqual(transport.sent, [bookmark(1)])
    }

    func test_aChangeTheServerRejectsIsDropped() async {
        let outbox = makeOutbox()
        for status in [400, 403, 404, 422] {
            transport.fail(with: APIError.http(status: status, message: nil))
            await outbox.submit(bookmark(Double(status)))?.value
            XCTAssertEqual(outbox.waitingCount, 0, "HTTP \(status) cannot succeed on a retry")
        }
        XCTAssertTrue(transport.sent.isEmpty)
    }

    /// The fault this guards against: each change sent from a task of its
    /// own, so several were on their way at once and the server applied
    /// them in whatever order they landed.
    func test_changesMadeInQuickSuccessionAreSentOneAtATimeInOrder() async {
        let outbox = makeOutbox()
        transport.delay = .milliseconds(20)
        let tasks = (1...6).map { outbox.submit(bookmark(Double($0))) }
        XCTAssertEqual(outbox.waitingCount, 6, "each is in the queue until the server has answered for it")
        for task in tasks { await task?.value }
        XCTAssertEqual(transport.sent, (1...6).map { bookmark(Double($0)) })
        XCTAssertEqual(transport.mostAtOnce, 1, "never two on their way at once")
        XCTAssertEqual(outbox.waitingCount, 0)
    }

    /// With the server down, each new change used to try the head of the
    /// queue again: twenty changes, twenty attempts.
    func test_afterAFailureNewChangesWaitAWhileButAFlushStillTries() async {
        let outbox = makeOutbox()
        outbox.pauseAfterFailure = 60
        transport.fail(with: APIError.http(status: 503, message: nil))
        await outbox.submit(bookmark(1))?.value
        XCTAssertNil(outbox.submit(bookmark(2)), "queued, not tried: the server has just failed")
        XCTAssertNil(outbox.submit(bookmark(3)))
        XCTAssertEqual(outbox.waitingCount, 3)
        XCTAssertTrue(transport.sent.isEmpty)
        await outbox.flush()
        XCTAssertEqual(transport.sent, [bookmark(1), bookmark(2), bookmark(3)], "a flush always tries, and in order")
        XCTAssertNotNil(outbox.submit(bookmark(4)), "and once something has gone through, changes are sent as they are made")
    }

    /// A lone change made during the pause is sent when the pause ends,
    /// by the outbox itself: it must not wait for a sync to come along.
    func test_aChangeMadeDuringThePauseGoesByItselfWhenThePauseEnds() async {
        let outbox = makeOutbox()
        outbox.pauseAfterFailure = 0.3
        transport.fail(with: APIError.http(status: 503, message: nil))
        await outbox.submit(bookmark(1))?.value
        XCTAssertNil(outbox.submit(bookmark(2)))
        XCTAssertTrue(transport.sent.isEmpty)
        try? await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(transport.sent, [bookmark(1), bookmark(2)])
        XCTAssertEqual(outbox.waitingCount, 0)
    }

    func test_refusalsThatCanSucceedLaterAreKept() async {
        let outbox = makeOutbox()
        outbox.pauseAfterFailure = 0
        // Not signed in, timed out, rate limited, and a server error.
        for status in [401, 408, 429, 500] {
            transport.fail(with: APIError.http(status: status, message: nil))
            await outbox.submit(bookmark(Double(status)))?.value
        }
        XCTAssertEqual(outbox.waitingCount, 4)
    }

    func test_flushStopsAtTheFirstChangeThatCannotBeDeliveredAndKeepsOrder() async {
        reachable = false
        let outbox = makeOutbox()
        [1, 2, 3].forEach { outbox.submit(bookmark($0)) }
        reachable = true
        // 1 arrives, 2 times out: 3 must not jump ahead of 2.
        transport.script(nil, URLError(.networkConnectionLost))
        await outbox.flush()
        XCTAssertEqual(transport.sent, [bookmark(1)])
        XCTAssertEqual(outbox.waiting, [bookmark(2), bookmark(3)], "stopped at the one that did not arrive")
        await outbox.flush()
        XCTAssertEqual(transport.sent, [bookmark(1), bookmark(2), bookmark(3)])
        XCTAssertEqual(outbox.waitingCount, 0)
    }

    func test_flushDropsRejectedChangesAndCarriesOn() async {
        reachable = false
        let outbox = makeOutbox()
        [1, 2, 3].forEach { outbox.submit(bookmark($0)) }
        reachable = true
        transport.fail(with: APIError.http(status: 404, message: nil))
        await outbox.flush()
        XCTAssertEqual(transport.sent, [bookmark(2), bookmark(3)], "the rejected first change does not block the rest")
        XCTAssertEqual(outbox.waitingCount, 0)
    }

    func test_flushDoesNothingWithNoWayToTheServer() async {
        reachable = false
        let outbox = makeOutbox()
        outbox.submit(bookmark(1))
        await outbox.flush()
        XCTAssertEqual(outbox.waiting, [bookmark(1)])
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func test_whileBelievedOfflineChangesWaitButAFlushStillTries() async {
        var offline = true
        let outbox = Outbox(queue: PendingOperations(database: database), transport: { [unowned self] in self.transport },
                            believesOffline: { offline })
        XCTAssertNil(outbox.submit(bookmark(1)), "not tried, so it cannot hang on a dead connection")
        XCTAssertTrue(transport.sent.isEmpty)
        // A sync flushes before it knows whether the server is back.
        await outbox.flush()
        XCTAssertEqual(transport.sent, [bookmark(1)])
        offline = false
        await outbox.submit(bookmark(2))?.value
        XCTAssertEqual(transport.sent, [bookmark(1), bookmark(2)])
    }

    func test_waitingChangesSurviveARelaunch() async {
        reachable = false
        let first = makeOutbox()
        first.submit(.progress(itemID: "b", update: MediaProgressUpdate(currentTime: 42, isFinished: false)))
        first.submit(.hideSeries(itemID: "series"))

        // A new outbox over the same database, as after the app restarts.
        reachable = true
        let second = makeOutbox()
        XCTAssertEqual(second.waitingCount, 2)
        await second.flush()
        XCTAssertEqual(transport.sent.map(\.kind), ["progress", "hideSeries"])
    }
}
