import XCTest

/// Captures the App Store screenshots from the app signed in to the local
/// screenshot server (`scripts/screenshots/server.sh`), whose library is
/// public-domain books with public-domain cover art and whose account is
/// invented, so nothing copyrighted and nobody's real library appears.
///
/// Skipped unless the server is given: `scripts/capture_screenshots.sh`
/// passes `SCREENSHOT_SERVER_URL`, `_USER` and `_PASS` (as
/// `TEST_RUNNER_…`). It only ever signs in to a server on this Mac.
///
/// Each attachment is named with a two-digit order prefix and its
/// appearance, "01-Home-light"; the script exports them to
/// `fastlane/screenshots-raw/`. The order and the three dark screenshots
/// follow `docs/listing-style.md`.
@MainActor
final class ScreenshotTests: XCTestCase {
    private struct Server {
        let url: String, user: String, password: String
    }

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        if isPad {
            XCUIDevice.shared.orientation = .portrait
        }
    }

    private func server() throws -> Server {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SCREENSHOT_SERVER_URL"], let user = env["SCREENSHOT_SERVER_USER"], let password = env["SCREENSHOT_SERVER_PASS"] else {
            throw XCTSkip("Set SCREENSHOT_SERVER_URL/USER/PASS (scripts/screenshots/server.sh run) to capture screenshots")
        }
        // Never a real library: the screenshot server is on this machine.
        let host = URL(string: url)?.host
        guard host == "127.0.0.1" || host == "localhost" else {
            throw XCTSkip("SCREENSHOT_SERVER_URL must be the local screenshot server, not \(url)")
        }
        return Server(url: url, user: user, password: password)
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        // Let covers load and animations settle.
        Thread.sleep(forTimeInterval: 2.5)
        let attachment: XCTAttachment
        if isPad {
            // On iPadOS landscape, app.screenshot() crops the unrotated portrait
            // framebuffer and pads the right edge with black. XCUIScreen.main
            // captures the full framebuffer with an EXIF orientation; bake it
            // into upright 2752 x 2064 pixels.
            let shot = XCUIScreen.main.screenshot()
            let raw = shot.image
            if raw.imageOrientation != .up {
                let format = UIGraphicsImageRendererFormat()
                format.scale = raw.scale
                let upright = UIGraphicsImageRenderer(size: raw.size, format: format).image { _ in
                    raw.draw(in: CGRect(origin: .zero, size: raw.size))
                }
                attachment = XCTAttachment(image: upright)
            } else if raw.size.width < raw.size.height {
                let targetSize = CGSize(width: raw.size.height, height: raw.size.width)
                let format = UIGraphicsImageRendererFormat()
                format.scale = raw.scale
                let upright = UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
                    ctx.cgContext.translateBy(x: targetSize.width / 2, y: targetSize.height / 2)
                    ctx.cgContext.rotate(by: -.pi / 2)
                    raw.draw(in: CGRect(x: -raw.size.width / 2, y: -raw.size.height / 2, width: raw.size.width, height: raw.size.height))
                }
                attachment = XCTAttachment(image: upright)
            } else {
                attachment = XCTAttachment(screenshot: shot)
            }
        } else {
            attachment = XCTAttachment(screenshot: app.screenshot())
        }
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func waitForLandscape(in app: XCUIApplication, timeout: TimeInterval = 10) {
        guard isPad else { return }
        let window = app.windows.firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if window.exists {
                let frame = window.frame
                if frame.width > frame.height, abs(frame.origin.x) < 1, abs(frame.origin.y) < 1 {
                    return
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
    }

    /// Launches the app. The simulator is in the light appearance (the
    /// capture script sees to that); the dark screenshots come from the
    /// app's own Appearance setting. The `-AppleInterfaceStyle` launch
    /// argument does not change what an iOS app draws.
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = extra
        app.launch()
        waitForLandscape(in: app)
        return app
    }

    private func home(_ app: XCUIApplication) {
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 30), "Home didn't load")
    }

    /// Home, Settings, Appearance.
    private func openAppearance(_ app: XCUIApplication) {
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.appearance").waitForExistence(timeout: 10))
        app.element("settings.appearance").tap()
        XCTAssertTrue(app.element("appearance.mode").waitForExistence(timeout: 10))
    }

    private func signIn(_ app: XCUIApplication, to server: Server) {
        let address = app.textFields["login.url"]
        XCTAssertTrue(address.waitForExistence(timeout: 20), "the sign-in screen (the app starts with no accounts)")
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
        password.typeText(server.password)
        app.buttons["login.submit"].tap()
        // Not the tab bar: on iPhone Duo the tabs are not one.
        XCTAssertTrue(app.element("tab.library").waitForExistence(timeout: 30), "signed in")
        // The system offers to save the password, in a panel over Home that
        // comes up a moment after the sign-in and would be in every
        // screenshot: wait for it and turn it down. Home loads beneath it,
        // so Home being there says nothing about the panel.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func panel() -> XCUIElement? {
            [springboard.buttons["Not Now"], app.buttons["Not Now"]].first { $0.exists }
        }
        // Up to twelve seconds for it to come, then tapped until it has
        // gone: a tap while it is still sliding in does nothing.
        var deadline = Date().addingTimeInterval(12)
        while panel() == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        deadline = Date().addingTimeInterval(15)
        while let notNow = panel(), Date() < deadline {
            if notNow.isHittable { notNow.tap() }
            Thread.sleep(forTimeInterval: 1.5)
        }
        XCTAssertNil(panel(), "the save-password panel is still up")
        let home = app.element("shelf.continue")
        XCTAssertTrue(home.waitForExistence(timeout: 30), "Home shows the books in progress once the library has synced")
    }

    /// A first tap on a tab bar that has only just appeared is sometimes
    /// lost: tap until the screen shows.
    private func open(_ tab: String, until identifier: String, in app: XCUIApplication) {
        let landmark = app.element(identifier)
        for _ in 0..<5 where !landmark.exists {
            app.tab(tab).tap()
            _ = landmark.waitForExistence(timeout: 6)
        }
        XCTAssertTrue(landmark.exists, "\(tab) is showing")
    }

    /// Asks for a book in a Home shelf to be downloaded, from its menu.
    private func download(_ book: XCUIElement, in app: XCUIApplication) {
        guard book.exists else { return }
        book.press(forDuration: 1.2)
        let download = app.buttons["Download"]
        if download.waitForExistence(timeout: 5) {
            download.tap()
        } else {
            // Already downloaded or on its way: close the menu.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
        }
    }

    private func tile(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let tile = app.element(id)
        for _ in 0..<8 where !(tile.exists && tile.isHittable) {
            app.scrollUp(velocity: .slow)
        }
        for _ in 0..<8 where !(tile.exists && tile.isHittable) {
            app.scrollDown(velocity: .slow)
        }
        XCTAssertTrue(tile.exists, "missing \(id)")
        return tile
    }

    private func openGenres(_ app: XCUIApplication) {
        app.element("library.options").tap()
        app.menuItem("label == %@", "Genres…").tap()
        XCTAssertTrue(app.navigationBars["Genres"].waitForExistence(timeout: 10), "the Genres sheet")
    }

    /// Scrolls the grid so the Genres sheet, whose title bar starts at
    /// `barTop`, cuts no title: its top edge (about 14 points above the
    /// bar) crosses a cover's artwork, and the grid seen beside its
    /// bottom corners shows covers or gaps. A cover's title fills its
    /// lower 40 percent.
    private func alignCovers(in app: XCUIApplication, to barTop: CGFloat) {
        let grid = app.element("library.grid")
        func cells() -> [String: CGRect] {
            var cells: [String: CGRect] = [:]
            for cell in grid.buttons.allElementsBoundByIndex where cell.frame.width > 80 && cell.frame.minY > 0 {
                cells[cell.label] = cell.frame
            }
            return cells
        }
        let frames = Array(cells().values)
        let rowTops = Set(frames.map { $0.minY.rounded() }).sorted()
        guard rowTops.count > 1, let width = frames.first?.width else { return XCTFail("the grid shows two rows") }
        let pitch = rowTops[1] - rowTops[0]
        let cellHeight = frames.map(\.height).max() ?? pitch
        let edge = barTop - 14
        // The grid shows beside the sheet's bottom corners, in the lowest
        // 35 points of the screen.
        let foot = app.frame.maxY
        func clearAtFoot(depth: CGFloat) -> Bool {
            stride(from: foot - 35, through: foot, by: 2).allSatisfy { y in
                let inCell = (y - edge + depth).truncatingRemainder(dividingBy: pitch)
                return inCell < width || inCell > cellHeight
            }
        }
        // How far into a cover the edge falls: as near 30 points as the
        // foot allows.
        let depths = stride(from: CGFloat(12), through: width * 0.55, by: 2).sorted { abs($0 - 30) < abs($1 - 30) }
        let depth = depths.first(where: clearAtFoot) ?? 30
        let wanted = edge - depth

        // A drag moves the grid a little less than the finger; `lag`
        // learns by how much.
        var lag: CGFloat = 0
        for _ in 0..<6 {
            // Aim for a row below the target, so the grid only moves up.
            guard let nearest = cells().filter({ $0.value.minY >= wanted - 6 }).min(by: { $0.value.minY < $1.value.minY }) else { break }
            let distance = nearest.value.minY - wanted
            if distance <= 6 { return }
            let drag = min(distance + lag, grid.frame.height * 0.5)
            let start = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            // Held before lifting so the grid doesn't coast.
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -drag)),
                        withVelocity: .slow, thenHoldForDuration: 0.6)
            if let after = cells()[nearest.key] { lag = max(0, drag - (nearest.value.minY - after.minY)) }
        }
        XCTAssertTrue(cells().values.contains { abs($0.minY - wanted) <= 6 }, "a row of covers lines up with the sheet's edge")
    }

    func testStoreScreenshots() throws {
        let server = try server()
        if isPad {
            XCUIDevice.shared.orientation = .landscapeLeft
        }

        // MARK: Light

        var app = launch(["-resetAccounts"])
        signIn(app, to: server)
        // Settings outlive an uninstall on a simulator (they sync through
        // iCloud's key-value store), so an earlier run that stopped half-way
        // can have left a dark theme chosen. Start from the system look.
        openAppearance(app)
        app.element("appearance.mode").buttons["System"].tap()
        tile(app, "theme.light.system").tap()
        app.terminate()

        app = launch()
        home(app)
        capture(app, "01-Home-light")

        // Downloads under way: three books asked for from Home. The
        // screenshot server's proxy slows them, so they are still coming
        // in when the list is opened.
        let nextInSeries = app.element("shelf.continueSeries")
        XCTAssertTrue(nextInSeries.waitForExistence(timeout: 10), "Home shows Continue Series")
        for index in 0..<3 { download(nextInSeries.buttons.element(boundBy: index), in: app) }
        let indicator = app.element("home.downloads")
        XCTAssertTrue(indicator.waitForExistence(timeout: 20), "unfinished downloads show on Home")
        // Long enough for each to have something in.
        Thread.sleep(forTimeInterval: 6)
        indicator.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "downloads.cancel").firstMatch.waitForExistence(timeout: 5), "the downloads list")
        capture(app, "03-Downloads-light")
        // Cancelled, so that no half-fetched book carries a paused or
        // failed mark into the screenshots that follow.
        let cancels = app.buttons.matching(identifier: "downloads.cancel")
        for _ in 0..<6 where cancels.firstMatch.exists {
            cancels.firstMatch.tap()
            Thread.sleep(forTimeInterval: 0.7)
        }
        app.buttons["Done"].firstMatch.tap()

        // The Library comes back on the scope it was last left on, here or
        // in an earlier run, so the scope is chosen, not assumed.
        open("Library", until: "library.scope", in: app)
        app.buttons["Books"].firstMatch.tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        capture(app, "04-Library-light")

        // iPad only: editorial two-column Book Detail for Treasure Island.
        if isPad {
            open("Home", until: "shelf.continue", in: app)
            let treasureIsland = app.element("shelf.continue").buttons
                .matching(NSPredicate(format: "label CONTAINS 'Treasure Island'")).firstMatch
            XCTAssertTrue(treasureIsland.waitForExistence(timeout: 10), "Treasure Island on Home's Continue shelf")
            treasureIsland.tap()
            XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 10), "Treasure Island book detail")
            XCTAssertTrue(app.staticTexts["Chapters"].waitForExistence(timeout: 10), "Treasure Island chapters loaded")
            capture(app, "05-Book-light")
            app.goBack()
            XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 10))
            open("Library", until: "library.scope", in: app)
            app.buttons["Books"].firstMatch.tap()
            XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        }

        // Two genres ticked in the half-height sheet (or toolbar popover on
        // iPad), the Library narrowed behind it. Both are the list's first
        // rows, so on the shortest screen neither needs a scroll that would
        // raise the sheet. On phones the grid is scrolled so the sheet's edge
        // cuts no titles; skip that when Genres presents as a narrow popover.
        openGenres(app)
        for genre in ["Adventure", "Children"] {
            let row = app.buttons[genre].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5) && row.isHittable, "\(genre) is in sight")
            row.tap()
            // Past the row's pressed highlight.
            Thread.sleep(forTimeInterval: 1)
        }
        let genresBar = app.navigationBars["Genres"]
        let isPopover = genresBar.frame.width < app.activeWindow.frame.width * 0.8
        if !isPopover {
            let barTop = genresBar.frame.minY
            app.buttons["Done"].firstMatch.tap()
            alignCovers(in: app, to: barTop)
            openGenres(app)
        }
        capture(app, isPad ? "06-Genres-light" : "05-Genres-light")
        // Untick both: the options are saved and synced, and would narrow
        // the Library in a later run.
        app.buttons["All Genres"].firstMatch.tap()
        app.buttons["Done"].firstMatch.tap()
        // Back to the top, to restore the full tab bar for later shots.
        if !isPopover {
            for _ in 0..<3 { app.element("library.grid").swipeDown(velocity: .fast) }
        }

        // A playlist, with its books.
        app.buttons["Lists"].firstMatch.tap()
        XCTAssertTrue(app.element("library.collections").waitForExistence(timeout: 10))
        let playlist = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Winter Evenings'")).firstMatch
        XCTAssertTrue(playlist.waitForExistence(timeout: 10), "the playlist the server script made")
        playlist.tap()
        XCTAssertTrue(app.element("list.play").waitForExistence(timeout: 10))
        capture(app, isPad ? "08-Playlist-light" : "07-Playlist-light")

        // Start again rather than back out, as below: on iPhone Duo some
        // of these screens have no back button to find.
        app.terminate()
        app = launch()
        home(app)
        open("Library", until: "library.scope", in: app)
        app.element("library.bookmarksButton").tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "bookmark.row").firstMatch.waitForExistence(timeout: 10), "bookmarks from the server")
        capture(app, isPad ? "09-Bookmarks-light" : "08-Bookmarks-light")
        app.terminate()

        // MARK: Dark

        // The themes, with the dark appearance and one dark theme chosen.
        app = launch()
        home(app)
        openAppearance(app)
        // Forced dark, so that only the dark themes are listed.
        app.element("appearance.mode").buttons["Dark"].tap()
        tile(app, "theme.dark.tokyoNight").tap()
        capture(app, isPad ? "10-Appearance-dark" : "09-Appearance-dark")
        // Back to the system's own dark look for the two that follow.
        tile(app, "theme.dark.system").tap()
        app.terminate()

        // A series part-way through: progress, the next book, ticked
        // covers. Before anything is played, so the page is all there is.
        app = launch()
        home(app)
        open("Library", until: "library.scope", in: app)
        app.buttons["Series"].firstMatch.tap()
        XCTAssertTrue(app.element("library.series").waitForExistence(timeout: 10))
        app.staticTexts["Sherlock Holmes"].firstMatch.tap()
        XCTAssertTrue(app.element("series.primary").waitForExistence(timeout: 10))
        capture(app, isPad ? "07-Series-dark" : "06-Series-dark")
        app.terminate()

        // The book last listened to, playing: the cover is at its full
        // size only while it plays. On iPad, open the trailing Chapters
        // inspector beside the two-column player.
        app = launch()
        home(app)
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 20))
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 30), "the book is playing")
        app.element("mini.player").tap()
        XCTAssertTrue(app.element("player.scrubber").waitForExistence(timeout: 10))
        if isPad {
            app.element("player.chapters").tap()
            XCTAssertTrue(app.element("chapters.close").waitForExistence(timeout: 10), "Chapters inspector opened")
        }
        capture(app, "02-Player-dark")
        if isPad, app.element("chapters.close").exists {
            app.element("chapters.close").tap()
            _ = app.element("chapters.close").waitForNonExistence(timeout: 5)
        }
        app.element("player.dismiss").tap()
        XCTAssertTrue(app.element("mini.playPause").waitForExistence(timeout: 10))
        app.element("mini.playPause").tap()

        // Settings are shared by every account on this simulator: put the
        // system appearance back for whatever runs next.
        app.tab("Home").tap()
        home(app)
        openAppearance(app)
        app.element("appearance.mode").buttons["System"].tap()
    }
}
