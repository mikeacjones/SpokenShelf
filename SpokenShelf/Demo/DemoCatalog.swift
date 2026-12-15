import Foundation
import ShelfCore
import ShelfPhoneCore

/// The demo library as authored in `demo-catalog.json`, plus the values the
/// server derives from it (ids, file names, durations, chapters). Immutable;
/// the parts a user can change live in `DemoState`.
struct DemoCatalog: Sendable {
    struct User: Decodable, Sendable {
        let id: String
        let username: String
        let createdAt: Date
    }

    struct Library: Decodable, Sendable {
        let id: String
        let name: String
        let mediaType: String
        let icon: String
        let displayOrder: Int
        let createdAt: Date
    }

    struct AudioSource: Decodable, Sendable {
        let resource: String
        let ext: String
        let duration: Double
        let title: String
    }

    struct SeriesRef: Decodable, Sendable {
        let name: String
        let sequence: String
    }

    struct Book: Decodable, Sendable {
        let id: String
        let title: String
        let subtitle: String?
        let authors: [String]
        let narrators: [String]
        let series: [SeriesRef]
        let genres: [String]
        let year: String
        let publisher: String
        let description: String
        let addedAt: Date
        let audio: [String]
        let chapters: [String]?
        let tags: [String]

        private enum CodingKeys: String, CodingKey {
            case id, title, subtitle, authors, narrators, series, genres, year, publisher, description, addedAt, audio, chapters, tags
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decode(String.self, forKey: .title)
            subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
            authors = try c.decode([String].self, forKey: .authors)
            narrators = try c.decode([String].self, forKey: .narrators)
            series = try c.decodeIfPresent([SeriesRef].self, forKey: .series) ?? []
            genres = try c.decode([String].self, forKey: .genres)
            year = try c.decode(String.self, forKey: .year)
            publisher = try c.decode(String.self, forKey: .publisher)
            description = try c.decode(String.self, forKey: .description)
            addedAt = try c.decode(Date.self, forKey: .addedAt)
            audio = try c.decode([String].self, forKey: .audio)
            chapters = try c.decodeIfPresent([String].self, forKey: .chapters)
            tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        }

        #if DEBUG
        /// A numbered copy for the large performance library: same cover
        /// and audio, its own id, no series (so series stay as they are).
        func copy(_ n: Int) -> Book {
            Book(id: "\(id)~\(n)", title: "\(title) (\(n))", subtitle: subtitle, authors: authors, narrators: narrators,
                 series: [], genres: genres, year: year, publisher: publisher, description: description,
                 addedAt: addedAt.addingTimeInterval(-Double(n) * 3600), audio: audio, chapters: chapters, tags: tags)
        }

        private init(id: String, title: String, subtitle: String?, authors: [String], narrators: [String], series: [SeriesRef],
                     genres: [String], year: String, publisher: String, description: String, addedAt: Date, audio: [String],
                     chapters: [String]?, tags: [String]) {
            self.id = id; self.title = title; self.subtitle = subtitle; self.authors = authors; self.narrators = narrators
            self.series = series; self.genres = genres; self.year = year; self.publisher = publisher
            self.description = description; self.addedAt = addedAt; self.audio = audio; self.chapters = chapters
            self.tags = tags
        }
        #endif
    }

    #if DEBUG
    /// `-demo-large`: the library grows to 2,000 books, for the
    /// performance budget's scroll, memory and search checks.
    static var largeLibraryCount: Int? {
        ProcessInfo.processInfo.arguments.contains("-demo-large") ? 2000 : nil
    }
    #endif

    struct Collection: Decodable, Sendable {
        let id: String
        let libraryId: String
        let name: String
        let description: String
        let createdAt: Date
        let books: [String]
    }

    struct Progress: Decodable, Sendable {
        let libraryItemId: String
        let currentTime: Double
        let isFinished: Bool
        let startedAt: Date
        let lastUpdate: Date
    }

