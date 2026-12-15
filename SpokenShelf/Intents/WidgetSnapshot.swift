import Foundation

/// What the widget shows: the current book, its progress, and up to four
/// prioritized secondary items. The app writes it to the shared app group
/// container; the widget only reads. Nothing else (no Keychain item, no
/// download) lives in the group.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    enum SecondaryKind: String, Codable, Equatable, Sendable {
        case upNext
        case continueListening
        case upcomingChapters
    }

    struct SecondaryBook: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var title: String
        var author: String
        var progress: Double
        var timeLeft: Double
        var hasCover: Bool
    }

    struct UpcomingChapter: Codable, Equatable, Sendable, Identifiable {
        var title: String
        var duration: Double

        var id: String { "\(title)-\(duration)" }
    }

    var itemID: String?
    var title: String
    var author: String
    var progress: Double
    var timeLeft: Double
    var isPlaying: Bool
    var updatedAt: Date
    var chapterTitle: String?
    var canSkip: Bool
    var skipBackSeconds: Int
    var skipForwardSeconds: Int
    var secondaryKind: SecondaryKind?
    var secondaryBooks: [SecondaryBook]
    var upcomingChapters: [UpcomingChapter]
    /// How fast `progress` increases and `timeLeft` decreases per real second
    /// while playing. Used by WidgetKit to project a timeline forward without
    /// waking the extension every minute during steady playback.
    var progressPerSecond: Double
    var timeLeftPerSecond: Double

    static let appGroup = "group.tv.cruzjones.spokenshelf"
    static let widgetKind = "tv.cruzjones.spokenshelf.nowplaying"
    static let maxSecondaryCount = 4

    static let playerDeepLink = URL(string: "spokenshelf://player")!
    static let playerChaptersDeepLink = URL(string: "spokenshelf://player/chapters")!

    private static let skipSymbolIntervals: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]

    init(
        itemID: String?,
        title: String,
        author: String,
        progress: Double,
        timeLeft: Double,
        isPlaying: Bool,
        updatedAt: Date,
        chapterTitle: String? = nil,
        canSkip: Bool = true,
        skipBackSeconds: Int = 15,
        skipForwardSeconds: Int = 30,
        secondaryKind: SecondaryKind? = nil,
        secondaryBooks: [SecondaryBook] = [],
        upcomingChapters: [UpcomingChapter] = [],
        progressPerSecond: Double = 0,
        timeLeftPerSecond: Double = 0
    ) {
        self.itemID = itemID
        self.title = title
        self.author = author
        self.progress = progress
        self.timeLeft = timeLeft
        self.isPlaying = isPlaying
        self.updatedAt = updatedAt
        self.chapterTitle = chapterTitle
        self.canSkip = canSkip
        self.skipBackSeconds = skipBackSeconds
        self.skipForwardSeconds = skipForwardSeconds
        self.secondaryKind = secondaryKind
        self.secondaryBooks = secondaryBooks
        self.upcomingChapters = upcomingChapters
        self.progressPerSecond = isPlaying && progressPerSecond.isFinite ? max(progressPerSecond, 0) : 0
        self.timeLeftPerSecond = isPlaying && timeLeftPerSecond.isFinite ? max(timeLeftPerSecond, 0) : 0
    }

    private enum CodingKeys: String, CodingKey {
        case itemID
        case title
        case author
        case progress
        case timeLeft
        case isPlaying
        case updatedAt
        case chapterTitle
        case canSkip
        case skipBackSeconds
        case skipForwardSeconds
        case secondaryKind
        case secondaryBooks
        case upcomingChapters
        case progressPerSecond
        case timeLeftPerSecond
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try container.decodeIfPresent(String.self, forKey: .itemID)
        title = try container.decode(String.self, forKey: .title)
        author = try container.decode(String.self, forKey: .author)
        progress = try container.decode(Double.self, forKey: .progress)
        timeLeft = try container.decode(Double.self, forKey: .timeLeft)
        isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        chapterTitle = try container.decodeIfPresent(String.self, forKey: .chapterTitle)
        canSkip = try container.decodeIfPresent(Bool.self, forKey: .canSkip) ?? true
        skipBackSeconds = try container.decodeIfPresent(Int.self, forKey: .skipBackSeconds) ?? 15
        skipForwardSeconds = try container.decodeIfPresent(Int.self, forKey: .skipForwardSeconds) ?? 30
        secondaryKind = try container.decodeIfPresent(SecondaryKind.self, forKey: .secondaryKind)
        secondaryBooks = try container.decodeIfPresent([SecondaryBook].self, forKey: .secondaryBooks) ?? []
        upcomingChapters = try container.decodeIfPresent([UpcomingChapter].self, forKey: .upcomingChapters) ?? []
        let rawProgressRate = try container.decodeIfPresent(Double.self, forKey: .progressPerSecond) ?? 0
        let rawTimeRate = try container.decodeIfPresent(Double.self, forKey: .timeLeftPerSecond) ?? 0
        progressPerSecond = isPlaying && rawProgressRate.isFinite ? max(rawProgressRate, 0) : 0
        timeLeftPerSecond = isPlaying && rawTimeRate.isFinite ? max(rawTimeRate, 0) : 0
    }

    /// As it stands at `date`, counted forward from `updatedAt` while playing.
    func at(_ date: Date) -> WidgetSnapshot {
        guard isPlaying, itemID != nil else { return self }
        let elapsed = max(date.timeIntervalSince(updatedAt), 0)
        var later = self
        later.progress = min(progress + progressPerSecond * elapsed, 1)
        later.timeLeft = max(timeLeft - timeLeftPerSecond * elapsed, 0)
        later.updatedAt = date
        return later
    }

    /// The moments at which the widget would look different while the book
    /// plays on: each minute, for as long as there is book left, up to 240
    /// entries.
    func moments(from start: Date) -> [Date] {
        guard isPlaying, itemID != nil, timeLeftPerSecond > 0 else { return [start] }
        let left = at(start).timeLeft / timeLeftPerSecond
        let count = min(Int(left / 60) + 1, 240)
        return (0...max(count, 0)).map { start.addingTimeInterval(Double($0) * 60) }
    }

    /// True when the widget would look different from what `other` has come
    /// to by `updatedAt`: another book, playback/controls/chapter/queue
    /// change, a percent further on, a minute's difference in time left, or a
    /// change of playback/time rate.
    func looksDifferent(from other: WidgetSnapshot) -> Bool {
        let expected = other.at(updatedAt)
        return itemID != expected.itemID
            || title != expected.title
            || author != expected.author
            || isPlaying != expected.isPlaying
            || chapterTitle != expected.chapterTitle
            || canSkip != expected.canSkip
            || skipBackSeconds != expected.skipBackSeconds
            || skipForwardSeconds != expected.skipForwardSeconds
            || secondaryKind != expected.secondaryKind
            || secondaryBooks != expected.secondaryBooks
            || upcomingChapters != expected.upcomingChapters
            || abs(progress - expected.progress) >= 0.01
            || abs(timeLeft - expected.timeLeft) >= 60
            || abs(timeLeftPerSecond - expected.timeLeftPerSecond) > 0.01
            || abs(progressPerSecond - expected.progressPerSecond) > 0.0001
    }

    static var empty: WidgetSnapshot {
        WidgetSnapshot(
            itemID: nil,
            title: "",
            author: "",
            progress: 0,
            timeLeft: 0,
            isPlaying: false,
            updatedAt: .distantPast
        )
    }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    static var fileURL: URL? { fileURL(in: containerURL) }
    static var coverURL: URL? { coverURL(in: containerURL) }

    static func fileURL(in container: URL? = containerURL) -> URL? {
        container?.appendingPathComponent("widget-snapshot.json")
    }

    static func coverURL(in container: URL? = containerURL) -> URL? {
        container?.appendingPathComponent("widget-cover.jpg")
    }

    static func queueCoverURL(at index: Int, in container: URL? = containerURL) -> URL? {
        guard (0..<maxSecondaryCount).contains(index) else { return nil }
        return container?.appendingPathComponent("widget-queue-\(index).jpg")
    }

    static func load(from container: URL? = containerURL) -> WidgetSnapshot {
        guard let url = fileURL(in: container),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
        else {
            return .empty
        }
        return snapshot
    }

    func save(to container: URL? = Self.containerURL) {
        guard let url = Self.fileURL(in: container),
              let data = try? JSONEncoder().encode(self)
        else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func pruneQueueCovers(keeping count: Int, in container: URL? = containerURL) {
        let start = max(0, count)
        guard start < maxSecondaryCount else { return }
        for index in start..<maxSecondaryCount {
            if let url = queueCoverURL(at: index, in: container) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static func removeAllFiles(in container: URL? = containerURL) {
        let fm = FileManager.default
        if let file = fileURL(in: container) {
            try? fm.removeItem(at: file)
        }
        if let cover = coverURL(in: container) {
            try? fm.removeItem(at: cover)
        }
        pruneQueueCovers(keeping: 0, in: container)
    }

    static func skipSymbol(forward: Bool, seconds: Int) -> String {
        let base = forward ? "goforward" : "gobackward"
        return skipSymbolIntervals.contains(seconds) ? "\(base).\(seconds)" : base
    }

    static func bookDeepLink(id: String) -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encoded = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
        return URL(string: "spokenshelf://book/\(encoded)") ?? playerDeepLink
    }

    var isNothingPlaying: Bool {
        itemID == nil && secondaryBooks.isEmpty
    }

    var isReadyToResume: Bool {
        itemID == nil && !secondaryBooks.isEmpty
    }

    var secondaryItemCount: Int {
        switch secondaryKind {
        case .upNext, .continueListening:
            secondaryBooks.count
        case .upcomingChapters:
            upcomingChapters.count
        case nil:
            secondaryBooks.count
        }
    }

    var hasSecondaryItems: Bool {
        secondaryItemCount > 0
    }

    var secondaryHeading: String? {
        if itemID == nil {
            return secondaryBooks.isEmpty ? nil : "Ready to resume"
        }
        guard hasSecondaryItems else { return nil }
        switch secondaryKind {
        case .upNext: return "Up Next"
        case .continueListening: return "Continue Listening"
        case .upcomingChapters: return "Upcoming Chapters"
        case nil: return nil
        }
    }

    static func leftText(_ seconds: Double) -> String {
        "\(shortDurationText(seconds)) left"
    }

    static func shortDurationText(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        let minutes = Int(clamped / 60)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }
}
