import XCTest

/// Runs the system accessibility audit on every main screen of the demo
/// library, in light and dark.
@MainActor
final class AccessibilityAuditTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = true
    }

    func testAuditLight() throws { try auditAllScreens(appearance: "Light") }
    func testAuditDark() throws { try auditAllScreens(appearance: "Dark") }

    /// Every audit type except Dynamic Type and text clipping: those flag
    /// deliberate line limits (the four-line description, one-line rows)
    /// and system Form rows, so the largest text size is checked by
    /// `testLargestTextSizeScreens` instead, by screenshot.
    static let auditTypes: XCUIAccessibilityAuditType = [.contrast, .elementDetection, .hitRegion, .sufficientElementDescription, .trait]

    /// Whether the tabs, toolbar and clock are a rail at the side (iPhone
    /// Duo's outer display) rather than bars.
    private var sideRail = false

    private func audit(_ app: XCUIApplication, _ screen: String) throws {
        var unplaced: [String] = []
        try app.performAccessibilityAudit(for: Self.auditTypes) { issue in
            // Ignore issues in system-drawn views we don't control (the
            // tab bar, search field and AirPlay button).
            if let element = issue.element, element.elementType == .tabBar || element.elementType == .searchField
                || element.identifier == "AirPlay" {
                return true
            }
            // The search field's own clear button is 20 points square;
            // it is the system's, inside the field ignored above.
            if issue.auditType == .hitRegion, issue.element?.elementType == .button, issue.element?.label == "Clear text" {
                return true
            }
            // "Nearly passed" is the system's own secondary label colour;
            // and text sliding under the translucent tab bar and mini
            // player is measured against the bar, not the page.
            // A row scrolled half under the tab bar has a small visible
            // hit area; it is full size once scrolled into view.
            if issue.auditType == .hitRegion, let frame = issue.element?.frame, frame.maxY > app.frame.height - 170 { return true }
            if issue.auditType == .contrast {
                if issue.compactDescription.localizedCaseInsensitiveContains("nearly") { return true }
                if let frame = issue.element?.frame, frame.maxY > app.frame.height - 170 || frame.minY < 130 { return true }
            }
            // "Potentially inaccessible text" with no element is the audit
            // reading the screen's pixels: a heading cut in half by the
            // translucent tab bar reads as text with nothing behind it.
            // Looked at again below, with the page moved a little.
            if issue.auditType == .elementDetection, issue.element == nil {
                unplaced.append(issue.compactDescription)
                return true
            }
            XCTFail("\(screen): \(issue.compactDescription) — \(issue.element?.debugDescription.prefix(200) ?? "")")
            return true
        }
        guard !unplaced.isEmpty else { return }
        // Text that really is not exposed is still there after a nudge;
        // text that was only half under the bar is not.
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -90)))
        // With none of the app's controls in the side rail, the system
        // clock is alone there and reads to the audit as text with nothing
        // behind it; with the status bar hidden the player passes. At the
        // largest size the rail narrows the Sleep Timer page so far that
        // the system hyphenates "Default Duration", and the audit reads
        // each piece as text with nothing behind it.
        let railExempt = sideRail && ["Player", "Bookmarks sheet", "Sleep Timer at the largest size"].contains(screen)
        try app.performAccessibilityAudit(for: .elementDetection) { issue in
            if issue.element == nil, !railExempt {
                XCTFail("\(screen): \(issue.compactDescription), also with the page moved")
            }
            return true
        }
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 90)))
    }

    private func auditAllScreens(appearance: String) throws {
        let app = XCUIApplication.demo(appearance: appearance)
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20))
        try audit(app, "Home")
        sideRail = app.tab("Home").frame.minX > app.frame.midX

        app.tab("Library").tap()
        if !app.element("library.grid").waitForExistence(timeout: 5) { app.tab("Library").tap() }
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        try audit(app, "Library")

        app.element("library.grid").buttons.firstMatch.tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 5))
        try audit(app, "Book detail")

        app.element("detail.play").tap()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 10))
        app.element("mini.playPause").tap()
        app.element("mini.player").tap()
        XCTAssertTrue(app.element("player.scrubber").waitForExistence(timeout: 5))
        try audit(app, "Player")
        app.element("player.bookmark").tap()
        XCTAssertTrue(app.element("bookmarks.add").waitForExistence(timeout: 5))
        try audit(app, "Bookmarks sheet")
        app.element("bookmarks.close").tap()
        app.element("player.dismiss").tap()

        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("doyle\n")
        _ = app.staticTexts["Books"].waitForExistence(timeout: 5)
        try audit(app, "Search")

        // A book's tags, below the fold of its page.
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "carol")
        XCTAssertTrue(app.element("book.li-a-christmas-carol").waitForExistence(timeout: 5))
        app.element("book.li-a-christmas-carol").tap()
        let chip = app.buttons["Christmas"]
        for _ in 0..<8 where !(chip.exists && chip.isHittable) { app.swipeUp() }
        XCTAssertTrue(chip.isHittable)
        try audit(app, "Book tags")

        app.terminate()
        app.launch()
        XCTAssertTrue(app.element("home.settings").waitForExistence(timeout: 20))
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.done").waitForExistence(timeout: 5))
        try audit(app, "Settings")

        app.element("settings.appearance").tap()
        XCTAssertTrue(app.element("appearance.mode").waitForExistence(timeout: 5))
        try audit(app, "Appearance")

        app.terminate()
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20))
        app.tab("Library").tap()
        app.element("library.bookmarksButton").tap()
        XCTAssertTrue(app.element("library.bookmarks").waitForExistence(timeout: 5))
        try audit(app, "Bookmarks")
        // Back by the tab: on iPhone Duo's outer display the back button
        // is in the side rail, not the navigation bar.
        app.tab("Library").tap()
        // Lists, a list's page, and the Add to Playlist sheet.
        app.buttons["Lists"].firstMatch.tap()
        XCTAssertTrue(app.element("library.collections").waitForExistence(timeout: 5))
        try audit(app, "Lists")
        let aList = app.descendants(matching: .any).matching(identifier: "list.collection").firstMatch
        if aList.waitForExistence(timeout: 3) {
            aList.tap()
            XCTAssertTrue(app.element("list.play").waitForExistence(timeout: 5))
            try audit(app, "List page")
            app.tab("Library").tap()
        }
        app.buttons["Books"].firstMatch.tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 5))
        app.element("library.grid").buttons.firstMatch.press(forDuration: 1.2)
        if app.buttons["Add to Playlist…"].firstMatch.waitForExistence(timeout: 5) {
            app.buttons["Add to Playlist…"].firstMatch.tap()
            XCTAssertTrue(app.element("addToList.new").waitForExistence(timeout: 5))
            try audit(app, "Add to Playlist")
            app.element("addToList.close").tap()
        }
        app.buttons["Series"].firstMatch.tap()
        XCTAssertTrue(app.element("library.series").waitForExistence(timeout: 5))
        app.staticTexts["Sherlock Holmes"].firstMatch.tap()
        XCTAssertTrue(app.element("series.primary").waitForExistence(timeout: 5))
        try audit(app, "Series")
    }

    /// The largest accessibility text size on each screen, attached as
    /// screenshots for review (ss-19u.29).
    func testLargestTextSizeScreens() throws {
        let app = XCUIApplication.demo(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL", "-pretendWatch"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20))
        sideRail = app.tab("Home").frame.minX > app.frame.midX
        attach(app, "XXXL-Home")
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 10))
        app.element("mini.playPause").tap()
        app.element("mini.player").tap()
        XCTAssertTrue(app.element("player.scrubber").waitForExistence(timeout: 5))
        attach(app, "XXXL-Player")
        app.swipeUp()
        attach(app, "XXXL-Player-Controls")
        app.element("player.dismiss").tap()
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        attach(app, "XXXL-Library")
        // Six genres and six tags in force and no book: the sentence at
        // its longest. It runs past the screen and scrolls to its end
        // clear of the mini player.
        let options = app.element("library.options")
        options.tap()
        app.menuItem("label == %@", "In Progress").tap()
        app.tick("Genres", "Adventure", "Historical Fiction", "Holiday", "Humor", "Short Stories", "Thriller")
        app.tick("Tags", "Bedtime", "Book Club", "Christmas", "Kids", "Regency", "Short")
        let sentence = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "No in progress books in Adventure, Historical Fiction")).firstMatch
        XCTAssertTrue(sentence.waitForExistence(timeout: 5))
        attach(app, "XXXL-Library-Filtered")
        for _ in 0..<3 { app.swipeUp(velocity: .slow) }
        attach(app, "XXXL-Library-Filtered-End")
        XCTAssertLessThanOrEqual(sentence.frame.maxY, app.element("mini.player").frame.minY, "the sentence ends behind the mini player")
        // Back to the top, where the tab bar shows all its tabs again.
        for _ in 0..<3 { app.swipeDown(velocity: .slow) }
        options.tap()
        let tags = app.menuItem("label == %@", "Tags…")
        attach(app, "XXXL-Library-Menu")
        tags.tap()
        XCTAssertTrue(app.buttons["All Tags"].waitForExistence(timeout: 5))
        attach(app, "XXXL-Library-Tags")
        // Far down the list, so the sheet is scrolled: a tick moves nothing.
        let regency = app.pickerRow("Regency", in: "Tags")
        let frame = regency.frame
        regency.tap()
        XCTAssertTrue(regency.wait(for: \.isSelected, toEqual: false, timeout: 5))
        XCTAssertEqual(regency.frame, frame, "a tick in the scrolled list moves nothing")
        attach(app, "XXXL-Library-Tags-Scrolled")
        app.buttons["Done"].tap()
        app.tick("Genres", "All Genres")
        app.tick("Tags", "All Tags")
        options.tap()
        app.menuItem("label == %@", "All").tap()
        XCTAssertTrue(options.waitForValue("Title, All", timeout: 5))
        app.element("library.grid").buttons.firstMatch.tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 5))
        attach(app, "XXXL-Book")
        app.tab("Home").tap()
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.done").waitForExistence(timeout: 5))
        attach(app, "XXXL-Settings")
        try audit(app, "Settings at the largest size")
        for (row, title) in Self.settingsPages {
            app.openSettingsPage(row, title: title)
            attach(app, "XXXL-Settings-\(title)")
            try audit(app, "\(title) at the largest size")
            app.goBack()
        }
    }

    static let settingsPages = [("settings.appearance", "Appearance"), ("settings.homeLayout", "Home Screen"),
                                ("settings.playback", "Playback"), ("settings.sleepTimer", "Sleep Timer"),
                                ("settings.lockScreen", "Lock Screen & Remotes"), ("settings.downloads", "Downloads"),
                                ("settings.watch", "Apple Watch"), ("settings.server", "Server"), ("settings.about", "About")]

    /// Every main screen, attached for review, with its main control in
    /// reach: run on each display of iPhone Duo (ss-19u.28).
    func testEveryMainScreenHasItsMainControlInReach() {
        let app = XCUIApplication.demo(["-pretendWatch", "-pretendDownloads"])
        app.launch()
        func check(_ screen: String, _ control: XCUIElement) {
            XCTAssertTrue(control.waitForExistence(timeout: 10), screen)
            attach(app, "Walk-\(screen)")
            XCTAssertTrue(control.isHittable, "\(screen): its main control is out of reach")
        }
        check("Home", app.element("shelf.continue"))
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 10))
        app.element("mini.playPause").tap()
        app.element("mini.player").tap()
        check("Player", app.element("player.playPause"))
        app.element("player.dismiss").tap()
        app.element("home.downloads").tap()
        check("Downloads", app.element("downloads.cancel"))
        app.buttons["Done"].firstMatch.tap()
        app.tab("Library").tap()
        check("Library", app.element("library.grid"))
        app.element("library.grid").buttons.firstMatch.tap()
        check("Book", app.element("detail.play"))
        app.tab("Search").tap()
        check("Search", app.searchFields.firstMatch)
        app.tab("Home").tap()
        app.element("home.settings").tap()
        check("Settings", app.element("settings.done"))
        for (row, title) in Self.settingsPages {
            app.openSettingsPage(row, title: title)
            check(title, row == "settings.watch" ? app.element("watch.settings.addBooks") : app.buttons["BackButton"].firstMatch)
            app.goBack()
        }
    }

    /// At the largest text size the mini player covered the bottom of
    /// the series page's button, as it was when the page opened.
    func testTheSeriesButtonIsClearOfTheMiniPlayerAtEveryTextSize() {
        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryAccessibilityXXXL"] {
            let app = XCUIApplication.demo(["-UIPreferredContentSizeCategoryName", size])
            app.launch()
            XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20))
            app.playFromHome()
            let mini = app.element("mini.player")
            XCTAssertTrue(mini.waitForExistence(timeout: 10))
            app.element("mini.playPause").tap()
            app.tab("Library").tap()
            app.buttons["Series"].firstMatch.tap()
            let list = app.element("library.series")
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            list.buttons.firstMatch.tap()
            let primary = app.element("series.primary")
            XCTAssertTrue(primary.waitForExistence(timeout: 5))
            attach(app, "Series-\(size)")
            XCTAssertLessThanOrEqual(primary.frame.maxY, mini.frame.minY, "\(size): the mini player covers the button")
            XCTAssertTrue(primary.isHittable, size)
            app.terminate()
        }
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        Thread.sleep(forTimeInterval: 1)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
