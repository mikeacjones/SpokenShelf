import CoreSpotlight
import Foundation
import ShelfCore

/// The system search index (Spotlight), as the app uses it. Behind a
/// protocol so the rule for when books are in it is tested without it.
protocol BookIndexing: Sendable {
    func replace(with books: [IndexedBook]) async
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

    private let defaults: UserDefaults
    private let index: BookIndexing
    private var lastIndexed: [IndexedBook]?
    /// The last work started, so tests can wait for it.
    private(set) var pending: Task<Void, Never>?

    init(defaults: UserDefaults, index: BookIndexing = SpotlightIndex()) {
        self.defaults = defaults
        self.index = index
    }

    nonisolated static func isOn(_ defaults: UserDefaults) -> Bool { defaults.bool(forKey: enabledKey) }

    var isEnabled: Bool { Self.isOn(defaults) }

    /// Turns it on or off. Off removes everything the app had indexed.
    func setEnabled(_ enabled: Bool, books: [LibraryItem]) {
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled {
            update(books: books)
        } else {
            lastIndexed = nil
            let index = index
            pending = Task { await index.removeAll() }
        }
    }

    /// The library changed (a sync, or another library chosen): bring the
    /// index into step, when it is on. Does nothing when it is off.
    func update(books: [LibraryItem]) {
        guard isEnabled else { return }
        let entries = books.map {
            IndexedBook(id: $0.id, title: $0.title, author: $0.authorName, narrator: $0.narratorName,
                        series: $0.seriesMemberships.first?.name)
        }
        guard entries != lastIndexed else { return }
        lastIndexed = entries
        let index = index
        pending = Task { await index.replace(with: entries) }
    }

    /// Sign-out: the library is no longer this device's to show.
    func forget() {
        lastIndexed = nil
        let index = index
        pending = Task { await index.removeAll() }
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

    func replace(with books: [IndexedBook]) async {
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
        // Remove first, so books that left the library leave the index.
        try? await index.deleteSearchableItems(withDomainIdentifiers: [SystemSearch.domain])
        // In batches: a large library is not one enormous call.
        for start in stride(from: 0, to: items.count, by: 500) {
            try? await index.indexSearchableItems(Array(items[start..<min(start + 500, items.count)]))
        }
    }

    func removeAll() async {
        try? await index.deleteSearchableItems(withDomainIdentifiers: [SystemSearch.domain])
    }
}
