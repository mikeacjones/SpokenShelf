import Foundation

public struct LibraryItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let libraryId: String
    public let mediaType: String
    public let addedAt: Int64
    public let updatedAt: Int64?
    public var media: Media
    public let numFiles: Int?
    public let size: Int64?
    public let isMissing: Bool?
    public let isInvalid: Bool?

    public init(
        id: String,
        libraryId: String,
        mediaType: String,
        addedAt: Int64,
        updatedAt: Int64?,
        media: Media,
        numFiles: Int?,
        size: Int64?,
        isMissing: Bool? = nil,
        isInvalid: Bool? = nil
    ) {
        self.id = id
        self.libraryId = libraryId
        self.mediaType = mediaType
        self.addedAt = addedAt
        self.updatedAt = updatedAt
        self.media = media
        self.numFiles = numFiles
        self.size = size
        self.isMissing = isMissing
        self.isInvalid = isInvalid
    }

    /// True when the server reports the item's files are missing or invalid.
    public var isUnavailable: Bool {
        isMissing == true || isInvalid == true
    }

    public var title: String { media.metadata.title ?? "Untitled" }
    public var authorName: String {
        if let name = media.metadata.authorName, !name.isEmpty { return name }
        return media.metadata.authors?.map(\.name).joined(separator: ", ") ?? ""
    }
    public var narratorName: String? {
        if let name = media.metadata.narratorName, !name.isEmpty { return name }
        let joined = media.metadata.narrators?.joined(separator: ", ")
        return joined?.isEmpty == false ? joined : nil
    }
    public var duration: Double { media.duration ?? 0 }
    /// True for book-library items that actually carry playable audio
    /// (and are not flagged missing or invalid by the server).
    /// Audiobookshelf stores ebook-only items under `mediaType == "book"`
    /// with zero duration and zero audio files/tracks.
    public var isPlayableAudiobook: Bool {
        mediaType == "book" && !isUnavailable && duration > 0 && (media.numAudioFiles ?? 1) > 0 && (media.numTracks ?? 1) > 0
    }
    /// True for book-library items persisted in the library cache: playable
    /// audiobooks, plus items flagged missing or invalid by the server so the
    /// UI can indicate them as unavailable even when the server reports zero
    /// duration or zero audio files.
    public var isLibraryBook: Bool {
        isPlayableAudiobook || (mediaType == "book" && isUnavailable)
    }
    public var numChapters: Int { media.numChapters ?? 0 }
    public var seriesName: String? {
        if let name = media.metadata.seriesName, !name.isEmpty { return name }
        let joined = media.metadata.series?.items.map { s in s.sequence.map { "\(s.name) #\($0)" } ?? s.name }.joined(separator: ", ")
        return joined?.isEmpty == false ? joined : nil
    }
    public var publishedYear: String? { media.metadata.publishedYear }
    public var description: String? { media.metadata.description }
    public var coverAvailable: Bool { media.coverPath?.isEmpty == false }
    /// Deterministic, process-stable freshness token for this book's cover,
    /// or `nil` when the server reports no cover. Changes whenever the server
    /// updates the item (`updatedAt`) or its `coverPath`.
    public var coverToken: String? {
        guard let path = media.coverPath, !path.isEmpty else { return nil }
        var hash: UInt64 = 5381
        for byte in path.utf8 { hash = ((hash << 5) &+ hash) &+ UInt64(byte) }
        let fingerprint = String(hash, radix: 16)
        if let updatedAt { return "\(updatedAt)-\(fingerprint)" }
        return fingerprint
    }
    public var subtitle: String? { media.metadata.subtitle?.isEmpty == false ? media.metadata.subtitle : nil }

    /// Each series the book belongs to with its position, parsed from the
    /// listing's `seriesName` ("Name #1, Other Series #2.5").
    public var seriesMemberships: [(name: String, sequence: String?)] {
        if let series = media.metadata.series?.items, !series.isEmpty {
            return series.map { ($0.name, $0.sequence) }
        }
        return SeriesNameParser.parse(media.metadata.seriesName ?? "")
    }

    /// The same, read with the library's series names to hand
    /// (`SeriesNameParser.key` of each), so that a name with a comma or
    /// a " #" in it is taken whole.
    public func seriesMemberships(known: Set<String>) -> [(name: String, sequence: String?)] {
        if let series = media.metadata.series?.items, !series.isEmpty {
            return series.map { ($0.name, $0.sequence) }
        }
        return SeriesNameParser.parse(media.metadata.seriesName ?? "", known: known)
    }
}

public enum SeriesNameParser: Sendable {
    /// Parses "Series A #1, Series B #2.5, Series C" into names and
    /// sequences. Series names can themselves contain ", ", so a piece
    /// without a "#" is only split off when it is followed by a piece that
    /// carries a sequence of its own.
    public static func parse(_ raw: String) -> [(name: String, sequence: String?)] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var result: [(String, String?)] = []
        for piece in trimmed.components(separatedBy: ", ") {
            let part = piece.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { continue }
            if let hash = part.range(of: " #", options: .backwards) {
                let name = String(part[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces)
                let sequence = String(part[hash.upperBound...]).trimmingCharacters(in: .whitespaces)
                result.append((name, sequence.isEmpty ? nil : sequence))
            } else {
                result.append((part, nil))
            }
        }
        return result
    }

