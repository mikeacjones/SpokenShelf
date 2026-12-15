import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class PositionHistoryTests: XCTestCase {
    private func makeHistory() throws -> PositionHistory {
        PositionHistory(database: try LibraryDatabase.temporary())
    }

    /// A time stamped as playback stops can be a moment ahead of the clock
    /// reading it, which once showed as "Played in 0 seconds".
    func test_aMomentAgoOrAheadReadsJustNow() {
        let now = Date()
        XCTAssertEqual(TimeFormat.relative(now, now: now), "just now")
        XCTAssertEqual(TimeFormat.relative(now.addingTimeInterval(0.4), now: now), "just now")
        XCTAssertEqual(TimeFormat.relative(now.addingTimeInterval(-120), now: now), "2 minutes ago")
    }

    func test_thresholdAndCauses() throws {
        let history = try makeHistory()
        XCTAssertNil(history.record(itemID: "b", from: 100, to: 130, cause: .scrub), "under a minute")
        XCTAssertNil(history.record(itemID: "b", from: 100, to: 160, cause: .skip), "exactly a minute is not more than one")
        for cause in SeekCause.allCases where cause.isRecordable {
            XCTAssertNotNil(history.record(itemID: "b", from: 0, to: 500, cause: cause), "\(cause)")
        }
        XCTAssertNil(history.record(itemID: "b", from: 0, to: 500, cause: .smartRewind))
        XCTAssertNil(history.record(itemID: "b", from: 0, to: 500, cause: .reload))
    }

    func test_offerAndUndoOfUndo() throws {
        let history = try makeHistory()
        let jump = try XCTUnwrap(history.record(itemID: "b", from: 1000, to: 5000, cause: .lockScreen))
        XCTAssertEqual(history.undoOffer, jump)
        let undo = try XCTUnwrap(history.record(itemID: "b", from: 5000, to: jump.from, cause: .undo))
        XCTAssertEqual(history.undoOffer?.from, 5000, "the undo is itself undoable")
        XCTAssertEqual(history.entries(for: "b").map(\.id), [undo.id, jump.id])
    }

    func test_capAndPerBookAndSurvivesReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("h-\(UUID().uuidString).sqlite")
        var clock = Date(timeIntervalSince1970: 1000)
        let history = PositionHistory(database: try LibraryDatabase(url: url), now: { clock })
        for i in 0..<60 {
            clock = clock.addingTimeInterval(1)
            history.record(itemID: "a", from: 0, to: Double(100 + i), cause: .scrub, offerUndo: false)
        }
        history.record(itemID: "other", from: 0, to: 999, cause: .chapter, offerUndo: false)
        let reopened = PositionHistory(database: try LibraryDatabase(url: url))
        XCTAssertEqual(reopened.entries(for: "a").count, PositionHistory.capPerBook)
        XCTAssertEqual(reopened.entries(for: "a").first?.to, 159, "newest kept")
        XCTAssertEqual(reopened.entries(for: "other").count, 1)
    }
}

final class SmartRewindTests: XCTestCase {
    func test_table() {
        XCTAssertEqual(SmartRewind.amount(pausedFor: 5), 0)
        XCTAssertEqual(SmartRewind.amount(pausedFor: 30), 3)
        XCTAssertEqual(SmartRewind.amount(pausedFor: 5 * 60), 10)
        XCTAssertEqual(SmartRewind.amount(pausedFor: 30 * 60), 20)
        XCTAssertEqual(SmartRewind.amount(pausedFor: 5 * 3600), 30)
    }

    func test_neverBeforeTheChapterStart() {
        let chapters = [BookChapter(id: 0, start: 0, end: 100, title: "1"), BookChapter(id: 1, start: 100, end: 200, title: "2")]
        XCTAssertEqual(SmartRewind.resumePosition(from: 105, pausedFor: 3600 * 2, chapters: chapters), 100)
        XCTAssertEqual(SmartRewind.resumePosition(from: 150, pausedFor: 3600 * 2, chapters: chapters), 120)
        XCTAssertEqual(SmartRewind.resumePosition(from: 2, pausedFor: 120, chapters: []), 0)
    }

    func test_pauseMarkerPersists() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let date = Date(timeIntervalSince1970: 12345)
        PauseMarker(defaults: defaults).set(itemID: "b", at: date)
        XCTAssertEqual(PauseMarker(defaults: defaults).pausedAt(itemID: "b"), date, "survives a relaunch")
        XCTAssertNil(PauseMarker(defaults: defaults).pausedAt(itemID: "other"))
        PauseMarker(defaults: defaults).clear()
        XCTAssertNil(PauseMarker(defaults: defaults).pausedAt(itemID: "b"))
    }
}

final class ProgressJournalTests: XCTestCase {
    func test_appendAndMarkSyncedOnlyThoseSent() throws {
        let journal = ProgressJournal(database: try LibraryDatabase.temporary())
        let a = journal.append(itemID: "b", position: 10, duration: 100, listened: 10, sessionID: nil, sessionOpen: false)
        let b = journal.append(itemID: "b", position: 20, duration: 100, listened: 10, sessionID: nil, sessionOpen: false)
        journal.markSynced([a])
        XCTAssertEqual(journal.unsynced().map(\.seq), [b])
        journal.compact()
        XCTAssertEqual(journal.all().map(\.seq), [b], "synced entries go; unsynced ones stay")
        journal.markSynced([b])
        journal.compact()
        XCTAssertEqual(journal.all().map(\.seq), [b])
    }

    func test_whatTheServerCountedUnansweredIsFoundFromTheFirstEntryOn() {
        func entries(_ listened: [Double]) -> [JournalEntry] {
            listened.enumerated().map {
                JournalEntry(seq: Int64($0.offset + 1), itemID: "b", position: 0, duration: 600, wallTime: 0, listened: $0.element,
                             sessionID: "s", sessionOpen: true, isFinished: false, synced: false)
            }
        }
        func counted(_ listened: [Double], held: Double, acknowledged: Double = 100) -> [Int64] {
            ProgressJournal.alreadyCounted(entries(listened), held: held, acknowledged: acknowledged).map(\.seq)
        }
        XCTAssertEqual(counted([30, 10], held: 100), [], "nothing beyond what was acknowledged")
        XCTAssertEqual(counted([30, 10], held: 140), [1, 2], "all of it")
        XCTAssertEqual(counted([30, 10], held: 139.4), [1, 2], "within a second")
        XCTAssertEqual(counted([30, 10], held: 130), [1], "the first report, with more heard after it")
        XCTAssertEqual(counted([30, 0, 10, 0], held: 130), [1, 2], "a move made before the report went with it")
        XCTAssertEqual(counted([30, 10, 20], held: 140), [1, 2])
        XCTAssertEqual(counted([30, 10], held: 115), [], "matching no report: nothing is taken as counted")
        XCTAssertEqual(counted([30, 10], held: 200), [1, 2], "more than all of it is still all of it")
        XCTAssertEqual(counted([0.4], held: 100), [0 + 1], "under a second is not worth a report")
    }

    func test_stretchesSplitOnGapsAndBooks() {
        func e(_ seq: Int64, _ item: String, _ minute: Int64, listened: Double = 60) -> JournalEntry {
            JournalEntry(seq: seq, itemID: item, position: Double(minute * 60), duration: 9999, wallTime: minute * 60_000,
                         listened: listened, sessionID: nil, sessionOpen: false, isFinished: false, synced: false)
        }
        let stretches = ProgressJournal.stretches(from: [e(1, "x", 0), e(2, "x", 1), e(3, "y", 2), e(4, "x", 30), e(5, "x", 31)])
        XCTAssertEqual(stretches.map { $0.map(\.seq) }, [[1, 2], [3], [4, 5]])
        let payload = ProgressJournal.payload(for: stretches[0], item: nil, deviceID: "d", deviceModel: "iPhone")
        XCTAssertEqual(payload?.timeListening, 120)
        XCTAssertEqual(payload?.currentTime, 60)
        XCTAssertEqual(payload?.playMethod, 3)
        XCTAssertEqual(payload?.id, ProgressJournal.payload(for: stretches[0], item: nil, deviceID: "d", deviceModel: "iPhone")?.id, "stable id for retries")
    }
}

