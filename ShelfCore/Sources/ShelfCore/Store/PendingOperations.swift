import Foundation

/// A server change made while offline (or that failed to send), replayed
/// in order on the next sync.
public enum PendingOperation: Codable, Equatable, Sendable {
    case progress(itemID: String, update: ProgressPatch)
    case createBookmark(itemID: String, time: Double, title: String)
    case updateBookmark(itemID: String, time: Double, title: String)
    case deleteBookmark(itemID: String, time: Double)
    /// `itemID` is the series id.
    case hideSeries(itemID: String)
    /// For the list operations `itemID` is the list's device-made key
    /// (`BookList.id`); the server id is looked up when it is sent.
    /// Creates the list as it stands when this is sent.
    case listCreate(itemID: String)
    case listRename(itemID: String, name: String)
    /// The list's books, in order: adding, removing and reordering are
    /// all this.
    case listSetBooks(itemID: String, bookIDs: [String])
    /// Carries the server id and kind: the list is gone by now.
    case listDelete(itemID: String, serverID: String, kind: BookList.Kind)

    public var itemID: String {
        switch self {
        case .progress(let id, _), .createBookmark(let id, _, _), .updateBookmark(let id, _, _), .deleteBookmark(let id, _), .hideSeries(let id),
             .listCreate(let id), .listRename(let id, _), .listSetBooks(let id, _), .listDelete(let id, _, _): id
        }
    }

    public var kind: String {
        switch self {
        case .progress: "progress"
        case .createBookmark: "createBookmark"
        case .updateBookmark: "updateBookmark"
        case .deleteBookmark: "deleteBookmark"
        case .hideSeries: "hideSeries"
        case .listCreate: "listCreate"
        case .listRename: "listRename"
        case .listSetBooks: "listSetBooks"
        case .listDelete: "listDelete"
        }
    }
}

/// `MediaProgressUpdate` as a stored value.
public struct ProgressPatch: Codable, Equatable, Sendable {
    public var duration: Double?
    public var currentTime: Double?
    public var progress: Double?
    public var isFinished: Bool?
    public var hideFromContinueListening: Bool?

    public init(
        duration: Double? = nil,
        currentTime: Double? = nil,
        progress: Double? = nil,
        isFinished: Bool? = nil,
        hideFromContinueListening: Bool? = nil
    ) {
        self.duration = duration
        self.currentTime = currentTime
        self.progress = progress
        self.isFinished = isFinished
        self.hideFromContinueListening = hideFromContinueListening
    }

    public var update: MediaProgressUpdate {
        MediaProgressUpdate(duration: duration, currentTime: currentTime, progress: progress,
                            isFinished: isFinished, hideFromContinueListening: hideFromContinueListening)
    }
}

/// The durable queue behind `Outbox`: operations in the order they were
/// made. Nothing else reads or writes it.
public final class PendingOperations: Sendable {
    private let database: LibraryDatabase

    public init(database: LibraryDatabase) {
        self.database = database
    }

    public func enqueue(_ op: PendingOperation) {
        guard let data = try? JSONEncoder().encode(op) else { return }
        try? database.writer.run(
            "INSERT INTO pending_ops (kind, itemId, payload, createdAt) VALUES (?, ?, ?, ?)",
            [.text(op.kind), .text(op.itemID), .blob(data), .double(Date().timeIntervalSince1970)]
        )
    }

    public func all() -> [(id: Int64, op: PendingOperation)] {
        (try? database.writer.query("SELECT id, payload FROM pending_ops ORDER BY id") { row -> (Int64, PendingOperation)? in
            guard let data = row.blob(1), let op = try? JSONDecoder().decode(PendingOperation.self, from: data) else { return nil }
            return (row.int(0), op)
        })?.compactMap { $0.map { (id: $0.0, op: $0.1) } } ?? []
    }

    public var count: Int { all().count }

    public func remove(_ id: Int64) {
        try? database.writer.run("DELETE FROM pending_ops WHERE id = ?", [.int(id)])
    }
}
