import Foundation

/// Sends listening that was saved on this device and that the server has
/// not heard of: the time listened, as local sessions, and each book's
/// position. It needs only an account's own stores and a way to its
/// server, not a player, so it serves the player for the account on
/// screen and equally an account that is not, whose listening would
/// otherwise wait until the listener next switched to it.
///
/// The rules it keeps:
/// - time listened goes up as local sessions, and is marked sent only
///   for the sessions the server acknowledged;
/// - the server stamps progress with its own clock when it takes the
///   first session and ignores the older timestamps of later ones, so
///   the final position is set explicitly afterwards, unless the server
///   already had a newer one;
/// - a position the server holds a newer copy of loses: the server's is
///   saved, and the local one is kept in the position history so it can
///   be reached again.
@MainActor
public struct ListeningUpload {
    private let service: LibraryService
    private let progress: PlaybackProgressStore
    private let journal: ProgressJournal?
    private let history: PositionHistory?
    private let deviceID: String
    private let deviceModel: String

    /// A playback session still open on the server: its listening is
    /// sent by the session itself, not here.
    /// Asked each time it matters, not once: a session may open or
    /// close while a request here is on its way.
    public var liveSessionID: () -> String? = { nil }
    /// The book in the player, if there is a player.
    public var loadedItem: () -> LibraryItem? = { nil }
    /// Asked after every wait on the server, before anything more is
    /// sent or saved. When false the upload stops where it is: the
    /// stores it was given are no longer its to write (the account has
    /// come on screen, where its own player and stores take over, or
    /// has been signed out or removed). What it read at the start may
    /// be out of date by then, and sending it would put the server's
    /// position back.
    public var mayContinue: () -> Bool = { true }
    /// The server had a newer position for a book than the one saved
    /// here, and the server's has been saved in its place.
    public var serverWasNewer: (MediaProgress) -> Void = { _ in }
    /// A book's saved position changed or was acknowledged.
    public var positionSaved: (String) -> Void = { _ in }

    public init(service: LibraryService, progress: PlaybackProgressStore, journal: ProgressJournal?, history: PositionHistory? = nil, deviceID: String, deviceModel: String) {
        self.service = service
        self.progress = progress
        self.journal = journal
        self.history = history
        self.deviceID = deviceID
        self.deviceModel = deviceModel
    }

    /// True when something is waiting to be sent.
    public var hasAnything: Bool {
        !progress.pendingRecords.isEmpty || journal?.unsynced().contains { $0.sessionID == nil || $0.sessionID != liveSessionID() } == true
    }

