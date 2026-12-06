import XCTest

/// Captures the App Store screenshots of the watch app on a watch
/// simulator. `scripts/capture_screenshots.sh` exports the attachments,
/// named with a two-digit order prefix, to `fastlane/screenshots/raw/`.
///
/// Three come from the app launched with `-demo`, where a scripted phone
/// in memory publishes a small shelf and answers the controls (the watch
/// as the iPhone's remote). One, listening on the watch itself, needs a
/// server to download from and is skipped unless the local screenshot
/// server is given (`SCREENSHOT_SERVER_URL`, `_USER`, `_PASS`).
///
/// Covers reach a real watch as files from the phone, which simulators do
/// not deliver; the capture script puts the demo shelf's three covers
/// where the app keeps received ones.
@MainActor
final class WatchScreenshotTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        Thread.sleep(forTimeInterval: 2)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Opens a shelf book's page. On a watch simulator that has only just
    /// started, the first tap after launch is sometimes not delivered, so
    /// the tap is made until the page opens, a few times at most.
    private func open(_ row: XCUIElement, in app: XCUIApplication, until landmark: XCUIElement) {
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the shelf lists the book")
        for _ in 0..<4 where !landmark.exists {
            if row.exists, row.isHittable { row.tap() }
            _ = landmark.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(landmark.exists, "the book's page opened")
    }

    /// The demo app with a book started on the scripted phone, showing Now
    /// Playing.
    private func launchPlaying() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let play = app.buttons["watch.book.play"]
        open(app.buttons["watch.shelf.book.pride"], in: app, until: play)
        play.tap()
        XCTAssertTrue(app.staticTexts["watch.nowPlaying.title"].waitForExistence(timeout: 10), "Now Playing shows after starting a book")
        return app
    }

    func testRemoteScreenshots() {
        // The Shelf, as the app opens with nothing loaded on the phone.
        var app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["watch.shelf.book.pride"].waitForExistence(timeout: 20), "the shelf lists the book")
        capture(app, "03-Shelf")
        app.terminate()

        // Now Playing, controlling the phone.
        app = launchPlaying()
        capture(app, "01-NowPlaying")

        app.buttons["watch.chapters"].firstMatch.tap()
        XCTAssertTrue(app.buttons["watch.chapter.3"].waitForExistence(timeout: 10), "the chapter list")
        capture(app, "04-Chapters")
    }

    /// A book downloaded to the watch and playing there, with no phone.
    func testOnThisWatchScreenshot() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SCREENSHOT_SERVER_URL"], let user = env["SCREENSHOT_SERVER_USER"], let password = env["SCREENSHOT_SERVER_PASS"] else {
            throw XCTSkip("Set SCREENSHOT_SERVER_URL/USER/PASS (scripts/screenshots/server.sh run) for the screenshot of listening on the watch")
        }
        let host = URL(string: url)?.host
        guard host == "127.0.0.1" || host == "localhost" else {
            throw XCTSkip("SCREENSHOT_SERVER_URL must be the local screenshot server, not \(url)")
        }
        let app = XCUIApplication()
        // The watch signs in by itself and a stand-in phone lists the
        // server's three smallest books (WatchModel's TestServer).
        app.launchEnvironment = ["WATCH_TEST_SERVER_URL": url, "WATCH_TEST_SERVER_USER": user, "WATCH_TEST_SERVER_PASS": password]
        app.launch()

        // Of the three, the one whose title fits Now Playing on one line;
        // any of them if the library has changed.
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'watch.shelf.book.'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 30), "the shelf lists the server's books")
        let short = rows.matching(NSPredicate(format: "label BEGINSWITH 'A Christmas Carol'")).firstMatch
        let row = short.exists ? short : rows.firstMatch
        let download = app.buttons["watch.book.download"]
        let playHere = app.buttons["watch.book.playHere"]
        open(row, in: app, until: app.buttons["watch.book.play"])
        // "On This Watch" is below the fold of a lazy list.
        for _ in 0..<5 where !download.waitForExistence(timeout: 2) && !playHere.exists { app.swipeUp(velocity: .slow) }
        if !playHere.exists {
            XCTAssertTrue(download.waitForExistence(timeout: 10), "a signed-in watch offers to download the book")
            download.tap()
        }
        // The screenshot server's proxy slows book downloads: allow for it.
        XCTAssertTrue(playHere.waitForExistence(timeout: 180), "the book downloaded from the server to the watch")
        playHere.tap()
        XCTAssertTrue(app.staticTexts["watch.local"].waitForExistence(timeout: 30), "Now Playing turned to the watch's own player")
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Pause'"), object: app.buttons["watch.playPause"])
        XCTAssertEqual(XCTWaiter().wait(for: [playing], timeout: 30), .completed, "the book is playing on the watch")
        capture(app, "02-OnThisWatch")
    }
}
