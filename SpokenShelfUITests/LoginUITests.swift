import XCTest

/// The sign-in screen, reached by launching without the demo library on a
/// simulator that has no saved session. Skips when one is signed in.
@MainActor
final class LoginUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testConnectionCanBeTestedAndAdvancedStartsCollapsed() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleInterfaceStyle", "Light"]
        app.launch()
        let address = app.element("login.url")
        guard address.waitForExistence(timeout: 10) else {
            throw XCTSkip("This simulator has a saved session, so the sign-in screen is not shown")
        }

        // Nothing to test until there is an address.
        XCTAssertFalse(app.element("login.url.test").isEnabled)
        XCTAssertFalse(app.element("login.localURL").exists, "Advanced starts collapsed")
        attach(app, "G1-SignIn")

        // A port nothing listens on: the test fails, in words, without
        // signing in.
        address.tap()
        address.typeText("http://127.0.0.1:9")
        XCTAssertTrue(app.element("login.url.test").isEnabled)
        app.element("login.url.test").tap()
        let result = app.element("login.url.result")
        XCTAssertTrue(result.waitForExistence(timeout: 15), "the test never reported")
        XCTAssertEqual(result.value as? String, "Not reachable")
        attach(app, "G2-SignIn-TestFailed")

        // Editing the address clears a result that no longer describes it.
        address.tap()
        address.typeText("0")
        XCTAssertFalse(result.exists)

        // Advanced opens to the local address, with its own test.
        XCTAssertEqual(app.element("login.advanced").value as? String, "Collapsed")
        app.element("login.advanced").tap()
        let local = app.element("login.localURL")
        XCTAssertTrue(local.waitForExistence(timeout: 5))
        XCTAssertTrue(app.element("login.localURL.test").exists)
        XCTAssertFalse(app.element("login.localURL.test").isEnabled)
        attach(app, "G3-SignIn-Advanced")
    }
}
