import Foundation
import Observation
import ShelfCore

/// A playlist (the listener's own) or a collection (shared, curated by
/// whoever may edit the library): a named, ordered list of books.
public struct BookList: Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case playlist, collection
    }

    public enum State: String, Sendable {
        /// The server has it.
        case saved
        /// Made on this device and not yet on the server.
        case waiting
        /// The server would not take it; it exists only here.
        case refused
        /// The request to make it has been sent and not yet answered. If
        /// the answer is lost, the next attempt looks for the list the
        /// first one made rather than making a second.
        case sending
        /// The server has it, but as it was when the request went; it was
        /// edited meanwhile and those edits are still to be sent.
        case catchingUp
        /// Deleted here while the request to make it was out and not yet
        /// answered. It is no longer a list to show; the row stays until
        /// it is known whether the server made it, so that copy can go.
        case deleting

        /// One of the three things a screen says about a list: saved,
        /// waiting, or refused. The other two are how far sending has got.
        public var shown: State {
            switch self {
            case .sending: .waiting
            case .catchingUp: .saved
            default: self
            }
        }
    }

    /// Made on this device and never changes, so a screen showing a list
    /// survives the list being saved. For a list that came from the
    /// server it is the server's id.
    public let id: String
    /// Nil until the server has the list.
    public var serverID: String?
    public let kind: Kind
    public let libraryID: String
    public var name: String
    public var description: String?
    public var bookIDs: [String]
    public var state: State
    /// Milliseconds since 1970, when it was made here or on the server.
    public var createdAt: Int64

    public init(id: String, serverID: String?, kind: Kind, libraryID: String, name: String, description: String? = nil,
                bookIDs: [String], state: State = .saved, createdAt: Int64 = 0) {
        self.id = id
        self.serverID = serverID
        self.kind = kind
        self.libraryID = libraryID
        self.name = name
        self.description = description
        self.bookIDs = bookIDs
        self.state = state
        self.createdAt = createdAt
    }
}

/// Playlists and collections, edited locally first. An edit applies to the
/// on-device store at once and is handed to the `Outbox`, which sends it
/// or keeps it until it can, so everything here works offline, creating a
/// list included.
///
/// The server gives a list its id, which a list made offline does not
/// have yet. That stays in here: a list is known by a key made on the
/// device; one `listCreate` is queued for it; while the server does not
/// have it, further edits change only the local copy, and the create is
/// built from the list as it stands when it is sent. So ten offline edits
/// cost one request, and no queued change ever has to be rewritten.
@Observable
@MainActor
public final class BookLists {
    public private(set) var revision = 0
    /// Whether this account may edit collections (the server's `update`
    /// permission). Playlists are always the listener's own.
    public var canEditCollections = false
    @ObservationIgnored private let database: LibraryDatabase
    @ObservationIgnored private let outbox: Outbox

    public init(database: LibraryDatabase, outbox: Outbox) {
        self.database = database
        self.outbox = outbox
    }

    /// A library's lists: playlists, then collections, each by name.
    public func lists(libraryID: String?) -> [BookList] {
        _ = revision
        guard let libraryID else { return [] }
        return (try? database.lists(libraryID: libraryID)) ?? []
    }

    public func list(id: String) -> BookList? {
        _ = revision
        return try? database.visibleList(key: id)
    }

    public func canEdit(_ list: BookList) -> Bool { list.kind == .playlist || canEditCollections }

    /// The store changed underneath (a sync, or the outbox saved a list).
    public func refresh() { revision += 1 }

    // MARK: Edits

