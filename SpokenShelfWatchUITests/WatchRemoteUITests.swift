import XCTest

/// The watch app as the iPhone's remote, driven on the watch simulator.
/// Launched with `-demo`, the app talks to a scripted phone in memory
/// (`DemoPhone`), so these need no iPhone: they check that each control
/// sends its command and that the screens follow the state that comes
/// back.
@MainActor
final class WatchRemoteUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
    }

    @discardableResult
    private func open(_ bookID: String) -> XCUIElement { app.openBook(bookID) }

    /// Opens a shelf book and starts it "on the phone", which lands on
    /// Now Playing.
    private func play(_ bookID: String) {
        let play = open(bookID)
        XCTAssertEqual(play.label, "Play on iPhone")
        play.tap()
        XCTAssertTrue(app.staticTexts["watch.nowPlaying.title"].waitForExistence(timeout: 10), "Now Playing shows after starting a book")
    }

    private func waitForLabel(_ element: XCUIElement, _ label: String, _ message: String) {
        let matches = NSPredicate(format: "label == %@", label)
        let expectation = XCTNSPredicateExpectation(predicate: matches, object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 10), .completed, "\(message) (label is \"\(element.label)\")")
    }

    func testShelfListsWhatThePhonePublishedInItsSections() {
        XCTAssertTrue(app.buttons["watch.shelf.book.island"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Up Next"].exists)
        XCTAssertTrue(app.buttons["watch.shelf.book.pride"].exists)
    }

    func testABookOpensToItsChaptersAndStartsOnThePhone() {
        let play = open("pride")
        // The chapters are below the fold of a lazy list: scroll a little
        // and any of them will do.
        let chapters = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "watch.book.chapter."))
        // How far one swipe goes depends on the watch's size.
        for _ in 0..<5 where !chapters.firstMatch.waitForExistence(timeout: 2) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(chapters.firstMatch.waitForExistence(timeout: 10), "the book page lists chapters")
        XCTAssertTrue(chapters.firstMatch.label.hasPrefix("Chapter "), chapters.firstMatch.label)
        for _ in 0..<8 where !play.isHittable { app.swipeDown(velocity: .slow) }
        play.tap()
        let title = app.staticTexts["watch.nowPlaying.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Pride and Prejudice")
        XCTAssertEqual(app.staticTexts["watch.nowPlaying.chapter"].label, "Chapter 3", "it resumes where the listener was")
    }

    func testPlayPauseAndSkipsControlThePhone() {
        play("pride")
        let playPause = app.buttons["watch.playPause"]
        waitForLabel(playPause, "Pause", "the phone is playing, so the button offers Pause")
        playPause.tap()
        waitForLabel(playPause, "Play", "pausing from the watch is reflected back")
        playPause.tap()
        waitForLabel(playPause, "Pause", "and playing again")

        XCTAssertEqual(app.buttons["watch.skipBack"].label, "Skip back 15 seconds")
        XCTAssertEqual(app.buttons["watch.skipForward"].label, "Skip forward 30 seconds")
        app.buttons["watch.skipForward"].tap()
        app.buttons["watch.skipBack"].tap()
        XCTAssertFalse(app.staticTexts["watch.notice"].exists, "the phone was reachable throughout")
    }

    func testAChapterJumpCanBeUndone() {
        play("pride")
        let chapter = app.staticTexts["watch.nowPlaying.chapter"]
        waitForLabel(chapter, "Chapter 3", "starts in chapter 3")
        app.buttons["watch.chapters"].firstMatch.tap()
        // The list opens on the current chapter; the next one is the row
        // below it.
        let four = app.buttons["watch.chapter.3"]
        XCTAssertTrue(four.waitForExistence(timeout: 10), "the chapter list shows the chapter after the current one")
        XCTAssertTrue(four.label.hasPrefix("Chapter 4,"), four.label)
        four.tap()
        waitForLabel(chapter, "Chapter 4", "picking a chapter jumps the phone there")

        let undo = app.buttons["watch.undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "a long jump can be taken back")
        undo.tap()
        waitForLabel(chapter, "Chapter 3", "undo returns to where the listener was")
    }

    func testSleepTimerStartsAndTurnsOff() {
        play("pride")
        app.buttons["watch.sleepTimer"].firstMatch.tap()
        let thirty = app.buttons["watch.sleep.30"]
        XCTAssertTrue(thirty.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["watch.sleep.off"].exists, "nothing to turn off yet")
        thirty.tap()
        let status = app.staticTexts["watch.sleepStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 10), "the running timer is shown")
        XCTAssertEqual(status.label, "Sleep in 30 min")

        app.buttons["watch.sleepTimer"].firstMatch.tap()
        let off = app.buttons["watch.sleep.off"]
        XCTAssertTrue(off.waitForExistence(timeout: 10))
        off.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: status)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed, "turning the timer off clears the line")
    }
}