    struct Bookmark: Decodable, Sendable {
        let libraryItemId: String
        let title: String
        let time: Double
        let createdAt: Date
    }

    private struct File: Decodable {
        let user: User
        let libraries: [Library]
        let audio: [String: AudioSource]
        let books: [Book]
        let collections: [Collection]
        let progress: [Progress]
        let bookmarks: [Bookmark]
    }

    let user: User
    let libraries: [Library]
    let audio: [String: AudioSource]
    let books: [Book]
    let collections: [Collection]
    let initialProgress: [Progress]
    let initialBookmarks: [Bookmark]
    /// Byte size of each bundled audio file, by audio key.
    let audioSizes: [String: Int64]
    private let indexByID: [String: Int]

    static let catalogResource = "demo-catalog"
    static let bookLibraryID = "lib-demo-books"
    static let serverVersion = "2.38.0"

    /// The bundle holding the fixtures: the app bundle, also when the code
    /// runs inside the hosted unit-test bundle.
    static var bundle: Bundle { Bundle(for: DemoURLProtocol.self) }

    static func load() -> DemoCatalog {
        guard let url = bundle.url(forResource: catalogResource, withExtension: "json"),
              let data = try? Data(contentsOf: url)
        else {
            assertionFailure("demo-catalog.json is missing from the app bundle")
            return DemoCatalog(file: File(user: .init(id: "usr-demo", username: DemoMode.username, createdAt: .now), libraries: [], audio: [:], books: [], collections: [], progress: [], bookmarks: []))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return DemoCatalog(file: try decoder.decode(File.self, from: data))
        } catch {
            assertionFailure("demo-catalog.json doesn't decode: \(error)")
            return DemoCatalog(file: File(user: .init(id: "usr-demo", username: DemoMode.username, createdAt: .now), libraries: [], audio: [:], books: [], collections: [], progress: [], bookmarks: []))
        }
    }

    private init(file: File) {
        user = file.user
        libraries = file.libraries
        audio = file.audio
        var allBooks = file.books
        #if DEBUG
        if let target = Self.largeLibraryCount, !file.books.isEmpty {
            var n = 1
            while allBooks.count < target {
                for book in file.books where allBooks.count < target { allBooks.append(book.copy(n)) }
                n += 1
            }
        }
        #endif
        books = allBooks
        collections = file.collections
        initialProgress = file.progress
        initialBookmarks = file.bookmarks
        indexByID = Dictionary(allBooks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        var sizes: [String: Int64] = [:]
        for (key, source) in file.audio {
            if let url = Self.bundle.url(forResource: source.resource, withExtension: source.ext),
               let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                sizes[key] = Int64(size)
            }
        }
        audioSizes = sizes
    }

    func book(id: String) -> Book? {
        indexByID[id].map { books[$0] }
    }

    func index(of book: Book) -> Int {
        indexByID[book.id] ?? 0
    }

    func audioURL(key: String) -> URL? {
        guard let source = audio[key] else { return nil }
        return Self.bundle.url(forResource: source.resource, withExtension: source.ext)
    }

    // MARK: - Derived values

    /// One audio file of a book, in playback order.
    struct BookFile: Sendable {
        let index: Int
        let ino: String
        let key: String
        let source: AudioSource
        let size: Int64
        let startOffset: Double
        let fileName: String
    }

    func files(of book: Book) -> [BookFile] {
        var offset = 0.0
        var result: [BookFile] = []
        for (n, key) in book.audio.enumerated() {
            guard let source = audio[key] else { continue }
            let name = book.audio.count == 1
                ? "\(book.title).m4a"
                : "\(book.title) - Part \(n + 1).m4a"
            result.append(BookFile(
                index: n + 1,
                ino: String(1000 * (index(of: book) + 1) + n + 1),
                key: key,
                source: source,
                size: audioSizes[key] ?? 0,
                startOffset: offset,
                fileName: name
            ))
            offset += source.duration
        }
        return result
    }

