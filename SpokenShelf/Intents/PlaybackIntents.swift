import AppIntents
import Foundation

/// What the playback intents ask of the app. The app registers its
/// handler at launch; in the widget extension there is none, and the
/// system runs `AudioPlaybackIntent`s in the app's process anyway.
@MainActor
protocol PlaybackIntentHandling: AnyObject {
    func intentResume() async throws
    func intentPause() async
    func intentTogglePlayback() async throws
    func intentSkip(forward: Bool) async
    func intentStartSleepTimer(minutes: Int?) async
    func intentChapter(next: Bool) async throws
    func intentAddBookmark(note: String?) async throws
    /// What is loaded, in a sentence, or nil when nothing is.
    func intentNowPlaying() async -> String?
}

@MainActor
enum PlaybackIntentRouter {
    static weak var handler: PlaybackIntentHandling?
}

enum PlaybackIntentError: Error, CustomLocalizedStringResourceConvertible {
    case nothingToResume
    case notDownloaded
    case unavailable
    case nothingLoaded

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .nothingToResume: "There's no book to resume."
        case .notDownloaded: "That book isn't downloaded, and the server can't be reached."
        case .unavailable: "SpokenShelf couldn't start playback."
        case .nothingLoaded: "No book is loaded."
        }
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

struct TogglePlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play or Pause"

    @MainActor
    func perform() async throws -> some IntentResult {
        try await PlaybackIntentRouter.handler?.intentTogglePlayback()
        return .result()
    }
}

struct SkipBackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Skip Back"

    @MainActor
    func perform() async throws -> some IntentResult {
        await PlaybackIntentRouter.handler?.intentSkip(forward: false)
        return .result()
    }
}

struct SkipForwardIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Skip Forward"

    @MainActor
    func perform() async throws -> some IntentResult {
        await PlaybackIntentRouter.handler?.intentSkip(forward: true)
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

/// "Resume and start sleep timer", for bedtime: a Control Center control
/// and the Action button.
struct ResumeWithSleepTimerIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Resume with Sleep Timer"

    @MainActor
    func perform() async throws -> some IntentResult {
        try await PlaybackIntentRouter.handler?.intentResume()
        await PlaybackIntentRouter.handler?.intentStartSleepTimer(minutes: nil)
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
