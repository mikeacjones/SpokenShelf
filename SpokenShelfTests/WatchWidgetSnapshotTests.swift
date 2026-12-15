import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import ShelfCore

/// What the watch's widget is told to show.
final class WatchWidgetSnapshotTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func test_thePhonesBookIsShownWhereItIsNowNotWhereItWasLastHeardOf() {
        let playing = PhonePlayerState(bookID: "1", title: "Emma", author: "Jane Austen", isPlaying: true, position: 900, duration: 3600, rate: 1, asOf: t0)
        let snapshot = WatchWidgetSnapshot(phone: playing, at: t0.addingTimeInterval(900))
        XCTAssertEqual(snapshot.bookID, "1")
        XCTAssertEqual(snapshot.title, "Emma")
        XCTAssertEqual(snapshot.progress, 0.5, accuracy: 0.001, "a quarter in when heard of, and fifteen minutes on")
        XCTAssertEqual(snapshot.timeLeft, 1800, accuracy: 1)
        XCTAssertTrue(snapshot.isPlaying)
    }

    func test_withNoBookOnThePhoneOrNoWordFromItThereIsNothingToShow() {
        XCTAssertEqual(WatchWidgetSnapshot(phone: nil), .empty)
        XCTAssertEqual(WatchWidgetSnapshot(phone: PhonePlayerState(bookID: nil, title: "", isPlaying: false, position: 0, duration: 0, asOf: t0)), .empty)
        XCTAssertNil(WatchWidgetSnapshot.empty.bookID)
    }

    func test_theWatchsOwnBookAndABookThatHasRunPastItsEnd() {
        let snapshot = WatchWidgetSnapshot(bookID: "2", title: "Persuasion", author: "Jane Austen", position: 4000, duration: 3600, isPlaying: false)
        XCTAssertEqual(snapshot.progress, 1)
        XCTAssertEqual(snapshot.timeLeft, 0)
        let unknown = WatchWidgetSnapshot(bookID: "2", title: "Persuasion", author: "", position: 10, duration: 0, isPlaying: true)
        XCTAssertEqual(unknown.progress, 0, "a length not known yet is not a division by zero")
    }

    /// A widget may be redrawn only so often, and it counts a playing
    /// book forward by itself: only what it could not have worked out
    /// asks for a redraw.
    func test_onlyAChangeTheWidgetCouldNotCountForwardAsksForARedraw() {
        let base = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 1800, duration: 3600, isPlaying: true, asOf: t0)
        // Half a minute on, where it would be by now.
        let onTime = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 1830, duration: 3600, isPlaying: true, asOf: t0.addingTimeInterval(30))
        XCTAssertFalse(onTime.looksDifferent(from: base))
        // Twenty minutes of playing with no word: still as expected.
        let later = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 3000, duration: 3600, isPlaying: true, asOf: t0.addingTimeInterval(1200))
        XCTAssertFalse(later.looksDifferent(from: base))
        // A jump of five minutes.
        let jumped = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 2130, duration: 3600, isPlaying: true, asOf: t0.addingTimeInterval(30))
        XCTAssertTrue(jumped.looksDifferent(from: base))
        // Paused, another book, a change of speed.
        let paused = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 1830, duration: 3600, isPlaying: false, asOf: t0.addingTimeInterval(30))
        XCTAssertTrue(paused.looksDifferent(from: base))
        let other = WatchWidgetSnapshot(bookID: "2", title: "Persuasion", author: "", position: 1830, duration: 3600, isPlaying: true, asOf: t0.addingTimeInterval(30))
        XCTAssertTrue(other.looksDifferent(from: base))
        let faster = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 1830, duration: 3600, isPlaying: true, rate: 2, asOf: t0.addingTimeInterval(30))
        XCTAssertTrue(faster.looksDifferent(from: base))
        // The time setting alone (time left shown at the playing speed).
        let shown = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 1830, duration: 3600, isPlaying: true, rate: 2, timeRate: 2,
                                        asOf: t0.addingTimeInterval(30))
        XCTAssertTrue(shown.looksDifferent(from: faster), "half the time left is a different widget")
    }

    func test_thePlayingBookIsCountedForwardAMinuteAtATimeToItsEnd() {
        let playing = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 3300, duration: 3600, isPlaying: true, asOf: t0)
        let moments = playing.moments(from: t0)
        XCTAssertEqual(moments.count, 7, "now and each of the six minutes there are left")
        XCTAssertEqual(playing.at(moments[3]).timeLeft, 120, accuracy: 0.5)
        XCTAssertEqual(playing.at(moments[3]).progress, (3300 + 180) / 3600, accuracy: 0.001)
        XCTAssertEqual(playing.at(t0.addingTimeInterval(9999)).progress, 1, "never past the end")
        XCTAssertEqual(playing.at(t0.addingTimeInterval(9999)).timeLeft, 0)
        // At twice the speed the book is done in half the time.
        let fast = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 3300, duration: 3600, isPlaying: true, rate: 2, asOf: t0)
        XCTAssertEqual(fast.at(t0.addingTimeInterval(60)).progress, (3300 + 120) / 3600, accuracy: 0.001)
        // A paused book does not move, and a long one is not planned out without end.
        let paused = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: 3300, duration: 3600, isPlaying: false, asOf: t0)
        XCTAssertEqual(paused.moments(from: t0).count, 1)
        XCTAssertEqual(paused.at(t0.addingTimeInterval(600)).progress, paused.progress)
        let long = WatchWidgetSnapshot(bookID: "1", title: "Long", author: "", position: 0, duration: 200_000, isPlaying: true, asOf: t0)
        XCTAssertLessThanOrEqual(long.moments(from: t0).count, 241)
    }

    func test_valuesThatAreNotNumbersAreNotKept() throws {
        let odd = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "", position: .nan, duration: 3600, isPlaying: true, rate: .infinity, asOf: t0)
        XCTAssertEqual(odd.progress, 0)
        XCTAssertTrue(odd.timeLeft.isFinite)
        XCTAssertNoThrow(try JSONEncoder().encode(odd))
        XCTAssertFalse(odd.looksDifferent(from: odd))
    }

    func test_whatTheAppWritesTheWidgetReads() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        XCTAssertEqual(WatchWidgetSnapshot.load(from: container), .empty, "nothing written yet")
        let snapshot = WatchWidgetSnapshot(bookID: "1", title: "Emma", author: "Jane Austen", position: 900, duration: 3600, isPlaying: true, asOf: t0)
        snapshot.save(to: container)
        XCTAssertEqual(WatchWidgetSnapshot.load(from: container), snapshot)
        XCTAssertEqual(WatchWidgetSnapshot.load(from: nil), .empty, "no shared container: nothing, not a crash")
    }
}