/// Offline listening is uploaded as local sessions and entries are marked
/// synced only on a 2xx for the request that carried them.
@MainActor
final class OfflineListeningUploadTests: XCTestCase {
    private var engine: PlayerEngine!
    private var journal: ProgressJournal!

    override func setUp() async throws {
        journal = ProgressJournal(database: try LibraryDatabase.temporary())
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.journal = journal
        engine.progressStore = PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        journal.append(itemID: "b", position: 60, duration: 600, listened: 60, sessionID: nil, sessionOpen: false, wallTime: 1_000)
        journal.append(itemID: "b", position: 120, duration: 600, listened: 60, sessionID: nil, sessionOpen: false, wallTime: 61_000)
        journal.append(itemID: "b", position: 400, duration: 600, listened: 30, sessionID: nil, sessionOpen: false, wallTime: 3_600_000)
    }

    override func tearDown() async throws { OfflineURLProtocol.reset() }

    func test_serverErrorLeavesEntriesUnsynced() async {
        OfflineURLProtocol.statusCode = 500
        await engine.uploadOfflineListening()
        XCTAssertEqual(journal.unsynced().count, 3)
    }

    func test_droppedConnectionLeavesEntriesUnsynced() async {
        await engine.uploadOfflineListening()
        XCTAssertEqual(journal.unsynced().count, 3)
    }

    func test_successSendsEachStretchWithItsListeningTime() async throws {
        OfflineURLProtocol.handler = { request in
            let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let sessions = body?["sessions"] as? [[String: Any]] ?? []
            let results = sessions.map { ["id": $0["id"]!, "success": true] }
            return (200, try! JSONSerialization.data(withJSONObject: ["results": results]))
        }
        await engine.uploadOfflineListening()
        XCTAssertTrue(journal.unsynced().isEmpty)
        let index = try XCTUnwrap(OfflineURLProtocol.receivedRequests.firstIndex { $0.url?.path == "/api/session/local-all" })
        let withBodies = OfflineURLProtocol.receivedRequests.prefix(index).filter { $0.capturedBody != nil }.count
        let body = OfflineURLProtocol.receivedBodies[withBodies]
        let sessions = try XCTUnwrap((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["sessions"] as? [[String: Any]])
        XCTAssertEqual(sessions.count, 2, "two stretches an hour apart")
        XCTAssertEqual(sessions.map { $0["timeListening"] as? Double }, [120, 30])
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.last?.url?.path, "/api/me/progress/batch/update", "then the final position")
    }

