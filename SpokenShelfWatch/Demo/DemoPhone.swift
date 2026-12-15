#if DEBUG
import Foundation
import ShelfCore
import ShelfWatchCore

/// A stand-in for the iPhone, for `-demo` launches: UI tests, previews
/// and screenshots. It holds a small shelf and a pretend player, answers
/// the watch's commands the way the phone app does, and publishes the
/// result through a real `PhoneSideLink` over an in-memory transport, so
/// everything on the watch's side of the wire is the real code.
@MainActor
final class DemoPhone {
    static let launchArgument = "-demo"
    /// With `-demo`: a phone with nothing on its shelf, and a watch with
    /// nothing on it.
    static let emptyArgument = "-demo-empty"
    /// With `-demo`: books on the watch in each download state, and the
    /// watch waiting for the phone to sign it in.
    static let onWatchArgument = "-demo-watch"

    /// The watch's side of `-demo-watch`: Pride and Prejudice downloaded
    /// and Sherlock Holmes downloading, from the shelf, and two books not
    /// on it, one paused and one failed. Records only, with no parts for
    /// the download manager to restart.
    static func fill(_ downloads: DownloadStore) {
        let books: [(String, String, String, DownloadRecord.Status, Int64)] = [
            ("pride", "Pride and Prejudice", "Jane Austen", .completed, 100),
            ("holmes", "The Adventures of Sherlock Holmes", "Arthur Conan Doyle", .downloading, 40),
            ("emma", "Emma", "Jane Austen", .paused, 60),
            ("dracula", "Dracula", "Bram Stoker", .failed, 10),
        ]
        for (id, title, author, status, done) in books {
            downloads.upsert(DownloadRecord(id: id, title: title, author: author, duration: 3600, fileName: "", remoteURL: "",
                                            totalBytes: 100, downloadedBytes: done, status: status, lastError: nil,
                                            startedAt: .now, completedAt: status == .completed ? .now : nil, parts: []))
        }
    }

    private let link: PhoneSideLink
    private var books: [WatchShelfBook]
    private var state = PhonePlayerState()

    /// - Parameter books: The shelf to publish; the built-in three when
    ///   nil.
    init(transport: WatchLinkTransport, books shelf: [WatchShelfBook]?) {
        link = PhoneSideLink(transport: transport)
        func chapters(_ count: Int, each: Double) -> [BookChapter] {
            (0..<count).map { BookChapter(id: $0, start: Double($0) * each, end: Double($0 + 1) * each, title: "Chapter \($0 + 1)") }
        }
        books = shelf ?? [
            WatchShelfBook(id: "pride", title: "Pride and Prejudice", author: "Jane Austen", duration: 12 * 1800, position: 2 * 1800 + 240,
                           isFinished: false, place: .inProgress, chapters: chapters(12, each: 1800)),
            WatchShelfBook(id: "holmes", title: "The Adventures of Sherlock Holmes", author: "Arthur Conan Doyle", duration: 8 * 2400, position: 600,
                           isFinished: false, place: .inProgress, chapters: chapters(8, each: 2400)),
            WatchShelfBook(id: "island", title: "Treasure Island", author: "Robert Louis Stevenson", duration: 6 * 2000, position: 0,
                           isFinished: false, place: .upNext, chapters: chapters(6, each: 2000)),
        ]
        link.onCommand = { [weak self] in self?.perform($0) }
    }

    func start() {
        link.start()
        publish()
    }

    /// Replaces the shelf, as when the phone's library changes.
    func setBooks(_ shelf: [WatchShelfBook]) {
        books = shelf
        publish()
    }

    private var current: WatchShelfBook? { books.first { $0.id == state.bookID } }

    /// Brings the pretend position up to now, as the real player's clock
    /// would have.
    private func settle(_ now: Date) {
        state.position = state.position(at: now)
        state.asOf = now
    }

    private func jump(to position: Double, now: Date) {
        let from = state.position
        state.position = min(max(position, 0), state.duration)
        // Like the phone, offer to undo a jump of more than a minute.
        state.undo = abs(state.position - from) > 60 ? .init(position: from, expires: now.addingTimeInterval(15)) : nil
    }

    private func perform(_ command: WatchCommand) {
        let now = Date.now
        settle(now)
        switch command {
        case .play: if state.bookID != nil { state.isPlaying = true }
        case .pause: state.isPlaying = false
        case .skipBackward: jump(to: state.position - state.skipBack, now: now)
        case .skipForward: jump(to: state.position + state.skipForward, now: now)
        case .seek(let position): jump(to: position, now: now)
        case .startSleepTimer(let minutes): state.sleepTimer = .until(now.addingTimeInterval(Double(minutes) * 60))
        case .sleepAtEndOfChapter: state.sleepTimer = .endOfChapter
        case .cancelSleepTimer: state.sleepTimer = .off
        case .undoJump:
            if let undo = state.undo { state.position = undo.position }
            state.undo = nil
        case .playBook(let id):
            guard let book = books.first(where: { $0.id == id }) else { return }
            if let index = books.firstIndex(where: { $0.id == state.bookID }) {
                books[index].position = state.position
            }
            state = PhonePlayerState(bookID: book.id, title: book.title, author: book.author, isPlaying: true, position: book.position,
                                     duration: book.duration, asOf: now)
        }
        publish()
    }

    private func publish() {
        // The loaded book leads the shelf, as on the phone.
        var loaded = books.filter { $0.id == state.bookID }
        for index in loaded.indices { loaded[index].place = .current }
        link.publish(shelf: WatchShelf(books: loaded + books.filter { $0.id != state.bookID }))
        link.publish(player: state)
    }
}
#endif