    /// Makes a list with at least one book. The server refuses an empty
    /// collection, so both kinds start with a book. Nil when it may not
    /// be made (no books, or a collection without permission).
    @discardableResult
    public func create(kind: BookList.Kind, name: String, libraryID: String, bookIDs: [String]) -> BookList? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !bookIDs.isEmpty, kind == .playlist || canEditCollections else { return nil }
        let list = BookList(id: "local-" + UUID().uuidString.lowercased(), serverID: nil, kind: kind, libraryID: libraryID, name: name,
                            bookIDs: Self.unique(bookIDs), state: .waiting, createdAt: PlaybackProgressStore.nowMillis())
        try? database.save(list)
        revision += 1
        submit(.listCreate(itemID: list.id))
        return list
    }

    public func rename(_ list: BookList, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEdit(list), !name.isEmpty, var current = try? database.visibleList(key: list.id), current.name != name else { return }
        current.name = name
        try? database.save(current)
        revision += 1
        if current.serverID != nil { submit(.listRename(itemID: current.id, name: name)) }
    }

    /// Replaces a list's books, in order. An empty list is deleted: the
    /// server deletes a playlist with its last book, and a list of
    /// nothing is not worth keeping.
    public func setBooks(_ list: BookList, to bookIDs: [String]) {
        guard canEdit(list), var current = try? database.visibleList(key: list.id) else { return }
        let books = Self.unique(bookIDs)
        guard !books.isEmpty else { return delete(current) }
        guard current.bookIDs != books else { return }
        current.bookIDs = books
        try? database.save(current)
        revision += 1
        if current.serverID != nil { submit(.listSetBooks(itemID: current.id, bookIDs: books)) }
    }

    public func add(bookIDs: [String], to list: BookList) {
        guard let current = try? database.visibleList(key: list.id) else { return }
        setBooks(current, to: current.bookIDs + bookIDs)
    }

    public func remove(bookID: String, from list: BookList) {
        guard let current = try? database.visibleList(key: list.id) else { return }
        setBooks(current, to: current.bookIDs.filter { $0 != bookID })
    }

    /// Puts some of a list's books in a new order, leaving the others
    /// where they are. A screen shows only the books it knows (those in
    /// this library and still on the server) and reorders by their rows,
    /// which are not positions in the whole list.
    public func reorder(_ list: BookList, shown ordered: [String]) {
        guard let current = try? database.visibleList(key: list.id) else { return }
        let moved = Set(ordered)
        // The page may be a moment behind the list (a sync in between):
        // an order that names a book twice, or one the list does not
        // hold, is not an order of this list, and is ignored.
        guard moved.count == ordered.count, moved.isSubset(of: current.bookIDs) else { return }
        var next = ordered.makeIterator()
        setBooks(current, to: current.bookIDs.map { moved.contains($0) ? (next.next() ?? $0) : $0 })
    }

    public func delete(_ list: BookList) {
        guard canEdit(list), let current = try? database.visibleList(key: list.id) else { return }
        if current.serverID == nil, current.state == .sending {
            // Its create is out, or went out and was not answered: the
            // server may have it. The queued create settles that.
            try? database.setListState(key: current.id, .deleting)
            revision += 1
            return
        }
        try? database.deleteList(key: current.id)
        revision += 1
        // A list the server never had needs no request; its queued create
        // finds nothing and counts as done.
        if let serverID = current.serverID { submit(.listDelete(itemID: current.id, serverID: serverID, kind: current.kind)) }
    }

    /// Tries again to save a list the server refused.
    public func retry(_ list: BookList) {
        guard var current = try? database.visibleList(key: list.id), current.serverID == nil else { return }
        current.state = .waiting
        try? database.save(current)
        revision += 1
        submit(.listCreate(itemID: current.id))
    }

    private func submit(_ op: PendingOperation) {
        guard let sending = outbox.submit(op) else { return }
        // When it has gone (or been dropped), the list's state may have
        // changed: saved, or refused.
        Task { [weak self] in
            await sending.value
            self?.revision += 1
        }
    }

    private static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}

/// A list as the server reports it.
public struct ServerList: Sendable, Equatable {
    public let id: String
    public let name: String
    public let description: String?
    public let bookIDs: [String]
    public let createdAt: Int64?

    public init(id: String, name: String, description: String? = nil, bookIDs: [String], createdAt: Int64? = nil) {
        self.id = id
        self.name = name
        self.description = description
        self.bookIDs = bookIDs
        self.createdAt = createdAt
    }
}

// MARK: - Sending list changes

extension LibraryServiceTransport {
    /// A list operation as its request. The server id is looked up when
    /// the operation is sent: the outbox keeps order, so a list's create
    /// has always gone before its edits.
    func perform(list op: PendingOperation, database: LibraryDatabase) async throws {
        switch op {
        case .listCreate(let key):
            try await create(key: key, database: database)
        case .listRename(let key, let name):
            guard let list = try database.list(key: key), let serverID = list.serverID else { return }
            try await service.updateList(list.kind, id: serverID, name: name, bookIDs: nil)
        case .listSetBooks(let key, let bookIDs):
            guard let list = try database.list(key: key), let serverID = list.serverID else { return }
            try await service.setBooks(of: list.kind, id: serverID, libraryID: list.libraryID, to: bookIDs)
        case .listDelete(_, let serverID, let kind):
            do {
                try await service.deleteList(kind, id: serverID)
            } catch APIError.http(status: 404, _) {
                // Already gone: what was wanted.
            }
        default:
            break
        }
    }