    /// The watch follows the phone to another account while its upload
    /// is on its way: nothing more goes out with the other account's
    /// token, and what is left waits for its own account.
    func test_anUploadStopsWhenTheAccountChangesUnderIt() async {
        nonisolated(unsafe) var token = "root"
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        let engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { token }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        engine.progressStore.save(itemId: "pride", duration: 600, currentTime: 77, isFinished: false, pendingSync: true, updatedAt: 1_000)
        engine.progressStore.save(itemId: "scarlet", duration: 600, currentTime: 88, isFinished: false, pendingSync: true, updatedAt: 2_000)
        nonisolated(unsafe) var patched: [String] = []
        OfflineURLProtocol.handler = { request in
            guard request.httpMethod == "PATCH", let id = request.url?.lastPathComponent else {
                return (200, Data(#"{"id":"u","username":"u","mediaProgress":[]}"#.utf8))
            }
            patched.append(id)
            token = "reader"
            return (200, Data())
        }
        await engine.syncPendingProgress()
        XCTAssertEqual(patched, ["pride"])
    }

    func test_partialSuccessMarksOnlyAcknowledgedStretches() async {
        OfflineURLProtocol.handler = { request in
            let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let sessions = body?["sessions"] as? [[String: Any]] ?? []
            let results = sessions.enumerated().map { ["id": $0.element["id"]!, "success": $0.offset == 0] }
            return (200, try! JSONSerialization.data(withJSONObject: ["results": results]))
        }
        await engine.uploadOfflineListening()
        XCTAssertEqual(journal.unsynced().map(\.position), [400])
    }
}

/// A fake player for the sleep timer.
@MainActor
final class FakeSleepHost: SleepTimerHost {
    var currentTime: Double = 0
    var duration: Double = 10_000
    var isPlaying = true
    var playbackRate: Float = 1
    /// The current chapter's end, for tests that need only one chapter.
    var currentChapterEnd: Double? = 600
    /// Chapter ends in order, for tests that count chapters; the current
    /// one is the first that is past `currentTime`.
    var chapterEnds: [Double]?
    func chapterEnd(after count: Int) -> Double? {
        guard let ends = chapterEnds, !ends.isEmpty else { return currentChapterEnd }
        let index = ends.firstIndex { currentTime < $0 } ?? ends.count - 1
        return ends[min(index + count, ends.count - 1)]
    }
    var volume: Float = 1
    var seeks: [(Double, SeekCause)] = []
    var pauses = 0
    var resumes = 0

    func sleepTimerPause() { isPlaying = false; pauses += 1 }
    func sleepTimerResume() { isPlaying = true; resumes += 1 }
    func setFadeVolume(_ volume: Float) { self.volume = volume }
    func seek(to seconds: Double, cause: SeekCause) { seeks.append((seconds, cause)); currentTime = seconds }
    var chimes = 0
    func playSleepChime() { chimes += 1 }
}

@MainActor
final class FakeShake: ShakeDetecting {
    var onShake: (() -> Void)?
    var running = false
    func start() { running = true }
    func stop() { running = false }
}

@MainActor
final class SleepTimerTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var host: FakeSleepHost!
    private var shake: FakeShake!
    private var timer: SleepTimer!

    override func setUp() async throws {
        host = FakeSleepHost()
        shake = FakeShake()
        timer = SleepTimer(shake: shake, now: { [unowned self] in self.clock })
        timer.host = host
    }

    /// Plays for `seconds`, checked every few seconds as a player does
    /// (the real one ticks twice a second).
    private func advance(_ seconds: TimeInterval) {
        var left = seconds
        repeat {
            let step = min(left, 5)
            clock = clock.addingTimeInterval(step)
            host.currentTime += step
            timer.tick()
            left -= step
        } while left > 0 && host.isPlaying
    }

    func test_stopsAtTheDeadlineEvenAfterSuspension() {
        timer.start(minutes: 5)
        clock = clock.addingTimeInterval(5 * 60 + 30)   // suspended past the deadline
        timer.tick()
        XCTAssertEqual(host.pauses, 1)
        XCTAssertFalse(timer.isActive)
    }

    /// A fade that began before a jump was for the place just left: after
    /// the jump the timer stops where it now stands, not back there.
    func test_aSeekDuringTheFadeForgetsWhereTheFadeBegan() {
        host.chapterEnds = [100, 200, 300]
        host.currentTime = 80
        host.playbackRate = 1
        timer.start(chapters: 1)
        advance(5)                       // 15 s left: fading
        XCTAssertLessThan(host.volume, 1)
        host.currentTime = 290           // jump to near the end of chapter three
        timer.playerDidSeek()
        XCTAssertEqual(host.volume, 1, "the fade is called off by the jump")
        timer.fadeEnabled = false
        advance(5)
        advance(6)
        XCTAssertEqual(host.pauses, 1, "it stops at the end of the chapter it is now in")
        XCTAssertEqual(host.seeks.last?.0 ?? 300, 300, accuracy: 1.5, "at that chapter's end, not back in chapter one")
    }

    func test_fadesOverTheLastThirtySecondsRewindsAndRestoresVolume() {
        host.currentTime = 1000
        timer.start(minutes: 1)
        advance(29)
        XCTAssertEqual(host.volume, 1)
        advance(1)          // 30 s left: fade starts here
        let fadeStart = host.currentTime
        advance(15)
        XCTAssertEqual(host.volume, 0.5, accuracy: 0.05)
        advance(15)
        XCTAssertEqual(host.pauses, 1)
        XCTAssertEqual(host.volume, 1, "next play is at full volume")
        XCTAssertEqual(host.seeks.last?.0, fadeStart, "resumes where the fade began")
    }

    func test_shakeExtendsOnlyInTheWindow() {
        timer.start(minutes: 10)
        XCTAssertFalse(shake.running, "nine minutes from the end a shake counts for nothing, and nothing listens for one")
        shake.onShake?()
        XCTAssertEqual(timer.mode, .duration(deadline: clock.addingTimeInterval(600), minutes: 10), "too early: nothing")
        advance(9 * 60 + 10)
        shake.onShake?()
        XCTAssertEqual(timer.remaining ?? 0, 600, accuracy: 1, "in the last minute: the default is added again")
    }

    /// The accelerometer runs only while a shake would count: the last
    /// minute before the timer stops, and two minutes after.
    func test_theShakeDetectorRunsOnlyWhileAShakeCounts() {
        timer.start(minutes: 30)
        XCTAssertFalse(shake.running)
        advance(28 * 60)
        XCTAssertFalse(shake.running, "two minutes to go")
        advance(65)
        XCTAssertTrue(shake.running, "inside the last minute")
        advance(60)
        XCTAssertFalse(host.isPlaying, "the timer stopped playback")
        XCTAssertTrue(shake.running, "and a shake now resumes")
        clock = clock.addingTimeInterval(SleepTimer.shakeWindowAfterStop + 5)
        timer.tick()
        XCTAssertFalse(shake.running, "the two minutes are over")

        // A timer short enough to begin inside the window listens at once.
        timer.start(minutes: 1)
        XCTAssertTrue(shake.running)
        timer.cancel()
        XCTAssertFalse(shake.running)

        // Turned off in Settings: never.
        timer.shakeEnabled = false
        timer.start(minutes: 1)
        XCTAssertFalse(shake.running)

        // Turned on after the timer has stopped playback, with nothing
        // ticking any more: a shake counts, and is listened for.
        advance(61)
        XCTAssertFalse(host.isPlaying)
        timer.shakeEnabled = true
        XCTAssertTrue(shake.running)
        timer.shakeEnabled = false
        XCTAssertFalse(shake.running)
    }

    func test_shakeAfterStopResumesWithinTwoMinutes() {
        timer.start(minutes: 1)
        advance(61)
        XCTAssertEqual(host.pauses, 1)
        clock = clock.addingTimeInterval(60)
        shake.onShake?()
        XCTAssertEqual(host.resumes, 1)
        XCTAssertTrue(timer.isActive)
    }

    func test_shakeLongAfterStopDoesNothing() {
        timer.start(minutes: 1)
        advance(61)
        clock = clock.addingTimeInterval(200)
        shake.onShake?()
        XCTAssertEqual(host.resumes, 0)
    }

    func test_endOfChapterStopsAtTheBoundaryIncludingAFileBoundary() {
        host.currentTime = 590
        host.currentChapterEnd = 600
        timer.startEndOfChapter()
        XCTAssertTrue(timer.shouldStop(atBookTime: 600))
        XCTAssertFalse(timer.shouldStop(atBookTime: 300))
        advance(10)
        XCTAssertEqual(host.pauses, 1)
    }

    func test_afterThreeChaptersStopsAtTheEndOfTheThird() {
        host.chapterEnds = [600, 1200, 1800, 2400]
        host.currentTime = 500
        timer.fadeEnabled = false
        timer.start(chapters: 3)
        XCTAssertEqual(timer.chaptersLeft, 3)
        XCTAssertEqual(timer.remaining ?? 0, 1300, accuracy: 0.01, "to the end of the third chapter from here")
        advance(101)
        XCTAssertEqual(timer.chaptersLeft, 2, "one chapter listened through")
        advance(600)
        XCTAssertEqual(timer.chaptersLeft, 1)
        XCTAssertEqual(host.pauses, 0)
        advance(600)
        XCTAssertEqual(host.pauses, 1, "stops at the end of the third")
        XCTAssertEqual(timer.mode, .off)
        XCTAssertEqual(host.currentTime, 1800, accuracy: 1.5)
    }

    func test_aSeekAcrossAChapterIsNotCountedOff() {
        host.chapterEnds = [600, 1200, 1800, 2400]
        host.currentTime = 100
        timer.start(chapters: 2)
        advance(5)
        // The player tells the timer about every seek.
        host.currentTime = 1300
        timer.playerDidSeek()
        advance(5)
        XCTAssertEqual(timer.chaptersLeft, 2, "jumping into chapter three counts nothing off")
        XCTAssertEqual(timer.remaining ?? 0, 2400 - 1305, accuracy: 0.5, "two chapter ends from where it is now")
    }

    /// A position report from before a jump can arrive after it. It must
    /// not make the jump look like playing through a chapter's end.
    func test_aLatePositionFromBeforeAJumpCountsNothingOff() {
        host.chapterEnds = [600, 1200, 1800, 2400]
        host.currentTime = 100
        timer.start(chapters: 1)
        advance(5)
        timer.playerDidSeek()
        host.currentTime = 105          // the late report
        timer.tick()
        host.currentTime = 700          // where the jump went
        timer.tick()
        advance(5)
        XCTAssertEqual(host.pauses, 0, "a jump into the next chapter does not end the timer")
        XCTAssertEqual(timer.chaptersLeft, 1)
        XCTAssertEqual(timer.remaining ?? 0, 1200 - 705, accuracy: 0.5)
    }

    func test_askingForMoreChaptersThanAreLeftIsShownAsWhatIsLeft() {
        host.chapterEnds = [600, 1200]
        host.currentTime = 700
        timer.start(chapters: 5)
        XCTAssertEqual(timer.chaptersLeft, 1, "the last chapter: its end is all there is")
        host.currentTime = 100
        timer.start(chapters: 5)
        XCTAssertEqual(timer.chaptersLeft, 2)
    }

    func test_theLastChapterEndSlippingPastATickStillStops() {
        host.chapterEnds = [600, 1200]
        host.currentTime = 599
        host.playbackRate = 3
        timer.fadeEnabled = false
        timer.startEndOfChapter()
        // One coarse step carries playback over the boundary without a
        // tick landing in the last 0.05 seconds.
        host.currentTime = 603
        timer.tick()
        XCTAssertEqual(host.pauses, 1)
        XCTAssertEqual(host.seeks.last?.0, 600, "goes back to the boundary it overran")
        XCTAssertEqual(timer.mode, .off)
    }

    func test_chapterCountIsKeptToOneThroughNine() {
        host.chapterEnds = (1...12).map { Double($0) * 600 }
        timer.start(chapters: 0)
        XCTAssertEqual(timer.chaptersLeft, 1)
        timer.start(chapters: 50)
        XCTAssertEqual(timer.chaptersLeft, 9)
        host.chapterEnds = [600, 1200]
        timer.start(chapters: 50)
        XCTAssertEqual(timer.chaptersLeft, 2, "no more than the book has left")
        XCTAssertEqual(timer.remaining ?? 0, 1200, accuracy: 0.01, "more chapters than the book has means the end of the last")
    }

    func test_chimePlaysOnceWhenTheTimerStopsAndOnlyWhenAskedFor() {
        timer.start(minutes: 1)
        advance(61)
        XCTAssertEqual(host.chimes, 0, "off by default")
        host.isPlaying = true
        timer.chimeEnabled = true
        timer.start(minutes: 1)
        advance(61)
        advance(1)
        XCTAssertEqual(host.chimes, 1)
    }

    func test_rewindAfterSleepGoesFurtherBackAndIsRecordedAsAJump() {
        host.currentTime = 1000
        timer.rewindAfterSleep = 300
        timer.start(minutes: 1)
        advance(30)
        let fadeStart = host.currentTime
        advance(31)
        XCTAssertEqual(host.pauses, 1)
        XCTAssertEqual(host.seeks.last?.0 ?? 0, fadeStart - 300, accuracy: 0.01, "five minutes before the fade began")
        XCTAssertEqual(host.seeks.last?.1, .sleepTimer, "recorded, so Position History can take it back")
    }

    func test_resumingSoonAfterSleepUndoesTheLongRewind() {
        host.currentTime = 1000
        timer.rewindAfterSleep = 300
        timer.start(minutes: 1)
        advance(30)
        let fadeStart = host.currentTime
        advance(31)
        // Awake: play is pressed a minute later.
        clock = clock.addingTimeInterval(60)
        XCTAssertTrue(timer.playerWillResume(), "the timer has placed the position")
        XCTAssertEqual(host.currentTime, fadeStart, accuracy: 0.01, "back where it stopped")
        XCTAssertFalse(timer.playerWillResume(), "only once")
    }

    func test_resumingLongAfterSleepKeepsTheRewind() {
        host.currentTime = 1000
        timer.rewindAfterSleep = 300
        timer.start(minutes: 1)
        advance(30)
        let fadeStart = host.currentTime
        advance(31)
        clock = clock.addingTimeInterval(3 * 3600)
        XCTAssertTrue(timer.playerWillResume(), "still the timer's position: no second rewind on top")
        XCTAssertEqual(host.currentTime, fadeStart - 300, accuracy: 0.01)
    }

    func test_shakeAfterSleepUndoesTheLongRewindAndResumes() {
        host.currentTime = 1000
        timer.rewindAfterSleep = 120
        timer.start(minutes: 1)
        advance(30)
        let fadeStart = host.currentTime
        advance(31)
        clock = clock.addingTimeInterval(30)
        shake.onShake?()
        XCTAssertEqual(host.resumes, 1)
        XCTAssertEqual(host.currentTime, fadeStart, accuracy: 0.01)
        XCTAssertFalse(timer.playerWillResume(), "nothing left to place")
    }

    func test_aSeekAfterSleepIsNotUndoneByResuming() {
        host.currentTime = 1000
        timer.rewindAfterSleep = 300
        timer.start(minutes: 1)
        advance(61)
        // The listener picks a place themselves; the player reports it.
        host.currentTime = 50
        timer.playerDidSeek()
        clock = clock.addingTimeInterval(20)
        XCTAssertFalse(timer.playerWillResume())
        XCTAssertEqual(host.currentTime, 50)
    }

    func test_remainingAccountsForSpeed() {
        host.currentTime = 0
        host.currentChapterEnd = 600
        host.playbackRate = 2
        timer.startEndOfChapter()
        XCTAssertEqual(timer.remaining ?? 0, 300, accuracy: 0.01)
    }

    func test_automaticStartOnlyInsideTheWindow() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let scheduled = SleepTimer(shake: shake, now: { [unowned self] in self.clock }, calendar: calendar)
        scheduled.host = host
        scheduled.autoStart = .init(enabled: true, startMinute: 22 * 60, endMinute: 6 * 60, minutes: 20)

        clock = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 23))!
        XCTAssertFalse(scheduled.playerWillResume())
        XCTAssertTrue(scheduled.isActive)
        if case .duration(_, let minutes) = scheduled.mode {
            XCTAssertEqual(minutes, 20)
        } else {
            XCTFail("expected duration mode")
        }

        // An existing timer is not overwritten when resuming inside the window.
        scheduled.start(minutes: 45)
        _ = scheduled.playerWillResume()
        if case .duration(_, let minutes) = scheduled.mode {
            XCTAssertEqual(minutes, 45)
        } else {
            XCTFail("expected existing timer to remain")
        }

        // After firing with rewindAfterSleep, resuming inside the window both
        // places the position (avoiding a second smart rewind) and re-arms.
        host.currentTime = 1000
        scheduled.rewindAfterSleep = 300
        scheduled.start(minutes: 1)
        clock = clock.addingTimeInterval(61)
        scheduled.tick()
        XCTAssertFalse(scheduled.isActive)
        clock = clock.addingTimeInterval(30)
        XCTAssertTrue(scheduled.playerWillResume(), "sleep timer still reports it placed the resume position")
        XCTAssertTrue(scheduled.isActive, "and re-arms inside the nightly window")
        scheduled.cancel()

        clock = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 12))!
        _ = scheduled.playerWillResume()
        XCTAssertFalse(scheduled.isActive)
        XCTAssertTrue(SleepTimer.isInWindow(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 3))!, start: 1320, end: 360, calendar: calendar))
    }

    func test_endedPlaybackRecentlyBlocksUpNext() {
        timer.start(minutes: 1)
        advance(61)
        XCTAssertTrue(timer.endedPlaybackRecently())
    }

    func test_chapterTimerReconcilesWhenBookChaptersChangeOrDisappear() {
        host.chapterEnds = [600, 1200, 1800, 2400]
        host.currentTime = 100
        timer.start(chapters: 4)
        XCTAssertEqual(timer.chaptersLeft, 4)

        // Switching to a book with fewer remaining chapters clamps the count.
        host.chapterEnds = [600, 1200]
        host.currentTime = 0
        timer.playerDidLoadBook()
        XCTAssertEqual(timer.chaptersLeft, 2)

        // Switching to a chapterless book clears the chapter timer cleanly.
        host.chapterEnds = nil
        host.currentChapterEnd = nil
        timer.playerDidLoadBook()
        XCTAssertEqual(timer.mode, .off)
        XCTAssertFalse(timer.isActive)

        // Starting a chapter timer on a chapterless book does not leave it armed.
        timer.startEndOfChapter()
        XCTAssertEqual(timer.mode, .off)
    }

    func test_withoutAShakeDetectorSupportsShakeIsFalseAndShakesDoNothing() {
        XCTAssertTrue(timer.supportsShake)

        let padTimer = SleepTimer(shake: nil, now: { [unowned self] in self.clock })
        padTimer.host = host
        padTimer.shakeEnabled = true
        var extended = 0
        padTimer.onExtended = { extended += 1 }
        XCTAssertFalse(padTimer.supportsShake)

        padTimer.start(minutes: 1)
        clock = clock.addingTimeInterval(30)
        padTimer.tick()
        padTimer.handleShake()
        XCTAssertEqual(padTimer.remaining ?? 0, 30, accuracy: 0.01)
        XCTAssertEqual(extended, 0)
    }
}

