import AVFoundation
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

final class PassageTranscriberTests: XCTestCase {
    /// Says what it is told to, and records what it was asked.
    final class ScriptedEngine: SpeechEngine, @unchecked Sendable {
        struct Call: Equatable { let file: String; let start: Double; let end: Double; let locale: String }
        private let lock = NSLock()
        private var _calls: [Call] = []
        private var _running = 0
        private var _mostAtOnce = 0
        var reply = "He stopped. It is a truth universally acknowledged. That a single"
        var failure: TranscriptionFailure?
        var calls: [Call] { lock.withLock { _calls } }
        var mostAtOnce: Int { lock.withLock { _mostAtOnce } }

        func transcribe(file: URL, from start: Double, to end: Double, locale: Locale,
                        installing: AsyncStream<Double>.Continuation?) async throws -> String {
            lock.withLock {
                _calls.append(Call(file: file.lastPathComponent, start: start, end: end, locale: locale.identifier))
                _running += 1
                _mostAtOnce = max(_mostAtOnce, _running)
            }
            try? await Task.sleep(for: .milliseconds(30))
            lock.withLock { _running -= 1 }
            if let failure { throw failure }
            return reply
        }
    }

    private let files = [
        PassageTranscriber.Track(url: URL(fileURLWithPath: "/books/one.m4b"), startOffset: 0, duration: 600),
        PassageTranscriber.Track(url: URL(fileURLWithPath: "/books/two.m4b"), startOffset: 600, duration: 300),
    ]

    private func make(_ engine: ScriptedEngine, downloaded: Bool = true, language: String? = "en") -> PassageTranscriber {
        let files = self.files
        return PassageTranscriber(tracks: { _ in downloaded ? files : nil }, language: { _ in language }, engine: engine)
    }

    func test_listensToThirtySecondsBeforeAndTenAfterInTheFileThatHoldsTheMoment() async throws {
        let engine = ScriptedEngine()
        let text = try await make(engine).transcribe(itemID: "b", around: 700)
        XCTAssertEqual(engine.calls, [.init(file: "two.m4b", start: 70, end: 110, locale: "en")], "100 s into the second file")
        XCTAssertEqual(text, "It is a truth universally acknowledged.", "the fragments at the cut ends are left off")
    }

    func test_theWindowStaysInsideOneFile() {
        func window(_ time: Double) -> PassageTranscriber.Window? { PassageTranscriber.window(around: time, in: files) }
        XCTAssertEqual(window(5), .init(url: files[0].url, start: 0, end: 15, fileDuration: 600), "near the start of the book")
        XCTAssertEqual(window(595), .init(url: files[0].url, start: 565, end: 600, fileDuration: 600), "not into the next file")
        XCTAssertEqual(window(605), .init(url: files[1].url, start: 0, end: 15, fileDuration: 300), "not back into the last one")
        XCTAssertEqual(window(5000)?.end, 300, "past the end of the book: the end of the last file")
        XCTAssertEqual(window(-10)?.start, 0)
        XCTAssertNil(PassageTranscriber.window(around: 10, in: []))
        XCTAssertNil(window(.nan))
    }

    func test_aBookThatIsNotDownloadedSaysSoWithoutListening() async {
        let engine = ScriptedEngine()
        do {
            _ = try await make(engine, downloaded: false).transcribe(itemID: "b", around: 10)
            XCTFail("should have thrown")
        } catch {
            XCTAssertEqual(error as? TranscriptionFailure, .notDownloaded)
        }
        XCTAssertTrue(engine.calls.isEmpty)
    }

    func test_silenceAndEngineFailuresComeBackAsTheyAre() async {
        let engine = ScriptedEngine()
        engine.reply = "   "
        do { _ = try await make(engine).transcribe(itemID: "b", around: 100); XCTFail("silence") } catch {
            XCTAssertEqual(error as? TranscriptionFailure, .noSpeech)
        }
        engine.failure = .languageUnsupported
        do { _ = try await make(engine).transcribe(itemID: "b", around: 100); XCTFail("language") } catch {
            XCTAssertEqual(error as? TranscriptionFailure, .languageUnsupported)
        }
    }

    func test_requestsRunOneAtATime() async throws {
        let engine = ScriptedEngine()
        let transcriber = make(engine)
        async let a = transcriber.transcribe(itemID: "b", around: 100)
        async let b = transcriber.transcribe(itemID: "b", around: 200)
        async let c = transcriber.transcribe(itemID: "b", around: 700)
        _ = try await (a, b, c)
        XCTAssertEqual(engine.calls.count, 3)
        XCTAssertEqual(engine.mostAtOnce, 1)
    }

