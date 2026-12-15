import Foundation

/// One saved position, with the listening time since the previous one.
public struct JournalEntry: Hashable, Sendable {
    public let seq: Int64
    public let itemID: String
    public let position: Double
    public let duration: Double
    /// Milliseconds since 1970, like the server's timestamps.
    public let wallTime: Int64
    /// Seconds of audio heard since the previous entry for this book.
    public let listened: Double
    /// The server playback session the entry was recorded in, if one was
    /// open.
    public let sessionID: String?
    public let sessionOpen: Bool
    public let isFinished: Bool
    public let synced: Bool
}

/// Append-only record of every position save. This is what makes progress
/// impossible to lose: an entry is marked synced only by a 2xx answer to
/// the request that carried it, so a failed, interrupted or rejected sync
/// leaves it to be sent again.
public final class ProgressJournal: Sendable {
    private let database: LibraryDatabase

    /// A gap this long between entries starts a new offline stretch.
    public static let stretchGap: Int64 = 10 * 60 * 1000

    public init(database: LibraryDatabase) {
        self.database = database
    }

    @discardableResult
    public func append(itemID: String, position: Double, duration: Double, listened: Double,
                sessionID: String?, sessionOpen: Bool, isFinished: Bool = false,
                wallTime: Int64 = PlaybackProgressStore.nowMillis()) -> Int64 {
        do {
            try database.writer.run(
                """
                INSERT INTO journal (itemId, position, duration, wallTime, listened, sessionId, sessionOpen, isFinished, synced)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0)
                """,
                [.text(itemID), .double(position), .double(duration), .int(wallTime), .double(max(listened, 0)),
                 SQLValue(sessionID), SQLValue(sessionOpen), SQLValue(isFinished)]
            )
            return database.writer.lastInsertRowID
        } catch {
            DiagnosticsLog.shared.record("Journal append failed: \(error)")
            return -1
        }
    }

    public func unsynced(itemID: String? = nil) -> [JournalEntry] {
        let sql = "SELECT seq, itemId, position, duration, wallTime, listened, sessionId, sessionOpen, isFinished, synced FROM journal WHERE synced = 0"
            + (itemID == nil ? "" : " AND itemId = ?") + " ORDER BY seq"
        return (try? database.writer.query(sql, itemID.map { [.text($0)] } ?? [], Self.entry(from:))) ?? []
    }

    public func all() -> [JournalEntry] {
        (try? database.writer.query(
            "SELECT seq, itemId, position, duration, wallTime, listened, sessionId, sessionOpen, isFinished, synced FROM journal ORDER BY seq",
            [], Self.entry(from:)
        )) ?? []
    }

    public func markSynced(_ seqs: [Int64]) {
        guard !seqs.isEmpty else { return }
        try? database.writer.transaction {
            try database.writer.runMany("UPDATE journal SET synced = 1 WHERE seq = ?", seqs.map { [.int($0)] })
        }
    }

    /// Drops synced entries except the newest per book, which is kept as
    /// the record of where the book was left, and what is needed to know
    /// how much of a server session's listening the server has
    /// acknowledged (`acknowledgedListening`): that session's entries of
    /// the last two days as they are, and for older ones a single entry
    /// holding their total. After a month that goes too.
    public func compact(now: Int64 = PlaybackProgressStore.nowMillis()) {
        let recent = now - Self.keepsEntries
        let old = "synced = 1 AND sessionId IS NOT NULL AND wallTime < ?"
        try? database.writer.transaction {
            // Entries recorded outside any server session have nothing
            // to answer for once sent.
            try database.writer.run(
                "DELETE FROM journal WHERE synced = 1 AND sessionId IS NULL AND seq NOT IN (SELECT MAX(seq) FROM journal GROUP BY itemId)"
            )
            // A session's older entries become one, carrying their sum.
            try database.writer.run(
                """
                UPDATE journal SET listened = (
                    SELECT SUM(j.listened) FROM journal j WHERE j.sessionId = journal.sessionId AND j.synced = 1 AND j.wallTime < ?
                )
                WHERE \(old) AND seq = (
                    SELECT MAX(j.seq) FROM journal j WHERE j.sessionId = journal.sessionId AND j.synced = 1 AND j.wallTime < ?
                )
                """,
                [.int(recent), .int(recent), .int(recent)]
            )
            try database.writer.run(
                """
                DELETE FROM journal WHERE \(old)
                AND seq NOT IN (SELECT MAX(seq) FROM journal WHERE \(old) GROUP BY sessionId)
                AND seq NOT IN (SELECT MAX(seq) FROM journal GROUP BY itemId)
                """,
                [.int(recent), .int(recent)]
            )
            try database.writer.run(
                "DELETE FROM journal WHERE \(old) AND seq NOT IN (SELECT MAX(seq) FROM journal GROUP BY itemId)",
                [.int(now - Self.keepsAcknowledged)]
            )
        }
    }

