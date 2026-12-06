import Foundation
import Observation

/// Why the position moved. Everything except natural playback goes
/// through `PlayerEngine.seek(to:cause:)`.
public enum SeekCause: String, Sendable, CaseIterable {
    case scrub
    case chapter
    case bookmark
    case skip
    case lockScreen
    case headphones
    case sync
    case sleepTimer
    case undo
    case smartRewind
    case queue
    /// A control on the Apple Watch app.
    case watch
    /// Opening a new session or switching from the stream to downloaded
    /// files: never a jump.
    case reload

    /// Causes that may record a history entry. A smart rewind and a reload
    /// are bookkeeping, not jumps the listener could regret.
    public var isRecordable: Bool { self != .smartRewind && self != .reload }

    public var label: String {
        switch self {
        case .scrub: "Scrubbed"
        case .chapter: "Changed chapter"
        case .bookmark: "Jumped to bookmark"
        case .skip: "Skipped"
        case .lockScreen: "Lock screen"
        case .headphones: "Headphones"
        case .sync: "Synced from another device"
        case .sleepTimer: "Sleep timer"
        case .undo: "Went back"
        case .smartRewind: "Smart rewind"
        case .queue: "Up Next"
        case .watch: "Apple Watch"
        case .reload: "Reloaded"
        }
    }
}

public struct PositionHistoryEntry: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let itemID: String
    public let from: Double
    public let to: Double
    public let cause: SeekCause
    public let at: Date
}

/// Remembers where the listener was before every jump of more than a
/// minute, per book, so any jump can be undone. The latest jump is offered
/// as an undo chip for 15 seconds.
@Observable
@MainActor
public final class PositionHistory {
    public static let threshold: Double = 60
    public static let capPerBook = 50
    public static let offerDuration: TimeInterval = 15

    /// The jump the undo chip offers to reverse, while it is fresh.
    public private(set) var undoOffer: PositionHistoryEntry?
    /// Bumped on every change so lists can refresh.
    public private(set) var revision = 0

    @ObservationIgnored private let database: LibraryDatabase
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var expiry: Task<Void, Never>?

    public init(database: LibraryDatabase, now: @escaping () -> Date = Date.init) {
        self.database = database
        self.now = now
    }

    /// Records a jump if it is one: a recordable cause and a distance over
    /// the threshold. Returns the entry when one was recorded.
    @discardableResult
    public func record(itemID: String, from: Double, to: Double, cause: SeekCause, offerUndo: Bool = true) -> PositionHistoryEntry? {
        guard cause.isRecordable, from.isFinite, to.isFinite, abs(to - from) > Self.threshold || (cause == .sleepTimer && abs(to - from) >= Self.threshold) else { return nil }
        let at = now()
        do {
            try database.writer.run(
                "INSERT INTO position_history (itemId, fromPosition, toPosition, cause, at) VALUES (?, ?, ?, ?, ?)",
                [.text(itemID), .double(from), .double(to), .text(cause.rawValue), .double(at.timeIntervalSince1970)]
            )
            let id = database.writer.lastInsertRowID
            try database.writer.run(
                """
                DELETE FROM position_history WHERE itemId = ? AND id NOT IN
                (SELECT id FROM position_history WHERE itemId = ? ORDER BY at DESC, id DESC LIMIT \(Self.capPerBook))
                """,
                [.text(itemID), .text(itemID)]
            )
            let entry = PositionHistoryEntry(id: id, itemID: itemID, from: from, to: to, cause: cause, at: at)
            revision += 1
            if offerUndo { offer(entry) }
            return entry
        } catch {
            DiagnosticsLog.shared.record("Position history write failed: \(error)")
            return nil
        }
    }

    /// Newest first.
    public func entries(for itemID: String) -> [PositionHistoryEntry] {
        (try? database.reader.query(
            "SELECT id, itemId, fromPosition, toPosition, cause, at FROM position_history WHERE itemId = ? ORDER BY at DESC, id DESC",
            [.text(itemID)]
        ) { row in
            PositionHistoryEntry(
                id: row.int(0), itemID: row.text(1), from: row.double(2), to: row.double(3),
                cause: SeekCause(rawValue: row.text(4)) ?? .scrub,
                at: Date(timeIntervalSince1970: row.double(5))
            )
        }) ?? []
    }

    public func offer(_ entry: PositionHistoryEntry) {
        undoOffer = entry
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.offerDuration))
            guard !Task.isCancelled, let self, self.undoOffer?.id == entry.id else { return }
            self.undoOffer = nil
        }
    }

    public func dismissOffer() {
        expiry?.cancel()
        undoOffer = nil
    }

    public func eraseAll() {
        dismissOffer()
        revision += 1
    }
}