    func duration(of book: Book) -> Double {
        files(of: book).reduce(0) { $0 + $1.source.duration }
    }

    func size(of book: Book) -> Int64 {
        files(of: book).reduce(0) { $0 + $1.size }
    }

    /// Chapters split the book's audio evenly. Titles come from the catalog,
    /// or are "Chapter n" with roughly one chapter per 75 seconds.
    func chapters(of book: Book) -> [(id: Int, start: Double, end: Double, title: String)] {
        let total = duration(of: book)
        guard total > 0 else { return [] }
        let titles = book.chapters ?? (1...max(2, Int((total / 75).rounded()))).map { "Chapter \($0)" }
        let length = total / Double(titles.count)
        return titles.enumerated().map { i, title in
            let start = (Double(i) * length * 1000).rounded() / 1000
            let end = i == titles.count - 1 ? total : (Double(i + 1) * length * 1000).rounded() / 1000
            return (i, start, end, title)
        }
    }

    // MARK: - Names and ids

    static func slug(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var out = ""
        var dash = false
        for ch in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(ch), ch.isASCII {
                out.unicodeScalars.append(ch)
                dash = false
            } else if ch == "'" || ch == "\u{2019}" {
                continue
            } else if !dash, !out.isEmpty {
                out.append("-")
                dash = true
            }
        }
        return out.hasSuffix("-") ? String(out.dropLast()) : out
    }

    static func authorID(_ name: String) -> String { "aut-" + slug(name) }
    static func seriesID(_ name: String) -> String { "ser-" + slug(name) }

    /// AudiobookShelf identifies narrators by their name, base64-encoded.
    static func narratorID(_ name: String) -> String { Data(name.utf8).base64EncodedString() }

    /// "Arthur Conan Doyle" -> "Doyle, Arthur Conan".
    static func lastFirst(_ name: String) -> String {
        let parts = name.split(separator: " ")
        guard parts.count > 1, let last = parts.last else { return name }
        return "\(last), \(parts.dropLast().joined(separator: " "))"
    }

    /// "The Time Machine" -> "Time Machine, The", for the server's default
    /// sorting prefixes ("the", "a").
    static func ignoringPrefix(_ title: String) -> String {
        for prefix in ["the ", "a "] where title.lowercased().hasPrefix(prefix) && title.count > prefix.count {
            let head = title.prefix(prefix.count - 1)
            return "\(title.dropFirst(prefix.count)), \(head)"
        }
        return title
    }

    /// Every series in the library, with its books ordered by sequence.
    func allSeries() -> [(name: String, books: [(book: Book, sequence: String)])] {
        var order: [String] = []
        var members: [String: [(Book, String)]] = [:]
        for book in books {
            for ref in book.series {
                if members[ref.name] == nil { order.append(ref.name) }
                members[ref.name, default: []].append((book, ref.sequence))
            }
        }
        return order.map { name in
            let sorted = members[name, default: []].sorted { (Double($0.1) ?? 0) < (Double($1.1) ?? 0) }
            return (name, sorted.map { (book: $0.0, sequence: $0.1) })
        }
    }

    /// Every author, in first-appearance order, with their books.
    func allAuthors() -> [(name: String, books: [Book])] {
        var order: [String] = []
        var members: [String: [Book]] = [:]
        for book in books {
            for author in book.authors {
                if members[author] == nil { order.append(author) }
                members[author, default: []].append(book)
            }
        }
        return order.map { ($0, members[$0, default: []]) }
    }

    func allNarrators() -> [(name: String, books: [Book])] {
        var order: [String] = []
        var members: [String: [Book]] = [:]
        for book in books {
            for narrator in book.narrators {
                if members[narrator] == nil { order.append(narrator) }
                members[narrator, default: []].append(book)
            }
        }
        return order.map { ($0, members[$0, default: []]) }
    }
}

extension Date {
    /// Milliseconds since 1970, as AudiobookShelf sends timestamps.
    var demoMillis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
