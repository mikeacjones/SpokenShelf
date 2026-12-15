import Foundation
import ShelfCore
import ShelfPhoneCore

/// Which lists the listener keeps on the watch, and how much of each.
///
/// A watch has little room, so a synced list is not held whole: of each
/// list the watch holds the book on deck (the first one not finished, in
/// the list's order) and as many after it as the listener chose. When a
/// book is finished the next one takes its place; when the list changes,
/// on this phone or anywhere else, what the watch holds changes with it.
struct WatchListSync: Codable, Equatable, Sendable {
    /// The synced lists, in the order they were chosen.
    var listIDs: [String] = []
    /// How many books to hold beyond the one on deck.
    var extra = 0

    static let extraChoices = [0, 1, 2, 3, 5]
    private static let key = "watch.syncedLists"

    init(listIDs: [String] = [], extra: Int = 0) {
        self.listIDs = listIDs
        self.extra = extra
    }

    /// A stored value missing a field, or holding a number that is not
    /// one of the choices, still loads.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        listIDs = (try? container.decodeIfPresent([String].self, forKey: .listIDs)) ?? []
        let stored = (try? container.decodeIfPresent(Int.self, forKey: .extra)) ?? 0
        extra = Self.extraChoices.contains(stored) ? stored : 0
    }

    static func load(from defaults: UserDefaults) -> WatchListSync {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(WatchListSync.self, from: $0) } ?? WatchListSync()
    }

    func save(to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    /// "Next Book Only", "Next 2 Books".
    static func name(extra: Int) -> String {
        extra == 0 ? "Next Book Only" : "Next \(extra + 1) Books"
    }

    /// What Settings says under the choice.
    var explanation: String {
        let kept = extra == 0 ? "the next unfinished book" : "the next \(extra + 1) unfinished books"
        return "Your watch keeps \(kept) of each list. A book you finish leaves the watch and the next one takes its place, whatever Remove Finished Books is set to."
    }

    /// The books the watch should hold for the synced lists, in order
    /// and without repeats: for each list, its first unfinished books,
    /// one plus `extra` of them.
    ///
    /// - Parameters:
    ///   - books: a list's book ids in its order, or nil when the list no
    ///     longer exists.
    ///   - isFinished: whether the listener has finished a book.
    ///   - isPassedOver: a book that is not to take a place: one this
    ///     phone does not have (in another library, or gone from the
    ///     server), or one the listener took off the watch. The list
    ///     moves on to the next.
    func books(in books: (String) -> [String]?, isFinished: (String) -> Bool, isPassedOver: (String) -> Bool = { _ in false }) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for list in listIDs {
            guard let ids = books(list) else { continue }
            var taken = Set<String>()
            for id in ids where !isFinished(id) && !isPassedOver(id) {
                guard taken.count < 1 + max(extra, 0) else { break }
                // A book twice in a list holds one place.
                guard taken.insert(id).inserted else { continue }
                if seen.insert(id).inserted { result.append(id) }
            }
        }
        return result
    }

    /// Every unfinished book the synced lists hold, whether or not it is
    /// one of those kept.
    func everyUnfinishedBook(in books: (String) -> [String]?, isFinished: (String) -> Bool) -> Set<String> {
        Set(listIDs.flatMap { books($0) ?? [] }.filter { !isFinished($0) })
    }
}
