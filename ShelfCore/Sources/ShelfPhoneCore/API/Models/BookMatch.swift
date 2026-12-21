import Foundation
import ShelfCore

/// A source the server can search for a book's details ("Audible.com",
/// "Google Books").
public struct MatchProvider: Decodable, Hashable, Identifiable, Sendable {
    public let value: String
    public let text: String
    public var id: String { value }

    public init(value: String, text: String) {
        self.value = value
        self.text = text
    }
}

struct MatchProvidersResponse: Decodable {
    struct Providers: Decodable { let books: [MatchProvider]? }
    let providers: Providers
}

/// One result of searching a provider for a book
/// (`GET /api/search/books`). Providers differ in what they fill in and
/// how (a year as a number or as text, a missing field as null or left
/// out), so everything is optional and read leniently.
public struct BookMatch: Decodable, Hashable, Identifiable, Sendable {
    public struct Series: Decodable, Hashable, Sendable {
        public let name: String
        public let sequence: String?

        public init(name: String, sequence: String?) {
            self.name = name
            self.sequence = sequence
        }

        private enum CodingKeys: String, CodingKey { case series, sequence }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = BookMatch.text(container, .series) ?? ""
            sequence = BookMatch.text(container, .sequence)
        }
    }

    public var title: String?
    public var subtitle: String?
    public var author: String?
    public var narrator: String?
    public var publisher: String?
    public var publishedYear: String?
    /// As the provider gives it, usually HTML.
    public var description: String?
    public var cover: String?
    public var asin: String?
    public var isbn: String?
    public var language: String?
    public var genres: [String]
    public var tags: [String]
    public var series: [Series]
    /// Minutes, where the provider says.
    public var durationMinutes: Double?
    /// Match confidence from Audiobookshelf (0...1), populated for Audible
    /// providers when the search includes the library item ID.
    public var matchConfidence: Double?

    /// Rounded match confidence as a whole percentage (0...100), or `nil`
    /// when the server did not supply one.
    public var confidencePercent: Int? {
        matchConfidence.map { Int((min(max($0, 0), 1) * 100).rounded()) }
    }

    /// Ranks results highest-confidence first while preserving server order
    /// on ties and keeping unscored results after scored ones.
    public static func rankedByConfidence(_ matches: [BookMatch]) -> [BookMatch] {
        matches.enumerated().sorted { lhs, rhs in
            switch (lhs.element.matchConfidence, rhs.element.matchConfidence) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// Results carry no id of their own; within one search this tells
    /// them apart.
    public var id: String { [asin, isbn, title, author, narrator, publishedYear, cover].map { $0 ?? "" }.joined(separator: "|") }

    public init(title: String? = nil, subtitle: String? = nil, author: String? = nil, narrator: String? = nil, publisher: String? = nil,
                publishedYear: String? = nil, description: String? = nil, cover: String? = nil, asin: String? = nil, isbn: String? = nil,
                language: String? = nil, genres: [String] = [], tags: [String] = [], series: [Series] = [], durationMinutes: Double? = nil,
                matchConfidence: Double? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.author = author
        self.narrator = narrator
        self.publisher = publisher
        self.publishedYear = publishedYear
        self.description = description
        self.cover = cover
        self.asin = asin
        self.isbn = isbn
        self.language = language
        self.genres = genres
        self.tags = tags
        self.series = series
        self.durationMinutes = durationMinutes
        if let matchConfidence, matchConfidence.isFinite, matchConfidence >= 0 {
            self.matchConfidence = min(matchConfidence, 1)
        } else {
            self.matchConfidence = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case title, subtitle, author, narrator, publisher, publishedYear, description, cover, asin, isbn, language, genres, tags, series, duration, matchConfidence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = Self.text(container, .title)
        subtitle = Self.text(container, .subtitle)
        author = Self.text(container, .author)
        narrator = Self.text(container, .narrator)
        publisher = Self.text(container, .publisher)
        publishedYear = Self.text(container, .publishedYear)
        description = Self.text(container, .description)
        cover = Self.text(container, .cover)
        asin = Self.text(container, .asin)
        isbn = Self.text(container, .isbn)
        language = Self.text(container, .language)
        genres = Self.list(container, .genres)
        tags = Self.list(container, .tags)
        series = ((try? container.decodeIfPresent([Series].self, forKey: .series)) ?? []).filter { !$0.name.isEmpty }
        durationMinutes = (try? container.decodeIfPresent(Double.self, forKey: .duration))
            ?? Self.text(container, .duration).flatMap(Double.init)
        let rawConfidence = (try? container.decodeIfPresent(Double.self, forKey: .matchConfidence))
            ?? Self.text(container, .matchConfidence).flatMap(Double.init)
        if let rawConfidence, rawConfidence.isFinite, rawConfidence >= 0 {
            matchConfidence = min(rawConfidence, 1)
        } else {
            matchConfidence = nil
        }
    }

    /// A value as trimmed text, whether sent as text or a number; nil
    /// when missing, null or empty.
    fileprivate static func text<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) -> String? {
        var value: String?
        if let string = try? container.decodeIfPresent(String.self, forKey: key) {
            value = string
        } else if let int = try? container.decodeIfPresent(Int.self, forKey: key) {
            value = String(int)
        } else if let double = try? container.decodeIfPresent(Double.self, forKey: key) {
            value = String(double)
        }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// A list of names, sent as a list or as one comma-separated text.
    private static func list(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> [String] {
        if let list = try? container.decodeIfPresent([String].self, forKey: key) {
            return list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return text(container, key)?.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
    }
}

/// What to change on a book (`PATCH /api/items/:id/media`). Only what is
/// set is sent, and the server leaves the rest as it is. A list that is
/// sent (authors, narrators, genres, series, tags) replaces the book's.
public struct MatchUpdate: Encodable, Equatable, Sendable {
    public struct Named: Encodable, Equatable, Sendable {
        public let name: String
    }

    public struct Series: Encodable, Equatable, Sendable {
        public let name: String
        public let sequence: String?
    }

    public struct Metadata: Encodable, Equatable, Sendable {
        public var title: String?
        public var subtitle: String?
        public var description: String?
        public var publisher: String?
        public var publishedYear: String?
        public var asin: String?
        public var isbn: String?
        public var language: String?
        public var authors: [Named]?
        public var narrators: [String]?
        public var genres: [String]?
        public var series: [Series]?

        public init() {}
    }

    public var metadata: Metadata?
    public var tags: [String]?
    /// A new cover for the server to fetch.
    public var url: String?

    public init(metadata: Metadata? = nil, tags: [String]? = nil, url: String? = nil) {
        self.metadata = metadata
        self.tags = tags
        self.url = url
    }

    public var isEmpty: Bool { metadata == nil && tags == nil && url == nil }
}