final class ScrubberRangeTests: XCTestCase {
    let chapter = BookChapter(id: 1, start: 600, end: 1200, title: "Two")

    func test_chapterScopeNeverLeavesTheChapter() {
        let range = ScrubberRange.make(scope: .chapter, chapter: chapter, duration: 5000)
        XCTAssertEqual(range.time(at: -1), 600)
        XCTAssertEqual(range.time(at: 2), 1199.5)
        XCTAssertEqual(range.time(at: 0.5), 900)
        XCTAssertEqual(range.clamp(5000), 1199.5)
        XCTAssertEqual(range.clamp(0), 600)
    }

    func test_wholeBookWhenSetOrWithoutChapters() {
        XCTAssertEqual(ScrubberRange.make(scope: .book, chapter: chapter, duration: 5000), ScrubberRange(start: 0, end: 5000))
        XCTAssertEqual(ScrubberRange.make(scope: .chapter, chapter: nil, duration: 5000), ScrubberRange(start: 0, end: 5000))
    }

    /// The mini player's line and the player's bar both draw this fraction,
    /// so they agree in either scope.
    func test_fractionFollowsTheScope() {
        let inChapter = ScrubberRange.make(scope: .chapter, chapter: chapter, duration: 5000)
        XCTAssertEqual(inChapter.fraction(of: 900), 0.5)
        XCTAssertTrue(inChapter.isPartOfBook(duration: 5000))
        let inBook = ScrubberRange.make(scope: .book, chapter: chapter, duration: 5000)
        XCTAssertEqual(inBook.fraction(of: 900), 0.18)
        XCTAssertFalse(inBook.isPartOfBook(duration: 5000))
        XCTAssertEqual(ScrubberRange.make(scope: .chapter, chapter: nil, duration: 0).fraction(of: 10), 0)
    }
}

