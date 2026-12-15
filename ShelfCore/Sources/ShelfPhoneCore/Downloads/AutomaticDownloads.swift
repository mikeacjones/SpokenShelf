import Foundation
import Observation
import ShelfCore

/// When the next book of a series is downloaded while listening to
/// the one before it.
public enum NextInSeriesDownload: String, CaseIterable, Identifiable, Sendable {
    case off, atStart, atHalf, atEighty
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .off: "Off"
        case .atStart: "When I Start a Book"
        case .atHalf: "Halfway Through"
        case .atEighty: "80% Through"
        }
    }

    /// How far through the current book playback must be; nil is never.
    public var threshold: Double? {
        switch self {
        case .off: nil
        case .atStart: 0
        case .atHalf: 0.5
        case .atEighty: 0.8
        }
    }

    public func isDue(progress: Double) -> Bool {
        guard let threshold, progress.isFinite else { return false }
        return progress >= threshold
    }
}

/// When a finished book's download is removed automatically.
public enum RemoveFinished: String, CaseIterable, Codable, Sendable {
    case never
    case immediately
    case afterOneDay
    case afterSevenDays

    public static let `default`: RemoveFinished = .afterOneDay

    /// How long after the book was finished its files are kept, or nil to
    /// keep them until the user removes them.
    public var delay: TimeInterval? {
        switch self {
        case .never: return nil
        case .immediately: return 0
        case .afterOneDay: return 24 * 60 * 60
        case .afterSevenDays: return 7 * 24 * 60 * 60
        }
    }
}

/// The downloads nobody asks for one at a time: a book is saved when it
/// starts playing, the next book in its series follows once the listener
/// is far enough in, neither starts when it would leave the device short
/// of space, and a finished book's files are removed after a delay.
///
/// The rules decide; they do not transfer anything. A download they want
/// is handed to `start`, which the app points at its download manager.
/// What counts as short of space is the `DownloadStore`'s to say, so a
/// device with a tighter budget gives its store a different free-space
/// provider.
@Observable
@MainActor
public final class AutomaticDownloads {
    public struct Rules: Equatable, Sendable {
        /// "Download books when I start them."
        public var onPlay: Bool
        public var nextInSeries: NextInSeriesDownload
        public var removeFinished: RemoveFinished

        public init(onPlay: Bool = true, nextInSeries: NextInSeriesDownload = .off, removeFinished: RemoveFinished = .default) {
            self.onPlay = onPlay
            self.nextInSeries = nextInSeries
            self.removeFinished = removeFinished
        }
    }

    @ObservationIgnored public var rules = Rules()
    /// Starts the transfer of a book the rules chose.
    @ObservationIgnored public var start: ((LibraryItem) -> Void)?
    /// Books whose automatic download was skipped for lack of space, so
    /// the book's page can say why and offer to make room.
    public private(set) var blockedByLowStorage: Set<String> = []

    @ObservationIgnored private let store: DownloadStore
    @ObservationIgnored private let cache: LibraryCache
    /// Books whose next-in-series download has been decided, so each is
    /// asked once however many times playback reports in.
    @ObservationIgnored private var nextInSeriesDecided: Set<String> = []

    public init(store: DownloadStore, cache: LibraryCache) {
        self.store = store
        self.cache = cache
    }

    // MARK: Starting downloads

    /// A book began playing from the server rather than from its files.
    public func bookStartedStreaming(_ item: LibraryItem) {
        guard rules.onPlay, store.record(for: item.id) == nil else { return }
        request(item)
    }

    /// Playback of `item` is at `progress` (0 to 1). Cheap enough to call
    /// on every player tick, which is what lets a change to the setting
    /// take effect in the book that is playing.
    public func playbackAdvanced(in item: LibraryItem, progress: Double) {
        guard rules.nextInSeries.isDue(progress: progress), !nextInSeriesDecided.contains(item.id) else { return }
        nextInSeriesDecided.insert(item.id)
        guard let next = cache.nextInSeries(after: item.id), store.record(for: next.id) == nil else { return }
        request(next)
    }

    /// Starts an automatic download of `item` unless it would leave the
    /// device short of space, in which case the book is remembered in
    /// `blockedByLowStorage` instead.
    public func request(_ item: LibraryItem) {
        let size = item.size ?? item.media.size ?? 0
        if size > 0, store.isLowStorage(forBytes: size) {
            blockedByLowStorage.insert(item.id)
            return
        }
        blockedByLowStorage.remove(item.id)
        start?(item)
    }

    /// The listener started this download themselves: that is theirs to
    /// decide, so the book is no longer shown as blocked.
    public func listenerRequested(_ itemID: String) {
        blockedByLowStorage.remove(itemID)
    }

    // MARK: Removing finished books

    /// Removes the downloads of books finished since they were downloaded
    /// once the rules' delay has passed, record and files together. The
    /// app sweeps on launch and on returning to the foreground. Returns
    /// the removed ids.
    @discardableResult
    public func removeFinished(loadedItemID: String?, now: Date = .now) -> [String] {
        guard let delay = rules.removeFinished.delay else { return [] }
        let due = finished(except: loadedItemID, onlyFinishedSinceDownloaded: true)
            .filter { now.timeIntervalSince($0.finished) >= delay }
            .map(\.id)
        for id in due { store.remove(id: id) }
        return due
    }

    /// The listener's own asking, when space is short: every finished
    /// book's download goes now, whatever the delay and whenever it was
    /// downloaded. Returns the removed ids, longest finished first.
    @discardableResult
    public func removeAllFinished(loadedItemID: String?) -> [String] {
        let ids = finished(except: loadedItemID).map(\.id)
        for id in ids { store.remove(id: id) }
        return ids
    }

    /// Bytes `removeAllFinished` would free, for the offer's wording.
    public func reclaimableBytes(loadedItemID: String?) -> Int64 {
        finished(except: loadedItemID).reduce(0) { total, book in
            guard let record = store.record(for: book.id) else { return total }
            return total &+ store.bytesOnDisk(for: record)
        }
    }

    /// Finished books with a download that is not still transferring (the
    /// `DownloadManager`'s until it ends; a later sweep takes it), never
    /// the book loaded in the player, longest finished first.
    ///
    /// - Parameter onlyFinishedSinceDownloaded: a book already finished
    ///   when the listener asked for it (a whole series, to hear again)
    ///   was downloaded to be kept, not cleared away at the next sweep.
    private func finished(except loadedItemID: String?, onlyFinishedSinceDownloaded: Bool = false) -> [(id: String, finished: Date)] {
        cache.progress
            .compactMap { id, p -> (id: String, finished: Date)? in
                guard p.isFinished, id != loadedItemID, let record = store.record(for: id), !record.isActive else { return nil }
                let finished = Date(timeIntervalSince1970: Double(p.finishedAt ?? p.lastUpdate ?? 0) / 1000)
                if onlyFinishedSinceDownloaded, finished <= record.startedAt { return nil }
                return (id, finished)
            }
            .sorted { $0.finished != $1.finished ? $0.finished < $1.finished : $0.id < $1.id }
    }
}
