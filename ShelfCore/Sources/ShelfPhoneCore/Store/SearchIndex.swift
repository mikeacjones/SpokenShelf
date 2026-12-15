import Foundation
import ShelfCore

/// Search over the cached library, built once per cache reload. Every
/// field is folded (case, diacritics, apostrophes, punctuation) ahead of
/// time, so a query is a scan of short ASCII-ish strings: well under a
/// millisecond per thousand books.
public struct SearchIndex: Sendable {
    public struct Entry: Sendable {
        public let id: String
        public let title: [String]
        public let author: [String]
        public let narrator: [String]
        public let series: [String]
        public let subtitle: [String]
        /// One token list per genre, then per tag, so a query is matched
        /// within one, never across two.
        public let labels: [[String]]
    }

    public struct Results: Equatable, Sendable {
        public var bookIDs: [String] = []
        public var seriesNames: [String] = []
        public var authorNames: [String] = []
        public var narratorNames: [String] = []
        /// Exact names: "Kids" and "kids" are two tags, "Mystery" and
        /// "mystery" two genres.
        public var genreNames: [String] = []
        public var tagNames: [String] = []

        public init() {}

        public var isEmpty: Bool {
            bookIDs.isEmpty && seriesNames.isEmpty && authorNames.isEmpty && narratorNames.isEmpty && genreNames.isEmpty && tagNames.isEmpty
        }
    }

    private let entries: [Entry]
    private let seriesNames: [(display: String, tokens: [String])]
    private let authorNames: [(display: String, tokens: [String])]
    private let narratorNames: [(display: String, tokens: [String])]
    private let genreNames: [(display: String, tokens: [String])]
    private let tagNames: [(display: String, tokens: [String])]

    public init(books: [LibraryItem], genres: LabelIndex? = nil, tags: LabelIndex? = nil) {
        var series: [String: String] = [:]
        var authors: [String: String] = [:]
        var narrators: [String: String] = [:]
        entries = books.map { book in
            let seriesList = book.seriesMemberships.map(\.name)
            for s in seriesList { series[s.lowercased()] = s }
            for a in book.authorName.components(separatedBy: ", ") where !a.isEmpty { authors[a.lowercased()] = a }
            for n in (book.narratorName ?? "").components(separatedBy: ", ") where !n.isEmpty { narrators[n.lowercased()] = n }
            return Entry(
                id: book.id,
                title: Self.tokens(book.title),
                author: Self.tokens(book.authorName),
                narrator: Self.tokens(book.narratorName ?? ""),
                series: Self.tokens(seriesList.joined(separator: " ")),
                subtitle: Self.tokens(book.subtitle ?? ""),
                labels: (book.shownGenres + book.shownTags).map(Self.tokens)
            )
        }
        func table(_ map: [String: String]) -> [(String, [String])] {
            map.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { ($0, Self.tokens($0)) }
        }
        seriesNames = table(series)
        authorNames = table(authors)
        narratorNames = table(narrators)
        genreNames = (genres ?? LabelIndex(books: books, \.shownGenres)).names.map { ($0, Self.tokens($0)) }
        tagNames = (tags ?? LabelIndex(books: books, \.shownTags)).names.map { ($0, Self.tokens($0)) }
    }

    /// Every query token must prefix some token of the field (in any
    /// order), so "holmes sher" finds "The Adventures of Sherlock Holmes".
    /// Books matching on title rank first, then author, series, narrator,
    /// subtitle, one of the book's genres or tags, and last the fields
    /// together.
    public func search(_ query: String, limit: Int = 200) -> Results {
        let q = Self.tokens(query)
        guard !q.isEmpty else { return Results() }

        var ranked: [(rank: Int, index: Int)] = []
        for (index, entry) in entries.enumerated() {
            let rank: Int
            if Self.matches(q, entry.title) { rank = 0 }
            else if Self.matches(q, entry.author) { rank = 1 }
            else if Self.matches(q, entry.series) { rank = 2 }
            else if Self.matches(q, entry.narrator) { rank = 3 }
            else if Self.matches(q, entry.subtitle) { rank = 4 }
            else if entry.labels.contains(where: { Self.matches(q, $0) }) { rank = 5 }
            else if q.count > 1, Self.matchesAcross(q, entry) { rank = 6 }
            else { continue }
            ranked.append((rank, index))
        }
        ranked.sort { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index < $1.index }

        var results = Results()
        results.bookIDs = ranked.prefix(limit).map { entries[$0.index].id }
        results.seriesNames = seriesNames.filter { Self.matches(q, $0.tokens) }.map(\.display)
        results.authorNames = authorNames.filter { Self.matches(q, $0.tokens) }.map(\.display)
        results.narratorNames = narratorNames.filter { Self.matches(q, $0.tokens) }.map(\.display)
        results.genreNames = genreNames.filter { Self.matches(q, $0.tokens) }.map(\.display)
        results.tagNames = tagNames.filter { Self.matches(q, $0.tokens) }.map(\.display)
        return results
    }

    /// Whether every word of `query` prefixes a word of `text`, folded as
    /// a search is; an empty query matches everything.
    public static func matches(_ query: String, in text: String) -> Bool {
        let q = tokens(query)
        return q.isEmpty || matches(q, tokens(text))
    }

    private static func matches(_ query: [String], _ field: [String]) -> Bool {
        guard !field.isEmpty else { return false }
        return query.allSatisfy { q in
            let qUTF8 = q.utf8
            return field.contains { $0.utf8.starts(with: qUTF8) }
        }
    }

    private static func matchesAcross(_ query: [String], _ entry: Entry) -> Bool {
        query.allSatisfy { q in
            let qUTF8 = q.utf8
            return entry.title.contains { $0.utf8.starts(with: qUTF8) }
                || entry.author.contains { $0.utf8.starts(with: qUTF8) }
                || entry.series.contains { $0.utf8.starts(with: qUTF8) }
                || entry.narrator.contains { $0.utf8.starts(with: qUTF8) }
        }
    }

    /// Folds case, diacritics and width, drops apostrophes (so "dont"
    /// finds "Don't"), NFC-normalizes, and splits on everything that
    /// isn't a letter or digit.
    public static func tokens(_ text: String) -> [String] {
        let folded = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .precomposedStringWithCanonicalMapping
        return folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