@MainActor
final class UpNextQueueTests: XCTestCase {
    func test_orderPersistsAcrossRelaunch() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID().uuidString).sqlite")
        let queue = UpNextQueue(database: try LibraryDatabase(url: url))
        queue.append("a"); queue.append("b"); queue.append("c"); queue.append("a")
        queue.playNext("c")
        queue.move(from: [2], to: 0)
        queue.remove("a")
        let reopened = UpNextQueue(database: try LibraryDatabase(url: url))
        XCTAssertEqual(reopened.itemIDs, ["b", "c"])
        XCTAssertEqual(reopened.popFirst(), "b")
        XCTAssertEqual(UpNextQueue(database: try LibraryDatabase(url: url)).itemIDs, ["c"])
    }
}

@MainActor
final class BookmarkStoreTests: XCTestCase {
    override func tearDown() async throws { OfflineURLProtocol.reset() }

    /// A store whose outbox reaches the stubbed server only while `online`
    /// is true, as the app's does only while signed in and connected.
    private var online = false

    private func makeStore(online: Bool) throws -> (BookmarkStore, Outbox) {
        self.online = online
        let database = try LibraryDatabase.temporary()
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        let outbox = Outbox(queue: PendingOperations(database: database), transport: { [unowned self] in
            self.online ? LibraryServiceTransport(service: LibraryService(client: client)) : nil
        })
        return (BookmarkStore(database: database, outbox: outbox), outbox)
    }

    func test_offlineChangesQueueAndFlushInOrder() async throws {
        let (store, outbox) = try makeStore(online: false)
        let first = await store.add(itemID: "b", time: 61.7, title: "One")
        await store.add(itemID: "b", time: 61.2, title: "Same second")
        await store.delete(first)
        XCTAssertTrue(store.bookmarks(for: "b").isEmpty)
        XCTAssertEqual(outbox.waiting, [
            .createBookmark(itemID: "b", time: 61, title: "One"),
            .updateBookmark(itemID: "b", time: 61, title: "Same second"),
            .deleteBookmark(itemID: "b", time: 61),
        ])

        OfflineURLProtocol.statusCode = 200
        OfflineURLProtocol.responseBody = Data("{}".utf8)
        online = true
        await outbox.flush()
        XCTAssertEqual(outbox.waitingCount, 0)
        // Only this test's requests: the stub is shared, and a request left
        // in flight by an earlier test class can land here late.
        let requests = OfflineURLProtocol.receivedRequests.filter { $0.url?.path.contains("/bookmark") == true }
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "PATCH", "DELETE"])
        XCTAssertEqual(requests.last?.url?.path, "/api/me/item/b/bookmark/61")
    }

    func test_secondBookmarkAtTheSameSecondEditsTheFirst() async throws {
        let (store, _) = try makeStore(online: false)
        await store.add(itemID: "b", time: 10.1, title: "First")
        await store.add(itemID: "b", time: 10.9, title: "Second")
        XCTAssertEqual(store.bookmarks(for: "b").map(\.title), ["Second"])
    }

    func test_serverReplaceKeepsQueuedLocalChanges() async throws {
        let (store, _) = try makeStore(online: false)
        await store.add(itemID: "b", time: 5, title: "Local")
        store.replace(with: [Bookmark(libraryItemId: "b", title: "Web", time: 99, createdAt: 1)])
        XCTAssertEqual(store.bookmarks(for: "b").map(\.title), ["Local", "Web"])
    }
}

/// Listening is sent from an account's stores alone: no player.
@MainActor
final class ListeningUploadTests: XCTestCase {
    private var journal: ProgressJournal!
    private var progress: PlaybackProgressStore!

