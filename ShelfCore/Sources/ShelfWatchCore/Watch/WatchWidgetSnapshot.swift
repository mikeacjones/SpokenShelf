import Foundation

/// What the watch's widget shows: the book being listened to and how far
/// in it is. The watch app writes it to the app group it shares with its
/// widget extension; the widget only reads. Nothing else lives there.
///
/// Whichever player the watch's Now Playing is showing is the one in the
/// widget: the watch's own when a book is playing from the watch, else
/// the phone's.
public struct WatchWidgetSnapshot: Codable, Equatable, Sendable {
    /// Nil when nothing is loaded anywhere.
    public var bookID: String?
    public var title: String
    public var author: String
    /// Through the whole book, 0 to 1, at `asOf`.
    public var progress: Double
    /// Seconds of the book left, at the listener's chosen time setting,
    /// at `asOf`.
    public var timeLeft: Double
    public var isPlaying: Bool
    /// When `progress` and `timeLeft` were true.
    public var asOf: Date
    /// How fast they move while the book plays: progress gained and
    /// time left lost per second. The widget counts forward from `asOf`
    /// with these, since nobody tells it of every second: a player says
    /// when it starts, stops or jumps, and is quiet while it simply
    /// plays.
    public var progressPerSecond: Double
    public var timeLeftPerSecond: Double

    public static let appGroup = "group.tv.cruzjones.spokenshelf"
    public static let kind = "tv.cruzjones.spokenshelf.watch.nowlistening"
    /// What a tap on the widget opens the app with: carry on listening.
    public static let resumeURL = URL(string: "spokenshelf-watch://resume")!

    public static let empty = WatchWidgetSnapshot(bookID: nil, title: "", author: "", progress: 0, timeLeft: 0, isPlaying: false)

    public init(bookID: String?, title: String, author: String, progress: Double, timeLeft: Double, isPlaying: Bool,
                asOf: Date = Date(timeIntervalSince1970: 0), progressPerSecond: Double = 0, timeLeftPerSecond: Double = 0) {
        func sane(_ value: Double) -> Double { value.isFinite ? value : 0 }
        self.bookID = bookID
        self.title = title
        self.author = author
        self.progress = min(max(sane(progress), 0), 1)
        self.timeLeft = max(sane(timeLeft), 0)
        self.isPlaying = isPlaying
        self.asOf = asOf
        self.progressPerSecond = isPlaying ? max(sane(progressPerSecond), 0) : 0
        self.timeLeftPerSecond = isPlaying ? max(sane(timeLeftPerSecond), 0) : 0
    }

    /// As it stands at `date`, counted forward from `asOf` while playing.
    public func at(_ date: Date) -> WatchWidgetSnapshot {
        guard isPlaying, bookID != nil else { return self }
        let elapsed = max(date.timeIntervalSince(asOf), 0)
        var later = self
        later.progress = min(progress + progressPerSecond * elapsed, 1)
        later.timeLeft = max(timeLeft - timeLeftPerSecond * elapsed, 0)
        later.asOf = date
        return later
    }

    /// The moments at which the widget would look different while the
    /// book plays on: each minute, for as long as there is book left, up
    /// to 240 of them.
    public func moments(from start: Date) -> [Date] {
        guard isPlaying, bookID != nil, timeLeftPerSecond > 0 else { return [start] }
        let left = at(start).timeLeft / timeLeftPerSecond
        let count = min(Int(left / 60) + 1, 240)
        return (0...max(count, 0)).map { start.addingTimeInterval(Double($0) * 60) }
    }

    /// True when the widget would look different from what `other` has
    /// come to by now: another book, playing or not, a percent further
    /// on, or a minute's difference in the time left (a jump, a change
    /// of speed or of the time setting). A widget may only be redrawn
    /// so often, and it counts a playing book forward by itself.
    public func looksDifferent(from other: WatchWidgetSnapshot) -> Bool {
        let expected = other.at(asOf)
        return bookID != expected.bookID || title != expected.title || isPlaying != expected.isPlaying
            || abs(progress - expected.progress) >= 0.01 || abs(timeLeft - expected.timeLeft) >= 60
            || abs(timeLeftPerSecond - expected.timeLeftPerSecond) > 0.01
    }

    // MARK: The shared file

    public static func fileURL(in container: URL?) -> URL? { container?.appendingPathComponent("watch-widget.json") }

    public static var sharedContainer: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    public static func load(from container: URL? = sharedContainer) -> WatchWidgetSnapshot {
        guard let url = fileURL(in: container), let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(WatchWidgetSnapshot.self, from: data) else { return .empty }
        return snapshot
    }

    public func save(to container: URL? = sharedContainer) {
        guard let url = Self.fileURL(in: container), let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
