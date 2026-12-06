import Foundation

/// How much room books may take on the watch, and what happens to a book
/// once it is finished. Chosen on the watch and kept there.
public struct WatchStoragePolicy: Codable, Equatable, Sendable {
    /// The most the watch's books may take together; nil for no limit
    /// beyond the watch's own free space.
    public var limitBytes: Int64?
    /// Take a finished book off the watch.
    public var removesFinished: Bool

    public init(limitBytes: Int64? = WatchStoragePolicy.defaultLimit, removesFinished: Bool = true) {
        self.limitBytes = limitBytes
        self.removesFinished = removesFinished
    }

    /// Decimal, as Apple counts storage.
    public static let gigabyte: Int64 = 1_000_000_000
    /// 1.1.2 kept and sent its limits in binary gigabytes. A whole number
    /// of them still reads as that many gigabytes, and is written that way,
    /// so a phone or watch still on 1.1.2 names the same limit.
    private static let gigabyteIn112: Int64 = 1_073_741_824
    public static let defaultLimit: Int64 = 2 * gigabyte
    /// What the watch offers; nil is No Limit.
    public static let limitChoices: [Int64?] = [gigabyte, 2 * gigabyte, 4 * gigabyte, 8 * gigabyte, nil]

    /// True when a book of `bytes` would take the watch's books past the
    /// limit, given the `used` bytes already taken or reserved.
    public func refuses(adding bytes: Int64, used: Int64) -> Bool {
        guard let limitBytes else { return false }
        return used + max(bytes, 0) > limitBytes
    }

    /// Which downloaded books to take off the watch: the finished ones,
    /// except a book that is loaded in the watch's player.
    public func booksToRemove(finished: Set<String>, downloaded: [String], loaded: String?) -> [String] {
        guard removesFinished else { return [] }
        return downloaded.filter { finished.contains($0) && $0 != loaded }
    }

    private enum CodingKeys: CodingKey { case limitBytes, removesFinished }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        limitBytes = try values.decodeIfPresent(Int64.self, forKey: .limitBytes)
            .map { $0 % Self.gigabyteIn112 == 0 ? $0 / Self.gigabyteIn112 * Self.gigabyte : $0 }
        removesFinished = try values.decode(Bool.self, forKey: .removesFinished)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(limitBytes.map { $0 % Self.gigabyte == 0 ? $0 / Self.gigabyte * Self.gigabyteIn112 : $0 }, forKey: .limitBytes)
        try values.encode(removesFinished, forKey: .removesFinished)
    }

    // MARK: Keeping

    private static let key = "watch.storagePolicy"

    public static func saved(in defaults: UserDefaults = .standard) -> WatchStoragePolicy {
        guard let data = defaults.data(forKey: key), let policy = try? JSONDecoder().decode(WatchStoragePolicy.self, from: data) else {
            return WatchStoragePolicy()
        }
        return policy
    }

    public func save(in defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

/// What is on the watch, as the watch itself and the phone show it.
public struct WatchStorageReport: Codable, Equatable, Sendable {
    public struct Book: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public var title: String
        /// What it takes, or will take once its download is done.
        public var bytes: Int64
        public var isComplete: Bool
        /// How far an unfinished download has got, 0 to 1. Nil when it is
        /// complete, and always from a 1.1.2 watch, which does not say.
        public var progress: Double?

        public init(id: String, title: String, bytes: Int64, isComplete: Bool, progress: Double? = nil) {
            self.id = id
            self.title = title
            self.bytes = bytes
            self.isComplete = isComplete
            self.progress = progress
        }
    }

    /// Largest first.
    public var books: [Book]
    public var policy: WatchStoragePolicy
    /// An asking the watch could not meet, or a download that failed
    /// there, and why in a sentence (over the limit, no room, not found).
    public struct Refusal: Codable, Equatable, Sendable {
        /// The `WatchRequests.Book.asked` it answers, or 0 for a download
        /// the listener started on the watch, which no asking numbers.
        public var asked: Int
        public var reason: String

        public init(asked: Int, reason: String) {
            self.asked = asked
            self.reason = reason
        }
    }

    /// Books the phone asked for that the watch could not take, and
    /// books whose download failed there.
    public var refused: [String: Refusal]
    /// Books the phone asked for that the listener has since taken off
    /// the watch there, or that the watch removed as finished, each with
    /// the asking it was: the phone stops asking, unless it has asked
    /// again since.
    public var dropped: [String: Int]
    /// The `WatchRequests.revision` the watch has carried out. What the
    /// phone asked for after that, the watch has not acted on yet.
    public var carriedOut: Int

    public init(books: [Book], policy: WatchStoragePolicy, refused: [String: Refusal] = [:], dropped: [String: Int] = [:], carriedOut: Int = 0) {
        self.books = books.sorted { ($0.bytes, $1.title) > ($1.bytes, $0.title) }
        self.policy = policy
        self.refused = refused
        self.dropped = dropped
        self.carriedOut = carriedOut
    }

    /// The report without the figures of downloads under way, which
    /// change many times a second: what decides whether a report is
    /// news. Their size goes too, which follows the bytes received while
    /// the total is not yet known.
    public var withoutFigures: WatchStorageReport {
        var report = self
        report.books = books.map { book in
            var book = book
            book.progress = nil
            if !book.isComplete { book.bytes = 0 }
            return book
        }
        return report
    }

    public var usedBytes: Int64 { books.reduce(0) { $0 + $1.bytes } }

    /// "1.2 GB of 2 GB" or, with no limit, "1.2 GB".
    public var summary: String {
        let used = Self.size(usedBytes)
        guard let limit = policy.limitBytes else { return used }
        return "\(used) of \(Self.size(limit))"
    }

    public static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// "No Limit", "2 GB".
    public static func limitName(_ bytes: Int64?) -> String {
        bytes.map(size) ?? "No Limit"
    }
}
