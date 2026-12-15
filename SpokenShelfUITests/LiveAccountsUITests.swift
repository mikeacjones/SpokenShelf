import XCTest

/// Two accounts on two real servers with different libraries: sign in to
/// both, switch between them, relaunch, remove one. Skipped unless both
/// servers are given (`scripts/live_servers.sh run` sets the variables):
/// `TEST_RUNNER_SPOKENSHELF_LIVE_URL/_USER/_PASS` and
/// `TEST_RUNNER_SPOKENSHELF_LIVE2_URL/_USER/_PASS`.
@MainActor
final class LiveAccountsUITests: XCTestCase {
    private struct Server {
        let url: String, user: String, pass: String
        /// The port, which the account's name ends with and which tells
        /// the two local servers apart.
        var port: String { url.split(separator: ":").last.map(String.init) ?? url }
    }

    private func servers() throws -> (Server, Server) {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SPOKENSHELF_LIVE_URL"], let user = env["SPOKENSHELF_LIVE_USER"], let pass = env["SPOKENSHELF_LIVE_PASS"],
              let url2 = env["SPOKENSHELF_LIVE2_URL"], let user2 = env["SPOKENSHELF_LIVE2_USER"], let pass2 = env["SPOKENSHELF_LIVE2_PASS"] else {
            throw XCTSkip("Set SPOKENSHELF_LIVE_* and SPOKENSHELF_LIVE2_* to test two accounts on two servers")
        }
        return (Server(url: url, user: user, pass: pass), Server(url: url2, user: user2, pass: pass2))
    }

    private func signIn(_ app: XCUIApplication, to server: Server) {
        let address = app.textFields["login.url"]
        XCTAssertTrue(address.waitForExistence(timeout: 15), "the sign-in screen")
        func type(_ text: String, into field: XCUIElement) {
            field.tap()
            if let existing = field.value as? String, !existing.isEmpty, existing != field.placeholderValue {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
            }
            field.typeText(text)
        }
        type(server.url, into: address)
        type(server.user, into: app.textFields["login.username"])
        let password = app.secureTextFields["login.password"]
        password.tap()
        password.typeText(server.pass)
        app.buttons["login.submit"].tap()
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 30), "signed in to \(server.url)")
    }

    private func book(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func openLibrary(_ app: XCUIApplication) {
        // Just after signing in or switching, a first tap on the tab bar
        // can be lost: tap until the library is showing.
        for _ in 0..<5 {
            app.tab("Library").tap()
            if app.element("library.grid").waitForExistence(timeout: 6) { break }
        }
        XCTAssertTrue(app.element("library.grid").exists, "the library is showing")
    }

    private func openAccounts(_ app: XCUIApplication) {
        // The tab bar can still be settling after a library loads: tap
        // until Home is showing.
        for _ in 0..<5 {
            app.tab("Home").tap()
            if app.element("home.settings").waitForExistence(timeout: 3) { break }
        }
        XCTAssertTrue(app.element("home.settings").exists, "Home is showing")
        app.element("home.settings").tap()
        app.openSettingsPage("settings.server", title: "Server")
        let accounts = app.element("settings.accounts")
        for _ in 0..<6 where !accounts.isHittable { app.swipeUp() }
        accounts.tap()
        XCTAssertTrue(app.element("accounts.add").waitForExistence(timeout: 5))
    }

    private func row(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'accounts.row' AND label CONTAINS %@", text)).firstMatch
    }

    func testTwoAccountsOnTwoServersStayApartThroughSwitchingRelaunchAndRemoval() throws {
        let (a, b) = try servers()
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-resetAccounts"]
        app.launch()

        // The first account: server A's library.
        signIn(app, to: a)
        openLibrary(app)
        XCTAssertTrue(book(app, "Pride and Prejudice").waitForExistence(timeout: 20), "server A's book")
        XCTAssertFalse(book(app, "Emma").exists)

        // A second account, on server B.
        openAccounts(app)
        app.element("accounts.add").tap()
        XCTAssertTrue(app.element("login.otherAccount").waitForExistence(timeout: 15), "the new account's sign-in screen offers the way back")
        signIn(app, to: b)
        openLibrary(app)
        XCTAssertTrue(book(app, "Emma").waitForExistence(timeout: 20), "server B's book")
        XCTAssertFalse(book(app, "Pride and Prejudice").exists, "and none of server A's")

        // Both are listed; switch back to the first.
        openAccounts(app)
        XCTAssertTrue(row(app, containing: b.port).waitForExistence(timeout: 5))
        XCTAssertEqual(row(app, containing: b.port).value as? String, "In use")
        row(app, containing: a.port).tap()
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 20))
        openLibrary(app)
        XCTAssertTrue(book(app, "Pride and Prejudice").waitForExistence(timeout: 20), "back on server A without signing in again")
        XCTAssertFalse(book(app, "Emma").exists)

        // All Accounts shows both servers' books together, and a book
        // from the other account opens there.
        openAccounts(app)
        app.element("accounts.browseAll").tap()
        XCTAssertTrue(app.element("allAccounts").waitForExistence(timeout: 10))
        XCTAssertTrue(book(app, "Pride and Prejudice").waitForExistence(timeout: 20), "server A's books")
        let emma = book(app, "Emma")
        for _ in 0..<4 where !emma.exists { app.swipeUp() }
        XCTAssertTrue(emma.waitForExistence(timeout: 20), "and server B's, in one list")
        emma.tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 30), "Emma opens, in its own account")
        openAccounts(app)
        XCTAssertEqual(row(app, containing: b.port).value as? String, "In use", "the app switched to the book's account")
        row(app, containing: a.port).tap()
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 20))
        openLibrary(app)
        XCTAssertTrue(book(app, "Pride and Prejudice").waitForExistence(timeout: 20))

        // A relaunch comes back to the account that was on screen.
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 20))
        openLibrary(app)
        XCTAssertTrue(book(app, "Pride and Prejudice").waitForExistence(timeout: 20))

        // Remove the second account; the first is untouched.
        openAccounts(app)
        row(app, containing: b.port).swipeLeft()
        app.buttons["Remove"].firstMatch.tap()
        let confirm = app.buttons["Remove Account and Its Downloads"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "removal is confirmed, naming what goes")
        confirm.tap()
        XCTAssertFalse(row(app, containing: b.port).waitForExistence(timeout: 3))
        XCTAssertTrue(row(app, containing: a.port).exists)
    }
}
