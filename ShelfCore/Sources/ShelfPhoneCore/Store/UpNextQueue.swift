import Foundation
import Observation
import ShelfCore

/// Up Next: an ordered, device-local list of books to play after the
/// current one. Persisted in the library database.
@Observable
@MainActor
public final class UpNextQueue {
    public private(set) var itemIDs: [String] = []
    @ObservationIgnored private let database: LibraryDatabase

    public init(database: LibraryDatabase) {
        self.database = database
        itemIDs = (try? database.reader.query("SELECT itemId FROM queue ORDER BY position") { $0.text(0) }) ?? []
    }

    public func contains(_ id: String) -> Bool { itemIDs.contains(id) }

    /// Adds to the end; a book already queued keeps its place.
    public func append(_ id: String) {
        guard !itemIDs.contains(id) else { return }
        itemIDs.append(id)
        persist()
    }

    /// Puts the book first.
    public func playNext(_ id: String) {
        itemIDs.removeAll { $0 == id }
        itemIDs.insert(id, at: 0)
        persist()
    }

    public func remove(_ id: String) {
        itemIDs.removeAll { $0 == id }
        persist()
    }

    public func move(from source: IndexSet, to destination: Int) {
        // The same result as SwiftUI's `move(fromOffsets:toOffset:)`, which
        // this package does not import: the moved books keep their order
        // and land where `destination` pointed before they were lifted out.
        let moved = source.map { itemIDs[$0] }
        let landing = destination - source.count(in: 0..<destination)
        for index in source.reversed() { itemIDs.remove(at: index) }
        itemIDs.insert(contentsOf: moved, at: landing)
        persist()
    }

    public func remove(atOffsets offsets: IndexSet) {
        for index in offsets.reversed() { itemIDs.remove(at: index) }
        persist()
    }

    /// Takes the first book off the queue.
    public func popFirst() -> String? {
        guard !itemIDs.isEmpty else { return nil }
        let first = itemIDs.removeFirst()
        persist()
        return first
    }

    public func removeAll() {
        itemIDs = []
        persist()
    }

    private func persist() {
        let ids = itemIDs
        try? database.writer.transaction {
            try database.writer.run("DELETE FROM queue")
            try database.writer.runMany(
                "INSERT INTO queue (itemId, position) VALUES (?, ?)",
                ids.enumerated().map { [.text($0.element), .int(Int64($0.offset))] }
            )
        }
    }
}
