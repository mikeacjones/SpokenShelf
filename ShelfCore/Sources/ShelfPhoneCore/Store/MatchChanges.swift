import Foundation
import ShelfCore

/// What applying a match to a book would change, one line a field, each
/// to be taken or left. It turns a book as it is and a provider's result
/// into a list to show and, from what is switched on, the update to send.
///
/// The rules it keeps:
/// - a field is listed only when the match has a value for it and that
///   value differs from the book's;
/// - series are listed one by one, since a provider often files a book
///   under several ("Discworld" and "Discworld: Rincewind") and the
///   listener may want only some. Each line says whether the book will
///   be in that series afterwards. The match's series start on; a series
///   the book is in that the match does not name starts on too, so
///   nothing is lost without being switched off;
/// - the server replaces a book's whole list of series, so when any
///   series line differs from how things are, every series left on is
///   sent.
public struct MatchChanges: Equatable, Sendable {
    public enum Kind: Hashable, Sendable {
        case cover, title, subtitle, author, narrator, description, publisher, year, genres, tags, asin, isbn, language
        case series(String)
    }

    public struct Field: Identifiable, Equatable, Sendable {
        public let kind: Kind
        public let label: String
        /// The book's value now; empty when it has none.
        public let old: String
        /// The value after applying.
        public let new: String
        public var isOn: Bool

        public var id: String {
            if case .series(let name) = kind { return "series:\(name.lowercased())" }
            return label
        }
    }

    public var fields: [Field]
    private let match: BookMatch
    private let currentSeries: [BookMatch.Series]

    public init(current: LibraryItem, match: BookMatch, mayChangeCover: Bool) {
        // A series a result names twice is one series: the first stands.
        var match = match
        var named = Set<String>()
        match.series = match.series.filter { named.insert(SeriesKey.of($0.name)).inserted }
        self.match = match
        let metadata = current.media.metadata
        var fields: [Field] = []
        /// - Parameter same: how the two are compared, where being
        ///   written differently is not being different.
        func add(_ kind: Kind, _ label: String, old: String?, new: String?, same: (String, String) -> Bool = { $0 == $1 }) {
            let new = new?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let old = old?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !new.isEmpty, !same(new, old) else { return }
            fields.append(Field(kind: kind, label: label, old: old, new: new, isOn: true))
        }
        // The same names in another order are the same names.
        let sameNames: (String, String) -> Bool = { Set(Self.names($0).map { $0.lowercased() }) == Set(Self.names($1).map { $0.lowercased() }) }
        if mayChangeCover, let cover = match.cover, URL(string: cover) != nil {
            fields.append(Field(kind: .cover, label: "Cover", old: "", new: cover, isOn: true))
        }
        add(.title, "Title", old: metadata.title, new: match.title)
        add(.subtitle, "Subtitle", old: metadata.subtitle, new: match.subtitle)
        add(.author, "Author", old: current.authorName, new: Self.names(match.author).joined(separator: ", "), same: sameNames)
        add(.narrator, "Narrator", old: current.narratorName, new: Self.names(match.narrator).joined(separator: ", "), same: sameNames)

        let now = current.seriesMemberships.map { BookMatch.Series(name: $0.name, sequence: $0.sequence) }
        currentSeries = now
        for series in match.series {
            let mine = now.first { $0.name.caseInsensitiveCompare(series.name) == .orderedSame }
            fields.append(Field(kind: .series(series.name), label: "Series", old: mine.map(Self.shown) ?? "", new: Self.shown(series), isOn: true))
        }
        for series in now where !match.series.contains(where: { $0.name.caseInsensitiveCompare(series.name) == .orderedSame }) {
            // Kept unless switched off: the match does not name it.
            fields.append(Field(kind: .series(series.name), label: "Series", old: Self.shown(series), new: Self.shown(series), isOn: true))
        }

        add(.year, "Year", old: metadata.publishedYear, new: match.publishedYear)
        add(.publisher, "Publisher", old: metadata.publisher, new: match.publisher)
        // The same words with and without their markup are the same.
        add(.description, "Description", old: metadata.description, new: match.description) { Self.plain($0) == Self.plain($1) }
        add(.genres, "Genres", old: metadata.genres?.joined(separator: ", "), new: match.genres.joined(separator: ", "), same: sameNames)
        add(.tags, "Tags", old: current.media.tags?.joined(separator: ", "), new: match.tags.joined(separator: ", "), same: sameNames)
        add(.language, "Language", old: metadata.language, new: match.language)
        add(.asin, "ASIN", old: metadata.asin, new: match.asin)
        add(.isbn, "ISBN", old: metadata.isbn, new: match.isbn)
        self.fields = fields
    }

