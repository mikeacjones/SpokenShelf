import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Which books of the synced lists the watch should hold.
final class WatchListSyncTests: XCTestCase {
    private let lists = ["road": ["a", "b", "c", "d"], "sleep": ["c", "x", "y"]]

    private func books(_ sync: WatchListSync, finished: Set<String> = []) -> [String] {
        sync.books(in: { self.lists[$0] }, isFinished: finished.contains)
    }

    func test_ofEachListTheBookOnDeckAndAsManyMoreAsChosen() {
        XCTAssertEqual(books(WatchListSync(listIDs: ["road"], extra: 0)), ["a"])
        XCTAssertEqual(books(WatchListSync(listIDs: ["road"], extra: 2)), ["a", "b", "c"])
        XCTAssertEqual(books(WatchListSync(listIDs: ["road"], extra: 5)), ["a", "b", "c", "d"], "no more than the list has")
        XCTAssertEqual(books(WatchListSync()), [], "nothing synced, nothing called for")
    }

    func test_finishingABookMovesOnToTheNext() {
        let sync = WatchListSync(listIDs: ["road"], extra: 1)
        XCTAssertEqual(books(sync), ["a", "b"])
        XCTAssertEqual(books(sync, finished: ["a"]), ["b", "c"])
        XCTAssertEqual(books(sync, finished: ["a", "c"]), ["b", "d"], "a finished book further on is passed over")
        XCTAssertEqual(books(sync, finished: ["a", "b", "c", "d"]), [], "a list all finished calls for nothing")
    }

    func test_twoListsEachGiveTheirOwnAndABookInBothIsHeldOnce() {
        let sync = WatchListSync(listIDs: ["road", "sleep"], extra: 0)
        XCTAssertEqual(books(sync), ["a", "c"])
        XCTAssertEqual(books(sync, finished: ["a", "b"]), ["c"], "on deck in both: once")
        XCTAssertEqual(books(WatchListSync(listIDs: ["gone", "sleep"], extra: 0)), ["c"], "a list that no longer exists is passed over")
    }

    func test_theChoiceIsKeptAndNamed() {
        let suite = "watch-list-sync-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        XCTAssertEqual(WatchListSync.load(from: defaults), WatchListSync())
        WatchListSync(listIDs: ["road"], extra: 2).save(to: defaults)
        XCTAssertEqual(WatchListSync.load(from: defaults), WatchListSync(listIDs: ["road"], extra: 2))
        XCTAssertEqual(WatchListSync.name(extra: 0), "Next Book Only")
        XCTAssertEqual(WatchListSync.name(extra: 2), "Next 3 Books")
    }

    /// A book this phone does not have (another library, or gone from
    /// the server), or one the listener took off the watch, takes no
    /// place: the list moves on to the next.
    func test_aBookPassedOverTakesNoPlace() {
        let sync = WatchListSync(listIDs: ["road"], extra: 0)
        XCTAssertEqual(sync.books(in: { self.lists[$0] }, isFinished: { _ in false }, isPassedOver: { $0 == "a" }), ["b"])
        let two = WatchListSync(listIDs: ["road"], extra: 1)
        XCTAssertEqual(two.books(in: { self.lists[$0] }, isFinished: { $0 == "b" }, isPassedOver: { $0 == "a" }), ["c", "d"])
        XCTAssertEqual(sync.everyUnfinishedBook(in: { self.lists[$0] }, isFinished: { $0 == "b" }), ["a", "c", "d"], "passed over or not, it is still in the list")
    }

    func test_aBookTwiceInAListHoldsOnePlace() {
        let sync = WatchListSync(listIDs: ["twice"], extra: 1)
        XCTAssertEqual(sync.books(in: { _ in ["a", "a", "c"] }, isFinished: { _ in false }), ["a", "c"])
    }

    func test_aStoredChoiceWithAMissingOrImpossibleNumberStillLoads() throws {
        let missing = try JSONDecoder().decode(WatchListSync.self, from: Data(#"{"listIDs":["road"]}"#.utf8))
        XCTAssertEqual(missing, WatchListSync(listIDs: ["road"], extra: 0))
        let impossible = try JSONDecoder().decode(WatchListSync.self, from: Data(#"{"listIDs":["road"],"extra":-7}"#.utf8))
        XCTAssertEqual(impossible.extra, 0)
        XCTAssertTrue(WatchListSync(listIDs: [], extra: 2).explanation.contains("next 3 unfinished books"))
        XCTAssertTrue(WatchListSync().explanation.contains("the next unfinished book"))
    }
}