    func test_theBooksLanguageIsUsedWhenTheServerNamesOne() {
        let device = Locale(identifier: "fr_FR")
        XCTAssertEqual(PassageTranscriber.locale(for: "en", device: device).identifier, "en")
        XCTAssertEqual(PassageTranscriber.locale(for: "en-GB", device: device).identifier, "en-GB")
        XCTAssertEqual(PassageTranscriber.locale(for: "English", device: device).language.languageCode?.identifier, "en")
        XCTAssertEqual(PassageTranscriber.locale(for: "german", device: device).language.languageCode?.identifier, "de")
        XCTAssertEqual(PassageTranscriber.locale(for: nil, device: device), device)
        XCTAssertEqual(PassageTranscriber.locale(for: "  ", device: device), device)
        XCTAssertEqual(PassageTranscriber.locale(for: "Klingon-ish words", device: device), device, "nonsense falls back to the device")
    }

    func test_wholeSentencesAreKeptAndAShortPassageIsLeftAlone() {
        let text = "ended there. A whole sentence. Another one! And then it"
        XCTAssertEqual(PassageTranscriber.wholeSentences(text, cutAtStart: true, cutAtEnd: true), "A whole sentence. Another one!")
        XCTAssertEqual(PassageTranscriber.wholeSentences(text, cutAtStart: false, cutAtEnd: true), "ended there. A whole sentence. Another one!")
        XCTAssertEqual(PassageTranscriber.wholeSentences(text, cutAtStart: false, cutAtEnd: false), text)
        XCTAssertEqual(PassageTranscriber.wholeSentences("no punctuation at all here", cutAtStart: true, cutAtEnd: true), "no punctuation at all here")
        XCTAssertEqual(PassageTranscriber.wholeSentences("Yes. and then a very long trailing fragment that is most of it", cutAtStart: false, cutAtEnd: true),
                       "Yes. and then a very long trailing fragment that is most of it", "not cut down to almost nothing")
        XCTAssertEqual(PassageTranscriber.wholeSentences("  ", cutAtStart: true, cutAtEnd: true), "")
    }

    func test_aTranscriptReplacesANoteTheAppWroteAndJoinsOneSomeoneWrote() {
        XCTAssertEqual(BookmarkNote.adding(transcript: " A truth. ", to: "Chapter 2 · 1:47", automatic: true), "“A truth.”")
        XCTAssertEqual(BookmarkNote.adding(transcript: "A truth.", to: "My favourite line", automatic: false), "My favourite line\n“A truth.”")
        XCTAssertEqual(BookmarkNote.adding(transcript: "A truth.", to: "Mine: “Elementary”", automatic: false), "Mine: “Elementary”\n“A truth.”")
        let long = String(repeating: "word ", count: 400)
        let capped = BookmarkNote.adding(transcript: long, to: "", automatic: true)
        XCTAssertLessThanOrEqual(capped.count, BookmarkNote.longestTranscript + 4)
        XCTAssertTrue(capped.hasSuffix("…”"))
    }

    /// A line in curly quotes may be the listener's own: text alone does
    /// not say. It used to be taken for an earlier transcript and replaced.
    func test_aNoteTheListenerWroteInQuotationMarksIsKept() {
        XCTAssertEqual(BookmarkNote.adding(transcript: "A truth.", to: "“my own words”", automatic: false), "“my own words”\n“A truth.”")
    }

    func test_transcribingAgainDoesNotRepeatTheSameWords() {
        let twoLines = BookmarkNote.adding(transcript: "First line.\nSecond line.", to: "Mine", automatic: false)
        XCTAssertEqual(BookmarkNote.adding(transcript: "First line.\nSecond line.", to: twoLines, automatic: false), twoLines,
                       "a transcript with a line break in it was added a second time")
    }

    /// Cutting a stretch out of a real audio file gives a file of that
    /// length the recogniser can open.
    func test_excerptCopiesTheStretchAskedFor() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"), "the demo recording is in the app")
        let excerpt = try SystemSpeechEngine.excerpt(of: url, from: 10, to: 25)
        defer { try? FileManager.default.removeItem(at: excerpt) }
        let file = try AVAudioFile(forReading: excerpt)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 15, accuracy: 0.1)
        XCTAssertThrowsError(try SystemSpeechEngine.excerpt(of: url, from: 100_000, to: 100_010), "past the end of the file")
    }

    /// The real recogniser on a real recording. Skipped where the device
    /// (or simulator) has no speech model to run.
    func test_theSystemTranscribesTheOpeningOfPrideAndPrejudice() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        try XCTSkipUnless(SystemSpeechEngine.isAvailable, "this device cannot transcribe")
        let text: String
        do {
            text = try await SystemSpeechEngine().transcribe(file: url, from: 0, to: 40, locale: Locale(identifier: "en-US"), installing: nil)
        } catch let failure as TranscriptionFailure {
            throw XCTSkip("no speech model here: \(failure)")
        }
        print("TRANSCRIBED: \(text)")
        XCTAssertFalse(text.isEmpty)
    }
}
