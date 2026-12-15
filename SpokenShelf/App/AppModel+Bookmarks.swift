import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// Where transcribing a bookmark stands, as its row shows it.
enum TranscriptionState: Equatable {
    /// `underWay` once the download has been seen: only then does its
    /// absence mean it was removed, not that it has yet to begin.
    case awaitingDownload(underWay: Bool)
    /// `model`: how far fetching the speech model has got, while it does.
    case running(model: Double? = nil)
    case failed(String)
}

/// Bookmarks: adding one, playing from one, and transcribing the passage
/// at one. Where a bookmark screen or shortcut asks the app to act.
extension AppModel {

    /// Bookmarks the position of the loaded book, noted with the chapter
    /// and the time unless a note is given. The one way to add a bookmark:
    /// the player, CarPlay and Shortcuts all call it. A second already
    /// bookmarked keeps its note unless a new one is given: the server
    /// holds one bookmark per second, and adding must never cost a note
    /// someone wrote.
    @discardableResult
    func addBookmarkHere(note: String? = nil) -> Bool {
        guard let item = player.loadedItem else { return false }
        let time = player.currentTime
        let given = note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if given == nil, bookmarks.bookmarks(for: item.id).contains(where: { $0.time == BookmarkStore.key(time) }) {
            showToast("Already bookmarked here")
            return true
        }
        let automatic = Self.automaticNote(at: time, in: player.chapters)
        // Said at once: the bookmark is made on this device now, and is
        // sent when the server can take it. Waiting for the send held the
        // confirmation for as long as a slow server took.
        bookmarks.addNow(itemID: item.id, time: time, title: given ?? automatic)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("Bookmark added")
        return true
    }

    /// The note the app gives a bookmark: the chapter it is in, when the
    /// book has chapters, and its time.
    static func automaticNote(at time: Double, in chapters: [BookChapter]) -> String {
        [PlayerEngine.chapter(at: time, in: chapters)?.title, TimeFormat.clock(time)].compactMap { $0 }.joined(separator: " · ")
    }

    /// A downloaded book's files as the transcriber wants them.
    func downloadedTracks(of itemID: String) -> [PassageTranscriber.Track]? {
        downloads.localTracks(for: itemID)?.map { PassageTranscriber.Track(url: $0.url, startOffset: $0.startOffset, duration: $0.duration) }
    }

    /// Whether a bookmark's passage can be transcribed now: only from a
    /// book whose audio is on this device.
    func canTranscribeNow(_ bookmark: Bookmark) -> Bool { downloads.isComplete(bookmark.libraryItemId) }

    /// Puts the words spoken around a bookmark into its note. Its row
    /// shows how that stands, and why when it cannot be done; VoiceOver
    /// is told the start and the outcome.
    func transcribe(_ bookmark: Bookmark) {
        if case .running = transcriptions[bookmark.id]?.state { return }
        transcriptions[bookmark.id] = (bookmark, .running())
        // Said so as to stand alone: a bookmark that waited for its book
        // is transcribed wherever the listener is by then.
        UIAccessibility.post(notification: .announcement, argument: "Transcribing bookmark")
        let (figures, installing) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        Task { [transcriber] in
            // A task, not `async let`: begun here on the main actor, runs
            // reach the transcriber, which takes them one at a time, in
            // the order they were asked for.
            let heard = Task { try await transcriber.transcribe(itemID: bookmark.libraryItemId, around: bookmark.time, installing: installing) }
            // The figures end when the fetch does, whatever the last one
            // was: from there the row is listening, with no bar.
            for await figure in figures where !figure.isNaN {
                transcriptions[bookmark.id]?.state = .running(model: min(max(figure, 0), 1))
            }
            transcriptions[bookmark.id]?.state = .running()
            let outcome: Result<String, Error>
            do { outcome = .success(try await heard.value) } catch { outcome = .failure(error) }
            // The bookmark as it is now: its note may have been edited
            // meanwhile. One deleted meanwhile is left alone, and unsaid.
            guard let current = bookmarks.bookmarks(for: bookmark.libraryItemId).first(where: { $0.time == bookmark.time }) else { return }
            switch outcome {
            case .success(let text):
                // The app's own note is exactly what it writes somewhere
                // in this bookmark's second, in whichever chapter that
                // was or, made before the chapters were known, in none.
                // One that only ends with the time is the listener's.
                let chapters = downloads.chapters(for: current.libraryItemId).nonEmpty ?? cache.details(for: current.libraryItemId)?.chapters ?? []
                let automatic = ["", Self.automaticNote(at: current.time, in: []), Self.automaticNote(at: current.time, in: chapters),
                                 Self.automaticNote(at: (current.time + 1).nextDown, in: chapters)].contains(current.title)
                await bookmarks.rename(current, to: BookmarkNote.adding(transcript: text, to: current.title, automatic: automatic))
                transcriptions[bookmark.id] = nil
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                UIAccessibility.post(notification: .announcement, argument: "Bookmark transcribed")
            case .failure(let error):
                let why = (error as? TranscriptionFailure)?.message ?? "That passage couldn't be transcribed."
                transcriptions[bookmark.id] = (current, .failed(why))
                UIAccessibility.post(notification: .announcement, argument: why)
            }
        }
    }

