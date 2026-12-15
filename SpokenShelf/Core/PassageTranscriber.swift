import AVFoundation
import Foundation
import ShelfCore
import Speech
import ShelfPhoneCore

/// Why a passage could not be turned into text, in the listener's terms.
enum TranscriptionFailure: Error, Equatable {
    /// The book's audio is not on this device.
    case notDownloaded
    /// The system has no speech model for the book's language.
    case languageUnsupported
    /// The model for the language could not be fetched (often: offline).
    case modelUnavailable
    /// Nothing was said in the passage.
    case noSpeech
    /// This device cannot transcribe.
    case unavailable

    var message: String {
        switch self {
        case .notDownloaded: "Download this book to transcribe its bookmarks."
        case .languageUnsupported: "Transcription isn't available in this book's language."
        case .modelUnavailable: "The speech model for this language couldn't be fetched. Try again when you're online."
        case .noSpeech: "No speech was found at this bookmark."
        case .unavailable: "This device can't transcribe audio."
        }
    }
}

/// The speech recogniser, as the transcriber uses it. The system's in the
/// app; a scripted one in tests, so the rules about which audio to read
/// are tested without a speech model.
protocol SpeechEngine: Sendable {
    /// The words spoken in `file` between two times, in seconds.
    /// `installing` is given how far fetching the speech model has got,
    /// and finished when the fetch returns: a stream, so that no figure
    /// can arrive after its end.
    func transcribe(file: URL, from start: Double, to end: Double, locale: Locale,
                    installing: AsyncStream<Double>.Continuation?) async throws -> String
}

/// Turns the audio around a moment in a downloaded book into text, on the
/// device. Ask for a book and a time; which file holds that moment, how
/// much of it to read, which language to listen in, and waiting for a
/// request already running all stay in here.
actor PassageTranscriber {
    /// A file of a downloaded book and where it sits in the book.
    struct Track: Sendable, Equatable {
        let url: URL
        let startOffset: Double
        let duration: Double
    }

    /// People bookmark just after hearing the line: most of the window is
    /// before the bookmark.
    static let before: Double = 30
    static let after: Double = 10

    private let tracks: @Sendable (String) async -> [Track]?
    private let language: @Sendable (String) async -> String?
    private let engine: SpeechEngine
    private var running: Task<String, Error>?

    /// `tracks` gives a book's downloaded files (nil when it is not fully
    /// on the device); `language` the book's language as the server has it.
    init(tracks: @escaping @Sendable (String) async -> [Track]?, language: @escaping @Sendable (String) async -> String?,
         engine: SpeechEngine = SystemSpeechEngine()) {
        self.tracks = tracks
        self.language = language
        self.engine = engine
    }

    /// The passage around `time` in the book, as text. `installing` is
    /// finished when the request ends, even when nothing was fetched.
    func transcribe(itemID: String, around time: Double,
                    installing: AsyncStream<Double>.Continuation? = nil) async throws -> String {
        // One at a time: recognition is heavy, and two at once are slower
        // than one after the other.
        let previous = running
        let work = Task { [tracks, language, engine] () throws -> String in
            defer { installing?.finish() }
            _ = try? await previous?.value
            guard let files = await tracks(itemID), let window = Self.window(around: time, in: files) else {
                throw TranscriptionFailure.notDownloaded
            }
            let locale = Self.locale(for: await language(itemID))
            let raw = try await engine.transcribe(file: window.url, from: window.start, to: window.end, locale: locale, installing: installing)
            let text = Self.wholeSentences(raw, cutAtStart: window.start > 0.5, cutAtEnd: window.end < window.fileDuration - 0.5)
            guard !text.isEmpty else { throw TranscriptionFailure.noSpeech }
            return text
        }
        running = work
        return try await work.value
    }

    // MARK: Rules, pure so they are tested directly

    struct Window: Equatable {
        let url: URL
        /// Seconds into the file.
        let start: Double
        let end: Double
        let fileDuration: Double
    }

    /// The stretch to listen to: from 30 seconds before the moment to 10
    /// after, kept inside the one file that holds the moment (a passage is
    /// never stitched across files).
    static func window(around time: Double, in tracks: [Track]) -> Window? {
        guard !tracks.isEmpty, time.isFinite else { return nil }
        let track = tracks.last { time >= $0.startOffset } ?? tracks[0]
        let local = min(max(time - track.startOffset, 0), track.duration)
        let start = max(local - before, 0)
        let end = min(local + after, track.duration)
        guard end - start >= 1 else { return nil }
        return Window(url: track.url, start: start, end: end, fileDuration: track.duration)
    }

    private static let englishLocale = Locale(identifier: "en")

    /// The book's language when the server names one the system can make
    /// sense of ("en", "en-GB", "English"), else the device's.
    static func locale(for language: String?, device: Locale = .current) -> Locale {
        guard let language = language?.trimmingCharacters(in: .whitespaces), !language.isEmpty else { return device }
        // A language tag: two or three letters, then optional subtags.
        if language.wholeMatch(of: /[A-Za-z]{2,3}([-_][A-Za-z0-9]{2,8})*/) != nil {
            let locale = Locale(identifier: language)
            if let code = locale.language.languageCode, Locale.LanguageCode.isoLanguageCodes.contains(code) { return locale }
        }
        // A name: find the language called that, in English or in itself.
        let wanted = language.lowercased()
        for code in Locale.LanguageCode.isoLanguageCodes {
            let english = englishLocale.localizedString(forLanguageCode: code.identifier)?.lowercased()
            if english == wanted { return Locale(identifier: code.identifier) }
        }
        return device
    }

    /// A window cut out of running speech starts and ends mid-sentence.
    /// Leaves off the fragment at a cut end, when whole sentences remain.
    static func wholeSentences(_ text: String, cutAtStart: Bool, cutAtEnd: Bool) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return "" }
        let enders: Set<Character> = [".", "!", "?", "…"]
        if cutAtEnd, let last = result.lastIndex(where: enders.contains), last != result.index(before: result.endIndex) {
            let kept = result[...last]
            if kept.count > result.count / 3 { result = String(kept) }
        }
        if cutAtStart, let first = result.firstIndex(where: enders.contains) {
            let rest = result[result.index(after: first)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.count > result.count / 3 { result = rest }
        }
        return result
    }
}

