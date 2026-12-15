import CryptoKit
import Foundation

/// One book on the watch shelf, as the phone describes it.
public struct WatchShelfBook: Codable, Hashable, Identifiable, Sendable {
    /// Why the book is on the shelf. The shelf lists them in this order.
    public enum Place: String, Codable, Sendable, CaseIterable {
        /// Loaded in the phone's player.
        case current
        case upNext
        case inProgress
    }

    public let id: String
    public var title: String
    public var author: String
    public var duration: Double
    /// Where the listener is, in seconds of book time.
    public var position: Double
    public var isFinished: Bool
    public var place: Place
    /// Empty when the phone had to leave them out to keep the shelf small;
    /// see `WatchShelf.fitting(bytes:)`.
    public var chapters: [BookChapter]
    /// The speed to show this book's time left at, when the phone's
    /// Show Time at Playback Speed is on and the speed is not 1; nil
    /// means book time. The phone decides, so the watch needs neither
    /// the setting nor the per-book speeds.
    public var timeRate: Double?
    /// The speed the phone plays this book at, whatever its time
    /// setting: the watch starts the book at it. Nil from 1.1.2.
    public var speed: Double?

    public init(
        id: String,
        title: String,
        author: String,
        duration: Double,
        position: Double,
        isFinished: Bool,
        place: Place,
        chapters: [BookChapter],
        timeRate: Double? = nil,
        speed: Double? = nil
    ) {
        self.timeRate = timeRate
        self.speed = speed
        self.id = id
        self.title = title
        self.author = author
        self.duration = duration
        self.position = position
        self.isFinished = isFinished
        self.place = place
        self.chapters = chapters
    }

    /// 0 to 1.
    public var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    /// Seconds left to listen, at `timeRate` when the phone gave one.
    public var timeLeft: Double {
        PhonePlayerState.shown(max(duration - position, 0), at: timeRate)
    }
}

/// What the watch shows without holding the library: the phone's current
/// book, Up Next and the books in progress.
public struct WatchShelf: Codable, Equatable, Sendable {
    public var books: [WatchShelfBook]

    public init(books: [WatchShelfBook] = []) {
        self.books = books
    }

    /// The most the phone sends as one shelf. WatchConnectivity carries
    /// the latest application context as a property list and is meant for
    /// small state, so the shelf stays well under what it accepts.
    public static let byteBudget = 48_000

    /// The shelf made to fit `bytes` of JSON: chapters are dropped from
    /// the last book backwards (the current book's last of all), then
    /// books from the end, until it fits. The watch asks for nothing it
    /// was not sent, so a shelf that had to shrink only shows less.
    public func fitting(bytes: Int = WatchShelf.byteBudget) -> WatchShelf {
        fittingEncoded(bytes: bytes, using: JSONEncoder()).shelf
    }

    func fittingEncoded(bytes: Int = WatchShelf.byteBudget, using encoder: JSONEncoder) -> (shelf: WatchShelf, data: Data?) {
        var shelf = self
        var encoded = try? encoder.encode(shelf)
        var index = shelf.books.count - 1
        while let data = encoded, data.count > bytes, index >= 0 {
            if !shelf.books[index].chapters.isEmpty {
                shelf.books[index].chapters = []
                encoded = try? encoder.encode(shelf)
            }
            index -= 1
        }
        while let data = encoded, data.count > bytes, shelf.books.count > 1 {
            shelf.books.removeLast()
            encoded = try? encoder.encode(shelf)
        }
        return (shelf, encoded)
    }
}

/// The phone's player as the watch needs to draw and control it.
public struct PhonePlayerState: Codable, Equatable, Sendable {
    public enum SleepTimer: Codable, Equatable, Sendable {
        case off
        case until(Date)
        case endOfChapter
        case endOfBook
    }

    /// A jump the listener can still take back.
    public struct Undo: Codable, Equatable, Sendable {
        /// Where undoing returns to.
        public var position: Double
        public var expires: Date

        public init(position: Double, expires: Date) {
            self.position = position
            self.expires = expires
        }
    }

    /// Nil when the phone has no book loaded.
    public var bookID: String?
    public var title: String
    public var author: String
    public var isPlaying: Bool
    /// Seconds of book time at `asOf`.
    public var position: Double
    public var duration: Double
    public var rate: Float
    /// When `position` was read. The watch counts forward from here while
    /// the phone plays, so the phone sends changes, not every tick.
    public var asOf: Date
    public var skipBack: Double
    public var skipForward: Double
    public var sleepTimer: SleepTimer
    /// With `sleepTimer == .endOfChapter`: how many chapter ends are left,
    /// when more than one.
    public var sleepChaptersLeft: Int?
    /// What the phone's progress bar covers, so the watch's covers the
    /// same.
    public var progressScope: ScrubberScope
    /// As `WatchShelfBook.timeRate`, for the loaded book.
    public var timeRate: Double?
    public var undo: Undo?