    /// How long a session's acknowledged entries are kept one by one.
    static let keepsEntries: Int64 = 48 * 3_600_000
    /// How long the journal knows what the server acknowledged for a
    /// session at all.
    static let keepsAcknowledged: Int64 = 30 * 24 * 3_600_000

    /// The listening time recorded in a server session that the server
    /// has acknowledged, from a sync or a close.
    public func acknowledgedListening(sessionID: String) -> Double {
        ((try? database.writer.query(
            "SELECT COALESCE(SUM(listened), 0) FROM journal WHERE synced = 1 AND sessionId = ?", [.text(sessionID)], { $0.double(0) }
        ))?.first) ?? 0
    }

    /// Of a session's entries the server has not acknowledged, in the
    /// order they were made, those it has counted all the same: a
    /// report can arrive and its answer be lost. `held` is the listening
    /// time the server has for the session and `acknowledged` what it
    /// has confirmed taking; what it holds beyond that came from reports
    /// whose answers this device never saw. A report carries every
    /// entry waiting at the time, so what arrived is the entries from
    /// the first up to some point, and the point is found by their
    /// listening adding up to the difference, within a second. Where it
    /// matches no such run, nothing is taken as counted.
    public static func alreadyCounted(_ entries: [JournalEntry], held: Double, acknowledged: Double) -> [JournalEntry] {
        let beyond = held - acknowledged
        let total = entries.reduce(0) { $0 + $1.listened }
        if beyond >= total - 1 { return entries }
        guard beyond >= 1 else { return [] }
        var sum = 0.0
        var counted = 0
        for (index, entry) in entries.enumerated() {
            sum += entry.listened
            if abs(sum - beyond) <= 1 { counted = index + 1 }
        }
        return Array(entries.prefix(counted))
    }

    private static func entry(from row: SQLRow) -> JournalEntry {
        JournalEntry(
            seq: row.int(0), itemID: row.text(1), position: row.double(2), duration: row.double(3),
            wallTime: row.int(4), listened: row.double(5), sessionID: row.optionalText(6),
            sessionOpen: row.bool(7), isFinished: row.bool(8), synced: row.bool(9)
        )
    }

    // MARK: - Offline stretches

    /// Groups unsynced entries into listening stretches per book: entries
    /// closer together than `stretchGap`. Each stretch becomes one local
    /// session whose listening time is the sum of its entries'.
    public static func stretches(from entries: [JournalEntry]) -> [[JournalEntry]] {
        var result: [[JournalEntry]] = []
        var open: [String: Int] = [:]
        for entry in entries.sorted(by: { $0.seq < $1.seq }) {
            if let index = open[entry.itemID], let last = result[index].last, entry.wallTime - last.wallTime <= stretchGap {
                result[index].append(entry)
            } else {
                open[entry.itemID] = result.count
                result.append([entry])
            }
        }
        return result
    }