    private func create(key: String, database: LibraryDatabase) async throws {
        // Deleted before it was ever sent: nothing to do.
        guard let list = try database.list(key: key) else { return }
        do {
            if let serverID = list.serverID {
                // Saved by an earlier attempt that did not get as far as
                // sending what was edited meanwhile.
                if list.state == .catchingUp { try await catchUp(key: key, serverID: serverID, sent: nil, database: database) }
                return
            }
            var serverID: String?
            var sent = try database.sentList(key: key)
            if let sent {
                // An earlier attempt went out and its answer never came.
                // If it reached the server there is a list with the name
                // and books that attempt carried (not the list's present
                // ones: it may have been edited since), not tied to any
                // other list here, made about when the attempt was sent.
                let taken = Set(try database.linkedServerListIDs())
                let fits = try await service.lists(list.kind, libraryID: list.libraryID).filter {
                    $0.name == sent.name && $0.bookIDs == sent.bookIDs && !taken.contains($0.id)
                        && abs(($0.createdAt ?? 0) - sent.at) <= 600_000
                }
                if list.state == .deleting, fits.count > 1 {
                    // Deleted here, and more than one list fits: one may
                    // be another device's that only looks the same. A
                    // list that may be someone else's is never deleted on
                    // a guess; this device's copy, if the server made
                    // one, is left there.
                    try database.deleteList(key: key)
                    return
                }
                // Of several that fit, the one made nearest to when the
                // attempt was sent: a look-alike made on another device
                // before or after is further off.
                serverID = fits.min { abs(($0.createdAt ?? 0) - sent.at) < abs(($1.createdAt ?? 0) - sent.at) }?.id
            }
            if list.state == .deleting {
                // Deleted here after an attempt went out: its copy goes.
                if let serverID { try await deleteOnServer(list.kind, id: serverID) }
                try database.deleteList(key: key)
                return
            }
            if serverID == nil {
                // What is about to be sent is written down first, so a
                // retry knows what to look for.
                let at = PlaybackProgressStore.nowMillis()
                try database.markListSending(key: key, name: list.name, bookIDs: list.bookIDs, at: at)
                sent = (list.name, list.bookIDs, at)
                serverID = try await service.createList(list.kind, libraryID: list.libraryID, name: list.name, bookIDs: list.bookIDs).id
            }
            guard let serverID else { return }
            // Deleted here while the request was away: the server's copy
            // goes too, or the next sync would bring it back.
            guard let after = try database.list(key: key), after.state != .deleting else {
                try await deleteOnServer(list.kind, id: serverID)
                try database.deleteList(key: key)
                return
            }
            try database.markListSaved(key: key, serverID: serverID)
            let carried = sent.map { BookList(id: key, serverID: serverID, kind: list.kind, libraryID: list.libraryID, name: $0.name, bookIDs: $0.bookIDs) }
            try await catchUp(key: key, serverID: serverID, sent: carried, database: database)
        } catch let error as APIError {
            if error.isRejection, let now = try? database.list(key: key), now.serverID == nil {
                if now.state == .deleting {
                    // It was to be deleted anyway.
                    try? database.deleteList(key: key)
                } else {
                    // Refused, and the outbox will drop it: the list stays
                    // on the device, marked, never silently lost.
                    try? database.setListState(key: key, .refused)
                }
            }
            throw error
        }
    }

    private func deleteOnServer(_ kind: BookList.Kind, id: String) async throws {
        do { try await service.deleteList(kind, id: id) } catch APIError.http(status: 404, _) {}
    }

    /// Sends a list as it is now, when that is not what the create request
    /// carried (`sent`; nil when not known, after a relaunch). The list is
    /// marked until this has gone through, so a failure here is picked up
    /// when the create is tried again.
    private func catchUp(key: String, serverID: String, sent: BookList?, database: LibraryDatabase) async throws {
        guard let now = try database.list(key: key) else { return }
        if let sent, now.name == sent.name, now.bookIDs == sent.bookIDs { return }
        try database.setListState(key: key, .catchingUp)
        if sent?.name != now.name { try await service.updateList(now.kind, id: serverID, name: now.name, bookIDs: nil) }
        if sent?.bookIDs != now.bookIDs { try await service.setBooks(of: now.kind, id: serverID, libraryID: now.libraryID, to: now.bookIDs) }
        // Edited again while those were away: once more.
        if let after = try database.list(key: key), after.name != now.name || after.bookIDs != now.bookIDs {
            return try await catchUp(key: key, serverID: serverID, sent: now, database: database)
        }
        try database.setListState(key: key, .saved)
    }
}

