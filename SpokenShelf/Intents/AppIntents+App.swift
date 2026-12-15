import AppIntents
import AVFoundation
import Foundation
import ShelfCore
import UIKit
import WidgetKit
import ShelfPhoneCore

/// A book from the local cache, so Shortcuts and Siri can find books by
/// title or author offline.
struct BookEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Audiobook")
    static let defaultQuery = BookQuery()

    let id: String
    let title: String
    let author: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(author)")
    }
}

struct BookQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [BookEntity] {
        guard let cache = AppModel.current?.cache else { return [] }
        return identifiers.compactMap { cache.book(id: $0) }.map(BookEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [BookEntity] {
        guard let cache = AppModel.current?.cache else { return [] }
        return cache.searchIndex.search(string, limit: 20).bookIDs.compactMap { cache.book(id: $0) }.map(BookEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [BookEntity] {
        guard let model = AppModel.current else { return [] }
        let sections = model.homeSections()
        return (sections.continueListening + sections.recentlyAdded).prefix(10).map(BookEntity.init)
    }
}

extension BookEntity {
    init(_ item: LibraryItem) {
        self.init(id: item.id, title: item.title, author: item.authorName)
    }
}

struct PlayBookIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Book"
    static let description = IntentDescription("Plays an audiobook from your library.")

    @Parameter(title: "Book")
    var book: BookEntity

    init() {}

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$book)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let model = AppModel.current else { throw PlaybackIntentError.unavailable }
        await model.launchIfNeeded()
        guard let item = model.cache.book(id: book.id) else { throw PlaybackIntentError.unavailable }
        guard model.isPlayable(item) else {
            throw item.isUnavailable ? PlaybackIntentError.unavailable : PlaybackIntentError.notDownloaded
        }
        model.play(item)
        return .result()
    }
}

struct ResumeListeningIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Resume Listening"
    static let description = IntentDescription("Resumes the book you were listening to.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await PlaybackIntentRouter.handler?.intentResume()
        return .result()
    }
}

struct PauseListeningIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Pause"

    @MainActor
    func perform() async throws -> some IntentResult {
        await PlaybackIntentRouter.handler?.intentPause()
        return .result()
    }
}

struct SetSleepTimerIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Set Sleep Timer"

    @Parameter(title: "Minutes", inclusiveRange: (5, 120))
    var minutes: Int?

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        await PlaybackIntentRouter.handler?.intentStartSleepTimer(minutes: minutes)
        return .result()
    }
}

struct NextChapterIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next Chapter"
    static let description = IntentDescription("Goes to the start of the next chapter.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await PlaybackIntentRouter.handler?.intentChapter(next: true)
        return .result()
    }
}

struct PreviousChapterIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous Chapter"
    static let description = IntentDescription("Goes back to the start of this chapter, or of the one before.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await PlaybackIntentRouter.handler?.intentChapter(next: false)
        return .result()
    }
}

struct AddBookmarkIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Add Bookmark"
    static let description = IntentDescription("Bookmarks where you are in the book that is loaded.")

    @Parameter(title: "Note", description: "Left empty, the note is the chapter and the time.")
    var note: String?

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let handler = PlaybackIntentRouter.handler else { throw PlaybackIntentError.unavailable }
        try await handler.intentAddBookmark(note: note)
        return .result()
    }
}

/// Says, and hands to the next step of a shortcut, what is loaded and how
/// much of it is left.
struct NowPlayingIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Get What's Playing"
    static let description = IntentDescription("The book that is loaded, its chapter and the time left.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = await PlaybackIntentRouter.handler?.intentNowPlaying() ?? "Nothing is playing."
        return .result(value: summary, dialog: "\(summary)")
    }
}

// There is no `AppShortcutsProvider`, on purpose. App Shortcuts give Siri
// spoken phrases for the app from the moment it is installed, and they
// cannot be turned on later: a condition in an App Shortcuts builder may
// only test OS availability, so a setting cannot gate them. The owner's
// rule is that the app stays out of Siri until asked, so the app declares
// no phrases. Every action is still in the Shortcuts app, where someone
// who wants to say "resume my book" makes a shortcut of that name.

extension AppModel {
    /// CarPlay connected: resumes the last book when the listener has
    /// asked for that and nothing argues against it. True when it did.
    @discardableResult
    func resumeForCarPlay(otherAudioPlaying: Bool = AVAudioSession.sharedInstance().isOtherAudioPlaying) async -> Bool {
        await launchIfNeeded()
        let item = player.loadedItem
        let play = ResumeOnConnect.shouldPlay(
            enabled: settings.resumeOnCarPlay,
            hasUnfinishedBook: item.map { cache.progress(for: $0.id)?.isFinished != true } ?? false,
            playableNow: item.map(isPlayable) ?? false,
            alreadyPlaying: player.isPlaying,
            otherAudioPlaying: otherAudioPlaying,
            pausedByListenerAt: player.pausedByListenerAt,
            now: Date()
        )
        guard play else { return false }
        // The one way to resume, shared with Shortcuts, the widget and the
        // Home Screen quick action.
        return (try? await intentResume()) != nil
    }
}