/// How a transcript joins a bookmark's note. The note is the bookmark's
/// one text on the server, so the transcript goes into it, quoted, and
/// reaches every device.
enum BookmarkNote {
    /// Notes are kept readable in a list.
    static let longestTranscript = 600

    /// A note the app wrote (a time, or a chapter and a time) is replaced
    /// by the transcript. A note someone wrote is kept whole, with the
    /// transcript after it unless it already ends with it. Nothing is
    /// taken out: text alone cannot tell an earlier transcript from a
    /// quotation the listener typed.
    static func adding(transcript: String, to note: String, automatic: Bool) -> String {
        var passage = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if passage.count > longestTranscript { passage = String(passage.prefix(longestTranscript)).trimmingCharacters(in: .whitespaces) + "…" }
        let quoted = "“\(passage)”"
        let own = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if automatic || own.isEmpty { return quoted }
        return own.hasSuffix(quoted) ? own : "\(own)\n\(quoted)"
    }
}

/// The system's on-device recogniser. Nothing leaves the device; the
/// system fetches a language's model itself the first time it is needed.
struct SystemSpeechEngine: SpeechEngine {
    static let isAvailable = SpeechTranscriber.isAvailable

    func transcribe(file: URL, from start: Double, to end: Double, locale: Locale,
                    installing: AsyncStream<Double>.Continuation?) async throws -> String {
        guard Self.isAvailable else { throw TranscriptionFailure.unavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw TranscriptionFailure.languageUnsupported }
        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .unsupported:
            throw TranscriptionFailure.languageUnsupported
        case .installed:
            break
        default:
            do {
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    let watching = request.progress.observe(\.fractionCompleted) { progress, _ in installing?.yield(progress.fractionCompleted) }
                    defer { watching.invalidate() }
                    try await request.downloadAndInstall()
                }
            } catch {
                throw TranscriptionFailure.modelUnavailable
            }
        }
        installing?.finish()
        let passage = try Self.excerpt(of: file, from: start, to: end)
        defer { try? FileManager.default.removeItem(at: passage) }
        let audio = try AVAudioFile(forReading: passage)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        async let heard: String = {
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
            return text
        }()
        if let last = try await analyzer.analyzeSequence(from: audio) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await heard
    }

    /// Copies a stretch of an audio file into a temporary file of its own:
    /// the recogniser reads a whole file, not a range of one.
    static func excerpt(of file: URL, from start: Double, to end: Double) throws -> URL {
        let source = try AVAudioFile(forReading: file)
        let format = source.processingFormat
        let rate = format.sampleRate
        let first = AVAudioFramePosition(max(start, 0) * rate)
        let total = AVAudioFramePosition(max(min(end * rate, Double(source.length)) - Double(first), 0))
        let chunkFrames: AVAudioFramePosition = 32_768
        guard total > 0, first < source.length,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(min(chunkFrames, total))) else {
            throw TranscriptionFailure.noSpeech
        }
        source.framePosition = first
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("passage-\(UUID().uuidString).caf")
        do {
            let output = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            var remaining = total
            while remaining > 0 {
                let wanted = AVAudioFrameCount(min(chunkFrames, remaining))
                try source.read(into: buffer, frameCount: wanted)
                if buffer.frameLength == 0 { break }
                try output.write(from: buffer)
                remaining -= AVAudioFramePosition(buffer.frameLength)
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

#if DEBUG
/// Stands in for the recogniser in UI tests: every passage is this one
/// sentence, after a moment.
struct ScriptedSpeechEngine: SpeechEngine {
    static let sentence = "It is a truth universally acknowledged."

    func transcribe(file: URL, from start: Double, to end: Double, locale: Locale,
                    installing: AsyncStream<Double>.Continuation?) async throws -> String {
        try? await Task.sleep(for: .milliseconds(400))
        return Self.sentence
    }
}
#endif
