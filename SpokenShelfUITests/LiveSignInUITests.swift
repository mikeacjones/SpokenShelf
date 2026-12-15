import XCTest

/// Signs the app in to a real server, for checks that need a signed-in
/// phone on a simulator (the watch's account handoff, say). Skipped unless
/// the server is given, as for the unit suite's live tests:
/// `TEST_RUNNER_SPOKENSHELF_LIVE_URL`, `_USER` and `_PASS`. The app is left
/// running and signed in when the test ends.
@MainActor
final class LiveSignInUITests: XCTestCase {
    func testSignInToTheLiveServerAndLeaveTheAppRunning() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"], let user = env["SPOKENSHELF_LIVE_USER"], let pass = env["SPOKENSHELF_LIVE_PASS"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_URL/USER/PASS to sign in to a live server")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        // From no accounts, so the sign-in below is the one that happens:
        // an app already signed in to another server would otherwise pass
        // this test without ever reaching the server it names.
        app.launchArguments = ["-resetAccounts"]
        app.launch()

        let address = app.textFields["login.url"]
        XCTAssertTrue(address.waitForExistence(timeout: 15), "the sign-in screen (the app starts signed out)")
        do {
            address.tap()
            // Replace whatever a previous sign-in left in the field.
            if let existing = address.value as? String, !existing.isEmpty, existing != address.placeholderValue {
                address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
            }
            address.typeText(url)
            let username = app.textFields["login.username"]
            username.tap()
            if let existing = username.value as? String, !existing.isEmpty, existing != username.placeholderValue {
                username.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
            }
            username.typeText(user)
            let password = app.secureTextFields["login.password"]
            password.tap()
            password.typeText(pass)
            app.buttons["login.submit"].tap()
        }
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 30), "signed in and showing the library")
    }
}