extension XCUIApplication {
    /// Opens a shelf book's page. On a watch simulator that has only just
    /// started, the first tap after launch is sometimes not delivered:
    /// the row is there and nothing happens. So the tap is made until the
    /// page opens, a few times at most; a row that never opens still
    /// fails the test.
    @discardableResult
    func openBook(_ bookID: String) -> XCUIElement {
        let row = buttons["watch.shelf.book.\(bookID)"]
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the shelf lists the book")
        let play = buttons["watch.book.play"]
        let account = descendants(matching: .any)["watch.account"]
        for _ in 0..<8 where !play.exists {
            // A row under the account line at the foot takes no tap
            // there: it is scrolled up first.
            if row.exists, account.exists, row.frame.maxY > account.frame.minY {
                nudgeUp()
            } else if row.exists, row.isHittable {
                row.tap()
            }
            _ = play.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(play.exists, "the book's page opened")
        return play
    }

    /// Scrolls a fifth of the screen, held still before letting go: a
    /// swipe flings a short list from its top to its end, past the rows
    /// between.
    func nudgeUp() {
        coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.1, thenDragTo: coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// Scrolls down until the element is among a lazy list's rows.
    func scroll(to element: XCUIElement) {
        for _ in 0..<10 where !element.exists { nudgeUp() }
    }
}

/// What the shelf says about the watch itself: how books get onto it,
/// which are there, why one cannot be downloaded, and where the Device
/// Log is. The demo phone with `-demo-empty` publishes no books; with
/// `-demo-watch` the watch holds books in each download state and waits
/// for the phone to sign it in.
@MainActor
final class WatchShelfUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func launch(_ argument: String) {
        app.launchArguments = ["-demo", argument]
        app.launch()
    }

    /// Kept with the results, to look at each screen on each watch size.
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func value(_ element: XCUIElement) -> String { element.value as? String ?? "" }

    func testAnEmptyShelfSaysHowToGetABookOnTheWatch() {
        launch("-demo-empty")
        let text = app.staticTexts["On your iPhone, start a book, or tap Apple Watch on a book's page to download it here."]
        XCTAssertTrue(text.waitForExistence(timeout: 15), "the empty shelf names the iPhone's Apple Watch button")
        capture("EmptyShelf")
    }

    func testDeviceLogIsTheLastRowOfStorage() {
        launch("-demo-empty")
        // With no books, the foot of the screen links to Storage.
        let storage = app.buttons["watch.storage"]
        XCTAssertTrue(storage.waitForExistence(timeout: 15))
        storage.tap()
        let empty = app.staticTexts["No books are on this watch."]
        let log = app.buttons["watch.deviceLog"]
        app.scroll(to: log)
        for _ in 0..<2 where !log.isHittable { app.nudgeUp() }
        XCTAssertTrue(log.isHittable, "Storage lists the Device Log")
        XCTAssertGreaterThan(log.frame.minY, empty.frame.maxY, "below the books on the watch")
        capture("StorageEnd")
        log.tap()
        XCTAssertTrue(app.buttons["watch.deviceLog.check"].waitForExistence(timeout: 10), "the Device Log opened")
    }

    func testShelfRowsMarkTheBooksOnTheWatch() {
        launch("-demo-watch")
        let pride = app.buttons["watch.shelf.book.pride"]
        XCTAssertTrue(pride.waitForExistence(timeout: 15))
        XCTAssertFalse(value(app.buttons["watch.shelf.book.island"]).contains("download"), value(app.buttons["watch.shelf.book.island"]))
        XCTAssertTrue(value(pride).hasSuffix(", downloaded"), value(pride))
        let prideTitle = pride.staticTexts["Pride and Prejudice"], prideDetail = pride.staticTexts["Jane Austen · 4h 56m left"]
        XCTAssertEqual(prideDetail.frame.minX, prideTitle.frame.minX, "the mark takes no width from the detail line")
        let account = app.descendants(matching: .any)["watch.account"]
        XCTAssertTrue(account.frame.minX <= pride.frame.minX && account.frame.maxX >= pride.frame.maxX,
                      "the account line covers rows from side to side (\(account.frame) over \(pride.frame))")
        let holmes = app.buttons["watch.shelf.book.holmes"]
        app.scroll(to: holmes)
        app.nudgeUp()
        capture("ShelfMarks")
        XCTAssertTrue(value(holmes).hasSuffix(", downloading, 40 percent"), value(holmes))

        // Books on the watch that the phone's shelf does not list.
        let dracula = app.buttons["watch.onWatch.book.dracula"]
        app.scroll(to: dracula)
        XCTAssertEqual(value(dracula), "download failed")
        let emma = app.buttons["watch.onWatch.book.emma"]
        app.scroll(to: emma)
        XCTAssertEqual(value(emma), "download paused")
        // To the end of the list, where no row is under the account line.
        for _ in 0..<3 { app.nudgeUp() }
        capture("OnThisWatchMarks")
        XCTAssertFalse(app.buttons["watch.deviceLog"].exists, "the Device Log is not on the shelf")

        // Storage says the same of each book.
        let storage = app.buttons["watch.storage"]
        for _ in 0..<3 where storage.frame.maxY > account.frame.minY { app.nudgeUp() }
        storage.tap()
        let state = { [app] (word: String) in app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", word)).firstMatch }
        _ = state("download failed").waitForExistence(timeout: 5)
        app.scroll(to: state("download failed"))
        app.scroll(to: state("download paused"))
        capture("StorageStates")
        XCTAssertTrue(state("download failed").exists && state("download paused").exists, "Storage tells paused and failed downloads apart")
    }

    func testABookPageSaysWhyItCannotBeDownloadedWhileSignedOut() {
        launch("-demo-watch")
        app.openBook("island")
        let line = app.descendants(matching: .any)["watch.book.downloadBlocked"]
        app.scroll(to: line)
        app.nudgeUp()
        capture("SignedOutBook")
        XCTAssertEqual(line.label, "Bring your iPhone near to download to this watch.")
    }

    func testABookOnTheWatchGetsNoSignedOutLine() {
        launch("-demo-watch")
        app.openBook("pride")
        let chapters = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "watch.book.chapter."))
        app.scroll(to: chapters.firstMatch)
        XCTAssertTrue(chapters.firstMatch.exists, "scrolled past where the line would be")
        XCTAssertFalse(app.descendants(matching: .any)["watch.book.downloadBlocked"].exists, "a book already here is left as it was")
    }
}