    /// Sends every unacknowledged journal stretch that no live session
    /// covers as a local session (`POST /api/session/local-all`), so time
    /// listened offline reaches the server. Then compacts the journal.
    public func sendListening(knownServerProgress: [String: MediaProgress]? = nil) async {
        guard let journal else { return }
        let live = liveSessionID()
        let loaded = loadedItem()
        let entries = journal.unsynced().filter { $0.sessionID == nil || $0.sessionID != live }
        guard !entries.isEmpty else { return }
        var payloads: [LocalSessionPayload] = []
        var seqsByID: [String: [Int64]] = [:]

        // What the server had before any of this: it stamps progress
        // with its own clock when it takes a session, so whether its
        // position was the newer has to be known first.
        let serverBefore: [String: MediaProgress]?
        if let knownServerProgress {
            serverBefore = knownServerProgress
        } else {
            serverBefore = (try? await service.allProgress()).map { Dictionary($0.map { ($0.libraryItemId, $0) }, uniquingKeysWith: { a, _ in a }) }
            guard mayContinue() else { return }
        }

        // Entries recorded in a server session that is no longer open
        // here were to go up with that session's sync or its close. They
        // are still here because no answer came back, and from here a
        // request that never arrived looks the same as one that did and
        // lost its answer. Sent blindly as a session of their own they
        // are counted twice in the second case.
        //
        // What tells the two apart is the session's time. The journal
        // knows how much of it the server has acknowledged; the server's
        // saved record says how much it holds. Holding the acknowledged
        // time and these entries' too, it has them: they are not sent.
        //
        // Otherwise the session is closed again with their time, as the
        // first close would have done. If the server still has it open,
        // that is the whole of it: nothing is written beside the copy in
        // the server's memory for that copy to write over later, and a
        // first close still on its way finds no session when it lands.
        // If there is nothing open to close (404, or 403: not ours), the
        // saved record is updated, its time the server's plus theirs,
        // which the server sets, so a repeat counts once; with no saved
        // record they go up as a session of their own.
        //
        // A close also sets the book's position. Where the server's is
        // the newer (listened to further elsewhere since), the close
        // gives it its own position back.
        //
        // No verdict at any step leaves the entries waiting.
        var remaining = entries
        let inSessions = Dictionary(grouping: entries.filter { $0.sessionID != nil }, by: { $0.sessionID ?? "" })
            .filter { $0.value.contains { $0.listened > 0 } }
        var saved: [ServerSession] = []
        if !inSessions.isEmpty {
            do {
                saved = try await service.recentSessions()
            } catch APIError.http(let status, _) where status == 404 {
                // A server with no such list: nothing is known to be saved.
            } catch {
                // No word on what the server holds: all of them wait.
                remaining.removeAll { $0.sessionID.map { inSessions[$0] != nil } ?? false }
                return await finish(remaining, payloads: payloads, seqsByID: seqsByID, serverBefore: serverBefore, entries: entries, journal: journal, loaded: loaded)
            }
            guard mayContinue() else { return }
        }
        for (sessionID, all) in inSessions {
            var group = all.sorted { $0.seq < $1.seq }
            let record = saved.first { $0.id == sessionID }
            let acknowledged = journal.acknowledgedListening(sessionID: sessionID)
            // The journal knows what the server acknowledged for a
            // session for a month. Of a session that began before that
            // it may no longer know, and the comparison would take time
            // the server already had for theirs: such entries are sent.
            // The session's age is the server's to say; how recent the
            // unsent entries are says nothing of it.
            let known = (record?.startedAt).map { $0 > PlaybackProgressStore.nowMillis() - ProgressJournal.keepsAcknowledged + 3_600_000 } ?? false
            if known, let held = record?.timeListening {
                // All of it, or the first part: a report made while the
                // session was open can have arrived unanswered, with
                // more listened to after it.
                let counted = Set(ProgressJournal.alreadyCounted(group, held: held, acknowledged: acknowledged).map(\.seq))
                if !counted.isEmpty {
                    seqsByID["arrived-\(sessionID)"] = Array(counted)
                    remaining.removeAll { counted.contains($0.seq) }
                    group.removeAll { counted.contains($0.seq) }
                }
            }
            // Nothing listened to is left: what remains, if anything, is
            // where the book stands, which the progress update carries.
            guard group.contains(where: { $0.listened > 0 }), let last = group.last else { continue }
            let listened = group.reduce(0) { $0 + $1.listened }
            let seqs = group.map(\.seq)
            let newer = standing(over: last, in: serverBefore)?.currentTime
            do {
                try await service.closeSession(sessionId: sessionID, body: SessionSyncBody(currentTime: newer ?? last.position, timeListened: listened, duration: last.duration))
                remaining.removeAll { $0.sessionID == sessionID }
                seqsByID["closed-\(sessionID)"] = seqs
            } catch APIError.http(let status, _) where status == 404 || status == 403 {
                if let record {
                    remaining.removeAll { $0.sessionID == sessionID }
                    let item = loaded?.id == last.itemID ? loaded : nil
                    if let payload = ProgressJournal.payload(for: group, item: item, deviceID: deviceID, deviceModel: deviceModel,
                                                             continuing: (sessionID, record.timeListening ?? 0)) {
                        payloads.append(payload)
                        seqsByID[payload.id] = seqs
                    }
                }
            } catch {
                remaining.removeAll { $0.sessionID == sessionID }
            }
            guard mayContinue() else {
                journal.markSynced(seqsByID.filter { $0.key.hasPrefix("closed-") || $0.key.hasPrefix("arrived-") }.flatMap(\.value))
                return
            }
        }
        await finish(remaining, payloads: payloads, seqsByID: seqsByID, serverBefore: serverBefore, entries: entries, journal: journal, loaded: loaded)
    }