// MARK: - Storage

extension LibraryDatabase {
    private static let listColumns = "key, serverId, kind, libraryId, name, description, state, createdAt"

    /// A list as a screen may see it: not one that is only waiting to be
    /// cleared from the server.
    func visibleList(key: String) throws -> BookList? {
        guard let list = try list(key: key), list.state != .deleting else { return nil }
        return list
    }

    /// Notes that the list's create is going out, and what it carries.
    func markListSending(key: String, name: String, bookIDs: [String], at: Int64) throws {
        let books = String(data: try JSONEncoder().encode(bookIDs), encoding: .utf8) ?? "[]"
        try writer.run("UPDATE lists SET state = 'sending', sentName = ?, sentBooks = ?, sentAt = ? WHERE key = ?",
                       [.text(name), .text(books), .int(at), .text(key)])
    }

    /// What the list's create carried when it last went out, if it has.
    func sentList(key: String) throws -> (name: String, bookIDs: [String], at: Int64)? {
        try writer.query("SELECT sentName, sentBooks, sentAt FROM lists WHERE key = ? AND sentName IS NOT NULL", [.text(key)]) { row in
            (row.text(0), (try? JSONDecoder().decode([String].self, from: Data(row.text(1).utf8))) ?? [], row.int(2))
        }.first
    }

    private func list(from row: SQLRow, books: [String]) -> BookList {
        BookList(
            id: row.text(0), serverID: row.optionalText(1), kind: BookList.Kind(rawValue: row.text(2)) ?? .collection,
            libraryID: row.text(3), name: row.text(4), description: row.optionalText(5), bookIDs: books,
            state: BookList.State(rawValue: row.text(6)) ?? .saved, createdAt: row.int(7)
        )
    }

    func lists(libraryID: String) throws -> [BookList] {
        var members: [String: [String]] = [:]
        _ = try reader.query(
            """
            SELECT lb.listKey, lb.bookId FROM list_books lb JOIN lists l ON l.key = lb.listKey
            WHERE l.libraryId = ? ORDER BY lb.listKey, lb.position
            """,
            [.text(libraryID)]
        ) { row -> Void in members[row.text(0), default: []].append(row.text(1)) }
        return try reader.query(
            "SELECT \(Self.listColumns) FROM lists WHERE libraryId = ? AND state != 'deleting' ORDER BY kind DESC, name COLLATE NOCASE, key",
            [.text(libraryID)]
        ) { row in list(from: row, books: members[row.text(0)] ?? []) }
    }

    func list(key: String) throws -> BookList? {
        // The writer: the outbox reads a list just after it was written.
        let books = try writer.query("SELECT bookId FROM list_books WHERE listKey = ? ORDER BY position", [.text(key)]) { $0.text(0) }
        return try writer.query("SELECT \(Self.listColumns) FROM lists WHERE key = ?", [.text(key)]) { row in list(from: row, books: books) }.first
    }

    func save(_ list: BookList) throws {
        noteListEdit(key: list.id, serverID: list.serverID)
        try writer.transaction {
            // An update in place, not a replacement: what the create
            // carried (sentName, sentBooks) stays beside the list.
            try writer.run(
                """
                INSERT INTO lists (\(Self.listColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET serverId = excluded.serverId, kind = excluded.kind, libraryId = excluded.libraryId,
                    name = excluded.name, description = excluded.description, state = excluded.state, createdAt = excluded.createdAt
                """,
                [.text(list.id), list.serverID.map(SQLValue.text) ?? .null, .text(list.kind.rawValue), .text(list.libraryID), .text(list.name),
                 list.description.map(SQLValue.text) ?? .null, .text(list.state.rawValue), .int(list.createdAt)]
            )
            try writer.run("DELETE FROM list_books WHERE listKey = ?", [.text(list.id)])
            try writer.runMany(
                "INSERT OR REPLACE INTO list_books (listKey, bookId, position) VALUES (?, ?, ?)",
                list.bookIDs.enumerated().map { [.text(list.id), .text($0.element), .int(Int64($0.offset))] }
            )
        }
    }

    func deleteList(key: String) throws {
        noteListEdit(key: key, serverID: try? list(key: key)?.serverID)
        try writer.transaction {
            try writer.run("DELETE FROM list_books WHERE listKey = ?", [.text(key)])
            try writer.run("DELETE FROM lists WHERE key = ?", [.text(key)])
        }
    }