    /// - Parameter continuing: a session the server already holds, which
    ///   these entries were recorded in: its id, and the listening time
    ///   the server has for it. The payload then updates that session,
    ///   its time the server's plus these entries'. The server sets a
    ///   known session's time to what it is sent, so sending this twice
    ///   counts once.
    public static func payload(for stretch: [JournalEntry], item: LibraryItem?, deviceID: String, deviceModel: String,
                               continuing: (id: String, timeListening: Double)? = nil) -> LocalSessionPayload? {
        guard let first = stretch.first, let last = stretch.last else { return nil }
        let listened = stretch.reduce(0) { $0 + $1.listened } + (continuing?.timeListening ?? 0)
        let startedAt = first.wallTime - Int64(first.listened * 1000)
        let start = Date(timeIntervalSince1970: Double(startedAt) / 1000)
        let day = DateFormatter()
        day.calendar = .current
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        let weekday = DateFormatter()
        weekday.locale = Locale(identifier: "en_US_POSIX")
        weekday.dateFormat = "EEEE"
        // A stable id per stretch, so a retried upload updates the same
        // session on the server instead of adding a second one. The
        // server looks a session up by id alone, across users, and each
        // account's journal numbers its entries from one, so the id also
        // carries the device and the moment: without them one account's
        // first session replaced another's.
        let id = continuing?.id ?? "local-\(first.itemID.prefix(36))-\(deviceID.prefix(8))-\(first.wallTime)-\(first.seq)"
        return LocalSessionPayload(
            id: id,
            libraryId: item?.libraryId,
            libraryItemId: first.itemID,
            episodeId: nil,
            mediaType: "book",
            displayTitle: item?.title ?? "",
            displayAuthor: item?.authorName ?? "",
            duration: last.duration,
            playMethod: LocalSessionPayload.localPlayMethod,
            mediaPlayer: "avfoundation",
            deviceInfo: .init(deviceId: deviceID, clientName: "SpokenShelf", clientVersion: StartSessionRequest.appVersion,
                              manufacturer: "Apple", model: deviceModel),
            timeListening: listened,
            startTime: max(first.position - first.listened, 0),
            currentTime: last.position,
            startedAt: startedAt,
            updatedAt: last.wallTime,
            date: day.string(from: start),
            dayOfWeek: weekday.string(from: start)
        )
    }
}

/// How far to rewind when playback resumes after a pause, so the listener
/// picks the thread back up.
public enum SmartRewind {
    /// Under 10 s: nothing; to 1 min: 3 s; to 10 min: 10 s; to 1 h: 20 s;
    /// beyond: 30 s.
    public static func amount(pausedFor seconds: TimeInterval) -> Double {
        switch seconds {
        case ..<10: 0
        case ..<60: 3
        case ..<600: 10
        case ..<3600: 20
        default: 30
        }
    }

    /// The position to resume at: rewound by the table, never before the
    /// start of the chapter `position` is in.
    public static func resumePosition(from position: Double, pausedFor seconds: TimeInterval, chapters: [BookChapter]) -> Double {
        let rewind = amount(pausedFor: seconds)
        guard rewind > 0 else { return position }
        let floor = chapters.chapter(at: position)?.start ?? 0
        return max(position - rewind, floor, 0)
    }
}

/// The moment playback last paused, persisted so smart rewind also applies
/// after a relaunch. Cleared when a seek or chapter change caused the
/// pause, or when playback resumes.
public struct PauseMarker {
    private let defaults: UserDefaults
    private static let timeKey = "player.pausedAt"
    private static let itemKey = "player.pausedItem"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func set(itemID: String, at date: Date) {
        defaults.set(date.timeIntervalSince1970, forKey: Self.timeKey)
        defaults.set(itemID, forKey: Self.itemKey)
    }

    public func pausedAt(itemID: String) -> Date? {
        guard defaults.string(forKey: Self.itemKey) == itemID,
              let t = defaults.object(forKey: Self.timeKey) as? Double else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.timeKey)
        defaults.removeObject(forKey: Self.itemKey)
    }
}
