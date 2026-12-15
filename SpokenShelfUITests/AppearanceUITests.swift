import XCTest

/// Themes, appearance and font, driven through Settings on the demo
/// library. Each step attaches a screenshot so the look can be reviewed.
@MainActor
final class AppearanceUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        Thread.sleep(forTimeInterval: 1.0)
        let attachment = XCTAttachment(screenshot: app.activeScreenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openAppearance(_ app: XCUIApplication) {
        app.tab("Home").tap()
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.appearance").waitForExistence(timeout: 5))
        app.element("settings.appearance").tap()
        XCTAssertTrue(app.element("appearance.mode").waitForExistence(timeout: 5))
    }

    private func tile(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        let tile = app.element(id)
        var tries = 0
        while !(tile.exists && tile.isHittable) && tries < 8 {
            app.scrollUp(velocity: .slow)
            tries += 1
        }
        // A font change reflows the page, which can leave the tile above
        // the screen instead of below it.
        while !(tile.exists && tile.isHittable) && tries < 16 {
            app.scrollDown(velocity: .slow)
            tries += 1
        }
        XCTAssertTrue(tile.exists, "missing \(id)")
        return tile
    }

    func testChoosingADarkThemeAppliesEverywhereAndCanBeUndone() {
        let app = XCUIApplication.demo(appearance: "Light")
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't load")

        openAppearance(app)
        attach(app, "A1-Appearance-System")

        // Force dark: only the dark themes are offered.
        app.element("appearance.mode").buttons["Dark"].tap()
        XCTAssertFalse(app.element("theme.light.githubLight").exists)
        let dracula = tile(app, "theme.dark.dracula")
        dracula.tap()
        XCTAssertTrue(dracula.isSelected)
        XCTAssertFalse(app.element("theme.dark.system").isSelected)
        attach(app, "A2-Appearance-Dracula")

        tile(app, "font.serif").tap()
        XCTAssertTrue(app.element("font.serif").isSelected)
        attach(app, "A3-Appearance-Dracula-Serif")

        // Back out: the Settings row names the choice.
        app.goBack()
        let summary = app.element("settings.appearance")
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue((summary.value as? String ?? "").contains("Dracula"), "summary was \(String(describing: summary.value))")
        attach(app, "A4-Settings-Dracula")
        app.element("settings.done").tap()
        attach(app, "A5-Home-Dracula")

        // The player is a full-screen cover with its own background: it
        // must take the theme too.
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 10))
        app.element("mini.playPause").tap()
        app.element("mini.player").tap()
        XCTAssertTrue(app.element("player.scrubber").waitForExistence(timeout: 5))
        attach(app, "A5b-Player-Dracula")
        app.element("player.dismiss").tap()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 5))

        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        attach(app, "A6-Library-Dracula")

        app.element("library.grid").buttons.element(boundBy: 2).tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 5))
        attach(app, "A7-Book-Dracula")
        app.goBack()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 5))

        // Scrolled: books pass under the scope picker and the bar.
        app.element("library.grid").swipeUp(velocity: .slow)
        attach(app, "A8-Library-Dracula-Scrolled")

        // Back to the system look in light. The tab bar minimised on the
        // scroll; scrolling back up restores it.
        app.element("library.grid").swipeDown()
        openAppearance(app)
        app.element("appearance.mode").buttons["Light"].tap()
        XCTAssertFalse(app.element("theme.dark.dracula").exists)
        tile(app, "theme.light.solarizedLight").tap()
        attach(app, "A9-Appearance-SolarizedLight")
        tile(app, "theme.light.system").tap()
        XCTAssertTrue(app.element("theme.light.system").isSelected)
        tile(app, "font.standard").tap()
        attach(app, "A10-Appearance-Light-System")
    }

    /// A playlist's or collection's page is a plain list, and its rows
    /// are the screen's colour in every theme. They were the system's
    /// own row colour: black, in a dark theme that is not.
    func testAListsPageHasItsRowsInTheThemesColour() throws {
        let app = XCUIApplication.demo(appearance: "Light")
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't load")
        openAppearance(app)
        app.element("appearance.mode").buttons["Dark"].tap()
        tile(app, "theme.dark.dracula").tap()
        app.goBack()
        XCTAssertTrue(app.element("settings.appearance").waitForExistence(timeout: 5))
        app.element("settings.done").tap()

        app.tab("Library").tap()
        app.buttons["Lists"].firstMatch.tap()
        XCTAssertTrue(app.element("library.collections").waitForExistence(timeout: 5))
        let aList = app.descendants(matching: .any).matching(identifier: "list.collection").firstMatch
        XCTAssertTrue(aList.waitForExistence(timeout: 5))
        aList.tap()
        let play = app.element("list.play")
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        attach(app, "L1-List-Dracula")

        // The left margin of a row against the left margin of the
        // screen beside the page's title, above the rows.
        let shot = app.activeScreenshot().image
        let screen = try XCTUnwrap(Self.colour(of: shot, at: CGPoint(x: 4, y: play.frame.minY - 60)))
        let playRow = try XCTUnwrap(Self.colour(of: shot, at: CGPoint(x: 4, y: play.frame.midY)))
        let bookRow = try XCTUnwrap(Self.colour(of: shot, at: CGPoint(x: 4, y: play.frame.maxY + 60)))
        for (name, row) in [("the Play row", playRow), ("a book's row", bookRow)] {
            for (a, b) in zip(row, screen) {
                XCTAssertEqual(a, b, accuracy: 8, "\(name) is \(row), the screen \(screen)")
            }
        }
    }

    /// On iPhone Duo's outer display the clock, the toolbar and the tabs
    /// are a rail at the trailing edge, which the system reports as a
    /// safe-area inset. A shelf ends where the rail begins: beside the
    /// rail is the screen's background, not covers scrolling beneath it.
    func testHomeShelvesEndAtTheSideRail() throws {
        let app = XCUIApplication.demo(appearance: "Light")
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't load")
        let window = app.windows.firstMatch
        guard app.tab("Home").frame.minX > window.frame.midX else {
            throw XCTSkip("The tabs are a bar along the bottom, not a rail at the side")
        }
        let recent = app.element("shelf.recent")
        for _ in 0..<6 where !(recent.exists && recent.frame.maxY < window.frame.maxY - 40) {
            window.swipeUp(velocity: .slow)
        }
        XCTAssertGreaterThanOrEqual(recent.buttons.count, 3)
        let covers = recent.buttons.allElementsBoundByIndex.map(\.frame)
        let overflowing = try XCTUnwrap(
            covers.first { $0.maxX > window.frame.maxX },
            "a cover runs on past the screen's edge"
        )
        // Square covers: the middle of the cover, not of cover and title.
        let y = overflowing.minY + overflowing.width / 2
        let shot = app.activeScreenshot().image
        let edge = try XCTUnwrap(Self.colour(of: shot, at: CGPoint(x: window.frame.maxX - 3, y: y)))
        let margin = try XCTUnwrap(Self.colour(of: shot, at: CGPoint(x: 3, y: y)))
        for (a, b) in zip(edge, margin) {
            XCTAssertEqual(a, b, accuracy: 8, "beside the rail is \(edge), the screen's margin \(margin)")
        }
    }

    /// Red, green and blue (0 to 255) of the screenshot at a point.
    private static func colour(of image: UIImage, at point: CGPoint) -> [Double]? {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Flip Y for UIKit drawing so `UIImage.draw` applies `imageOrientation` and `scale`.
        context.translateBy(x: 0, y: 1)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        image.draw(at: CGPoint(x: -point.x, y: -point.y))
        UIGraphicsPopContext()
        return pixel.prefix(3).map(Double.init)
    }

    /// The choice is stored: a relaunch comes up in the chosen appearance
    /// and theme without visiting Settings.
    func testThemeSurvivesARelaunch() {
        var app = XCUIApplication.demo(appearance: "Light")
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't load")
        openAppearance(app)
        app.element("appearance.mode").buttons["Dark"].tap()
        tile(app, "theme.dark.tokyoNight").tap()
        app.terminate()

        app = XCUIApplication.demo(["-demo-keep"], appearance: "Light")
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't load")
        attach(app, "R1-Home-TokyoNight-AfterRelaunch")
        openAppearance(app)
        XCTAssertTrue(tile(app, "theme.dark.tokyoNight").isSelected)
        XCTAssertFalse(app.element("theme.light.githubLight").exists, "still forced dark")
    }

    /// A bundled font is applied across the app and its licence can be read.
    func testBundledFontAppliesAndItsLicenceIsShown() {
        let app = XCUIApplication.demo(appearance: "Light")
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't load")
        openAppearance(app)
        // With a system design chosen, the other tiles keep their own faces.
        tile(app, "font.serif").tap()
        attach(app, "F0-Appearance-Serif")
        for font in ["literata", "atkinson", "manrope"] {
            tile(app, "font.\(font)").tap()
            XCTAssertTrue(tile(app, "font.\(font)").isSelected)
            attach(app, "F0-Appearance-\(font)")
        }
        tile(app, "font.jetBrainsMono").tap()
        XCTAssertTrue(app.element("font.jetBrainsMono").isSelected)
        attach(app, "F1-Appearance-JetBrainsMono")
        tile(app, "font.iosevkaTerm").tap()
        XCTAssertTrue(tile(app, "font.iosevkaTerm").isSelected)
        XCTAssertFalse(tile(app, "font.jetBrainsMono").isSelected)
        attach(app, "F2-Appearance-IosevkaTerm")
        app.goBack()
        attach(app, "F3-Settings-IosevkaTerm")
        app.element("settings.done").tap()
        attach(app, "F4-Home-IosevkaTerm")

        app.element("home.settings").tap()
        app.openSettingsPage("settings.about", title: "About")
        let licences = app.buttons["Licences"]
        var tries = 0
        while !(licences.exists && licences.isHittable) && tries < 8 {
            app.scrollUp()
            tries += 1
        }
        licences.tap()
        XCTAssertTrue(app.element("licence.OFL-IosevkaTerm").waitForExistence(timeout: 5))
        app.element("licence.OFL-IosevkaTerm").tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'SIL Open Font License'")).firstMatch.waitForExistence(timeout: 5))
    }

    /// The system look, scrolled, in both appearances: the picker stays
    /// legible over books passing beneath it.
    func testLibraryScrollsLegiblyUnderTheBar() {
        for appearance in ["Light", "Dark"] {
            let app = XCUIApplication.demo(appearance: appearance)
            app.launch()
            XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't load")
            app.tab("Library").tap()
            XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
            app.element("library.grid").swipeUp(velocity: .slow)
            XCTAssertTrue(app.element("library.scope").exists)
            attach(app, "L-Library-Scrolled-\(appearance)")
            app.terminate()
        }
    }
}