    /// Sends what is left as local sessions, sets each book's final
    /// position, and marks what the server took.
    private func finish(_ remaining: [JournalEntry], payloads: [LocalSessionPayload], seqsByID: [String: [Int64]],
                        serverBefore: [String: MediaProgress]?, entries: [JournalEntry], journal: ProgressJournal, loaded: LibraryItem?) async {
        var payloads = payloads
        var seqsByID = seqsByID
        let stretches = ProgressJournal.stretches(from: remaining)
        for stretch in stretches {
            let item = loaded?.id == stretch.first?.itemID ? loaded : nil
            guard let payload = ProgressJournal.payload(for: stretch, item: item, deviceID: deviceID, deviceModel: deviceModel) else { continue }
            // Position-only entries (a seek while paused) are carried by
            // the progress update.
            if payload.timeListening > 0 { payloads.append(payload) }
            seqsByID[payload.id] = stretch.map(\.seq)
        }
        do {
            var acknowledged: Set<String> = Set(seqsByID.keys).subtracting(payloads.map(\.id))
            if !payloads.isEmpty {
                let response = try await service.uploadLocalSessions(payloads)
                for result in response.results where result.success { acknowledged.insert(result.id) }
            }
            // The sessions are with the server either way, so they are
            // marked sent; the position is only set if this upload is
            // still the one that knows it.
            guard mayContinue() else {
                journal.markSynced(acknowledged.flatMap { seqsByID[$0] ?? [] })
                return
            }
            let sent = entries.filter { entry in acknowledged.contains { seqsByID[$0]?.contains(entry.seq) == true } }
            var finals: [String: JournalEntry] = [:]
            for entry in sent where (finals[entry.itemID]?.wallTime ?? .min) <= entry.wallTime { finals[entry.itemID] = entry }
            let updates = finals.values.compactMap { last -> MediaProgressBatchUpdate? in
                if standing(over: last, in: serverBefore) != nil { return nil }
                return MediaProgressBatchUpdate(
                    libraryItemId: last.itemID, duration: last.duration, currentTime: last.position,
                    progress: last.duration > 0 ? min(last.position / last.duration, 1) : 0, isFinished: last.isFinished
                )
            }
            if !updates.isEmpty { try await service.batchUpdateProgress(updates) }
            journal.markSynced(acknowledged.flatMap { seqsByID[$0] ?? [] })
            journal.compact()
        } catch {
            DiagnosticsLog.shared.record("Offline listening upload failed: \(error.localizedDescription)")
        }
    }

    /// The server's copy of the book where it, and not the place this
    /// listening left the book at, stands.
    private func standing(over last: JournalEntry, in server: [String: MediaProgress]?) -> MediaProgress? {
        guard let copy = server?[last.itemID] else { return nil }
        let heard = PlaybackProgressRecord(itemId: last.itemID, duration: last.duration, currentTime: last.position, progress: 0,
                                           isFinished: last.isFinished, updatedAt: last.wallTime, pendingSync: true)
        return ProgressVerdict(ours: heard, theirs: copy, isLateWord: progress.isLateWord(copy), sending: true) == .theirs ? copy : nil
    }

    /// Sends the listening and then each position the server has not
    /// acknowledged, stopping at the first that cannot be delivered. One
    /// the server refuses is set aside instead.
    public func send() async {
        let pending = progress.pendingRecords
        guard !pending.isEmpty else {
            await sendListening()
            return
        }
        let serverProgress: [String: MediaProgress]
        do {
            serverProgress = (try await service.me()).progressByItem
        } catch {
            return
        }
        guard mayContinue() else { return }
        await sendListening(knownServerProgress: serverProgress)

        let loaded = loadedItem()
        for record in pending {
            guard mayContinue() else { return }
            if let server = serverProgress[record.itemId],
               ProgressVerdict(ours: record, theirs: server, isLateWord: progress.isLateWord(server), sending: true) == .theirs {
                history?.record(itemID: record.itemId, from: record.currentTime, to: server.currentTime, cause: .sync,
                                offerUndo: record.itemId == loaded?.id)
                progress.save(serverProgress: server)
                serverWasNewer(server)
                positionSaved(record.itemId)
                continue
            }
            do {
                progress.noteSent(itemId: record.itemId, place: record.currentTime)
                try await service.updateProgress(itemId: record.itemId, update: record.update)
                guard mayContinue() else { return }
                progress.markSynced(itemId: record.itemId)
                positionSaved(record.itemId)
            } catch let error as APIError where error.isRejection {
                // The book is gone from the server, or out of the
                // listener's reach: its place is kept here and not
                // offered again, so the other books' still go up.
                progress.markSynced(itemId: record.itemId)
            } catch {
                return
            }
        }
    }
}