    /// `bookSeconds` as listening time at `timeRate`; book time when the
    /// rate is missing or not a usable speed.
    public static func shown(_ bookSeconds: Double, at timeRate: Double?) -> Double {
        guard let timeRate, timeRate.isFinite, timeRate > 0.1 else { return bookSeconds }
        return bookSeconds / timeRate
    }

    public init(
        bookID: String? = nil,
        title: String = "",
        author: String = "",
        isPlaying: Bool = false,
        position: Double = 0,
        duration: Double = 0,
        rate: Float = 1,
        asOf: Date = .now,
        skipBack: Double = 15,
        skipForward: Double = 30,
        sleepTimer: SleepTimer = .off,
        sleepChaptersLeft: Int? = nil,
        progressScope: ScrubberScope = .chapter,
        timeRate: Double? = nil,
        undo: Undo? = nil
    ) {
        self.timeRate = timeRate
        self.bookID = bookID
        self.title = title
        self.author = author
        self.isPlaying = isPlaying
        self.position = position
        self.duration = duration
        self.rate = rate
        self.asOf = asOf
        self.skipBack = skipBack
        self.skipForward = skipForward
        self.sleepTimer = sleepTimer
        self.sleepChaptersLeft = sleepChaptersLeft
        self.progressScope = progressScope
        self.undo = undo
    }

    /// Where playback is at `now`: `position`, moved on by the time since
    /// `asOf` at the playback rate while playing, never past the end.
    public func position(at now: Date) -> Double {
        guard isPlaying else { return position }
        let moved = max(now.timeIntervalSince(asOf), 0) * Double(rate)
        return duration > 0 ? min(position + moved, duration) : position + moved
    }

    /// True when `other` tells the watch nothing new: everything matches
    /// and its position is where this state would have counted to anyway
    /// (within 1.5 seconds). The phone uses it to stay quiet while a book
    /// simply plays.
    public func tellsTheSame(as other: PhonePlayerState) -> Bool {
        var a = self, b = other
        let drift = abs(position(at: other.asOf) - other.position)
        a.position = 0; b.position = 0
        a.asOf = .distantPast; b.asOf = .distantPast
        return a == b && drift <= 1.5
    }
}

/// What the watch can ask the phone's player to do.
public enum WatchCommand: Codable, Equatable, Sendable {
    case play
    case pause
    case skipBackward
    case skipForward
    /// Jump to a position in the current book, in seconds of book time.
    case seek(to: Double)
    case startSleepTimer(minutes: Int)
    case sleepAtEndOfChapter
    case cancelSleepTimer
    /// Take back the jump the phone is offering to undo.
    case undoJump
    /// Start a book from the shelf on the phone.
    case playBook(id: String)
}

/// Which account the phone is signed in to, without anything secret. It
/// travels in the context, so the watch learns of a sign-in, a sign-out
/// or a changed password even if it was not running at the time.
public struct WatchAccountMarker: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case signedOut
        /// Signed in with a password, which the phone can hand over.
        case password
        /// Signed in through single sign-on: there is no password to hand
        /// over.
        case singleSignOn
    }

    public var kind: Kind
    public var username: String
    /// Changes whenever the server, the user, the password or the custom
    /// headers do. The watch signs in again when it differs from the one
    /// it signed in with. It is a keyed hash made on the phone and says
    /// nothing about the values themselves.
    public var revision: String

    public init(kind: Kind, username: String = "", revision: String = "") {
        self.kind = kind
        self.username = username
        self.revision = revision
    }

    public static let signedOut = WatchAccountMarker(kind: .signedOut)
}

/// What the watch needs to sign in for itself. Sent only as a live
/// message, on request, never kept in the context: the watch stores the
/// password in its own Keychain once it has signed in.
public struct WatchCredentials: Codable, Equatable, Sendable {
    public var serverURL: String
    public var localURL: String
    public var username: String
    public var password: String
    public var customHeaders: [String: String]
    /// The `WatchAccountMarker.revision` these belong to.
    public var revision: String

    public init(serverURL: String, localURL: String = "", username: String, password: String, customHeaders: [String: String] = [:], revision: String) {
        self.serverURL = serverURL
        self.localURL = localURL
        self.username = username
        self.password = password
        self.customHeaders = customHeaders
        self.revision = revision
    }
}