extension AppModel: PlaybackIntentHandling {
    func intentResume() async throws {
        await launchIfNeeded()
        // With no book loaded on this device yet, the one Home offers
        // first: the book most recently listened to anywhere.
        let resolved: LibraryItem?
        if let loaded = player.loadedItem {
            resolved = loaded
        } else {
            let candidates = homeSections().continueListening
            resolved = candidates.first(where: isPlayable) ?? candidates.first
        }
        guard let item = resolved else { throw PlaybackIntentError.nothingToResume }
        guard isPlayable(item) else {
            throw item.isUnavailable ? PlaybackIntentError.unavailable : PlaybackIntentError.notDownloaded
        }
        if !player.isPlaying { play(item) }
    }

    func intentPause() async {
        player.pause()
    }

    func intentTogglePlayback() async throws {
        if player.isPlaying { player.pause() } else { try await intentResume() }
    }

    func intentSkip(forward: Bool) async {
        await launchIfNeeded()
        guard !isPlayerLocked, !settings.limitLockScreenControls else { return }
        forward ? player.skipForward() : player.skipBackward()
    }

    func intentStartSleepTimer(minutes: Int?) async {
        sleepTimer.start(minutes: minutes ?? settings.sleepTimerMinutes)
    }

    func intentChapter(next: Bool) async throws {
        await launchIfNeeded()
        guard player.loadedItem != nil else { throw PlaybackIntentError.nothingLoaded }
        guard !isPlayerLocked, !settings.limitLockScreenControls else { return }
        next ? player.nextChapter() : player.previousChapter()
    }

    func intentAddBookmark(note: String?) async throws {
        await launchIfNeeded()
        guard addBookmarkHere(note: note) else { throw PlaybackIntentError.nothingLoaded }
    }

    func intentNowPlaying() async -> String? {
        await launchIfNeeded()
        guard let item = player.loadedItem else { return nil }
        let left = listeningTime.duration(player.bookTimeLeft, itemID: item.id)
        let chapter = player.currentChapter.map { "\($0.title) of " } ?? ""
        let state = player.isPlaying ? "" : " Paused."
        // Said when the time is not book time, as on screen.
        let note = listeningTime.note(for: item.id).map { " \($0)" } ?? ""
        return "\(chapter)\(item.title) by \(item.authorName), \(TimeFormat.spoken(left)) left\(note).\(state)"
    }