    /// A series name as it is compared: without case or surrounding
    /// spaces. The server keeps a name as typed, spaces and all.
    public static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Parses the same line with the library's series names to hand
    /// (their `key`s). The line alone is ambiguous: "Tales, Retold #1"
    /// is one series or two, and "Vol #2" is a series called "Vol #2"
    /// or the second book of "Vol". Where a run of pieces makes a known
    /// name, with or without a number after it, it is taken whole, the
    /// longest run first; what matches nothing known is read as
    /// `parse(_:)` reads it.
    public static func parse(_ raw: String, known: Set<String>) -> [(name: String, sequence: String?)] {
        guard !known.isEmpty else { return parse(raw) }
        let pieces = raw.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ", ")
        var result: [(String, String?)] = []
        var index = 0
        while index < pieces.count {
            var matched = false
            var end = pieces.count
            while end > index, !matched {
                let run = pieces[index..<end].joined(separator: ", ").trimmingCharacters(in: .whitespaces)
                // A number after a known name, before the name whole:
                // "Vol #2" is far more often the second book of "Vol".
                if let hash = run.range(of: " #", options: .backwards) {
                    let name = String(run[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let sequence = String(run[hash.upperBound...]).trimmingCharacters(in: .whitespaces)
                    // A number is one piece: "A #1, Tales" is not book
                    // "1, Tales" of A.
                    if !sequence.contains(", "), known.contains(key(name)) {
                        result.append((name, sequence.isEmpty ? nil : sequence))
                        matched = true
                    }
                }
                if !matched, !run.isEmpty, known.contains(key(run)) {
                    result.append((run, nil))
                    matched = true
                }
                if matched { index = end } else { end -= 1 }
            }
            if !matched {
                result.append(contentsOf: parse(pieces[index]))
                index += 1
            }
        }
        return result
    }

    /// Orders series sequences numerically where they are numbers ("1.5"
    /// sorts between "1" and "2"), and textually otherwise; books without a
    /// sequence go last.
    public static func precedes(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return false
        case (nil, _): return false
        case (_, nil): return true
        case let (l?, r?):
            if let a = Double(l), let b = Double(r), a != b { return a < b }
            return l.localizedStandardCompare(r) == .orderedAscending
        }
    }
}

public struct Media: Codable, Hashable, Sendable {
    public let id: String
    public let metadata: MediaMetadata
    public let coverPath: String?
    public var tags: [String]?
    public let numTracks: Int?
    public let numAudioFiles: Int?
    public let numChapters: Int?
    public let duration: Double?
    public let size: Int64?

    public init(
        id: String,
        metadata: MediaMetadata,
        coverPath: String?,
        tags: [String]?,
        numTracks: Int?,
        numAudioFiles: Int?,
        numChapters: Int?,
        duration: Double?,
        size: Int64?
    ) {
        self.id = id
        self.metadata = metadata
        self.coverPath = coverPath
        self.tags = tags
        self.numTracks = numTracks
        self.numAudioFiles = numAudioFiles
        self.numChapters = numChapters
        self.duration = duration
        self.size = size
    }
}

public struct MediaMetadata: Codable, Hashable, Sendable {
    public let title: String?
    public let subtitle: String?
    public let authorName: String?
    public let narratorName: String?
    public let seriesName: String?
    public let genres: [String]?
    public let publishedYear: String?
    public let description: String?
    public let isbn: String?
    public let asin: String?
    public let language: String?
    public let explicit: Bool?
    public let abridged: Bool?
    /// Sort keys the server computes ("Hobbit, The", "Tolkien, J. R. R.").
    /// Present on library item listings; absent on older payloads.
    public var titleIgnorePrefix: String? = nil
    public var authorNameLF: String? = nil
    public var publisher: String? = nil
    /// Expanded payloads (`?expanded=1`, search) carry these structured
    /// lists instead of the joined name strings.
    public var authors: [NamedRef]? = nil
    public var narrators: [String]? = nil
    public var series: SeriesRefList? = nil

    public init(
        title: String?,
        subtitle: String?,
        authorName: String?,
        narratorName: String?,
        seriesName: String?,
        genres: [String]?,
        publishedYear: String?,
        description: String?,
        isbn: String?,
        asin: String?,
        language: String?,
        explicit: Bool?,
        abridged: Bool?,
        titleIgnorePrefix: String? = nil,
        authorNameLF: String? = nil,
        publisher: String? = nil,
        authors: [NamedRef]? = nil,
        narrators: [String]? = nil,
        series: SeriesRefList? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.authorName = authorName
        self.narratorName = narratorName
        self.seriesName = seriesName
        self.genres = genres
        self.publishedYear = publishedYear
        self.description = description
        self.isbn = isbn
        self.asin = asin
        self.language = language
        self.explicit = explicit
        self.abridged = abridged
        self.titleIgnorePrefix = titleIgnorePrefix
        self.authorNameLF = authorNameLF
        self.publisher = publisher
        self.authors = authors
        self.narrators = narrators
        self.series = series
    }

    public struct NamedRef: Codable, Hashable, Sendable {
        public let id: String
        public let name: String
    }

    public struct SeriesRef: Codable, Hashable, Sendable {
        public let id: String
        public let name: String
        public let sequence: String?
    }

    /// Expanded items send a list; series shelf entries send one object.
    public struct SeriesRefList: Codable, Hashable, Sendable {
        public var items: [SeriesRef]

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let list = try? container.decode([SeriesRef].self) { items = list }
            else if let one = try? container.decode(SeriesRef.self) { items = [one] }
            else { items = [] }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(items)
        }
    }
}

/// `/api/libraries/:id/items` response envelope.
public struct PagedLibraryItemsResponse: Decodable, Sendable {
    public let results: [LibraryItem]
    public let total: Int
    public let limit: Int
    public let page: Int
}
