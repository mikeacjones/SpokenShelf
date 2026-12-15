import Foundation
import ShelfCore

/// Tags and genres as values: the server keeps both as a list of exact
/// strings per book, so one rule serves both. A label is its exact text:
/// "Kids", "kids" and " Kids " are three tags. An entry that is blank
/// after trimming, or a repeat of one before it, is not a label; the
/// server keeps both as they were sent.
///
/// The index holds one list of a set of books: a library's tags or
/// genres, for the Library's filters and the cache's lists.
public struct LabelIndex: Equatable, Sendable {
    /// Each shown label of the books once, in `localizedStandardCompare`
    /// order; names that differ only by case stay apart.
    public let names: [String]
    private let known: Set<String>

    public init(books: [LibraryItem], _ shown: (LibraryItem) -> [String]) {
        known = Set(books.flatMap(shown))
        names = known.sorted {
            let order = $0.localizedStandardCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
    }

    /// Whether a book carries a label of exactly this name.
    public func contains(_ name: String) -> Bool { known.contains(name) }

    /// A typed tag as it is to be added: trimmed, nil if blank, itself if
    /// the library has it exactly, else in a known tag's spelling when one
    /// matches ignoring case (the first in `names`), so "kids" adds the
    /// library's "Kids" rather than a second tag.
    public func spelling(for typed: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if contains(trimmed) { return trimmed }
        return names.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame } ?? trimmed
    }
}

/// Changes made to one book's tags, kept as additions and removals so
/// that they can be put onto the tags the book has when they are sent:
/// the server replaces the whole list, and the library's copy of it can
/// be hours old.
public struct TagEdit: Sendable {
    private let added: [String]
    private let removed: Set<String>

    /// What turns the book's tags as shown into the ones chosen.
    public init(from shown: [String], to chosen: [String]) {
        added = chosen.filter { !shown.contains($0) }
        removed = Set(shown).subtracting(chosen)
    }

    public var isEmpty: Bool { added.isEmpty && removed.isEmpty }

    /// `fresh` with every exact copy of a removed tag dropped and the
    /// additions appended unless already there; everything else is kept
    /// as it was, blanks and repeats included.
    public func merged(onto fresh: [String]) -> [String] {
        var result = fresh.filter { !removed.contains($0) }
        for tag in added where !result.contains(tag) { result.append(tag) }
        return result
    }
}

extension LibraryItem {
    /// The book's tags as they are shown and matched: in the server's
    /// order, without blanks or repeats. A book has a tag when this
    /// contains its exact name.
    public var shownTags: [String] { Self.shown(media.tags) }

    /// The book's genres, by the same rule as its tags.
    public var shownGenres: [String] { Self.shown(media.metadata.genres) }

    private static func shown(_ labels: [String]?) -> [String] {
        var seen = Set<String>()
        return (labels ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted }
    }
}
