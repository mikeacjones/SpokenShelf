import XCTest

/// The UI tests CI runs on every pull request: does the app launch into
/// the demo library and does each main screen open.
///
/// They are deliberately plain so they pass on a slow shared machine every
/// time: taps only (no long presses, drags or swipes), no audio playback,
/// no checks that depend on how quickly something happens, and one long
/// wait per step. Behaviour is covered by the unit tests; the detailed UI
/// flows are in `DemoUITests` and friends, run on a developer's machine
/// or from the "Full UI tests" workflow.
@MainActor
final class SmokeUITests: XCTestCase {
    /// Long enough for a cold simulator on a busy CI machine.
    private let patience: TimeInterval = 90

    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.demo(extra)
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: patience), "Home didn't load the demo library")
        return app
    }

    private func waitForWindowLandscape(_ landscape: Bool, in app: XCUIApplication, timeout: TimeInterval = 15) -> Bool {
        let window = app.windows.firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var previous: CGRect?
        while Date() < deadline {
            if window.exists {
                let frame = window.frame
                let isSettledOrigin = abs(frame.origin.x) < 1 && abs(frame.origin.y) < 1
                let isLandscape = frame.width > frame.height
                if isSettledOrigin, isLandscape == landscape {
                    if let previous, abs(previous.width - frame.width) < 0.5, abs(previous.height - frame.height) < 0.5 {
                        return true
                    }
                    previous = frame
                } else {
                    previous = nil
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return false
    }

    /// Taps a tab until its screen shows: under heavy load a tap can land
    /// beside a tab bar still moving into place (on CI, 30 points above
    /// it), and tapping a tab again is harmless.
    private func open(_ tab: String, showing screen: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<3 {
            app.tab(tab).tap()
            if screen.waitForExistence(timeout: patience / 3) { return true }
        }
        return false
    }

    func testLaunchesToHomeAndEveryTabOpens() {
        let app = launch()

        XCTAssertTrue(open("Library", showing: app.element("library.grid"), in: app), "Library didn't open")
        XCTAssertTrue(open("Search", showing: app.searchFields.firstMatch, in: app), "Search didn't open")
        XCTAssertTrue(open("Home", showing: app.element("shelf.continue"), in: app), "Home didn't come back")
    }

    func testABookAndASeriesOpenFromTheLibrary() {
        let app = launch()
        XCTAssertTrue(open("Library", showing: app.element("library.grid"), in: app), "Library didn't open")

        app.element("library.grid").buttons.firstMatch.tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: patience), "Book detail didn't open")
        app.goBack()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: patience))

        app.buttons["Series"].firstMatch.tap()
        XCTAssertTrue(app.element("library.series").waitForExistence(timeout: patience), "the series list didn't open")
        app.element("library.series").buttons.firstMatch.tap()
        XCTAssertTrue(app.element("series.primary").waitForExistence(timeout: patience), "the series page didn't open")
    }

    func testSettingsAndAppearanceOpen() {
        let app = launch()
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.appearance").waitForExistence(timeout: patience), "Settings didn't open")
        app.element("settings.appearance").tap()
        XCTAssertTrue(app.element("appearance.mode").waitForExistence(timeout: patience), "Appearance didn't open")
    }

    /// Standard iPhones ignore landscape rotation requests and remain portrait.
    func testPhoneStaysPortraitWhenAskedToRotate() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .phone && DuoControl.fromEnvironment == nil,
            "Checks portrait orientation lock on standard iPhones"
        )
        addTeardownBlock { @MainActor in
            XCUIDevice.shared.orientation = .portrait
        }
        XCUIDevice.shared.orientation = .portrait

        let app = launch()
        let window = app.windows.firstMatch
        let portraitWidth = window.frame.width
        XCTAssertLessThan(portraitWidth, window.frame.height, "starts in portrait")

        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        XCTAssertLessThan(window.frame.width, window.frame.height, "standard iPhone stays portrait when asked to rotate")
        XCTAssertEqual(window.frame.width, portraitWidth, accuracy: 1, "window width does not rotate to landscape")
    }

    /// Native iPadOS checks: portrait ↔ landscape rotation across Book Detail
    /// (two-column) and Player (single → two-column), `.popover` Downloads and
    /// Speed, persistent Chapters `.inspector`, hardware keyboard shortcuts
    /// (`⌘1`–`⌘3`, `Space`, two-step `Esc`), `spokenshelf://player` routing,
    /// and hidden Shake-to-Extend / CarPlay / Watch settings.
    func testIPadRotationPopoversInspectorKeyboardShortcutsDeepLinkAndHiddenSettings() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires an iPad simulator")
        addTeardownBlock { @MainActor in
            XCUIDevice.shared.orientation = .portrait
        }
        XCUIDevice.shared.orientation = .portrait

        let app = launch(["-pretendDownloads", "-pretendWatch"])
        let window = app.windows.firstMatch
        XCTAssertTrue(waitForWindowLandscape(false, in: app), "starts in portrait")

        // Downloads opens as a toolbar-anchored popover rather than a full-width sheet.
        let downloads = app.element("home.downloads")
        XCTAssertTrue(downloads.waitForExistence(timeout: patience), "pretend downloads show on Home")
        downloads.tap()
        XCTAssertTrue(app.element("downloads.cancel").waitForExistence(timeout: patience), "Downloads popover opened")
        XCTAssertLessThan(app.navigationBars["Downloads"].frame.width, window.frame.width * 0.7, "Downloads presents as a popover")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.element("downloads.cancel").waitForNonExistence(timeout: 10))

        // Settings hides iPhone-only Apple Watch, CarPlay, and Shake-to-Extend controls on iPad.
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.done").waitForExistence(timeout: patience), "Settings didn't open")
        XCTAssertFalse(app.element("settings.watch").exists, "Apple Watch pairing is hidden on iPad even with -pretendWatch")

        app.openSettingsPage("settings.playback", title: "Playback")
        XCTAssertFalse(app.switches["Resume When CarPlay Connects"].exists, "CarPlay resume switch is hidden on iPad")
        XCTAssertFalse(app.staticTexts["Resume When CarPlay Connects"].exists)
        app.goBack()

        app.openSettingsPage("settings.sleepTimer", title: "Sleep Timer")
        XCTAssertFalse(app.switches["Shake to Extend"].exists, "Shake to Extend is hidden on iPad")
        XCTAssertFalse(app.staticTexts["Shake to Extend"].exists)
        app.goBack()
        app.element("settings.done").tap()
        XCTAssertTrue(app.element("settings.done").waitForNonExistence(timeout: 10))

        // Hardware keyboard tab shortcuts: ⌘2 Library, ⌘3 Search, ⌘1 Home.
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: patience), "⌘2 switches to Library")
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: patience), "⌘3 switches to Search")
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: patience), "⌘1 switches back to Home")

        // Book Detail stays two-column across portrait (834pt >= 760pt) ↔ landscape (1210pt).
        app.element("shelf.continue").buttons.firstMatch.tap()
        let detailPlay = app.element("detail.play")
        let about = app.staticTexts["About"]
        XCTAssertTrue(detailPlay.waitForExistence(timeout: patience), "Book detail didn't open")
        XCTAssertTrue(about.waitForExistence(timeout: patience), "About card didn't appear")
        XCTAssertLessThan(detailPlay.frame.maxX, about.frame.minX, "Book detail is two-column in iPad portrait")

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitForWindowLandscape(true, in: app), "rotated to landscape")
        XCTAssertLessThan(detailPlay.frame.maxX, about.frame.minX, "Book detail stays two-column in iPad landscape")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitForWindowLandscape(false, in: app), "rotated back to portrait")
        XCTAssertLessThan(detailPlay.frame.maxX, about.frame.minX, "Book detail stays two-column back in portrait")

        // Load playback, pause it, and route spokenshelf://player to open the full player.
        detailPlay.tap()
        let miniPlayPause = app.element("mini.playPause")
        XCTAssertTrue(miniPlayPause.waitForExistence(timeout: patience), "Mini player didn't appear")
        XCTAssertTrue(miniPlayPause.waitForLabel("Pause", timeout: 20), "playback didn't start")
        miniPlayPause.tap()
        XCTAssertTrue(miniPlayPause.waitForLabel("Play", timeout: 20), "playback didn't pause")

        XCUIDevice.shared.system.open(URL(string: "spokenshelf://player")!)
        let scrubber = app.element("player.scrubber")
        XCTAssertTrue(scrubber.waitForExistence(timeout: patience), "spokenshelf://player opened the full player")

        // Player is single-column in 11-inch portrait (834 < 1210 * 0.80) and two-column in landscape.
        XCTAssertEqual(scrubber.frame.midX, window.frame.midX, accuracy: 36, "Player is centered single-column in iPad portrait")

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitForWindowLandscape(true, in: app), "player rotated to landscape")
        XCTAssertGreaterThan(scrubber.frame.minX, window.frame.width * 0.42, "Player splits into two columns in iPad landscape")

        // Speed presents as an anchored popover rather than a full-width sheet.
        app.element("player.speed").tap()
        let preset = app.buttons["1.5×"]
        XCTAssertTrue(preset.waitForExistence(timeout: 10), "Speed popover opened")
        XCTAssertLessThan(app.navigationBars["Speed"].frame.width, window.frame.width * 0.5, "Speed presents as a popover")
        preset.tap()
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.element("player.speed").waitForValue("1.5×", timeout: 10))

        // Space toggles play and pause.
        let playerPlayPause = app.element("player.playPause")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(playerPlayPause.waitForLabel("Pause", timeout: 20), "Space starts playback")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(playerPlayPause.waitForLabel("Play", timeout: 20), "Space pauses playback")

        // Persistent Chapters inspector stays open when tapping a chapter; two-step Esc closes it first, then the player.
        app.element("player.chapters").tap()
        let closeChapters = app.element("chapters.close")
        XCTAssertTrue(closeChapters.waitForExistence(timeout: 10), "Chapters inspector opened")
        let chapter2 = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chapter 2'")).firstMatch
        XCTAssertTrue(chapter2.waitForExistence(timeout: 10))
        chapter2.tap()
        XCTAssertTrue(closeChapters.exists, "Chapters inspector stays open after selecting a chapter in regular width")

        // iOS 27 Simulator's TypistHWKeyboard drops raw "\u{1B}" (.escape), while
        // iPadOS natively maps ⌘. to UIKeyCommand.inputEscape (.cancelAction).
        app.typeKey(".", modifierFlags: .command)
        XCTAssertTrue(closeChapters.waitForNonExistence(timeout: 10), "First Esc closes the Chapters inspector")
        XCTAssertTrue(scrubber.exists, "First Esc leaves the player open")

        app.typeKey(".", modifierFlags: .command)
        XCTAssertTrue(scrubber.waitForNonExistence(timeout: 10), "Second Esc dismisses the player")
        XCTAssertTrue(app.element("mini.player").exists)
    }

    /// On an iPhone Duo driven by the `duo_control` helper: exercises 180°
    /// two-column Book Detail & Player + trailing rail clearance + rotation
    /// to 669×951 single-column `.regular`, 130° active 40pt `.division`
    /// fold-crease clearance across Book Detail & Player, and live 130° → 0°
    /// (outer 466×678 `.compact` ignoring landscape rotation) → 180° state
    /// continuity across tab, navigation stack, and playback.
    func testABookStaysOpenThroughFoldingAndTurningAnIPhoneDuo() throws {
        let duoControl = DuoControl.fromEnvironment
        try XCTSkipUnless(duoControl != nil, "Requires the duo_control host helper (DUO_CONTROL_URL)")
        let duo = try XCTUnwrap(duoControl)
        // Leave the device as the CI pass found it: open, upright.
        addTeardownBlock { @MainActor in
            duo.send(.open)
            duo.send(.portrait)
        }
        duo.send(.open)
        duo.send(.portrait)

        let app = launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.waitForWindowWidth(951), "the open Duo's inner display is 951 points wide")
        XCTAssertEqual(window.frame.height, 669, accuracy: 2)

        // Open Pride and Prejudice inside the Library tab (filtered to In Progress so no scrolling is needed).
        XCTAssertTrue(open("Library", showing: app.element("library.grid"), in: app), "Library didn't open")
        app.element("library.options").tap()
        app.menuItem("label == %@", "In Progress").tap()
        let targetBook = app.element("book.li-pride-and-prejudice")
        XCTAssertTrue(targetBook.waitForExistence(timeout: patience), "Pride and Prejudice is in the demo library")
        targetBook.tap()

        let detail = app.element("detail.play")
        let about = app.staticTexts["About"]
        let chapter2 = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chapter 2'")).firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: patience), "Book detail didn't open")
        XCTAssertTrue(about.waitForExistence(timeout: patience), "About card didn't load")
        XCTAssertTrue(chapter2.waitForExistence(timeout: patience), "Chapters didn't load")

        func trailingSafeLimit() -> CGFloat {
            let tabFrame = app.tab("Library").frame
            if tabFrame.width > 0, tabFrame.minX > window.frame.width - 140, tabFrame.height > tabFrame.width || tabFrame.minY > 80 {
                return tabFrame.minX + 1
            }
            return window.frame.maxX - 16
        }

        // 1. 180° (951×669pt): two-column Book Detail & Player + trailing rail clearance, then rotate to 669×951pt and back.
        XCTAssertLessThan(detail.frame.maxX, chapter2.frame.minX, "180° 951×669 Book Detail is two-column")
        XCTAssertLessThanOrEqual(chapter2.frame.maxX, trailingSafeLimit(), "Book Detail clears the trailing edge / vertical rail")

        detail.tap()
        let miniPlayPause = app.element("mini.playPause")
        XCTAssertTrue(miniPlayPause.waitForExistence(timeout: patience), "Mini player didn't appear")
        XCTAssertTrue(miniPlayPause.waitForLabel("Pause", timeout: 20), "playback didn't start")
        miniPlayPause.tap()
        XCTAssertTrue(miniPlayPause.waitForLabel("Play", timeout: 20), "playback didn't pause")

        app.element("mini.player").tap()
        let scrubber = app.element("player.scrubber")
        XCTAssertTrue(scrubber.waitForExistence(timeout: patience), "Player didn't open")
        XCTAssertGreaterThan(scrubber.frame.minX, window.frame.width * 0.40, "180° 951×669 Player is two-column")
        XCTAssertLessThanOrEqual(scrubber.frame.maxX, window.frame.maxX - 16, "180° Player controls are unclipped")

        duo.send(.landscapeLeft)
        XCTAssertTrue(app.waitForWindowWidth(669), "turned, the inner display is 669 points wide")
        XCTAssertEqual(window.frame.height, 951, accuracy: 2)
        XCTAssertEqual(scrubber.frame.midX, window.frame.midX, accuracy: 36, "669×951 (< 760pt) Player drops to centered single-column")

        app.element("player.dismiss").tap()
        XCTAssertTrue(scrubber.waitForNonExistence(timeout: 10))
        XCTAssertTrue(detail.waitForExistence(timeout: patience), "the book stays open when turned")
        XCTAssertLessThanOrEqual(detail.frame.maxY, about.frame.minY + 2, "669×951 (< 760pt) Book Detail drops to single-column")

        duo.send(.portrait)
        XCTAssertTrue(app.waitForWindowWidth(951), "turned back to 951×669")
        XCTAssertLessThan(detail.frame.maxX, chapter2.frame.minX, "Book Detail returns to two columns at 951×669")

        // 2. 130° (951×669pt): active 40pt .division fold-crease (x = 455.5...495.5) clearance on Book Detail & Player.
        duo.send(.partial)
        XCTAssertTrue(app.waitForWindowWidth(951), "half-closed, the inner display is still 951 points wide")
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(detail.exists, "the book stays open half-closed")
        XCTAssertGreaterThanOrEqual(detail.frame.minX, 16, "leading column clears left margin")
        XCTAssertLessThanOrEqual(detail.frame.width, 302, "leading column stays <= 300pt on left page")
        XCTAssertLessThanOrEqual(detail.frame.maxX, 456, "Book Detail leading column clears the 455.5...495.5 fold crease")
        XCTAssertGreaterThanOrEqual(chapter2.frame.minX, 495, "Book Detail trailing column starts past the 455.5...495.5 fold crease")
        XCTAssertLessThanOrEqual(chapter2.frame.maxX, trailingSafeLimit(), "Book Detail trailing column fits unclipped on right page")

        app.element("mini.player").tap()
        XCTAssertTrue(scrubber.waitForExistence(timeout: patience), "Player opens at 130°")
        XCTAssertGreaterThanOrEqual(scrubber.frame.minX, 495, "130° Player controls clear the 455.5...495.5 fold crease")
        XCTAssertLessThanOrEqual(scrubber.frame.maxX, window.frame.maxX - 16, "130° Player controls fit unclipped on right page")
        app.element("player.dismiss").tap()
        XCTAssertTrue(scrubber.waitForNonExistence(timeout: 10))

        // 3. Live fold (130° → 0°, 466×678pt outer .compact ignoring landscape-left) and re-open (0° → 180°).
        duo.send(.closed)
        XCTAssertTrue(app.waitForWindowWidth(466), "folded, the app moves to the 466-point outer display")
        XCTAssertEqual(window.frame.height, 678, accuracy: 2)
        XCTAssertTrue(detail.waitForExistence(timeout: patience), "the book stays open on the outer display")
        XCTAssertLessThanOrEqual(detail.frame.maxY, about.frame.minY + 2, "outer .compact Book Detail is single-column")
        XCTAssertTrue(app.tab("Library").isSelected, "Library tab selection survives fold to outer display")
        XCTAssertTrue(app.element("mini.player").exists, "Mini player survives fold to outer display")
        XCTAssertEqual(miniPlayPause.value as? String, "Pride and Prejudice", "loaded book survives fold")
        XCTAssertEqual(miniPlayPause.label, "Play", "paused playback state survives fold")

        duo.send(.landscapeLeft)
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        XCTAssertEqual(window.frame.width, 466, accuracy: 2, "outer 0° display ignores orient:landscape-left")
        XCTAssertLessThan(window.frame.width, window.frame.height, "outer 0° display stays portrait")
        duo.send(.portrait)

        duo.send(.open)
        XCTAssertTrue(app.waitForWindowWidth(951), "opened again, back on the inner display")
        XCTAssertTrue(detail.waitForExistence(timeout: patience), "the book stays open after opening again")
        XCTAssertLessThan(detail.frame.maxX, chapter2.frame.minX, "Book Detail restores two-column layout on re-open")
        XCTAssertTrue(app.tab("Library").isSelected, "Library tab selection survives re-open")
        XCTAssertTrue(app.element("mini.player").exists, "Mini player survives re-open")
        XCTAssertEqual(miniPlayPause.value as? String, "Pride and Prejudice", "loaded book survives re-open")
        XCTAssertEqual(miniPlayPause.label, "Play", "paused playback state survives re-open")
    }
}