    override func setUp() async throws {
        journal = ProgressJournal(database: try LibraryDatabase.temporary())
        progress = PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    override func tearDown() async throws { OfflineURLProtocol.reset() }

    private func upload() -> ListeningUpload {
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        return ListeningUpload(service: LibraryService(client: client), progress: progress, journal: journal, deviceID: "d", deviceModel: "iPhone")
    }

    func test_withNothingSavedThereIsNothingToSendAndTheServerIsNotAsked() async {
        nonisolated(unsafe) var requests = 0
        OfflineURLProtocol.handler = { _ in requests += 1; return (200, Data("{}".utf8)) }
        XCTAssertFalse(upload().hasAnything)
        await upload().send()
        XCTAssertEqual(requests, 0)
    }

    func test_listeningSavedOfflineIsSentAsALocalSessionAndMarkedSentWhenAcknowledged() async throws {
        journal.append(itemID: "b", position: 60, duration: 600, listened: 60, sessionID: nil, sessionOpen: false, wallTime: 1_000)
        journal.append(itemID: "b", position: 120, duration: 600, listened: 60, sessionID: nil, sessionOpen: false, wallTime: 61_000)
        XCTAssertTrue(upload().hasAnything)
        nonisolated(unsafe) var paths: [String] = []
        OfflineURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            paths.append("\(request.httpMethod ?? "") \(path)")
            if path == "/api/session/local-all" {
                let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                let ids = (body?["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                let results = ids.map { ["id": $0, "success": true] as [String: Any] }
                return (200, (try? JSONSerialization.data(withJSONObject: ["results": results])) ?? Data())
            }
            if path == "/api/me/progress" || path == "/api/me" { return (200, Data(#"{"id":"u","username":"u","mediaProgress":[]}"#.utf8)) }
            return (200, Data("{}".utf8))
        }
        await upload().send()
        XCTAssertTrue(paths.contains("POST /api/session/local-all"), "\(paths)")
        XCTAssertTrue(journal.unsynced().isEmpty, "acknowledged, so not sent again")
        XCTAssertFalse(upload().hasAnything)
    }

    func test_listeningTheServerDidNotTakeIsStillWaiting() async {
        journal.append(itemID: "b", position: 60, duration: 600, listened: 60, sessionID: nil, sessionOpen: false, wallTime: 1_000)
        OfflineURLProtocol.statusCode = 500
        await upload().send()
        XCTAssertTrue(upload().hasAnything)
    }

    /// The account comes on screen while a request is on its way: what
    /// this upload read at the start is no longer the truth, and it
    /// sends and saves nothing more.
    func test_anUploadToldToStopSendsNoPositionItReadBefore() async {
        journal.append(itemID: "b", position: 77, duration: 600, listened: 60, sessionID: nil, sessionOpen: false, wallTime: 1_000)
        progress.save(itemId: "b", duration: 600, currentTime: 77, isFinished: false, pendingSync: true)
        nonisolated(unsafe) var paths: [String] = []
        nonisolated(unsafe) var stop = false
        OfflineURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            paths.append("\(request.httpMethod ?? "") \(path)")
            if path == "/api/session/local-all" {
                // While this is on its way the listener switches to the account.
                stop = true
                return (200, Data(#"{"results":[]}"#.utf8))
            }
            return (200, Data(#"{"id":"u","username":"u","mediaProgress":[]}"#.utf8))
        }
        var upload = upload()
        upload.mayContinue = { !stop }
        await upload.send()
        XCTAssertFalse(paths.contains { $0.hasPrefix("PATCH") }, "\(paths)")
        XCTAssertFalse(paths.contains("PATCH /api/me/progress/batch/update") || paths.contains("POST /api/me/progress/batch/update"), "\(paths)")
        XCTAssertEqual(progress.pendingRecords.map(\.itemId), ["b"], "and marks nothing as sent")
    }

    /// A book gone from the server, or out of the listener's reach: its
    /// place is refused, and the other books' places still go up. The
    /// refused one is kept here and not offered again.
    func test_aPlaceTheServerRefusesIsSetAsideAndTheOthersGoUp() async {
        for (n, id) in ["a", "gone", "c"].enumerated() {
            progress.save(itemId: id, duration: 600, currentTime: 77, isFinished: false, pendingSync: true, updatedAt: 1_000 + Int64(n))
        }
        nonisolated(unsafe) var patched: [String] = []
        OfflineURLProtocol.handler = { request in
            guard request.httpMethod == "PATCH", let id = request.url?.lastPathComponent else {
                return (200, Data(#"{"id":"u","username":"u","mediaProgress":[]}"#.utf8))
            }
            patched.append(id)
            return id == "gone" ? (404, Data()) : (200, Data())
        }
        await upload().send()
        await upload().send()
        XCTAssertEqual(patched, ["a", "gone", "c"])
        XCTAssertEqual(progress.record(for: "gone")?.currentTime, 77)
    }

    /// The server looks a session up by its id alone, and every
    /// account's journal counts from one.
    func test_twoAccountsFirstSessionsOfTheSameBookHaveDifferentIDs() throws {
        let other = ProgressJournal(database: try LibraryDatabase.temporary())
        journal.append(itemID: "b", position: 60, duration: 600, listened: 60, sessionID: nil, sessionOpen: false, wallTime: 1_000_000)
        other.append(itemID: "b", position: 10, duration: 600, listened: 10, sessionID: nil, sessionOpen: false, wallTime: 2_000_000)
        let mine = try XCTUnwrap(ProgressJournal.payload(for: journal.unsynced(), item: nil, deviceID: "device-1", deviceModel: "iPhone"))
        let theirs = try XCTUnwrap(ProgressJournal.payload(for: other.unsynced(), item: nil, deviceID: "device-1", deviceModel: "iPhone"))
        XCTAssertNotEqual(mine.id, theirs.id)
        let again = try XCTUnwrap(ProgressJournal.payload(for: journal.unsynced(), item: nil, deviceID: "device-1", deviceModel: "iPhone"))
        XCTAssertEqual(mine.id, again.id, "and a retry is still the same session")
    }

    /// An upload made while another account was on screen was called
    /// off when the listener came back, but its request arrived all the
    /// same, after the player had moved on and said so: the server
    /// stands at the old place with the newer stamp.
    func test_thisDevicesOwnWordArrivingLateIsNotTakenForAnotherDevices() async {
        let now = PlaybackProgressStore.nowMillis()
        progress.save(itemId: "b", duration: 600, currentTime: 120, isFinished: false, pendingSync: true, updatedAt: now - 30_000)
        progress.noteSent(itemId: "b", place: 120, now: now - 20_000)
        // The listener is back and plays on.
        progress.save(itemId: "b", duration: 600, currentTime: 300, isFinished: false, pendingSync: true, updatedAt: now - 5_000)
        serve(progress: (position: 120, at: now - 1_000))
        await upload().send()
        let patches = OfflineURLProtocol.receivedRequests.filter { $0.httpMethod == "PATCH" && $0.url?.path == "/api/me/progress/b" }
        XCTAssertEqual(patches.count, 1, "this device's place is sent over its own late word")
        XCTAssertEqual(progress.record(for: "b")?.currentTime, 300)
        XCTAssertEqual(progress.record(for: "b")?.pendingSync, false)
    }

    /// The request was given up on after its time-out, so nothing was
    /// being sent when the listener came back, and still it arrived.
    func test_aPlaceWhoseRequestGotNoAnswerIsKnownWhenItArrivesAfterAll() async {
        let now = PlaybackProgressStore.nowMillis()
        progress.save(itemId: "b", duration: 600, currentTime: 120, isFinished: false, pendingSync: true, updatedAt: now - 30_000)
        OfflineURLProtocol.handler = { request in
            request.httpMethod == "PATCH" ? (0, Data()) : (200, Data(#"{"id":"u","username":"u","mediaProgress":[]}"#.utf8))
        }
        await upload().send()
        XCTAssertEqual(progress.record(for: "b")?.pendingSync, true, "no answer: still owed")

        // The listener plays on and that place is sent and answered;
        // then the first request lands at the server.
        progress.save(itemId: "b", duration: 600, currentTime: 300, isFinished: false, pendingSync: false, updatedAt: now + 5_000)
        let late = MediaProgress(id: "p", libraryItemId: "b", episodeId: nil, duration: 600, progress: 0.2, currentTime: 120, isFinished: false,
                                 hideFromContinueListening: nil, lastUpdate: now + 25_000, startedAt: nil, finishedAt: nil)
        XCTAssertTrue(progress.isLateWord(late))
        progress.standOverLateWords([late])
        XCTAssertEqual(progress.record(for: "b")?.currentTime, 300)
        XCTAssertEqual(progress.record(for: "b")?.pendingSync, true, "this device's place is sent again over it")
    }

    private func onServer(_ position: Double, at stamp: Int64, finished: Bool = false) -> MediaProgress {
        MediaProgress(id: "p", libraryItemId: "b", episodeId: nil, duration: 600, progress: position / 600, currentTime: position, isFinished: finished,
                      hideFromContinueListening: nil, lastUpdate: stamp, startedAt: nil, finishedAt: finished ? stamp : nil)
    }

    /// In ordinary use: this device sent 77 and 150; another device
    /// moved the book to 300 and this one followed; then the other
    /// device moved it back to 77. That is news, not an echo: the place
    /// this device stands at is the other device's, not its own.
    func test_aBookFollowedToAnotherDevicesPlaceTakesItsNextMoveToo() {
        let now = PlaybackProgressStore.nowMillis()
        progress.save(itemId: "b", duration: 600, currentTime: 77, isFinished: false, pendingSync: false, updatedAt: now - 60_000)
        progress.noteSent(itemId: "b", place: 77, now: now - 60_000)
        progress.save(itemId: "b", duration: 600, currentTime: 150, isFinished: false, pendingSync: false, updatedAt: now - 50_000)
        progress.noteSent(itemId: "b", place: 150, now: now - 50_000)

        // Followed by the player, which saves the place it was given.
        progress.save(serverProgress: onServer(300, at: now - 40_000))
        progress.save(itemId: "b", duration: 600, currentTime: 300, isFinished: false, pendingSync: false, updatedAt: now - 39_000)
        XCTAssertFalse(progress.isLateWord(onServer(77, at: now - 10_000)))

        // Or only seen by the library, the book not being in the player.
        let seen = PlaybackProgressStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        seen.save(itemId: "b", duration: 600, currentTime: 150, isFinished: false, pendingSync: false, updatedAt: now - 50_000)
        seen.noteSent(itemId: "b", place: 77, now: now - 60_000)
        seen.noteSent(itemId: "b", place: 150, now: now - 50_000)
        seen.standOverLateWords([onServer(300, at: now - 40_000)])
        XCTAssertFalse(seen.isLateWord(onServer(77, at: now - 10_000)))
        seen.standOverLateWords([onServer(77, at: now - 10_000)])
        XCTAssertEqual(seen.record(for: "b")?.pendingSync, false, "nothing of this device's is pushed back over it")
    }

    /// Finished here, marked unplayed on another device and followed,
    /// then finished again there: the end of the book is a place this
    /// device sent, and it is still the other device's word.
    func test_aBookFinishedAgainElsewhereIsNotTakenForThisDevicesOwnFinish() {
        let now = PlaybackProgressStore.nowMillis()
        progress.save(itemId: "b", duration: 600, currentTime: 600, isFinished: true, pendingSync: false, updatedAt: now - 60_000)
        progress.noteSent(itemId: "b", place: 600, now: now - 60_000)
        progress.save(serverProgress: onServer(0, at: now - 40_000))
        XCTAssertFalse(progress.isLateWord(onServer(600, at: now - 10_000, finished: true)))
    }

    func test_theNotesKeptAreFewHoweverManyPlacesAreSent() throws {
        let now = PlaybackProgressStore.nowMillis()
        progress.save(itemId: "b", duration: 600, currentTime: 1, isFinished: false, pendingSync: false, updatedAt: now)
        for step in 0..<500 { progress.noteSent(itemId: "b", place: Double(step), now: now + Int64(step)) }
        let size = try FileManager.default.attributesOfItem(atPath: progress.directory.appendingPathComponent("sent-places.json").path)[.size] as? Int
        XCTAssertLessThan(size ?? .max, 4_000)
        progress.save(itemId: "b", duration: 600, currentTime: 550, isFinished: false, pendingSync: false, updatedAt: now + 700)
        XCTAssertTrue(PlaybackProgressStore(directory: progress.directory).isLateWord(onServer(499, at: now + 800)), "the newest are the ones kept")
        XCTAssertFalse(PlaybackProgressStore(directory: progress.directory).isLateWord(onServer(3, at: now + 800)))
    }

    func test_anotherDevicesLaterPlaceIsStillTaken() async {
        let now = PlaybackProgressStore.nowMillis()
        progress.save(itemId: "b", duration: 600, currentTime: 120, isFinished: false, pendingSync: true, updatedAt: now - 30_000)
        progress.noteSent(itemId: "b", place: 120, now: now - 20_000)
        progress.save(itemId: "b", duration: 600, currentTime: 300, isFinished: false, pendingSync: true, updatedAt: now - 5_000)
        // Not a place this device sent: someone else's.
        serve(progress: (position: 450, at: now - 1_000))
        await upload().send()
        XCTAssertEqual(progress.record(for: "b")?.currentTime, 450)
        XCTAssertFalse(OfflineURLProtocol.receivedRequests.contains { $0.httpMethod == "PATCH" })
    }

    func test_whatCountsAsThisDevicesLateWord() {
        let now = PlaybackProgressStore.nowMillis()
        func server(_ position: Double, at stamp: Int64) -> MediaProgress {
            MediaProgress(id: "p", libraryItemId: "b", episodeId: nil, duration: 600, progress: position / 600, currentTime: position, isFinished: false,
                          hideFromContinueListening: nil, lastUpdate: stamp, startedAt: nil, finishedAt: nil)
        }
        progress.save(itemId: "b", duration: 600, currentTime: 120, isFinished: false, pendingSync: false, updatedAt: now - 30_000)
        XCTAssertFalse(progress.isLateWord(server(120, at: now)), "nothing was sent")
        progress.noteSent(itemId: "b", place: 120, now: now)
        XCTAssertFalse(progress.isLateWord(server(120, at: now + 1_000)), "the book has not moved on here: nothing to protect")
        progress.save(itemId: "b", duration: 600, currentTime: 300, isFinished: false, pendingSync: false, updatedAt: now + 500)
        XCTAssertTrue(progress.isLateWord(server(120, at: now + 1_000)))
        XCTAssertFalse(progress.isLateWord(server(120.2, at: now + 1_000)), "near it is not it: what was sent comes back exactly")
        XCTAssertFalse(progress.isLateWord(server(125, at: now + 1_000)), "another place")
        XCTAssertFalse(progress.isLateWord(server(120, at: now + 3_600_000)), "stamped an hour later: not that request")

        // Known to another store on the same folder: the account coming
        // back on screen, or the app after a relaunch.
        let again = PlaybackProgressStore(directory: progress.directory)
        XCTAssertTrue(again.isLateWord(server(120, at: now + 1_000)))

        // Shown and kept: the place here is marked as still to be sent.
        progress.standOverLateWords([server(120, at: now + 1_000)])
        XCTAssertEqual(progress.record(for: "b")?.pendingSync, true)
        XCTAssertEqual(progress.record(for: "b")?.currentTime, 300)
    }

    /// A report made while the session was open arrived and its answer
    /// was lost; more was listened to, and the app was closed before it
    /// could ask. The server holds the first part and only the rest is
    /// added.
    func test_theFirstPartOfASessionsListeningAlreadyCountedIsNotAddedAgain() async {
        let now = PlaybackProgressStore.nowMillis()
        journal.append(itemID: "b", position: 100, duration: 600, listened: 40, sessionID: "s1", sessionOpen: true, wallTime: now - 120_000)
        journal.append(itemID: "b", position: 130, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: now - 60_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 100, 40)], sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(sent.map { $0["id"] as? String }, ["s1"])
        XCTAssertEqual(sent.first?["timeListening"] as? Double, 70, "what the server held and the 30 s it had not")
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    func test_theSameWithTheSessionStillOpenClosesItWithOnlyTheRest() async {
        let now = PlaybackProgressStore.nowMillis()
        journal.append(itemID: "b", position: 100, duration: 600, listened: 40, sessionID: "s1", sessionOpen: true, wallTime: now - 120_000)
        journal.append(itemID: "b", position: 130, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: now - 60_000)
        nonisolated(unsafe) var closes: [[String: Any]] = []
        serve(open: ["s1"], saved: [("s1", 100, 40)], closes: { _, body in closes.append(body) })
        await upload().sendListening()
        XCTAssertEqual(closes.map { $0["timeListened"] as? Double }, [30])
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    /// A server that has `open` sessions in memory and `saved` ones in
    /// its database, and records what it is sent. `progress` is the
    /// book's position on the server and when it was set.
    private func serve(open: Set<String> = [], saved: [(id: String, position: Double, timeListening: Double)] = [],
                       began hoursAgo: Double = 1,
                       progress: (position: Double, at: Int64)? = nil, closeStatus: Int? = nil,
                       closes: @escaping @Sendable (String, [String: Any]) -> Void = { _, _ in },
                       sent: @escaping @Sendable ([String: Any]) -> Void = { _ in }) {
        OfflineURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let body = request.capturedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if path.hasPrefix("/api/session/"), path.hasSuffix("/close") {
                if let closeStatus { return (closeStatus, Data()) }
                let id = String(path.dropFirst("/api/session/".count).dropLast("/close".count))
                guard open.contains(id) else { return (404, Data()) }
                closes(id, body ?? [:])
                return (200, Data())
            }
            if path == "/api/me/listening-sessions" {
                let startedAt = PlaybackProgressStore.nowMillis() - Int64(hoursAgo * 3_600_000)
                let rows = saved.map { ["id": $0.id, "currentTime": $0.position, "timeListening": $0.timeListening, "startedAt": startedAt] as [String: Any] }
                return (200, (try? JSONSerialization.data(withJSONObject: ["sessions": rows])) ?? Data())
            }
            if path == "/api/session/local-all" {
                let sessions = body?["sessions"] as? [[String: Any]] ?? []
                sessions.forEach(sent)
                let results = sessions.map { ["id": $0["id"] ?? "", "success": true] as [String: Any] }
                return (200, (try? JSONSerialization.data(withJSONObject: ["results": results])) ?? Data())
            }
            var rows: [[String: Any]] = []
            if let progress {
                rows = [["id": "p", "libraryItemId": "b", "duration": 600, "progress": progress.position / 600, "currentTime": progress.position,
                         "isFinished": false, "lastUpdate": progress.at, "startedAt": progress.at]]
            }
            return (200, (try? JSONSerialization.data(withJSONObject: ["id": "u", "username": "u", "mediaProgress": rows])) ?? Data())
        }
    }

    /// The close never arrived and the server still has the session
    /// open: it is closed again, with the time, as the first close
    /// would have done. Nothing is written beside it for the server's
    /// own copy to write over.
    func test_listeningOfASessionStillOpenOnTheServerClosesIt() async {
        let synced = journal.append(itemID: "b", position: 100, duration: 600, listened: 40, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 180_000)
        journal.markSynced([synced])
        journal.append(itemID: "b", position: 130, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        nonisolated(unsafe) var closes: [(String, [String: Any])] = []
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(open: ["s1"], saved: [("s1", 100, 40)], closes: { closes.append(($0, $1)) }, sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(closes.map(\.0), ["s1"])
        XCTAssertEqual(closes.first?.1["timeListened"] as? Double, 30)
        XCTAssertEqual(closes.first?.1["currentTime"] as? Double, 130)
        XCTAssertTrue(sent.isEmpty, "no session of its own, and no update beside the open one")
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    /// The close arrived and only its answer was lost: the server has
    /// no open session and its saved one is where these entries end.
    func test_listeningTheServerAlreadyHasForItsSessionIsNotSentAgain() async {
        journal.append(itemID: "b", position: 60, duration: 600, listened: 60, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 60, 60)], sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(journal.unsynced().isEmpty, "known to have arrived")
    }

    /// The server let the session go without these entries: they update
    /// its saved copy, its time the server's plus theirs.
    func test_listeningTheServerLacksForASessionItClosedUpdatesThatSession() async {
        let synced = journal.append(itemID: "b", position: 100, duration: 600, listened: 40, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 180_000)
        journal.markSynced([synced])
        journal.append(itemID: "b", position: 130, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 100, 40)], sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?["id"] as? String, "s1")
        XCTAssertEqual(sent.first?["timeListening"] as? Double, 70)
        XCTAssertEqual(sent.first?["currentTime"] as? Double, 130)
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    /// A session the server neither has open nor ever saved: sent as a
    /// local session of its own.
    func test_listeningOfASessionTheServerNeverSavedGoesUpAsALocalSession() async {
        journal.append(itemID: "b", position: 130, duration: 600, listened: 30, sessionID: "gone", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 100, 40)], sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue((sent.first?["id"] as? String)?.hasPrefix("local-") == true)
        XCTAssertEqual(sent.first?["timeListening"] as? Double, 30)
    }

    /// The server gives no verdict on the close: the entries wait.
    func test_listeningWaitsWhenTheServerGivesNoVerdictOnItsSession() async {
        journal.append(itemID: "b", position: 130, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(open: ["s1"], closeStatus: 503, sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(journal.unsynced().count, 1, "still to send")
    }

    /// The book was listened to further on another device since: the
    /// close that delivers the time gives the server its own position
    /// back, not the older one these entries end at.
    func test_listeningOlderThanTheServersPositionClosesWithoutPuttingItBack() async {
        journal.append(itemID: "b", position: 90, duration: 600, listened: 60, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        nonisolated(unsafe) var closes: [[String: Any]] = []
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(open: ["s1"], progress: (400, PlaybackProgressStore.nowMillis()), closes: { closes.append($1) }, sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(closes.count, 1)
        XCTAssertEqual(closes.first?["timeListened"] as? Double, 60)
        XCTAssertEqual(closes.first?["currentTime"] as? Double, 400)
        XCTAssertTrue(sent.isEmpty)
    }

    /// What says whether a close arrived is the session's time, not
    /// where it stands. After a sync of thirty seconds the server
    /// acknowledged, the listener went back and listened thirty more,
    /// ending where the sync left off: the saved record is at their
    /// position, and holds only the thirty it was told of.
    func test_aSavedRecordAtTheSamePlaceWithoutTheirTimeIsNotTakenForArrival() async {
        let synced = journal.append(itemID: "b", position: 100, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        journal.markSynced([synced])
        journal.append(itemID: "b", position: 100.5, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 60_000)
        nonisolated(unsafe) var closes: [[String: Any]] = []
        serve(open: ["s1"], saved: [("s1", 100, 30)], closes: { closes.append($1) })
        await upload().sendListening()
        XCTAssertEqual(closes.first?["timeListened"] as? Double, 30, "their thirty goes up")
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    /// And the other way: the record stands somewhere else (the close
    /// that arrived carried another position), but holds the
    /// acknowledged time and theirs: they arrived.
    func test_aSavedRecordHoldingTheirTimeMeansTheyArrivedWhereverItStands() async {
        let synced = journal.append(itemID: "b", position: 30, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        journal.markSynced([synced])
        journal.append(itemID: "b", position: 90, duration: 600, listened: 60, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 60_000)
        nonisolated(unsafe) var closes = 0
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 400, 90)], closes: { _, _ in closes += 1 }, sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(closes, 0)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(journal.unsynced().isEmpty)
    }

    /// The server let the session go holding only what it had been told
    /// (a hundred and twenty seconds): their sixty is added to it.
    func test_aSessionTheServerLetGoIsUpdatedWithTheirTime() async {
        let synced = journal.append(itemID: "b", position: 100, duration: 600, listened: 120, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 120_000)
        journal.markSynced([synced])
        journal.append(itemID: "b", position: 100.5, duration: 600, listened: 60, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 60_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 100, 120)], sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(sent.first?["id"] as? String, "s1")
        XCTAssertEqual(sent.first?["timeListening"] as? Double, 180)
    }

    func test_whatASessionWasAcknowledgedIsKnownForAMonthHoweverOftenTheJournalIsCompacted() {
        let now: Int64 = 1_000_000_000_000
        let hour: Int64 = 3_600_000
        // A session three days old: three acknowledged entries, and two
        // acknowledged this morning.
        var old: [Int64] = []
        for (index, seconds) in [10.0, 20.0, 30.0].enumerated() {
            old.append(journal.append(itemID: "b", position: Double(index + 1) * 10, duration: 600, listened: seconds, sessionID: "s1", sessionOpen: true,
                                      wallTime: now - 72 * hour + Int64(index) * 1000))
        }
        let today = [journal.append(itemID: "b", position: 100, duration: 600, listened: 40, sessionID: "s1", sessionOpen: true, wallTime: now - hour),
                     journal.append(itemID: "b", position: 150, duration: 600, listened: 50, sessionID: "s1", sessionOpen: true, wallTime: now - hour + 1000)]
        journal.append(itemID: "b", position: 180, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: now)
        journal.markSynced(old + today)
        XCTAssertEqual(journal.acknowledgedListening(sessionID: "s1"), 150)

        journal.compact(now: now)
        XCTAssertEqual(journal.acknowledgedListening(sessionID: "s1"), 150, "the older entries are one entry now, with their sum")
        XCTAssertEqual(journal.all().filter { $0.synced }.count, 3, "one for the old three, and today's two")
        XCTAssertEqual(journal.unsynced().count, 1)
        journal.compact(now: now)
        XCTAssertEqual(journal.acknowledgedListening(sessionID: "s1"), 150, "and compacting again changes nothing")

        // Three days on, today's have aged too.
        journal.compact(now: now + 72 * hour)
        XCTAssertEqual(journal.acknowledgedListening(sessionID: "s1"), 150)
        XCTAssertEqual(journal.all().filter { $0.synced }.count, 1)

        // Another session's old entries are its own.
        let other = journal.append(itemID: "c", position: 5, duration: 600, listened: 5, sessionID: "s2", sessionOpen: true, wallTime: now - 80 * hour)
        journal.markSynced([other])
        journal.compact(now: now + 72 * hour)
        XCTAssertEqual(journal.acknowledgedListening(sessionID: "s2"), 5)
        XCTAssertEqual(journal.acknowledgedListening(sessionID: "s1"), 150)
    }

    /// A session begun more than a month ago: the journal may have let
    /// go of what the server acknowledged for it, so the server's total
    /// proves nothing about new entries, however recent they are.
    func test_ofASessionOlderThanTheJournalRemembersTheEntriesAreSentNotPresumedArrived() async {
        journal.append(itemID: "b", position: 150, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: PlaybackProgressStore.nowMillis() - 60_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 120, 120)], began: 31 * 24, sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertEqual(sent.first?["id"] as? String, "s1")
        XCTAssertEqual(sent.first?["timeListening"] as? Double, 150, "added to what the server holds, not taken as already in it")
    }

    /// A book paused for days and resumed, its session two days old and
    /// let go by the server, its close having arrived before that with
    /// the answer lost: the journal still knows what was acknowledged,
    /// so the server's total shows the entries are already there.
    func test_aLostAnswerOnASessionSomeDaysOldIsStillRecognised() async {
        let hour: Int64 = 3_600_000
        let now = PlaybackProgressStore.nowMillis()
        let synced = journal.append(itemID: "b", position: 120, duration: 600, listened: 120, sessionID: "s1", sessionOpen: true, wallTime: now - 49 * hour)
        journal.markSynced([synced])
        journal.compact()
        journal.append(itemID: "b", position: 150, duration: 600, listened: 30, sessionID: "s1", sessionOpen: true, wallTime: now - 60_000)
        nonisolated(unsafe) var sent: [[String: Any]] = []
        serve(saved: [("s1", 150, 150)], began: 49, sent: { sent.append($0) })
        await upload().sendListening()
        XCTAssertTrue(sent.isEmpty, "already there: not added again")
        XCTAssertTrue(journal.unsynced().isEmpty)
    }
}