/// The phone's current access token, lent to the watch for an account
/// that has no password to hand over (single sign-on). The watch uses it
/// until the server refuses it and then asks for another; it never renews
/// one itself.
public struct WatchLentToken: Codable, Equatable, Sendable {
    public var serverURL: String
    public var localURL: String
    public var username: String
    public var accessToken: String
    public var customHeaders: [String: String]
    /// The `WatchAccountMarker.revision` it belongs to.
    public var revision: String

    public init(serverURL: String, localURL: String = "", username: String, accessToken: String, customHeaders: [String: String] = [:], revision: String) {
        self.serverURL = serverURL
        self.localURL = localURL
        self.username = username
        self.accessToken = accessToken
        self.customHeaders = customHeaders
        self.revision = revision
    }

    /// Names a token without being it: the watch says which token the
    /// server refused by this, and the phone renews only if that is still
    /// the one it holds.
    public static func fingerprint(of token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// What the phone wants the watch to hold, chosen on the phone where
/// there is room to browse. It travels in the context, so it reaches a
/// watch whose app was not running, or was out of reach, when the choice
/// was made; the watch carries it out when it next can.
///
/// Every change gives the whole a new `revision`, and every asking for a
/// book carries the revision it was made at (`asked`). The watch answers
/// in the same numbers: which revision it has carried out, and for a
/// book it refused or the listener took off there, which asking that was
/// about. So a book sent again is a new asking, not the old one the
/// watch already answered, and the phone knows whether the watch has
/// acted on what it now wants or only on something earlier.
public struct WatchRequests: Codable, Equatable, Sendable {
    public struct Book: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public var title: String
        public var author: String
        /// The revision at which this book was asked for.
        public var asked: Int

        public init(id: String, title: String, author: String, asked: Int) {
            self.id = id
            self.title = title
            self.author = author
            self.asked = asked
        }
    }

    /// Books to have on the watch, in the order they were asked for.
    public var wanted: [Book]
    /// Books to take off the watch.
    public var unwanted: [String]
    /// The storage limit and finished-book rule as last set on the phone;
    /// nil when the phone has not set them, or the watch has changed them
    /// since.
    public var policy: WatchStoragePolicy?
    /// The revision at which `policy` was set. The watch takes a policy
    /// with a number it has not seen as its own.
    public var policySetAt: Int?
    public var revision: Int

    public init(wanted: [Book] = [], unwanted: [String] = [], policy: WatchStoragePolicy? = nil, policySetAt: Int? = nil, revision: Int = 0) {
        self.wanted = wanted
        self.unwanted = unwanted
        self.policy = policy
        self.policySetAt = policySetAt
        self.revision = revision
    }

    public var isEmpty: Bool { wanted.isEmpty && unwanted.isEmpty }
}

/// A live message between the two ends.
enum WatchLinkMessage: Codable, Equatable, Sendable {
    case player(PhonePlayerState)
    case command(WatchCommand)
    /// Watch to phone: send the credentials for the current account.
    case requestCredentials
    /// Phone to watch.
    case credentials(WatchCredentials)
    /// Watch to phone: a line of the watch's device log, for the phone's
    /// diagnostics export.
    case deviceLog(String)
    /// Watch to phone: what is on the watch, sent when it changes and
    /// when asked for.
    case storage(WatchStorageReport)
    /// Phone to watch: send the storage report.
    case requestStorage
    /// Phone to watch: take this book off the watch.
    case removeDownload(id: String)
    /// Watch to phone: lend the current access token. With the
    /// fingerprint of a token the server refused, renew first if that is
    /// the one the phone still holds.
    case requestToken(refused: String?)
    /// Phone to watch.
    case lentToken(WatchLentToken)
    /// Phone to watch: there is no token to lend just now (the phone
    /// could not renew its own, or is not on such an account). Said so
    /// that the watch stops waiting and knows to ask again later.
    case noTokenToLend
}

/// Keys of the application context the phone keeps current.
enum WatchLinkContextKey {
    static let shelf = "shelf"
    static let player = "player"
    static let account = "account"
    static let requests = "requests"
}

/// Names files are sent under.
enum WatchLinkFileName {
    private static let coverPrefix = "cover:"

    static func cover(_ bookID: String) -> String { coverPrefix + bookID }

    /// The book a cover file belongs to, or nil for any other file.
    static func coverBookID(_ name: String) -> String? {
        name.hasPrefix(coverPrefix) ? String(name.dropFirst(coverPrefix.count)) : nil
    }
}

extension PhonePlayerState.SleepTimer {
    /// A player's own timer as the watch shows one: the phone's, sent
    /// over the link, or that of the watch's own player.
    public init(_ mode: ShelfCore.SleepTimer.Mode) {
        self = switch mode {
        case .off: .off
        case .duration(let deadline, _): .until(deadline)
        case .chapters: .endOfChapter
        case .endOfBook: .endOfBook
        }
    }
}