/// The same remote over the real link to a paired iPhone simulator. It is
/// skipped unless `TEST_RUNNER_WATCH_LIVE_PHONE=1`, because it needs the
/// iPhone app already running on the paired phone with a library (launch
/// it with `-demo`): see "Watch app" in the README.
@MainActor
final class WatchLivePhoneUITests: XCTestCase {
    func testABookFromTheShelfPlaysAndPausesOnTheRealPhone() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WATCH_LIVE_PHONE"] == "1", "needs the iPhone app running on the paired simulator")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()

        let title = app.staticTexts["watch.nowPlaying.title"]
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "watch.shelf.book."))
        // A phone with a book already loaded opens the watch on Now
        // Playing; otherwise start the first shelf book.
        if !title.waitForExistence(timeout: 20) {
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 30), "the phone's shelf arrives")
            rows.firstMatch.tap()
            let play = app.buttons["watch.book.play"]
            XCTAssertTrue(play.waitForExistence(timeout: 10))
            play.tap()
            XCTAssertTrue(title.waitForExistence(timeout: 20), "the phone loaded the book and said so")
        }

        let playPause = app.buttons["watch.playPause"]
        func wait(for label: String, _ message: String) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: playPause)
            XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 20), .completed, "\(message) (label is \"\(playPause.label)\")")
        }
        if playPause.label == "Play" { playPause.tap() }
        wait(for: "Pause", "the phone is playing")
        playPause.tap()
        wait(for: "Play", "pause on the watch paused the phone")
        playPause.tap()
        wait(for: "Pause", "play on the watch started the phone")
        playPause.tap()
        wait(for: "Play", "and it is left paused")
    }
}