    /// Transcribes a bookmark as soon as its book is on this device: now,
    /// or when its download ends, which is asked for unless it is already
    /// on its way (asking again would start it over). Once asked, that
    /// happens whichever screen is showing: the wait is the model's, kept
    /// in memory, and ends only as `settleTranscriptions`,
    /// `failTranscriptions(awaiting:)` or signing out ends it.
    func transcribeWhenDownloaded(_ bookmark: Bookmark) {
        // A run under way is left to finish: made a wait again, it would
        // run a second time when the book next arrived.
        if case .running = transcriptions[bookmark.id]?.state { return }
        guard !canTranscribeNow(bookmark) else { return transcribe(bookmark) }
        guard let item = knownBook(id: bookmark.libraryItemId) else {
            transcriptions[bookmark.id] = (bookmark, .failed("That book is no longer in your library."))
            return
        }
        let underWay = downloads.active.contains { $0.id == item.id }
        transcriptions[bookmark.id] = (bookmark, .awaitingDownload(underWay: underWay))
        if !underWay { download(item) }
    }

    private static let bookNotDownloaded = "The book couldn't be downloaded."

    /// A book's download could not begin: the bookmarks waiting for it
    /// say so.
    func failTranscriptions(awaiting itemID: String) {
        for (id, entry) in transcriptions where entry.bookmark.libraryItemId == itemID {
            if case .awaitingDownload = entry.state { transcriptions[id]?.state = .failed(Self.bookNotDownloaded) }
        }
    }

    /// Keeps what the rows show in step with the bookmarks and with their
    /// books' downloads; called when either changes. Nothing outlives its
    /// bookmark. A wait ends with the passage when the book arrives, with
    /// the reason when its download fails, and without a word when the
    /// download is paused or removed. A failure lasts while its bookmark
    /// has the note it had, and one about the download until the book is
    /// here.
    func settleTranscriptions() {
        // By time in the book: the runs this starts listen one after
        // another, in the order they are started here.
        for (id, entry) in transcriptions.sorted(by: { $0.value.bookmark.time < $1.value.bookmark.time }) {
            guard let now = bookmarks.bookmarks(for: entry.bookmark.libraryItemId).first(where: { $0.time == entry.bookmark.time }) else {
                transcriptions[id] = nil
                continue
            }
            switch entry.state {
            case .running:
                break
            case .failed(let why):
                // By its note: a sync gives a bookmark the server's date.
                // And a book that has arrived since, by a retry, was
                // downloaded after all.
                let arrived = why == Self.bookNotDownloaded && downloads.record(for: now.libraryItemId)?.status == .completed
                if now.title != entry.bookmark.title || arrived { transcriptions[id] = nil }
            case .awaitingDownload(let underWay):
                switch downloads.record(for: now.libraryItemId)?.status {
                case .completed: transcribe(now)
                case .queued, .downloading: if !underWay { transcriptions[id]?.state = .awaitingDownload(underWay: true) }
                case .failed: transcriptions[id] = (now, .failed(Self.bookNotDownloaded))
                case .paused, nil: if underWay { transcriptions[id] = nil }
                }
            }
        }
    }

    /// Plays a book from one of its bookmarks, wherever the bookmark was
    /// listed. False, saying why, when the bookmark has since been deleted
    /// or its book is not one this device has.
    @discardableResult
    func play(bookmark: Bookmark) -> Bool {
        guard bookmarks.bookmarks(for: bookmark.libraryItemId).contains(where: { $0.time == bookmark.time }) else {
            showToast("That bookmark was removed")
            return false
        }
        guard let item = knownBook(id: bookmark.libraryItemId) else {
            showToast("That book is no longer in your library")
            return false
        }
        play(item, at: bookmark.time, cause: .bookmark)
        return true
    }

}
