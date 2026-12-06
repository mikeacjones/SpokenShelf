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

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.demo()
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: patience), "Home didn't load the demo library")
        return app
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
}