/// Listening on the watch itself, against a real server: the watch signs
/// in with its own session, downloads a book straight from the server and
/// plays it. Skipped unless the server is given
/// (`TEST_RUNNER_SPOKENSHELF_LIVE_URL`, `_USER`, `_PASS`, as for the phone's
/// live suites); the watch simulator must be able to reach it.
@MainActor
final class WatchLiveServerUITests: XCTestCase {
    func testABookDownloadsToTheWatchAndPlaysThere() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"], let user = env["SPOKENSHELF_LIVE_USER"], let pass = env["SPOKENSHELF_LIVE_PASS"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_URL/USER/PASS to run against a live server")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["WATCH_TEST_SERVER_URL": url, "WATCH_TEST_SERVER_USER": user, "WATCH_TEST_SERVER_PASS": pass]
        app.launch()

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "watch.shelf.book."))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 30), "signed in, and the shelf lists the server's books")

        // Storage: nothing here yet, and the limit and the finished-book
        // rule are offered.
        let storage = app.buttons["watch.storage"]
        for _ in 0..<6 where !storage.isHittable { app.swipeUp(velocity: .slow) }
        storage.tap()
        let labelled = { (text: String) in app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch }
        XCTAssertTrue(labelled("Used").waitForExistence(timeout: 10), "the Storage screen opened")
        XCTAssertTrue(labelled("Limit").exists, "the limit is offered")
        // Each checked as it scrolls into view: on a small watch the rule
        // has left the screen by the time the empty line is on it.
        let removeFinished = labelled("Remove Finished Books")
        for _ in 0..<4 where !removeFinished.exists { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(removeFinished.exists, "the finished-book rule is offered")
        let empty = app.staticTexts["No books are on this watch."]
        for _ in 0..<4 where !empty.exists { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(empty.exists, "and nothing is on the watch yet")
        app.navigationBars.buttons.firstMatch.tap()
        for _ in 0..<6 where !rows.firstMatch.isHittable { app.swipeDown(velocity: .slow) }
        rows.firstMatch.tap()

        let download = app.buttons["watch.book.download"]
        let playHere = app.buttons["watch.book.playHere"]
        for _ in 0..<4 where !download.waitForExistence(timeout: 2) && !playHere.exists { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(download.waitForExistence(timeout: 10), "a signed-in watch offers to download the book")
        download.tap()
        XCTAssertTrue(playHere.waitForExistence(timeout: 120), "the book downloaded from the server to the watch")

        playHere.tap()
        let local = app.staticTexts["watch.local"]
        XCTAssertTrue(local.waitForExistence(timeout: 20), "Now Playing turned to the watch's own player")
        let playPause = app.buttons["watch.playPause"]
        func wait(for label: String, _ message: String) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: playPause)
            XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 20), .completed, "\(message) (label is \"\(playPause.label)\")")
        }
        wait(for: "Pause", "the book is playing on the watch")

        // The watch player's own speed and sleep timer.
        let speed = app.buttons["watch.speed"].firstMatch
        let before = speed.value as? String
        speed.tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", before ?? ""), object: speed)
        XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 10), .completed, "a tap is the next speed (it stays \(before ?? "unset"))")
        app.buttons["watch.sleepTimer"].firstMatch.tap()
        let thirty = app.buttons["watch.sleep.30"]
        XCTAssertTrue(thirty.waitForExistence(timeout: 10))
        thirty.tap()
        let status = app.staticTexts["watch.sleepStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 10), "the watch's own timer is running")
        XCTAssertEqual(status.label, "Sleep in 30 min")
        app.buttons["watch.sleepTimer"].firstMatch.tap()
        let off = app.buttons["watch.sleep.off"]
        XCTAssertTrue(off.waitForExistence(timeout: 10))
        off.tap()
        XCTAssertTrue(local.waitForExistence(timeout: 10), "and turned off again")

        playPause.tap()
        wait(for: "Play", "pause stops it")
    }
}
