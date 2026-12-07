import AppIntents
import AVFoundation
import Foundation
import ShelfCore
import UIKit
import WidgetKit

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
        guard let item = player.loadedItem ?? homeSections().continueListening.first(where: isPlayable)
            ?? homeSections().continueListening.first
        else { throw PlaybackIntentError.nothingToResume }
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

    /// Keeps the widget's snapshot current: on load, play/pause and each
    /// position save. While a book plays its timeline reloads at most
    /// once a minute; a change of book or of playing and paused reloads
    /// at once; and a book moved while it stands paused is shown where
    /// it now stands within a few seconds, since nothing else would
    /// come along to correct the widget until it was played again.
    func publishWidgetSnapshot(force: Bool = false) {
        let item = player.loadedItem
        let snapshot = WidgetSnapshot(
            itemID: item?.id, title: item?.title ?? "", author: item?.authorName ?? "",
            progress: player.progress, timeLeft: listeningTime.duration(player.bookTimeLeft, itemID: player.loadedItem?.id), isPlaying: player.isPlaying, updatedAt: Date()
        )
        let previous = WidgetSnapshot.load()
        snapshot.save()
        let currentCover = item.flatMap(LibraryService.coverURL(for:))
        if previous.itemID != item?.id || WidgetReloads.lastCoverURL != currentCover,
           let coverFile = WidgetSnapshot.coverURL {
            if let url = currentCover,
               let image = CoverImageCache.shared.cached(url, maxPixel: 300),
               let data = image.jpegData(compressionQuality: 0.8) {
                try? data.write(to: coverFile, options: .atomic)
                WidgetReloads.lastCoverURL = url
            } else if previous.itemID != item?.id || currentCover == nil {
                try? FileManager.default.removeItem(at: coverFile)
                WidgetReloads.lastCoverURL = nil
            }
        }
        let changed = previous.itemID != snapshot.itemID || previous.isPlaying != snapshot.isPlaying
        // Since the last reload, not since the last snapshot: positions
        // are saved further apart than the old limit of 15 seconds, so
        // measured from the snapshot before, every save was a reload,
        // and each one starts the widget's process to draw it.
        let since = snapshot.updatedAt.timeIntervalSince(WidgetReloads.last)
        let moved = abs(previous.progress - snapshot.progress) > 0.0005
        let due = snapshot.isPlaying ? since > WidgetReloads.interval : (moved && since > WidgetReloads.pausedInterval)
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
        if changed {
            ControlCenter.shared.reloadAllControls()
        }
    }
}

/// When the Home Screen widget's timeline was last reloaded.
@MainActor
enum WidgetReloads {
    static var last = Date.distantPast
    /// While a book plays.
    static let interval: TimeInterval = 60
    /// For a book moved while it stands paused.
    static var pausedInterval: TimeInterval = 3
    /// The cover URL last written to `WidgetSnapshot.coverURL`.
    static var lastCoverURL: URL?
    /// The reload owed for the last of several moves made close together.
    static var trailing: Task<Void, Never>?
}