    /// Keeps the widget's snapshot current: on load, play/pause, each
    /// position save, queue/lock/settings edits, and library sync. While a
    /// book plays, WidgetKit projects its timeline forward from
    /// `progressPerSecond`/`timeLeftPerSecond` so steady playback requires no
    /// periodic reloads; a change of book, playback state, chapter, speed,
    /// controls, or secondary items reloads at once, and a book moved while
    /// paused is shown within a few seconds.
    func publishWidgetSnapshot(force: Bool = false) {
        if case .signedOut = auth.state { return }
        let container = widgetContainerURL
        if WidgetReloads.lastContainerURL != container {
            WidgetReloads.resetCache()
            WidgetReloads.lastContainerURL = container
        }
        let item = player.loadedItem
        let rawChapterTitle = player.currentChapter?.title
        let chapterTitle = (rawChapterTitle?.isEmpty == false) ? rawChapterTitle : nil
        let canSkip = !isPlayerLocked && !settings.limitLockScreenControls

        let sections = homeSections()
        let candidateUpNext = sections.upNext
        let candidateContinue = sections.continueListening.filter { $0.id != item?.id }

        let secondaryKind: WidgetSnapshot.SecondaryKind?
        let chosenBooks: [LibraryItem]
        let upcomingChapters: [WidgetSnapshot.UpcomingChapter]

        if !candidateUpNext.isEmpty {
            secondaryKind = .upNext
            chosenBooks = Array(candidateUpNext.prefix(WidgetSnapshot.maxSecondaryCount))
            upcomingChapters = []
        } else if !candidateContinue.isEmpty {
            secondaryKind = .continueListening
            chosenBooks = Array(candidateContinue.prefix(WidgetSnapshot.maxSecondaryCount))
            upcomingChapters = []
        } else if item != nil {
            let remainingSlice: ArraySlice<BookChapter>
            if let currentIndex = player.currentChapterIndex {
                remainingSlice = player.chapters.dropFirst(currentIndex + 1)
            } else {
                let now = player.currentTime
                remainingSlice = player.chapters.drop { $0.end <= now }
            }
            let upcoming = remainingSlice.prefix(WidgetSnapshot.maxSecondaryCount).map { chapter in
                WidgetSnapshot.UpcomingChapter(
                    title: chapter.title,
                    duration: listeningTime.duration(max(chapter.duration, 0), itemID: item?.id)
                )
            }
            secondaryKind = upcoming.isEmpty ? nil : .upcomingChapters
            chosenBooks = []
            upcomingChapters = upcoming
        } else {
            secondaryKind = nil
            chosenBooks = []
            upcomingChapters = []
        }

        let fm = FileManager.default
        var secondaryBooks: [WidgetSnapshot.SecondaryBook] = []
        secondaryBooks.reserveCapacity(chosenBooks.count)
        for (index, book) in chosenBooks.enumerated() {
            let mediaProgress = cache.progress(for: book.id)
            let bookProgress: Double
            let remainingBookSeconds: Double
            if mediaProgress?.isFinished == true {
                bookProgress = 1
                remainingBookSeconds = 0
            } else if let mediaProgress, mediaProgress.effectiveProgress > 0 {
                bookProgress = min(max(mediaProgress.effectiveProgress, 0), 1)
                remainingBookSeconds = max(book.duration - mediaProgress.currentTime, 0)
            } else {
                bookProgress = 0
                remainingBookSeconds = max(book.duration, 0)
            }

            var hasCover = false
            if let queueFile = WidgetSnapshot.queueCoverURL(at: index, in: container) {
                let coverURL = LibraryService.coverURL(for: book)
                let fileExists = fm.fileExists(atPath: queueFile.path)
                if let coverURL, WidgetReloads.lastQueueCoverURLs[index] == coverURL, fileExists {
                    hasCover = true
                } else if let coverURL,
                          let data = Self.widgetCoverJPEGData(for: coverURL, maxPixel: 120),
                          (try? data.write(to: queueFile, options: .atomic)) != nil {
                    WidgetReloads.lastQueueCoverURLs[index] = coverURL
                    hasCover = true
                } else {
                    if fileExists {
                        try? fm.removeItem(at: queueFile)
                    }
                    WidgetReloads.lastQueueCoverURLs[index] = nil
                }
            }

            secondaryBooks.append(
                WidgetSnapshot.SecondaryBook(
                    id: book.id,
                    title: book.title,
                    author: book.authorName,
                    progress: bookProgress,
                    timeLeft: listeningTime.duration(remainingBookSeconds, itemID: book.id),
                    hasCover: hasCover
                )
            )
        }
        for index in chosenBooks.count..<WidgetSnapshot.maxSecondaryCount {
            WidgetReloads.lastQueueCoverURLs[index] = nil
        }
        WidgetSnapshot.pruneQueueCovers(keeping: chosenBooks.count, in: container)

        let playRate = Double(player.rate)
        let validRate = playRate.isFinite && playRate > 0 ? playRate : 1
        let progressPerSecond = (player.isPlaying && player.duration > 0) ? validRate / player.duration : 0
        let timeLeftPerSecond = player.isPlaying ? listeningTime.duration(validRate, itemID: item?.id) : 0

        let snapshot = WidgetSnapshot(
            itemID: item?.id,
            title: item?.title ?? "",
            author: item?.authorName ?? "",
            progress: player.progress,
            timeLeft: listeningTime.duration(player.bookTimeLeft, itemID: item?.id),
            isPlaying: player.isPlaying,
            updatedAt: Date(),
            chapterTitle: chapterTitle,
            canSkip: canSkip,
            skipBackSeconds: settings.skipBackInterval,
            skipForwardSeconds: settings.skipForwardInterval,
            secondaryKind: secondaryKind,
            secondaryBooks: secondaryBooks,
            upcomingChapters: upcomingChapters,
            progressPerSecond: progressPerSecond,
            timeLeftPerSecond: timeLeftPerSecond
        )

        let snapshotFileExists = WidgetSnapshot.fileURL(in: container).map { fm.fileExists(atPath: $0.path) } ?? false
        let previous: WidgetSnapshot
        if snapshotFileExists, let cached = WidgetReloads.lastSnapshot {
            previous = cached
        } else if snapshotFileExists {
            previous = WidgetSnapshot.load(from: container)
        } else {
            previous = .empty
        }

        var primaryCoverChanged = false
        let currentCover = item.flatMap(LibraryService.coverURL(for:))
        if let coverFile = WidgetSnapshot.coverURL(in: container) {
            let fileExists = fm.fileExists(atPath: coverFile.path)
            if previous.itemID != item?.id || WidgetReloads.lastCoverURL != currentCover || (currentCover != nil && !fileExists) {
                if let url = currentCover,
                   let data = Self.widgetCoverJPEGData(for: url, maxPixel: 360) {
                    try? data.write(to: coverFile, options: .atomic)
                    WidgetReloads.lastCoverURL = url
                    primaryCoverChanged = true
                } else if previous.itemID != item?.id || currentCover == nil {
                    if fileExists {
                        try? fm.removeItem(at: coverFile)
                        primaryCoverChanged = true
                    }
                    WidgetReloads.lastCoverURL = nil
                }
            }
        }

        let controlChanged = previous.itemID != snapshot.itemID || previous.isPlaying != snapshot.isPlaying
        let changed = snapshot.looksDifferent(from: previous) || primaryCoverChanged
        let since = snapshot.updatedAt.timeIntervalSince(WidgetReloads.last)
        let moved = abs(previous.progress - snapshot.progress) > 0.0005
            || (!snapshot.isPlaying && abs(previous.timeLeft - snapshot.timeLeft) >= 1)
        let projected = snapshot.isPlaying && snapshot.itemID != nil && snapshot.timeLeftPerSecond > 0
        let due = snapshot.isPlaying
            ? (!projected && since > WidgetReloads.interval)
            : (moved && since > WidgetReloads.pausedInterval)

        let shouldWrite = !snapshotFileExists || changed || (!snapshot.isPlaying && moved) || (force && moved)
        if shouldWrite {
            snapshot.save(to: container)
            WidgetReloads.lastSnapshot = snapshot
        } else if WidgetReloads.lastSnapshot == nil {
            WidgetReloads.lastSnapshot = previous
        }

        if force || changed || due {
            WidgetReloads.last = snapshot.updatedAt
            WidgetReloads.trailing?.cancel()
            WidgetReloads.trailing = nil
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.widgetKind)
        } else if !snapshot.isPlaying, moved {
            // Moved again too soon after the last reload (a scrub is
            // many moves): the last of them is shown once they stop.
            WidgetReloads.trailing?.cancel()
            WidgetReloads.trailing = Task { [weak self] in
                try? await Task.sleep(for: .seconds(WidgetReloads.pausedInterval))
                guard !Task.isCancelled else { return }
                self?.publishWidgetSnapshot(force: true)
            }
        }
        if controlChanged {
            ControlCenter.shared.reloadAllControls()
        }
    }

    /// Deletes all widget snapshot JSON and primary/queue cover JPEGs on
    /// sign-out or account removal and reloads widget timelines.
    func clearWidgetSnapshot() {
        WidgetReloads.trailing?.cancel()
        WidgetReloads.trailing = nil
        WidgetReloads.resetCache()
        WidgetSnapshot.removeAllFiles(in: widgetContainerURL)
        WidgetReloads.last = Date()
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.widgetKind)
        ControlCenter.shared.reloadAllControls()
    }

    private static func widgetCoverJPEGData(for url: URL, maxPixel: CGFloat) -> Data? {
        let bucketed = CoverURL.url(base: url, width: maxPixel, scale: 1) ?? url
        let cached = CoverImageCache.shared.cached(bucketed, maxPixel: maxPixel)
            ?? CoverURL.siblings(of: bucketed).lazy.compactMap { CoverImageCache.shared.memoryHit($0) }.first
        guard let image = cached else { return nil }
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longestSide = max(pixelWidth, pixelHeight)
        guard longestSide > 0 else { return nil }
        let resized: UIImage
        if longestSide > maxPixel {
            let ratio = maxPixel / longestSide
            let targetSize = CGSize(
                width: max(1, (pixelWidth * ratio).rounded()),
                height: max(1, (pixelHeight * ratio).rounded())
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            resized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        } else {
            resized = image
        }
        return resized.jpegData(compressionQuality: 0.8)
    }
}

/// When the Home Screen widget's timeline was last reloaded.
@MainActor
enum WidgetReloads {
    static var last = Date.distantPast
    /// Fallback interval while a book plays without projection rates.
    static let interval: TimeInterval = 60
    /// For a book moved while it stands paused.
    static var pausedInterval: TimeInterval = 3
    /// Container URL that `lastSnapshot`, `lastCoverURL`, and `lastQueueCoverURLs` belong to.
    static var lastContainerURL: URL?
    /// Last snapshot known to be on disk in `lastContainerURL`.
    static var lastSnapshot: WidgetSnapshot?
    /// The cover URL last written to `WidgetSnapshot.coverURL`.
    static var lastCoverURL: URL?
    /// The cover URLs last written to `WidgetSnapshot.queueCoverURL(at:)`.
    static var lastQueueCoverURLs: [URL?] = Array(repeating: nil, count: WidgetSnapshot.maxSecondaryCount)
    /// The reload owed for the last of several moves made close together.
    static var trailing: Task<Void, Never>?

    static func resetCache() {
        lastContainerURL = nil
        lastSnapshot = nil
        lastCoverURL = nil
        lastQueueCoverURLs = Array(repeating: nil, count: WidgetSnapshot.maxSecondaryCount)
    }
}