    /// "Discworld #1", or the name alone.
    public static func shown(_ series: BookMatch.Series) -> String {
        guard let sequence = series.sequence, !sequence.isEmpty else { return series.name }
        return "\(series.name) #\(sequence)"
    }

    /// "Jane Austen, Lulu Raczka" as names. A piece that is only the
    /// tail of a name ("Jr.", "III", "PhD") stays with the name before
    /// it: "Martin Luther King, Jr." is one person.
    static func names(_ joined: String?) -> [String] {
        var names: [String] = []
        for piece in (joined ?? "").components(separatedBy: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !piece.isEmpty {
            if let last = names.last, nameTails.contains(piece.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))) {
                names[names.count - 1] = "\(last), \(piece)"
            } else {
                names.append(piece)
            }
        }
        return names
    }

    private static let nameTails: Set<String> = ["jr", "sr", "ii", "iii", "iv", "phd", "ph.d", "md", "m.d", "esq", "obe", "cbe", "mbe"]

    /// Text without its markup or runs of space, for comparing.
    static func plain(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (entity, character) in ["&amp;": "&", "&nbsp;": " ", "&quot;": "\"", "&#39;": "'", "&lt;": "<", "&gt;": ">"] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private enum SeriesKey {
        static func of(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    }

    /// The series the book will be in with the lines as they are set.
    public var seriesAfter: [BookMatch.Series] {
        fields.compactMap { field -> BookMatch.Series? in
            guard case .series(let name) = field.kind, field.isOn else { return nil }
            return match.series.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                ?? currentSeries.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
    }

    private var seriesWouldChange: Bool {
        func key(_ list: [BookMatch.Series]) -> Set<String> { Set(list.map { "\($0.name.lowercased())#\($0.sequence ?? "")" }) }
        return key(seriesAfter) != key(currentSeries)
    }

    /// True when applying would change anything.
    public var changesAnything: Bool { !update.isEmpty }

    /// What to send for the lines switched on.
    public var update: MatchUpdate {
        func isOn(_ kind: Kind) -> Bool { fields.contains { $0.kind == kind && $0.isOn } }
        var metadata = MatchUpdate.Metadata()
        var any = false
        func set<T>(_ kind: Kind, _ keyPath: WritableKeyPath<MatchUpdate.Metadata, T?>, _ value: T?) {
            guard isOn(kind), let value else { return }
            metadata[keyPath: keyPath] = value
            any = true
        }
        set(.title, \.title, match.title)
        set(.subtitle, \.subtitle, match.subtitle)
        set(.description, \.description, match.description)
        set(.publisher, \.publisher, match.publisher)
        set(.year, \.publishedYear, match.publishedYear)
        set(.asin, \.asin, match.asin)
        set(.isbn, \.isbn, match.isbn)
        set(.language, \.language, match.language)
        set(.author, \.authors, Self.names(match.author).map(MatchUpdate.Named.init))
        set(.narrator, \.narrators, Self.names(match.narrator))
        set(.genres, \.genres, match.genres)
        if seriesWouldChange {
            metadata.series = seriesAfter.map { MatchUpdate.Series(name: $0.name, sequence: $0.sequence) }
            any = true
        }
        return MatchUpdate(metadata: any ? metadata : nil, tags: isOn(.tags) ? match.tags : nil, url: isOn(.cover) ? match.cover : nil)
    }
}
