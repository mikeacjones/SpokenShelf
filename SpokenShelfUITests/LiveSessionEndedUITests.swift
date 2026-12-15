import XCTest

/// The server ends the phone's session. The listener must not be thrown
/// out to the sign-in screen: the library and downloads stay, a notice
/// says what happened, and signing in again from it carries on. Against a
/// real server (`TEST_RUNNER_SPOKENSHELF_LIVE_URL`, `_USER`, `_PASS`); the
/// ending itself is simulated with `-debugEndSession`, since a server's
/// tokens cannot be made to expire on demand.
@MainActor
final class LiveSessionEndedUITests: XCTestCase {
    func testAnEndedSessionKeepsTheLibraryAndSigningInAgainCarriesOn() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"], let user = env["SPOKENSHELF_LIVE_USER"], let pass = env["SPOKENSHELF_LIVE_PASS"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_URL/USER/PASS to run against a live server")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-resetAccounts"]
        app.launch()
        let address = app.textFields["login.url"]
        XCTAssertTrue(address.waitForExistence(timeout: 15))
        address.tap(); address.typeText(url)
        app.textFields["login.username"].tap(); app.textFields["login.username"].typeText(user)
        app.secureTextFields["login.password"].tap(); app.secureTextFields["login.password"].typeText(pass)
        app.buttons["login.submit"].tap()
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 30), "signed in")
        // After a sign-in the system may offer to save the password, in
        // a sheet over the tabs that swallows the tap; and a tap on a
        // tab that has only just appeared does not always take.
        let grid = app.element("library.grid")
        for _ in 0..<4 where !grid.exists {
            let notNow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Not Now"]
            if notNow.exists { notNow.tap() }
            if app.buttons["Not Now"].exists { app.buttons["Not Now"].tap() }
            app.tab("Library").tap()
            _ = grid.waitForExistence(timeout: 6)
        }
        XCTAssertTrue(grid.exists, "the library synced")
        let books = grid.buttons.count
        XCTAssertGreaterThan(books, 0)

        // The server ends the session; the app is opened again.
        app.terminate()
        app.launchArguments = ["-debugEndSession"]
        app.launch()
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 15), "not the sign-in screen")
        XCTAssertFalse(app.textFields["login.url"].exists)
        let notice = app.element("signInAgain.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: 10), "Home says what happened")
        app.tab("Library").tap()
        XCTAssertTrue(grid.waitForExistence(timeout: 10))
        XCTAssertEqual(grid.buttons.count, books, "the library is still here")

        // And again after another launch, with nothing simulated.
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(notice.waitForExistence(timeout: 15), "the ended session is remembered")

        // Signing in again from the notice.
        notice.tap()
        let password = app.secureTextFields["signInAgain.password"]
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["login.url"].exists, "the server and user are not asked for again")
        password.tap(); password.typeText("not-the-password")
        app.buttons["signInAgain.submit"].tap()
        XCTAssertTrue(password.waitForExistence(timeout: 10), "a wrong password stays on the sheet")
        password.tap()
        password.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + pass)
        app.buttons["signInAgain.submit"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: notice)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 30), .completed, "signed in again: the notice goes")
        XCTAssertTrue(app.element("tab.library").exists)
    }
}
