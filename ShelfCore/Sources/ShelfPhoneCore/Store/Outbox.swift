import Foundation
import ShelfCore

/// Carries one change to the server. The seam between the outbox's rules
/// and the network: `LibraryServiceTransport` in the app, an in-memory
/// one in tests.
public protocol OutboxTransport: Sendable {
    func perform(_ op: PendingOperation) async throws
}

/// The app's transport: each operation as its Audiobookshelf request.
public struct LibraryServiceTransport: OutboxTransport {
    public let service: LibraryService
    /// Where list operations look their list up; without it they are
    /// not sent.
    public let database: LibraryDatabase?

    public init(service: LibraryService, database: LibraryDatabase? = nil) {
        self.service = service
        self.database = database
    }

    public func perform(_ op: PendingOperation) async throws {
        switch op {
        case .createBookmark(let id, let time, let title):
            try await service.createBookmark(itemID: id, time: time, title: title)
        case .updateBookmark(let id, let time, let title):
            try await service.updateBookmark(itemID: id, time: time, title: title)
        case .deleteBookmark(let id, let time):
            try await service.deleteBookmark(itemID: id, time: time)
        case .progress(let id, let update):
            try await service.updateProgress(itemId: id, update: update)
        case .hideSeries(let id):
            try await service.removeSeriesFromContinueListening(seriesId: id)
        case .listCreate, .listRename, .listSetBooks, .listDelete:
            guard let database else { throw APIError.missingBaseURL }
            try await perform(list: op, database: database)
        }
    }
}

/// Every change the listener makes that the server must hear about goes
/// through here: `submit` it and forget it. The outbox writes it down,
/// sends it now when it can, keeps it across launches when it cannot, and
/// `flush` sends what is waiting.
///
/// The rules it keeps, so no caller has to:
/// - the server sees changes in the order they were made, one at a time:
///   every change is written to the queue first and the queue is sent
///   from its head by one sender, so two changes are never on their way
///   at once and a later one cannot arrive first;
/// - a change is in the queue until the server has answered for it, so
///   anything that asks "is a change to this still waiting?" (a sync
///   deciding whose copy of a list to keep) is right while one is in
///   flight;
/// - a change the server rejects outright (4xx other than 401, 408, 429)
///   is dropped, since sending it again cannot succeed;
/// - anything else that fails is kept, and sending stops at the first
///   change that cannot be delivered so order is preserved.
@MainActor
public final class Outbox {
    private let queue: PendingOperations
    /// The way to the server; nil while signed out, when nothing can be
    /// sent at all.
    public var transport: @MainActor () -> OutboxTransport?
    /// True while the app believes the server is out of reach. A new
    /// change then waits instead of being tried and timing out, but
    /// `flush` still tries: a flush is how being back online is found out.
    public var believesOffline: @MainActor () -> Bool
    /// The newest pass over the queue. Each waits for the one before, so
    /// there is only ever one sender.
    private var sending: Task<Void, Never>?
    /// When sending last stopped at a change that could not be delivered.
    /// For a little while after, a new change only joins the queue: with
    /// the server down, twenty changes are not twenty attempts. `flush`
    /// always tries.
    private var stoppedAt: Date?
    public var pauseAfterFailure: TimeInterval = 5

    public init(queue: PendingOperations, transport: @escaping @MainActor () -> OutboxTransport? = { nil },
         believesOffline: @escaping @MainActor () -> Bool = { false }) {
        self.queue = queue
        self.transport = transport
        self.believesOffline = believesOffline
    }

    /// Changes waiting to be sent, oldest first, the one in flight
    /// included.
    public var waiting: [PendingOperation] { queue.all().map(\.op) }
    public var waitingCount: Int { queue.count }

    /// Queues the change and, when the server is thought to be in reach,
    /// sends the queue. The change is in the queue before this returns.
    /// The returned task finishes when the queue has been sent as far as
    /// it would go; nil when nothing was tried (offline or signed out).
    @discardableResult
    public func submit(_ op: PendingOperation) -> Task<Void, Never>? {
        queue.enqueue(op)
        guard !believesOffline(), transport() != nil else { return nil }
        if let stoppedAt, Date().timeIntervalSince(stoppedAt) < pauseAfterFailure {
            // It goes by itself when the pause is over: a lone change
            // must not wait for whatever happens to sync next.
            sendAfterPause()
            return nil
        }
        return send()
    }

    /// Takes back the changes still waiting that say where a book
    /// stands: its place, or that it is played or unplayed. For when
    /// the listener has played the book since: what the player saves
    /// from then on is the later word, but the server stamps a change
    /// when it arrives, so a mark made offline and sent first would
    /// look newer than the listening that followed it, and that
    /// listening would give way to it.
    ///
    /// - Returns: whether anything was taken back.
    @discardableResult
    public func withdrawPlace(itemID: String) -> Bool {
        var withdrew = false
        for (id, op) in queue.all() {
            guard case .progress(let item, let patch) = op, item == itemID, patch.currentTime != nil || patch.isFinished != nil else { continue }
            queue.remove(id)
            withdrew = true
        }
        return withdrew
    }

    /// Sends what is waiting, in order. Does nothing while signed out; it
    /// does try while the app believes it is offline.
    public func flush() async {
        await send().value
    }

    /// One attempt when the pause ends, however many changes ask for it.
    private var afterPause: Task<Void, Never>?

    private func sendAfterPause() {
        guard afterPause == nil, let stoppedAt else { return }
        let wait = max(pauseAfterFailure - Date().timeIntervalSince(stoppedAt), 0) + 0.05
        afterPause = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            self.afterPause = nil
            guard self.queue.count > 0, !self.believesOffline() else { return }
            await self.send().value
        }
    }

    private func send() -> Task<Void, Never> {
        let earlier = sending
        let task = Task { [weak self] in
            await earlier?.value
            await self?.sendWaiting()
        }
        sending = task
        return task
    }

    private func sendWaiting() async {
        guard let transport = transport() else { return }
        for (id, op) in queue.all() {
            do {
                try await transport.perform(op)
                queue.remove(id)
                stoppedAt = nil
            } catch let error where Self.isRejection(error) {
                DiagnosticsLog.shared.record("Dropped \(op.kind): \(Self.describe(error))")
                queue.remove(id)
            } catch {
                stoppedAt = Date()
                return
            }
        }
    }

    /// The server understood and said no; trying again cannot help.
    private static func isRejection(_ error: Error) -> Bool {
        (error as? APIError)?.isRejection ?? false
    }

    private static func describe(_ error: Error) -> String {
        if case APIError.http(let status, _) = error { return "HTTP \(status)" }
        return error.localizedDescription
    }
}
