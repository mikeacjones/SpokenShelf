import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The phone's side of managing the watch's books: what it asks for, and
/// how the watch's reports settle it.
@MainActor
final class WatchStorageOnPhoneTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var storage: WatchStorageOnPhone!
    private var published: [WatchRequests] = []
    private var asked: [String] = []

    override func setUp() async throws {
        suite = "watch-on-phone-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        published = []
        storage = make()
    }

    override func tearDown() async throws { UserDefaults().removePersistentDomain(forName: suite) }

    private func make() -> WatchStorageOnPhone {
        let storage = WatchStorageOnPhone(defaults: defaults, counter: defaults)
        storage.publish = { [unowned self] in self.published.append($0) }
        return storage
    }

    private func item(_ id: String) -> ShelfCore.LibraryItem {
        let object: [String: Any] = [
            "id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0,
            "media": ["id": "m-\(id)", "metadata": ["title": "Book \(id)", "authorName": "An Author"]],
        ]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// A report from a watch that has acted on everything asked so far,
    /// unless `carriedOut` says otherwise.
    private func report(_ books: [(String, Bool)], refused: [String: WatchStorageReport.Refusal] = [:], dropped: [String: Int] = [:],
                        policy: WatchStoragePolicy? = nil, carriedOut: Int? = nil) -> WatchStorageReport {
        WatchStorageReport(books: books.map { .init(id: $0.0, title: "Book \($0.0)", bytes: 100, isComplete: $0.1) },
                           policy: policy ?? storage.policy, refused: refused, dropped: dropped,
                           carriedOut: carriedOut ?? storage.requests.revision)
    }

    private func asked(_ id: String) -> Int { storage.requests.wanted.first { $0.id == id }?.asked ?? -1 }

    func test_aBookSentGoesFromWaitingToDownloadingToOnTheWatch() {
        XCTAssertEqual(storage.state(of: "a"), .notOnWatch)
        storage.send(item("a"))
        XCTAssertEqual(storage.state(of: "a"), .waiting, "asked for; the watch has not said anything yet")
        XCTAssertEqual(published.last?.wanted.map(\.id), ["a"])
        XCTAssertFalse(storage.isUpToDate)
        storage.heard(report([("a", false)]))
        XCTAssertEqual(storage.state(of: "a"), .downloading)
        XCTAssertTrue(storage.isUpToDate)
        storage.heard(report([("a", true)]))
        XCTAssertEqual(storage.state(of: "a"), .onWatch)
        XCTAssertEqual(storage.books.map(\.id), ["a"], "listed once, whatever its state")
    }

    func test_theWatchsProgressIsShownOnlyWhileItIsFresh() {
        storage.heard(WatchStorageReport(books: [.init(id: "a", title: "Book a", bytes: 100, isComplete: false, progress: 0.4)],
                                         policy: storage.policy))
        XCTAssertEqual(storage.progress(of: "a", now: Date().addingTimeInterval(8)), 0.4)
        XCTAssertNil(storage.progress(of: "a", now: Date().addingTimeInterval(11)), "the watch has gone quiet: no figure, not an old one")
    }

    func test_aDownloadThatStoppedOnTheWatchShowsAsRefusedWithWhy() {
        storage.send(item("a"))
        storage.heard(report([("a", false)], refused: ["a": .init(asked: asked("a"), reason: "The download failed")]))
        XCTAssertEqual(storage.state(of: "a"), .refused("The download failed"))
        storage.send(item("a"))
        XCTAssertEqual(storage.state(of: "a"), .waiting, "Retry: the refusal was of the earlier asking, and the watch has not acted on this one")
        storage.heard(report([("a", false)]))
        XCTAssertEqual(storage.state(of: "a"), .downloading, "until it has")
    }

    /// Started on the watch itself, then failed: not shown as running, nor
    /// as on the watch.
    func test_aDownloadStartedOnTheWatchThatFailedShowsAsRefused() {
        storage.heard(report([("a", false)], refused: ["a": .init(asked: 0, reason: "The download failed")]))
        XCTAssertEqual(storage.state(of: "a"), .refused("The download failed"))
    }

    func test_whatWasAskedForIsKeptAcrossLaunches() {
        storage.send(item("a"))
        storage.setPolicy(WatchStoragePolicy(limitBytes: nil, removesFinished: false))
        let relaunched = make()
        XCTAssertEqual(relaunched.requests, storage.requests)
        XCTAssertEqual(relaunched.policy, WatchStoragePolicy(limitBytes: nil, removesFinished: false))
    }

    func test_removingABookAsksUntilTheWatchHasActedAndNoLongerHasIt() {
        storage.send(item("a"))
        storage.heard(report([("a", true)]))
        storage.remove("a")
        XCTAssertEqual(storage.requests.unwanted, ["a"])
        XCTAssertEqual(storage.state(of: "a"), .notOnWatch, "shown as gone at once")
        // A report from before the watch saw the removal, without the book
        // for some other reason, settles nothing.
        storage.heard(report([], carriedOut: storage.requests.revision - 1))
        XCTAssertEqual(storage.requests.unwanted, ["a"], "still asked: the watch has not acted on it")
        storage.heard(report([("a", true)]))
        XCTAssertEqual(storage.requests.unwanted, ["a"], "acted on other things, still holding it: still asked")
        storage.heard(report([]))
        XCTAssertTrue(storage.requests.unwanted.isEmpty, "done: nothing left to ask")
    }

    /// The watch's last report can be older than its starting on a book.
    func test_withdrawingABookTheWatchMayHaveStartedOnStillAsksItOff() {
        storage.heard(report([]))
        storage.send(item("a"))
        storage.remove("a")
        XCTAssertEqual(storage.requests.unwanted, ["a"], "the watch may be fetching it by now")
        XCTAssertTrue(storage.requests.wanted.isEmpty)
        storage.heard(report([]))
        XCTAssertTrue(storage.requests.unwanted.isEmpty)
    }

    func test_aBookTheWatchTurnedDownSaysWhyAndSendingItAgainIsANewAsking() {
        storage.send(item("big"))
        let first = asked("big")
        storage.heard(report([], refused: ["big": .init(asked: first, reason: "Over the watch's limit of 2 GB.")]))
        XCTAssertEqual(storage.state(of: "big"), .refused("Over the watch's limit of 2 GB."))
        XCTAssertEqual(storage.books.map(\.id), ["big"], "still listed, with its reason")

        let before = published.count
        storage.send(item("big"))              // Try Sending Again
        XCTAssertEqual(published.count, before + 1, "something new is sent to the watch")
        XCTAssertGreaterThan(asked("big"), first)
        XCTAssertEqual(storage.state(of: "big"), .waiting, "the old refusal is not the answer to the new asking")
    }

    func test_aBookRemovedOnTheWatchIsNoLongerAskedForButCanBeSentAgain() {
        storage.send(item("a"))
        let first = asked("a")
        storage.heard(report([("a", true)]))
        storage.heard(report([], dropped: ["a": first]))
        XCTAssertTrue(storage.requests.wanted.isEmpty, "the listener took it off on the watch: the phone stops asking")

        storage.send(item("a"))
        // The watch's next report still carries its note of the first asking.
        storage.heard(report([], dropped: ["a": first], carriedOut: storage.requests.revision - 1))
        XCTAssertEqual(storage.requests.wanted.map(\.id), ["a"], "the new asking is not undone by the answer to the old one")
        XCTAssertEqual(storage.state(of: "a"), .waiting)
    }

    func test_aLimitChangedOnTheWatchIsWhatThePhoneThenShowsAndCanBeSetAgain() {
        let mine = WatchStoragePolicy(limitBytes: WatchStoragePolicy.gigabyte, removesFinished: true)
        storage.setPolicy(mine)
        storage.heard(report([], policy: mine))
        XCTAssertEqual(storage.policy, mine)
        // Changed on the watch.
        let theirs = WatchStoragePolicy(limitBytes: nil, removesFinished: true)
        storage.heard(report([], policy: theirs))
        XCTAssertEqual(storage.policy, theirs, "the watch's own choice is the one in force, and is shown")
        let before = published.count
        storage.setPolicy(mine)                // the same value as before, chosen again
        XCTAssertGreaterThan(published.count, before, "and it is sent, as a new choice")
        XCTAssertEqual(published.last?.policy, mine)
        XCTAssertNotEqual(published.last?.policySetAt, nil)
    }

    func test_signingOutAsksNothingMoreOfTheWatch() {
        storage.send(item("a"))
        storage.clear()
        XCTAssertTrue(storage.requests.isEmpty)
        XCTAssertTrue(published.last?.isEmpty == true)
        XCTAssertTrue(make().requests.isEmpty, "nor after a relaunch")
    }

    func test_removalsAskedOfAWatchThatNeverReportsAreNotKeptWithoutEnd() {
        for index in 0..<260 {
            storage.send(item("b\(index)"))
            storage.remove("b\(index)")
        }
        XCTAssertLessThanOrEqual(storage.requests.unwanted.count, 200)
    }

    /// Two accounts on one phone, one watch. Each keeps its own
    /// requests; the watch keeps one note of what it has answered. Their
    /// numbers must never be the same for different things.
    func test_twoAccountsNeverGiveTheWatchTheSameNumberForDifferentThings() {
        let otherSuite = "watch-on-phone-other-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: otherSuite) }
        let first = storage!
        let second = WatchStorageOnPhone(defaults: UserDefaults(suiteName: otherSuite)!, counter: defaults)

        first.setPolicy(WatchStoragePolicy(limitBytes: WatchStoragePolicy.gigabyte, removesFinished: true))
        first.send(item("x"))
        let firstAsked = first.requests.wanted[0].asked
        // The first account's book is taken off on the watch, and the
        // watch has acted on all the first account asked.
        let stale = WatchStorageReport(books: [], policy: first.policy, dropped: ["x": firstAsked], carriedOut: first.requests.revision)

        // The second account's first choices of its own.
        let chosen = WatchStoragePolicy(limitBytes: 8 * WatchStoragePolicy.gigabyte, removesFinished: true)
        second.setPolicy(chosen)
        second.send(item("x"))
        XCTAssertNotEqual(second.requests.policySetAt, first.requests.policySetAt, "a choice the watch has not seen before")
        XCTAssertGreaterThan(second.requests.wanted[0].asked, firstAsked, "a new asking, not the one the watch dropped")
        XCTAssertGreaterThan(second.requests.revision, first.requests.revision)

        // A report made before the watch had seen the second account's
        // requests settles nothing for it.
        second.heard(stale)
        XCTAssertEqual(second.requests.policy, chosen, "its limit is still to be taken by the watch")
        XCTAssertEqual(second.requests.wanted.map(\.id), ["x"], "and its book is still asked for")
    }

    func test_aBookTheWatchStillHoldsIsNotLetOffTheRemovalList() {
        let held = (0..<3).map { "held\($0)" }
        for id in held { storage.send(item(id)) }
        storage.heard(report(held.map { ($0, true) }))
        for id in held { storage.remove(id) }
        for index in 0..<260 {
            storage.send(item("b\(index)"))
            storage.remove("b\(index)")
        }
        XCTAssertLessThanOrEqual(storage.requests.unwanted.count, 200)
        XCTAssertTrue(held.allSatisfy(storage.requests.unwanted.contains), "the watch still has these: they are still asked off")
    }

    func test_moreThanTwoHundredBooksOnTheWatchAllRemovedAreAllAskedOff() {
        let held = (0..<201).map { "x\($0)" }
        storage.heard(report(held.map { ($0, true) }))
        for id in held { storage.remove(id) }
        XCTAssertEqual(Set(storage.requests.unwanted), Set(held))
        XCTAssertEqual(storage.state(of: "x0"), .notOnWatch)
    }

    // MARK: Books that come from synced lists

    private func wanted() -> [String] { storage.requests.wanted.map(\.id) }

    func test_whatAListCallsForIsAskedForAndWhatItStopsCallingForIsAskedOff() {
        storage.setListBooks([item("a"), item("b")])
        XCTAssertEqual(wanted(), ["a", "b"])
        XCTAssertEqual(storage.fromLists, ["a", "b"])
        let before = published.count
        storage.setListBooks([item("a"), item("b")])
        XCTAssertEqual(published.count, before, "the same again asks nothing new")

        // "a" is finished: the list moves on to "c".
        storage.heard(report([("a", true), ("b", true)]))
        storage.setListBooks([item("b"), item("c")])
        XCTAssertEqual(wanted(), ["b", "c"], "b stays asked for; c is new")
        XCTAssertEqual(storage.state(of: "c"), .waiting)
        XCTAssertEqual(storage.requests.unwanted, ["a"])
        XCTAssertEqual(storage.state(of: "a"), .notOnWatch)
    }

    func test_aBookSentByHandStaysWhenTheListMovesPastIt() {
        storage.setListBooks([item("a")])
        storage.send(item("a"))                       // the listener wants this one regardless
        XCTAssertFalse(storage.fromLists.contains("a"))
        storage.heard(report([("a", true)]))
        storage.setListBooks([item("b")])
        XCTAssertFalse(storage.requests.unwanted.contains("a"), "theirs, not the list's")
        XCTAssertEqual(storage.state(of: "a"), .onWatch)
    }

    func test_aListBookTakenOffByTheListenerIsNotPutBackByTheList() {
        storage.setListBooks([item("a"), item("b")])
        storage.heard(report([("a", true), ("b", true)]))
        storage.remove("a")                           // on the phone
        storage.heard(report([("b", true)]))
        storage.setListBooks([item("a"), item("b")])
        XCTAssertEqual(storage.state(of: "a"), .notOnWatch, "still in the list, still left off")

        // Taken off on the watch itself: the same.
        storage.setListBooks([item("a"), item("b"), item("c")])
        let asked = storage.requests.wanted.first { $0.id == "c" }!.asked
        storage.heard(report([("b", true)], dropped: ["c": asked]))
        storage.setListBooks([item("a"), item("b"), item("c")])
        XCTAssertEqual(storage.state(of: "c"), .notOnWatch)

        // Sent by hand, it comes back; and once the list no longer calls
        // for a skipped book, the skip is forgotten.
        storage.send(item("a"))
        XCTAssertEqual(storage.state(of: "a"), .waiting)
        storage.setListBooks([item("b")])
        XCTAssertTrue(storage.skipped.isEmpty)
    }

    /// The on-deck book of a list is taken off by hand. It stays off
    /// while the list still holds it, and the list's next book takes
    /// its place on the watch.
    func test_aSkippedListBookStaysSkippedWhileTheListHoldsItAndTheNextTakesItsPlace() {
        storage.setListBooks([item("a")], stillInLists: ["a", "b", "c"])
        storage.heard(report([("a", true)]))
        storage.remove("a")
        XCTAssertEqual(storage.skipped, ["a"])
        // The lists now pass over "a" and call for "b".
        storage.setListBooks([item("b")], stillInLists: ["a", "b", "c"])
        XCTAssertEqual(storage.skipped, ["a"], "still in the list: still left off")
        XCTAssertEqual(storage.state(of: "b"), .waiting)
        XCTAssertEqual(storage.state(of: "a"), .notOnWatch)
        // Finished, or gone from the list: the skip is forgotten.
        storage.setListBooks([item("b")], stillInLists: ["b", "c"])
        XCTAssertTrue(storage.skipped.isEmpty)
    }

    func test_listMarksAreKeptAcrossLaunchesAndClearedOnSignOut() {
        storage.setListBooks([item("a"), item("b")])
        storage.heard(report([("a", true), ("b", true)]))
        storage.remove("b")
        let relaunched = make()
        XCTAssertEqual(relaunched.fromLists, ["a"])
        XCTAssertEqual(relaunched.skipped, ["b"])
        storage.clear()
        XCTAssertTrue(make().fromLists.isEmpty)
        XCTAssertTrue(make().skipped.isEmpty)
    }

    /// Settings' one list: turned down first, then on their way, then
    /// on the watch, largest first. A book asked off is not listed.
    func test_theBooksAreOneListTurnedDownFirstThenOnTheirWayThenOnTheWatch() {
        for id in ["waiting", "refused", "fetching", "gone"] { storage.send(item(id)) }
        let books: [WatchStorageReport.Book] = [
            .init(id: "small", title: "small", bytes: 100, isComplete: true),
            .init(id: "large", title: "large", bytes: 300, isComplete: true),
            .init(id: "fetching", title: "fetching", bytes: 200, isComplete: false),
            .init(id: "gone", title: "gone", bytes: 100, isComplete: true),
        ]
        let refusal = WatchStorageReport.Refusal(asked: asked("refused"), reason: "No room")
        storage.heard(WatchStorageReport(books: books, policy: storage.policy, refused: ["refused": refusal], carriedOut: storage.requests.revision))
        storage.send(item("later"))
        storage.remove("gone")
        XCTAssertEqual(storage.books.map(\.id), ["refused", "fetching", "waiting", "later", "large", "small"])
    }

    func test_theRoomLeftIsCountedAgainstTheLimitOnceTheWatchHasReported() {
        XCTAssertNil(storage.room, "nothing before the watch has reported")
        storage.heard(report([]))
        XCTAssertEqual(storage.room, "2 GB left of 2 GB")
        storage.setPolicy(WatchStoragePolicy(limitBytes: nil))
        storage.heard(WatchStorageReport(books: [.init(id: "a", title: "a", bytes: 1_500_000_000, isComplete: true)], policy: storage.policy,
                                         carriedOut: storage.requests.revision))
        XCTAssertEqual(storage.room, "1.5 GB used", "with no limit, only what is used")
    }

    /// Add Books: a tap asks, a second takes back an asking the watch has
    /// not met; a book it holds or is fetching is not taken off.
    func test_aTapInAddBooksAsksOrTakesBackButLeavesABookTheWatchHasOrIsFetching() {
        storage.toggle(item("a"))
        XCTAssertEqual(storage.state(of: "a"), .waiting)
        storage.toggle(item("a"))
        XCTAssertEqual(storage.state(of: "a"), .notOnWatch, "waiting: taken back")

        storage.toggle(item("big"))
        storage.heard(report([], refused: ["big": .init(asked: asked("big"), reason: "No room")]))
        storage.toggle(item("big"))
        XCTAssertEqual(storage.state(of: "big"), .notOnWatch, "turned down: taken back")

        storage.toggle(item("b"))
        storage.toggle(item("c"))
        storage.heard(report([("b", false), ("c", true)]))
        storage.toggle(item("b"))
        storage.toggle(item("c"))
        XCTAssertEqual(storage.state(of: "b"), .downloading)
        XCTAssertEqual(storage.state(of: "c"), .onWatch)
    }
}

private extension WatchStorageOnPhone {
    /// With the lists holding exactly the books they call for.
    func setListBooks(_ items: [ShelfCore.LibraryItem]) {
        setListBooks(items, stillInLists: Set(items.map(\.id)))
    }
}
