import CoreSpotlight
import Foundation
import ShelfCore
import ShelfPhoneCore

/// The system search index (Spotlight), as the app uses it. Behind a
/// protocol so the rule for when books are in it is tested without it.
protocol BookIndexing: Sendable {
    func update(indexing: [IndexedBook], removing: [String]) async
    func removeAll() async
}

struct IndexedBook: Sendable, Equatable {
    let id: String
    let title: String
    let author: String
    let narrator: String?
    let series: String?
}

/// Whether the app's books appear in Spotlight (and so in Siri's
/// suggestions). Off until the listener asks: nothing of the library is
/// handed to the system before then, and turning it off takes it all back.
@MainActor
final class SystemSearch {
    nonisolated static let domain = "books"
    nonisolated static let enabledKey = "settings.v2.spotlight"
    nonisolated static let digestsKey = "spotlight.digests"

    private let defaults: UserDefaults
    private let index: BookIndexing
    private var digests: [String: Int]
    /// The last work started, so tests can wait for it.
    private(set) var pending: Task<Void, Never>?

    init(defaults: UserDefaults, index: BookIndexing = SpotlightIndex()) {
        self.defaults = defaults
        self.index = index
        self.digests = defaults.dictionary(forKey: Self.digestsKey) as? [String: Int] ?? [:]
    }

    nonisolated static func isOn(_ defaults: UserDefaults) -> Bool { defaults.bool(forKey: enabledKey) }

    var isEnabled: Bool { Self.isOn(defaults) }

    /// Turns it on or off. Off removes everything the app had indexed.
    func setEnabled(_ enabled: Bool, books: [LibraryItem]) {
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled {
            update(books: books)
        } else {
            clearDigests()
            let index = index
            enqueue { await index.removeAll() }
        }
    }

    /// The library changed (a sync, or another library chosen): bring the
    /// index into step, when it is on. Does nothing when it is off.
    func update(books: [LibraryItem]) {
        guard isEnabled else { return }
        var nextDigests: [String: Int] = [:]
        nextDigests.reserveCapacity(books.count)
        var toIndex: [IndexedBook] = []
        for book in books {
            let entry = IndexedBook(
                id: book.id,
                title: book.title,
                author: book.authorName,
                narrator: book.narratorName,
                series: book.seriesMemberships.first?.name
            )
            let hash = Self.digest(of: entry)
            nextDigests[book.id] = hash
            if digests[book.id] != hash {
                toIndex.append(entry)
            }
        }
        let toRemove = digests.keys.filter { nextDigests[$0] == nil }
        guard !toIndex.isEmpty || !toRemove.isEmpty else { return }
        digests = nextDigests
        defaults.set(digests, forKey: Self.digestsKey)
        let index = index
        enqueue { [indexing = toIndex] in await index.update(indexing: indexing, removing: toRemove) }
    }

    /// Sign-out: the library is no longer this device's to show.
    func forget() {
        clearDigests()
        let index = index
        enqueue { await index.removeAll() }
    }

    private func clearDigests() {
        digests = [:]
        defaults.removeObject(forKey: Self.digestsKey)
    }

    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = pending
        pending = Task {
            await previous?.value
            await work()
        }
    }

    private static func digest(of book: IndexedBook) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        func feed(_ text: String?) {
            if let text {
                for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
                hash = (hash ^ 0xff) &* 0x100000001b3
            } else {
                hash = (hash ^ 0xfe) &* 0x100000001b3
            }
        }
        feed(book.title)
        feed(book.author)
        feed(book.narrator)
        feed(book.series)
        return Int(bitPattern: UInt(truncatingIfNeeded: hash))
    }

    /// The book a tapped Spotlight result names, if it is one of ours.
    static func bookID(from activity: NSUserActivity) -> String? {
        guard activity.activityType == CSSearchableItemActionType else { return nil }
        return activity.userInfo?[CSSearchableItemActivityIdentifier] as? String
    }
}

/// Spotlight through CoreSpotlight, in an index of the app's own.
struct SpotlightIndex: BookIndexing {
    private var index: CSSearchableIndex { CSSearchableIndex(name: "SpokenShelfBooks") }

    func update(indexing books: [IndexedBook], removing ids: [String]) async {
        for start in stride(from: 0, to: ids.count, by: 500) {
            try? await index.deleteSearchableItems(withIdentifiers: Array(ids[start..<min(start + 500, ids.count)]))
        }
        let items = books.map { book -> CSSearchableItem in
            let attributes = CSSearchableItemAttributeSet(contentType: .audio)
            attributes.title = book.title
            attributes.artist = book.author
            attributes.contentDescription = [book.author, book.series, book.narrator.map { "Narrated by \($0)" }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            attributes.keywords = [book.author, book.narrator, book.series, "audiobook"].compactMap { $0 }
            let item = CSSearchableItem(uniqueIdentifier: book.id, domainIdentifier: SystemSearch.domain, attributeSet: attributes)
            item.expirationDate = .distantFuture
            return item
        }
        // In batches: a large library is not one enormous call.
        for start in stride(from: 0, to: items.count, by: 500) {
            try? await index.indexSearchableItems(Array(items[start..<min(start + 500, items.count)]))
        }
    }

    func removeAll() async {
        try? await index.deleteSearchableItems(withDomainIdentifiers: [SystemSearch.domain])
    }
}