    /// The server ids already tied to a list made on this device. (A row
    /// a sync brought in is keyed by its server id and is not one.)
    func linkedServerListIDs() throws -> [String] {
        try writer.query("SELECT serverId FROM lists WHERE serverId IS NOT NULL AND key != serverId") { $0.text(0) }
    }

    func setListState(key: String, _ state: BookList.State) throws {
        try writer.run("UPDATE lists SET state = ? WHERE key = ?", [.text(state.rawValue), .text(key)])
    }

    /// The server has the list. If a sync already brought the same server
    /// list in as a row of its own, that row goes: this one is it.
    func markListSaved(key: String, serverID: String) throws {
        try writer.transaction {
            try writer.run("DELETE FROM list_books WHERE listKey = ? AND listKey != ?", [.text(serverID), .text(key)])
            try writer.run("DELETE FROM lists WHERE key = ? AND key != ?", [.text(serverID), .text(key)])
            try writer.run("UPDATE lists SET serverId = ?, state = 'saved' WHERE key = ?", [.text(serverID), .text(key)])
        }
    }

    /// Replaces one library's lists of one kind with the server's. A list
    /// the server does not have yet is kept, and so is any list with a
    /// change still waiting to be sent: the server's copy of that one is
    /// about to be overwritten by this device's.
    @discardableResult
    func replaceServerLists(libraryID: String, kind: BookList.Kind, _ server: [ServerList], keeping stale: Set<String> = []) throws -> Bool {
        var changed = false
        try writer.transaction {
            // `stale`: lists this device changed after the server was
            // asked, by key or server id. The answer is older than they are.
            let waiting = Set(try writer.query("SELECT DISTINCT itemId FROM pending_ops WHERE kind LIKE 'list%'") { $0.text(0) }).union(stale)
            let known = try writer.query(
                "SELECT key, serverId, name, description, state, createdAt FROM lists WHERE libraryId = ? AND kind = ? AND serverId IS NOT NULL",
                [.text(libraryID), .text(kind.rawValue)]
            ) { (key: $0.text(0), serverID: $0.text(1), name: $0.text(2), description: $0.optionalText(3), state: $0.text(4), createdAt: $0.int(5)) }
            let existingByKey = Dictionary(known.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            let keyByServerID = Dictionary(known.map { ($0.serverID, $0.key) }, uniquingKeysWith: { a, _ in a })
            let serverIDs = Set(server.map(\.id))
            for row in known where !serverIDs.contains(row.serverID) && !waiting.contains(row.key) {
                try writer.run("DELETE FROM list_books WHERE listKey = ?", [.text(row.key)])
                try writer.run("DELETE FROM lists WHERE key = ?", [.text(row.key)])
                changed = true
            }
            var existingBooks: [String: [String]] = [:]
            _ = try writer.query(
                "SELECT lb.listKey, lb.bookId FROM list_books lb JOIN lists l ON l.key = lb.listKey WHERE l.libraryId = ? AND l.kind = ? AND l.serverId IS NOT NULL ORDER BY lb.listKey, lb.position",
                [.text(libraryID), .text(kind.rawValue)]
            ) { row -> Void in
                existingBooks[row.text(0), default: []].append(row.text(1))
            }
            for list in server {
                let key = keyByServerID[list.id] ?? list.id
                guard !waiting.contains(key), !waiting.contains(list.id) else { continue }
                let createdAt = list.createdAt ?? 0
                if let current = existingByKey[key],
                   current.serverID == list.id,
                   current.name == list.name,
                   current.description == list.description,
                   current.state == BookList.State.saved.rawValue,
                   current.createdAt == createdAt,
                   (existingBooks[key] ?? []) == list.bookIDs {
                    continue
                }
                changed = true
                try writer.run(
                    "INSERT OR REPLACE INTO lists (\(Self.listColumns)) VALUES (?, ?, ?, ?, ?, ?, 'saved', ?)",
                    [.text(key), .text(list.id), .text(kind.rawValue), .text(libraryID), .text(list.name),
                     list.description.map(SQLValue.text) ?? .null, .int(createdAt)]
                )
                try writer.run("DELETE FROM list_books WHERE listKey = ?", [.text(key)])
                try writer.runMany(
                    "INSERT OR REPLACE INTO list_books (listKey, bookId, position) VALUES (?, ?, ?)",
                    list.bookIDs.enumerated().map { [.text(key), .text($0.element), .int(Int64($0.offset))] }
                )
            }
        }
        return changed
    }
}
