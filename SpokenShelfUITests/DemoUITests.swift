import XCTest

/// Shared helpers for UI tests on the built-in demo library: no server or
/// credentials needed. Controls are found by accessibility identifier or
/// label, never through `tabBars`, so the tests also pass on iPhone Duo,
/// where the tab bar becomes a side rail.
extension XCUIApplication {
    static func demo(_ extra: [String] = [], appearance: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"] + extra
        if let appearance { app.launchArguments += ["-AppleInterfaceStyle", appearance] }
        return app
    }

    func tab(_ name: String) -> XCUIElement {
        let byID = descendants(matching: .any).matching(identifier: "tab.\(name.lowercased())").firstMatch
        if byID.exists { return byID }
        return buttons[name].firstMatch
    }

    func element(_ identifier: String) -> XCUIElement {
        descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// The active window (on unfolded iPhone Duo, `XCUIApplication`'s own
    /// root frame/screenshot reflects the asleep outer display rather than
    /// the active 951×669 inner window).
    var activeWindow: XCUIElement {
        let win = windows.firstMatch
        return win.exists ? win : self
    }

    func activeScreenshot() -> XCUIScreenshot {
        let win = windows.firstMatch
        return win.exists ? win.screenshot() : screenshot()
    }

    /// Scrolls the frontmost floating `.form`/`.page`/`.popover` card when
    /// one is presented, otherwise the active window.
    func scrollUp(velocity: XCUIGestureVelocity = .default) {
        scrollActiveSurface(up: true, velocity: velocity)
    }

    func scrollDown(velocity: XCUIGestureVelocity = .default) {
        scrollActiveSurface(up: false, velocity: velocity)
    }

    var floatingSheetViewport: CGRect? {
        let winFrame = activeWindow.frame
        guard let modalBar = navigationBars.allElementsBoundByIndex.last(where: {
            $0.exists && $0.frame.width > 120 && $0.frame.width < winFrame.width * 0.94
        }) else { return nil }
        let modalScroller = collectionViews.allElementsBoundByIndex.last {
            $0.exists && $0.frame.height > 120 && abs($0.frame.midX - modalBar.frame.midX) < 100
        } ?? scrollViews.allElementsBoundByIndex.last {
            $0.exists && $0.frame.height > 120 && abs($0.frame.midX - modalBar.frame.midX) < 100
        }
        return modalScroller?.frame
    }

    private func scrollActiveSurface(up: Bool, velocity: XCUIGestureVelocity) {
        let win = activeWindow
        let winFrame = win.frame
        if let modalBar = navigationBars.allElementsBoundByIndex.last(where: {
            $0.exists && $0.frame.width > 120 && $0.frame.width < winFrame.width * 0.94
        }) {
            let modalScroller = collectionViews.allElementsBoundByIndex.last {
                $0.exists && $0.frame.height > 120 && abs($0.frame.midX - modalBar.frame.midX) < 100
            } ?? scrollViews.allElementsBoundByIndex.last {
                $0.exists && $0.frame.height > 120 && abs($0.frame.midX - modalBar.frame.midX) < 100
            }
            let rect = modalScroller?.frame ?? CGRect(
                x: modalBar.frame.minX,
                y: modalBar.frame.maxY,
                width: modalBar.frame.width,
                height: max(200, winFrame.height - modalBar.frame.maxY - max(modalBar.frame.minY, 40))
            )
            let startY = up ? rect.minY + rect.height * 0.75 : rect.minY + rect.height * 0.25
            let endY = up ? rect.minY + rect.height * 0.25 : rect.minY + rect.height * 0.75
            let origin = win.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: rect.midX, dy: startY))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: rect.midX, dy: endY)))
            return
        }
        if up {
            win.swipeUp(velocity: velocity)
        } else {
            win.swipeDown(velocity: velocity)
        }
    }

    func dismissOpenMenu() {
        if otherElements["PopoverDismissRegion"].exists {
            otherElements["PopoverDismissRegion"].tap()
            return
        }
        if buttons["Dismiss Context Menu"].exists {
            buttons["Dismiss Context Menu"].tap()
            return
        }
        activeWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
    }

    /// Back one page by the system's back button, which on iPhone Duo's
    /// outer display is in the side rail, not the navigation bar.
    func goBack() {
        buttons["BackButton"].firstMatch.tap()
    }

    /// Settings > Downloads > Storage.
    func openStorage() {
        element("home.settings").tap()
        openSettingsPage("settings.downloads", title: "Downloads")
        element("settings.storage").tap()
    }

    /// Opens a page from Settings' overview, scrolling down to its row.
    func openSettingsPage(_ row: String, title: String, file: StaticString = #filePath, line: UInt = #line) {
        let link = element(row)
        for _ in 0..<10 where !(link.waitForExistence(timeout: 1) && link.isHittable) { scrollUp(velocity: .slow) }
        link.tap()
        XCTAssertTrue(navigationBars[title].waitForExistence(timeout: 5), "\(row) opens \(title)", file: file, line: line)
    }

    /// A row's label and value together, as VoiceOver reads them.
    func spoken(_ identifier: String) -> String {
        let row = element(identifier)
        return "\(row.label) \(row.value as? String ?? "")"
    }

    /// Starts the first Continue book from its long-press menu, staying
    /// on Home: Home has no play button of its own. The mini player
    /// appears once the book is loaded.
    func playFromHome(file: StaticString = #filePath, line: UInt = #line) {
        element("shelf.continue").buttons.firstMatch.press(forDuration: 1.2)
        // Not the mini or full player's button, which is also labelled Play.
        let play = buttons.matching(NSPredicate(format: "label == 'Play' AND NOT (identifier ENDSWITH '.playPause')")).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5), "the book menu didn't offer Play", file: file, line: line)
        play.tap()
    }

    /// The item of the open menu whose label matches, scrolled into
    /// sight: a long menu, or any at the largest text sizes, runs to
    /// several screens and lists only the items in sight.
    func menuItem(_ format: String, _ label: String) -> XCUIElement {
        let item = buttons.matching(NSPredicate(format: format, label)).firstMatch
        let win = activeWindow
        let winFrame = win.frame
        for attempt in 0..<16 {
            if item.exists && item.isHittable { break }
            let scrollDownMenu = item.exists ? item.frame.minY < 0 : attempt >= 8
            let popup = collectionViews.allElementsBoundByIndex.last {
                $0.exists && $0.frame.width > 100 && $0.frame.width < winFrame.width * 0.94 && $0.frame.height > 100
            } ?? scrollViews.allElementsBoundByIndex.last {
                $0.exists && $0.frame.width > 100 && $0.frame.width < winFrame.width * 0.94 && $0.frame.height > 100
            }
            if let popup {
                if scrollDownMenu {
                    popup.swipeDown(velocity: .slow)
                } else {
                    popup.swipeUp(velocity: .slow)
                }
            } else if scrollDownMenu {
                win.swipeDown(velocity: .slow)
            } else {
                win.swipeUp(velocity: .slow)
            }
        }
        return item
    }

    /// The row of the open Genres or Tags sheet with this name, scrolled
    /// into sight between the sheet's title bar and its search field,
    /// after a drag opens a half-height sheet fully. Down only when the
    /// row is under the bar, so the sheet is scrolled and stays open. A
    /// row not yet in the list is sought further down: pick in its order.
    func pickerRow(_ name: String, in group: String) -> XCUIElement {
        let row = buttons[name].firstMatch, bar = navigationBars[group], field = searchFields.firstMatch
        let win = activeWindow
        let windowFrame = win.frame
        for _ in 0..<16 {
            let barFrame = bar.frame
            let isFullWidthSheet = barFrame.width > windowFrame.width * 0.8
            let searchAtBottom = field.exists && field.frame.minY >= barFrame.maxY + 80
            let top = (!searchAtBottom && field.exists && field.frame.minY >= barFrame.minY) ? field.frame.maxY : barFrame.maxY
            let bottom = searchAtBottom ? field.frame.minY : windowFrame.maxY
            if row.isHittable && row.frame.minY >= top && row.frame.maxY <= bottom { break }
            if isFullWidthSheet && barFrame.minY > windowFrame.height / 4 {
                let start = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -windowFrame.height / 4)))
            } else {
                let anchorX = barFrame.width > 0 ? barFrame.midX : windowFrame.midX
                let anchorY = min(max(top + 140, barFrame.maxY + 120), windowFrame.maxY - 80)
                let center = win.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: anchorX, dy: anchorY))
                let deltaY: CGFloat = (row.exists && row.frame.minY < top) ? 140 : -140
                center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: deltaY)))
            }
        }
        return row
    }

    /// Ticks or unticks names in the Library's Genres or Tags sheet, in
    /// the list's order, then closes it.
    func tick(_ group: String, _ names: String...) {
        element("library.options").tap()
        menuItem("label == %@", "\(group)…").tap()
        for name in names { pickerRow(name, in: group).tap() }
        buttons["Done"].tap()
    }
}

@MainActor
final class DemoUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func launchHome(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.demo(extra)
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Home didn't show the Continue shelf")
        return app
    }

    func testResumeFromHomeShowsTheMiniPlayer() {
        let app = launchHome()
        app.playFromHome()
        let mini = app.element("mini.playPause")
        XCTAssertTrue(mini.waitForExistence(timeout: 10), "mini player didn't appear")
        XCTAssertTrue(mini.waitForLabel("Pause", timeout: 10), "playback didn't start")
        app.tab("Library").tap()
        XCTAssertTrue(app.element("mini.playPause").exists, "mini player survives a tab switch")
        mini.tap()
        // Generous: a loaded CI runner has taken longer than five seconds
        // to reflect the pause.
        XCTAssertTrue(mini.waitForLabel("Play", timeout: 20), "pausing from the mini player didn't show Play")
    }

    func testPlayerScrubChapterSpeedAndDismiss() {
        let app = launchHome()
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 10))
        app.element("mini.player").tap()
        let scrubber = app.element("player.scrubber")
        XCTAssertTrue(scrubber.waitForExistence(timeout: 5), "player didn't open")

        // Scrub within the chapter.
        // The bar is the top 32 points of the scrubber; the times and the
        // chapter/book switch are below it.
        let start = scrubber.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0)).withOffset(CGVector(dx: 0, dy: 16))
        start.press(forDuration: 0.1, thenDragTo: scrubber.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0)).withOffset(CGVector(dx: 0, dy: 16)))

        // A sideways drag that starts on the times, just under the bar,
        // does not close the player.
        let onTimes = scrubber.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0)).withOffset(CGVector(dx: 0, dy: 52))
        onTimes.press(forDuration: 0.1, thenDragTo: scrubber.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0)).withOffset(CGVector(dx: 0, dy: 52)))
        XCTAssertTrue(scrubber.waitForExistence(timeout: 2) && scrubber.isHittable, "the player is still open")

        // Switch the bar to the whole book and back: the label follows.
        XCTAssertEqual(scrubber.label, "Chapter position")
        // A two-segment control: each segment names a scope and the selected
        // one is what the bar covers now.
        let scope = app.segmentedControls["player.scope"]
        XCTAssertTrue(scope.buttons["Chapter"].isSelected, "the control shows the current scope")
        scope.buttons["Book"].tap()
        XCTAssertTrue(scrubber.waitForLabel("Position", timeout: 3), "the bar covers the whole book")
        XCTAssertTrue(scope.buttons["Book"].isSelected)
        scope.buttons["Chapter"].tap()
        XCTAssertTrue(scrubber.waitForLabel("Chapter position", timeout: 3))

        // Change chapter.
        app.element("player.chapters").tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chapter 2'")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        second.tap()
        if app.element("chapters.close").exists {
            app.element("chapters.close").tap()
        }

        // Change speed.
        app.element("player.speed").tap()
        let preset = app.buttons["1.5×"]
        XCTAssertTrue(preset.waitForExistence(timeout: 5))
        preset.tap()
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.element("player.speed").waitForValue("1.5×", timeout: 5))

        app.element("player.dismiss").tap()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 5))
    }

    /// Home has no player of its own: the loaded book is the first
    /// Continue item and the mini player is the only transport.
    func testHomeHasNoPlayerOfItsOwn() {
        let app = launchHome()
        XCTAssertFalse(app.element("home.resume").exists)
        XCTAssertFalse(app.element("home.now").exists)

        app.playFromHome()
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 10), "playback didn't start")
        XCTAssertTrue(app.element("shelf.continue").exists)
        XCTAssertFalse(app.element("home.resume").exists)
        XCTAssertFalse(app.element("player.scrubber").exists, "playing from the menu does not open the player")
        app.element("mini.playPause").tap()
        let attachment = XCTAttachment(screenshot: app.activeScreenshot())
        attachment.name = "H1-Home-Loaded"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// In the note editor that a tap on a row in edit mode opens:
    /// replaces the note and saves.
    private func replaceNote(in app: XCUIApplication, with note: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["Note"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "tapping a row in edit mode edits its note", file: file, line: line)
        // At the field's trailing edge, so the cursor is after the text
        // there: a tap in the middle of a wide field lands inside the
        // text, and the deletes then clear only what is before it.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        let existing = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count) + note)
        // The alert moves as the keyboard comes up, and a tap made while
        // it is moving misses Save: tap until the alert has gone.
        for _ in 0..<3 where field.exists {
            app.buttons["Save"].tap()
            _ = field.waitForNonExistence(timeout: 3)
        }
        XCTAssertFalse(field.exists, "Save closes the note editor", file: file, line: line)
    }

    /// Bookmarks can be found: added from the player's sheet, listed in
    /// Library, found from Search, and each of those plays from there.
    func testBookmarksAreAddedListedSearchedAndPlayed() {
        let app = launchHome()
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 10))
        app.element("mini.player").tap()
        let button = app.element("player.bookmark")
        XCTAssertTrue(button.waitForExistence(timeout: 5), "player didn't open")

        // Tap shows the sheet, whose primary action adds one.
        button.tap()
        let add = app.element("bookmarks.add")
        XCTAssertTrue(add.waitForExistence(timeout: 5), "the bookmarks sheet has Add Bookmark")
        let rows = app.descendants(matching: .any).matching(identifier: "bookmark.row")
        let before = rows.count
        add.tap()
        let grew = NSPredicate { _, _ in rows.count == before + 1 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: grew, object: nil)], timeout: 5), .completed,
                       "the new bookmark is listed")
        let row = rows.firstMatch

        // Give it a note through Edit, with no swipe or long press.
        app.buttons["Edit"].firstMatch.tap()
        row.tap()
        replaceNote(in: app, with: "Zanzibar passage")
        app.buttons["Done"].firstMatch.tap()
        // A row is one element whose label starts with its note.
        let noted = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Zanzibar passage'")).firstMatch
        XCTAssertTrue(noted.waitForExistence(timeout: 5), "the note was saved")
        app.element("bookmarks.close").tap()

        // A long press adds one at once, while the finger is still down,
        // and does not open the sheet. (Held for a second: the message is
        // shown from the half-second mark and would be gone again after a
        // much longer hold.)
        button.press(forDuration: 1.0)
        XCTAssertTrue(app.staticTexts["Bookmark added"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.element("bookmarks.add").exists, "the long press is not also a tap")
        // Just over half a second is a hold too: 0.6 to 0.7 s used to
        // open the sheet.
        app.element("player.skipForward").tap()
        button.press(forDuration: 0.65)
        XCTAssertTrue(app.staticTexts["Bookmark added"].waitForExistence(timeout: 5), "0.65 s is a hold")
        XCTAssertFalse(app.element("bookmarks.add").exists, "a short hold is not a tap")
        // And a quarter of a second is a tap.
        button.press(forDuration: 0.25)
        XCTAssertTrue(app.element("bookmarks.add").waitForExistence(timeout: 5), "0.25 s is a tap")
        app.element("bookmarks.close").tap()
        // And the next tap is a tap.
        button.tap()
        XCTAssertTrue(app.element("bookmarks.add").waitForExistence(timeout: 5), "a tap after a long press opens the sheet")

        // Deleting every bookmark while editing leaves edit mode, so a
        // bookmark added next is a row to tap, not one stuck with a
        // delete control.
        while rows.count > 1 {
            rows.firstMatch.swipeLeft()
            let delete = app.buttons["Delete"].firstMatch
            guard delete.waitForExistence(timeout: 3) else { break }
            delete.tap()
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !delete.exists }, object: nil)], timeout: 3)
        }
        app.buttons["Edit"].firstMatch.tap()
        // The list's own delete control at the row's leading edge, then
        // its confirmation.
        rows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 22, dy: 0)).tap()
        let confirm = app.buttons["Delete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "the delete control asks to confirm")
        confirm.tap()
        XCTAssertTrue(app.element("bookmarks.empty").waitForExistence(timeout: 5), "every bookmark deleted")
        app.element("bookmarks.addFirst").tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Edit"].firstMatch.exists, "edit mode ended with the last row: the button says Edit, not Done")
        // Put the noted bookmark back for the rest of the test.
        app.buttons["Edit"].firstMatch.tap()
        rows.firstMatch.tap()
        replaceNote(in: app, with: "Zanzibar passage")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(noted.waitForExistence(timeout: 5))
        app.element("bookmarks.close").tap()
        // Paused, so that playing from a bookmark later is visible.
        app.element("player.playPause").tap()
        XCTAssertTrue(app.element("player.playPause").waitForLabel("Play", timeout: 10))
        app.buttons["Close player"].firstMatch.tap()

        // Library lists them.
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.bookmarksButton").waitForExistence(timeout: 5), "Library's top bar has Bookmarks")
        app.element("library.bookmarksButton").tap()
        XCTAssertTrue(app.element("library.bookmarks").waitForExistence(timeout: 5))
        XCTAssertTrue(noted.waitForExistence(timeout: 5), "Library lists the bookmark")

        // Search finds the note, and tapping the result plays from there.
        app.tab("Search").tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("zanz")
        let found = app.element("search.bookmark")
        XCTAssertTrue(found.waitForExistence(timeout: 5), "Search has a Bookmarks section")
        found.tap()
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 20), "the bookmark plays")
    }

    /// The Home Screen quick actions, started the way a cold launch from
    /// the icon's menu starts them. (A test cannot press the icon.)
    func testQuickActionsOpenWhatTheyName() {
        var app = XCUIApplication.demo(["-quickAction", "bookmarks"])
        app.launch()
        XCTAssertTrue(app.element("library.bookmarks").waitForExistence(timeout: 20), "Bookmarks opens the list of bookmarks")
        XCTAssertTrue(app.navigationBars["Bookmarks"].exists)
        app.terminate()

        app = XCUIApplication.demo(["-quickAction", "downloads"])
        app.launch()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 20), "Downloads opens the downloaded books")
        app.terminate()

        app = XCUIApplication.demo(["-quickAction", "search"])
        app.launch()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20), "Search opens the Search tab")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "with the field ready to type in")
        app.terminate()

        // Resume with nothing listened to yet in this launch's fresh demo
        // state plays the book the demo left off in, or just opens Home.
        app = XCUIApplication.demo(["-quickAction", "resume"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20), "Resume leaves the app on Home")
        XCTAssertFalse(app.alerts.firstMatch.exists, "and shows no error")
    }

    /// A playlist: made from a book's menu, added to from another book,
    /// listed in Library, renamed, and played through Up Next.
    func testPlaylistIsMadeFilledRenamedAndPlayed() {
        let app = launchHome()
        makePlaylist(in: app, named: "Night Drive")

        // A second book, added to the playlist that now exists.
        let second = app.element("library.grid").buttons.element(boundBy: 1)
        second.press(forDuration: 1.2)
        app.buttons["Add to Playlist…"].firstMatch.tap()
        let row = app.descendants(matching: .any).matching(identifier: "addToList.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the playlist is offered")
        row.tap()
        XCTAssertTrue(row.waitForValue("Contains this book", timeout: 3))
        app.element("addToList.close").tap()

        // Library lists it, under Playlists.
        app.buttons["Lists"].firstMatch.tap()
        XCTAssertTrue(app.element("library.collections").waitForExistence(timeout: 5))
        let listed = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Night Drive' AND label CONTAINS '2 books'")).firstMatch
        XCTAssertTrue(listed.waitForExistence(timeout: 5), "Night Drive, 2 books")
        listed.tap()
        XCTAssertTrue(app.element("list.play").waitForExistence(timeout: 5))

        // Rename it.
        app.element("list.more").tap()
        app.buttons["Rename"].firstMatch.tap()
        let field = app.textFields["Name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(" Home")
        app.buttons["Save"].tap()
        XCTAssertTrue(app.navigationBars["Night Drive Home"].waitForExistence(timeout: 5))

        // Play: the first book plays and the other waits in Up Next.
        app.element("list.play").tap()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 15), "the list plays")
        app.tab("Home").tap()
        XCTAssertTrue(app.staticTexts["Up Next"].waitForExistence(timeout: 10), "the rest of the list is in Up Next")
    }

    /// Made with no connection, a playlist exists at once and says it is
    /// waiting to be saved.
    func testPlaylistMadeOfflineWaitsToSync() {
        // Online once, so there is a library to make a playlist from.
        var app = launchHome()
        app.terminate()
        app = XCUIApplication.demo(["-demo-keep", "-demo-offline"])
        app.launch()
        XCTAssertTrue(app.element("home.offline").waitForExistence(timeout: 15), "offline")
        makePlaylist(in: app, named: "Offline Mix")
        app.buttons["Lists"].firstMatch.tap()
        let listed = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Offline Mix' AND label CONTAINS 'Waiting to sync'")).firstMatch
        XCTAssertTrue(listed.waitForExistence(timeout: 5), "listed, and waiting")
        listed.tap()
        XCTAssertTrue(app.element("list.state").waitForExistence(timeout: 5))
        app.element("list.state").tap()
        XCTAssertTrue(app.staticTexts["Waiting to Sync"].waitForExistence(timeout: 5), "tapping the line explains it")
    }

    /// From Library: the first book's menu, Add to Playlist, New Playlist.
    private func makePlaylist(in app: XCUIApplication, named name: String) {
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        app.element("library.grid").buttons.firstMatch.press(forDuration: 1.2)
        let add = app.buttons["Add to Playlist…"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5), "the book menu offers Add to Playlist")
        add.tap()
        XCTAssertTrue(app.element("addToList.new").waitForExistence(timeout: 5))
        app.element("addToList.new").tap()
        let field = app.textFields["Name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(name)
        app.buttons["Create"].tap()
        XCTAssertFalse(app.element("addToList.new").waitForExistence(timeout: 2), "the sheet closes when the playlist is made")
    }

    /// Transcribe puts the passage into a bookmark's note. The simulator
    /// has no speech model, so the recogniser is a scripted one; what is
    /// tested is the path around it. A book that is not downloaded offers
    /// the download first.
    func testTranscribingABookmarkFillsItsNoteAndNeedsTheDownload() {
        let app = XCUIApplication.demo(["-scriptedSpeech"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20))
        app.playFromHome()
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 10))
        app.element("mini.playPause").tap()
        app.element("mini.player").tap()
        let button = app.element("player.bookmark")
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        XCTAssertTrue(app.element("bookmarks.add").waitForExistence(timeout: 5))
        app.element("bookmarks.add").tap()
        let row = app.descendants(matching: .any).matching(identifier: "bookmark.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        // Playing a book downloads it (the demo copies it from the app).
        // Whether that has ended, is under way or has not begun, the
        // passage arrives without asking twice.
        row.press(forDuration: 1.2)
        let transcribe = app.buttons["Transcribe"].firstMatch
        XCTAssertTrue(transcribe.waitForExistence(timeout: 5), "the row's menu offers Transcribe")
        transcribe.tap()
        if app.staticTexts["Download to Transcribe?"].waitForExistence(timeout: 2) { app.buttons["Download Book"].tap() }
        let noted = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'It is a truth universally acknowledged.'")).firstMatch
        XCTAssertTrue(noted.waitForExistence(timeout: 20), "the passage is in the note")
    }

    /// A fresh demo at Library > Bookmarks, where no book is downloaded:
    /// its first row, held until its menu opens.
    private func pressFirstBookmark(in app: XCUIApplication) -> XCUIElement {
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20))
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.bookmarksButton").waitForExistence(timeout: 10))
        app.element("library.bookmarksButton").tap()
        let row = app.descendants(matching: .any).matching(identifier: "bookmark.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.2)
        return row
    }

    private func waitForTranscript(in row: XCUIElement) -> XCTWaiter.Result {
        let transcribed = NSPredicate(format: "label CONTAINS 'It is a truth universally acknowledged.'")
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: transcribed, object: row)], timeout: 30)
    }

    /// Taking the offered download is enough: the bookmark is transcribed
    /// when the book has arrived.
    func testDownloadToTranscribeTranscribesWhenTheBookHasArrived() {
        let app = XCUIApplication.demo(["-scriptedSpeech"])
        let row = pressFirstBookmark(in: app)
        app.buttons["Transcribe"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Download to Transcribe?"].waitForExistence(timeout: 5))
        app.buttons["Download Book"].tap()
        XCTAssertEqual(waitForTranscript(in: row), .completed, "transcribed without asking again")
    }

    /// The note editor's alert cannot be followed by the download dialog,
    /// so its button is the offer. It used to read Transcribe Passage
    /// there, and do nothing.
    func testTheNoteEditorOffersTheDownloadAndTranscribesWhenTheBookHasArrived() {
        let app = XCUIApplication.demo(["-scriptedSpeech"])
        let row = pressFirstBookmark(in: app)
        app.buttons["Edit Note"].firstMatch.tap()
        let offer = app.alerts.buttons["Download to Transcribe"].firstMatch
        XCTAssertTrue(offer.waitForExistence(timeout: 5))
        offer.tap()
        XCTAssertEqual(waitForTranscript(in: row), .completed)
    }

    /// After a jump the mini player offers the way back as a button of its
    /// own; a tap on the rest of the bar still opens the player.
    func testMiniPlayerUndoIsItsOwnButtonAndTheBarStillOpensThePlayer() {
        let app = launchHome()
        // Playing from a bookmark of another book is a jump from where
        // that book stood.
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.bookmarksButton").waitForExistence(timeout: 10))
        app.element("library.bookmarksButton").tap()
        let rows = app.descendants(matching: .any).matching(identifier: "bookmark.row")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        rows.element(boundBy: rows.count - 1).tap()
        let mini = app.element("mini.player")
        XCTAssertTrue(mini.waitForExistence(timeout: 15))
        let undo = app.element("mini.undo")
        guard undo.waitForExistence(timeout: 5) else {
            // The demo's bookmarks sit within a minute of where its books
            // stand, and a move that small is not offered back: nothing to
            // test, but the bar must still open the player.
            mini.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).tap()
            XCTAssertTrue(app.element("player.scrubber").waitForExistence(timeout: 5))
            return
        }
        mini.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).tap()
        XCTAssertTrue(app.element("player.scrubber").waitForExistence(timeout: 5), "a tap on the title opens the player, not the undo")
        app.buttons["Close player"].firstMatch.tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "the undo is still offered")
        undo.tap()
        XCTAssertFalse(undo.waitForExistence(timeout: 3), "and one tap on it takes the jump back")
        XCTAssertFalse(app.element("player.scrubber").exists)
    }

    /// At the largest text size the undo showed only "…": the bar does not
    /// grow, so its text stops growing and the time is kept whole.
    func testMiniPlayerUndoShowsItsTimeAtTheLargestTextSize() {
        let app = XCUIApplication.demo(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        app.launch()
        app.playFromHome()
        let mini = app.element("mini.player")
        XCTAssertTrue(mini.waitForExistence(timeout: 15))
        mini.tap()
        let chapters = app.element("player.chapters")
        for _ in 0..<4 where !chapters.waitForExistence(timeout: 2) || !chapters.isHittable { app.scrollUp() }
        chapters.tap()
        // The demo's book stands in its second chapter: back to the first
        // is a jump of more than a minute, which is offered back.
        let first = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chapter 1'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        if app.element("chapters.close").exists {
            app.element("chapters.close").tap()
        }
        app.buttons["Close player"].firstMatch.tap()
        let undo = app.element("mini.undo")
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertTrue(undo.label.hasPrefix("Back to "))
        XCTAssertGreaterThan(undo.frame.width, 80, "wide enough for the arrow and a time")
        XCTAssertTrue(mini.frame.contains(undo.frame), "inside the bar")
        XCTAssertGreaterThanOrEqual(undo.frame.height, 44)
        // Taking a jump back is a jump too, so the capsule then offers
        // the way forward again, with another time.
        let before = undo.label
        undo.tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !undo.exists || undo.label != before }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 5), .completed, "a tap on it takes the jump back")
    }

    /// The Bookmarks control times its own touch. It must not keep a drag
    /// that starts on it from scrolling the player (which scrolls at the
    /// largest text sizes) or from swiping the player away.
    func testADragStartingOnTheBookmarksControlStillScrollsAndDismisses() {
        let app = XCUIApplication.demo(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        app.launch()
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 15))
        app.element("mini.player").tap()
        let control = app.element("player.bookmark")
        for _ in 0..<4 where !control.waitForExistence(timeout: 2) || !control.isHittable { app.scrollUp() }
        XCTAssertTrue(control.isHittable)
        let before = control.frame.midY
        let start = control.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 220)))
        XCTAssertFalse(app.element("bookmarks.add").exists, "a drag is not a tap")
        XCTAssertFalse(app.staticTexts["Bookmark added"].exists, "nor a hold")
        XCTAssertTrue(!control.exists || abs(control.frame.midY - before) > 40, "the drag moved the player (it scrolled, or began to leave)")
    }

    /// At the largest text sizes Home shows one book to a row: side by
    /// side under fixed-width covers, titles had a few letters a line.
    func testHomeShowsOneBookPerRowAtTheLargestTextSize() {
        let app = XCUIApplication.demo(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        app.launch()
        let shelf = app.element("shelf.continue")
        XCTAssertTrue(shelf.waitForExistence(timeout: 15))
        let books = shelf.buttons
        XCTAssertGreaterThanOrEqual(books.count, 2)
        let first = books.element(boundBy: 0).frame, second = books.element(boundBy: 1).frame
        XCTAssertGreaterThanOrEqual(second.minY, first.maxY - 1, "the second book is under the first, not beside it")
        let window = app.windows.firstMatch.frame, tabs = app.tab("Home").frame
        let contentWidth = tabs.minX > window.midX ? tabs.minX : window.width
        if contentWidth > 808 {
            XCTAssertLessThanOrEqual(first.width, 764, "centered readable list column <= 760pt on wide canvases")
            XCTAssertGreaterThanOrEqual(first.width, 700)
        } else {
            XCTAssertGreaterThan(first.width, contentWidth * 0.8, "and a row is the width of the screen")
        }
        // A row still opens its book.
        books.element(boundBy: 0).tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 10))
    }

    /// Covers or a list, from a button in sight on Home and in the
    /// Library, each remembering its own choice.
    func testHomeAndTheLibrarySwitchBetweenCoversAndAList() {
        let app = XCUIApplication.demo()
        app.launch()
        let shelf = app.element("shelf.continue")
        XCTAssertTrue(shelf.waitForExistence(timeout: 15))
        // The width beside the tabs where they are a rail at the side
        // (iPhone Duo's outer display), else the window's.
        let window = app.windows.firstMatch.frame, tabs = app.tab("Home").frame
        let width = tabs.minX > window.midX ? tabs.minX : window.width
        func frames() -> (CGRect, CGRect) { (shelf.buttons.element(boundBy: 0).frame, shelf.buttons.element(boundBy: 1).frame) }
        XCTAssertGreaterThanOrEqual(shelf.buttons.count, 2)
        var (first, second) = frames()
        XCTAssertEqual(first.minY, second.minY, accuracy: 2, "covers sit side by side")
        if width >= 520 {
            XCTAssertGreaterThanOrEqual(first.width, 175, "wide-canvas shelf covers ramp from 176 to 196pt")
            XCTAssertLessThanOrEqual(first.width, 197, "wide-canvas shelf covers cap at 196pt")
        } else {
            XCTAssertGreaterThan(first.width, width * 0.35, "and are large")
        }
        // Whole covers plus a trailing cover peeking off the edge, on any width.
        let recent = app.element("shelf.recent")
        if recent.exists, recent.buttons.count >= 3 {
            if width < 520 {
                let third = recent.buttons.element(boundBy: 2).frame
                XCTAssertLessThan(third.minX, width - 24, "the third cover shows enough to say the shelf scrolls")
                XCTAssertGreaterThan(third.maxX, width, "and is not all on screen")
            } else {
                let visibleCovers = recent.buttons.allElementsBoundByIndex.map(\.frame)
                if visibleCovers.contains(where: { $0.maxX > width }) {
                    XCTAssertTrue(
                        visibleCovers.contains { $0.minX < width - 20 && $0.maxX > width },
                        "a trailing cover peeks across the edge so the shelf visibly scrolls"
                    )
                }
            }
        }

        let toggle = app.element("books.layout")
        XCTAssertEqual(toggle.label, "Show as list")
        toggle.tap()
        XCTAssertTrue(toggle.waitForLabel("Show as covers", timeout: 3))
        (first, second) = frames()
        XCTAssertGreaterThanOrEqual(second.minY, first.maxY - 1, "as a list, the second book is under the first")
        if width > 808 {
            XCTAssertLessThanOrEqual(first.width, 764, "centered readable list column <= 760pt on wide canvases")
            XCTAssertGreaterThanOrEqual(first.width, 700)
        } else {
            XCTAssertGreaterThan(first.width, width * 0.8)
        }

        // The Library keeps a choice of its own, and it is still covers.
        app.tab("Library").tap()
        let grid = app.element("library.grid")
        XCTAssertTrue(grid.waitForExistence(timeout: 10))
        let libraryToggle = app.element("books.layout")
        XCTAssertEqual(libraryToggle.label, "Show as list")
        libraryToggle.tap()
        XCTAssertTrue(libraryToggle.waitForLabel("Show as covers", timeout: 3))
        XCTAssertFalse(grid.exists, "the grid gives way to a list")

        // Both are remembered across a launch.
        app.terminate()
        let again = XCUIApplication.demo(["-demo-keep"])
        again.launch()
        XCTAssertTrue(again.element("shelf.continue").waitForExistence(timeout: 15))
        XCTAssertEqual(again.element("books.layout").label, "Show as covers")
        again.element("books.layout").tap()
        again.tab("Library").tap()
        XCTAssertTrue(again.element("books.layout").waitForLabel("Show as covers", timeout: 5))
        again.element("books.layout").tap()
    }

    /// A book's match is fixed from its menu: search, pick a result,
    /// leave out a series, apply, and the book shows its new title.
    func testFixingABooksMatchFromItsMenu() {
        // Without permission to change books, the menu does not offer it.
        let plain = XCUIApplication.demo()
        plain.launch()
        XCTAssertTrue(plain.element("shelf.continue").waitForExistence(timeout: 15))
        plain.element("shelf.continue").buttons.firstMatch.press(forDuration: 1.2)
        XCTAssertTrue(plain.buttons["Add to Playlist…"].waitForExistence(timeout: 5))
        XCTAssertFalse(plain.buttons["Fix Match…"].exists)
        plain.terminate()

        let app = XCUIApplication.demo(["-demo-editing"])
        app.launch()
        let shelf = app.element("shelf.continue")
        XCTAssertTrue(shelf.waitForExistence(timeout: 15))
        // The three-dot menu on the book's page offers it too.
        shelf.buttons.firstMatch.tap()
        XCTAssertTrue(app.element("detail.more").waitForExistence(timeout: 10))
        app.element("detail.more").tap()
        XCTAssertTrue(app.buttons["Fix Match…"].waitForExistence(timeout: 5), "the page's More menu offers it")
        app.buttons["Fix Match…"].tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        app.goBack()

        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        shelf.buttons.firstMatch.press(forDuration: 1.2)
        let fix = app.buttons["Fix Match…"]
        XCTAssertTrue(fix.waitForExistence(timeout: 5), "the long-press menu offers it")
        fix.tap()
        let title = app.textFields["match.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertFalse((title.value as? String ?? "").isEmpty, "the book's title is filled in")
        app.element("match.search").tap()
        let results = app.descendants(matching: .any).matching(identifier: "match.result")
        XCTAssertTrue(results.firstMatch.waitForExistence(timeout: 10))
        results.firstMatch.tap()
        let apply = app.element("match.apply")
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        // The series are below the other fields.
        let series = app.switches.matching(identifier: "match.series")
        for _ in 0..<5 where series.count < 2 { app.scrollUp() }
        XCTAssertEqual(series.count, 2, "each series the result names is its own line")
        // Leave the second series out.
        series.element(boundBy: 1).switches.firstMatch.tap()
        apply.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'The Complete Edition'")).firstMatch.waitForExistence(timeout: 15),
                      "the book shows its new title")
        XCTAssertFalse(app.element("match.apply").exists, "and the sheet has closed")
    }

    /// A book's tags are edited from its page's menu: add one the library
    /// has, add one by typing a known name in other letters, create one,
    /// take one off, and leave a new one in the field when tapping Done.
    func testEditingABooksTags() {
        let plain = XCUIApplication.demo()
        plain.launch()
        openEmma(in: plain)
        plain.element("detail.more").tap()
        XCTAssertTrue(plain.buttons["Add to Playlist…"].waitForExistence(timeout: 5))
        XCTAssertFalse(plain.buttons["Edit Tags…"].exists, "not without permission to change books")
        plain.terminate()

        let app = XCUIApplication.demo(["-demo-editing"])
        app.launch()
        openEmma(in: app)
        app.element("detail.more").tap()
        XCTAssertTrue(app.buttons["Edit Tags…"].waitForExistence(timeout: 5))
        app.buttons["Edit Tags…"].tap()
        let field = app.textFields["tags.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.element("tags.done").isEnabled, "nothing changed yet")
        app.buttons.matching(NSPredicate(format: "label == 'Book Club' AND selected == true")).firstMatch.tap()
        field.tap()
        field.typeText("book club\n")
        XCTAssertFalse(app.element("tags.done").isEnabled, "taken off and put back is no change")

        let kids = app.buttons["Kids"]
        for _ in 0..<6 where !(kids.exists && kids.isHittable) { app.scrollUp(velocity: .slow) }
        kids.tap()
        for _ in 0..<6 where !(field.exists && field.isHittable) { app.scrollDown(velocity: .slow) }
        field.tap()
        field.typeText("road trip\n")
        field.tap()
        field.typeText("Sunday Listening")
        app.element("tags.add").tap()
        let toListen = app.buttons.matching(NSPredicate(format: "label == 'To Listen' AND selected == true")).firstMatch
        for _ in 0..<6 where !(toListen.exists && toListen.isHittable) { app.scrollDown(velocity: .slow) }
        toListen.tap()
        for _ in 0..<4 where !(field.exists && field.isHittable) { app.scrollDown(velocity: .slow) }
        field.tap()
        field.typeText("Rainy Days")
        app.element("tags.done").tap()

        XCTAssertTrue(field.waitForNonExistence(timeout: 15), "the sheet has closed")
        let chip = app.buttons["Rainy Days"]
        for _ in 0..<8 where !(chip.exists && chip.isHittable) { app.scrollUp() }
        for tag in ["Book Club", "Kids", "Road Trip", "Sunday Listening", "Rainy Days"] {
            XCTAssertTrue(app.buttons[tag].waitForExistence(timeout: 10), "missing \(tag)")
        }
        XCTAssertFalse(app.buttons["To Listen"].exists)
        XCTAssertFalse(app.buttons["road trip"].exists, "typed in other letters, added as the library has it")
    }

    private func openEmma(in app: XCUIApplication) {
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 20))
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Emma")
        XCTAssertTrue(app.element("book.li-emma").waitForExistence(timeout: 5))
        app.element("book.li-emma").tap()
        XCTAssertTrue(app.element("detail.more").waitForExistence(timeout: 5))
    }

    /// While downloads are unfinished Home shows a sign of it; a tap
    /// lists them, each with its progress and a way to cancel.
    func testHomeShowsUnfinishedDownloadsAndTheListCancelsThem() throws {
        #if !DEBUG
        throw XCTSkip("-pretendDownloads is a Debug build's switch")
        #endif
        let plain = XCUIApplication.demo()
        plain.launch()
        XCTAssertTrue(plain.element("shelf.continue").waitForExistence(timeout: 15))
        XCTAssertFalse(plain.element("home.downloads").exists, "nothing downloading, nothing shown")
        plain.terminate()

        let app = XCUIApplication.demo(["-pretendDownloads"])
        app.launch()
        let indicator = app.element("home.downloads")
        XCTAssertTrue(indicator.waitForExistence(timeout: 15), "unfinished downloads show on Home")
        XCTAssertTrue((indicator.value as? String)?.contains("failed") == true, "\(String(describing: indicator.value))")
        XCTAssertGreaterThanOrEqual(indicator.frame.width, 24)
        indicator.tap()
        // One cancel button a row.
        let rows = app.buttons.matching(identifier: "downloads.cancel")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paused'")).firstMatch.exists, "the paused one says so, with how much is in")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Failed'")).firstMatch.exists, "the failed one says why")
        XCTAssertTrue(app.element("downloads.resumeAll").exists, "nothing is moving: all can be resumed at once")

        // Cancel both: the list empties and Home's sign goes.
        rows.firstMatch.tap()
        let one = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rows.count == 1 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [one], timeout: 5), .completed)
        rows.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Nothing Downloading"].waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertFalse(indicator.waitForExistence(timeout: 2), "and the sign is gone from Home")
    }

    /// Storage: Select, choose two downloads, Delete them together after
    /// one confirmation. Done before that leaves everything in place.
    func testStorageDeletesSeveralSelectedDownloadsTogether() {
        let app = XCUIApplication.demo(["-pretendDownloads"])
        app.launch()
        XCTAssertTrue(app.element("home.downloads").waitForExistence(timeout: 15), "the pretend downloads are in")
        app.openStorage()
        let rows = app.descendants(matching: .any).matching(identifier: "storage.book")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 2)
        let select = app.buttons["storage.select"], delete = app.buttons["storage.delete"]

        select.tap()
        XCTAssertFalse(delete.isEnabled, "nothing chosen, nothing to delete")
        rows.element(boundBy: 0).tap()
        select.tap()
        XCTAssertFalse(delete.exists, "Done ends selection")
        XCTAssertEqual(rows.count, 2, "and deletes nothing")

        select.tap()
        rows.element(boundBy: 0).tap()
        rows.element(boundBy: 1).tap()
        XCTAssertTrue(app.element("storage.selected").label.hasPrefix("2 books,"), app.element("storage.selected").label)
        delete.tap()
        let confirm = app.buttons["Delete 2 Downloads"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "one confirmation names the count")
        confirm.tap()
        XCTAssertTrue(rows.firstMatch.waitForNonExistence(timeout: 5), "both are gone")
        XCTAssertFalse(delete.exists, "and selection has ended")
    }

    /// The book playing from its files cannot be deleted, so its row says
    /// why and cannot be chosen, and Select All leaves it out.
    func testStorageLeavesThePlayingBookOutOfADelete() {
        let app = XCUIApplication.demo(["-pretendDownloads"])
        app.launch()
        let book = app.element("shelf.continue").buttons.firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 20))
        book.press(forDuration: 1.2)
        app.buttons["Download"].tap()
        let downloaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'downloaded'"), object: book)
        XCTAssertEqual(XCTWaiter().wait(for: [downloaded], timeout: 20), .completed)
        app.playFromHome()
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 20))
        app.openStorage()
        let row = app.descendants(matching: .any).matching(identifier: "storage.book")
            .matching(NSPredicate(format: "label CONTAINS 'Playing, pause to delete'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.buttons["storage.select"].tap()
        row.tap()
        XCTAssertFalse(row.isSelected, "the playing book cannot be chosen")
        app.buttons["Select All"].tap()
        XCTAssertTrue(app.element("storage.selected").label.hasPrefix("2 books,"), app.element("storage.selected").label)

        // With only the playing book left there is nothing to select.
        app.buttons["storage.delete"].tap()
        app.buttons["Delete 2 Downloads"].tap()
        XCTAssertTrue(row.exists)
        XCTAssertTrue(app.buttons["storage.select"].waitForNonExistence(timeout: 5))
    }

    func testPlayerLockDisablesControlsAndAHoldUnlocksIt() {
        let app = launchHome()
        app.playFromHome()
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 10))
        app.element("mini.player").tap()
        let lock = app.element("player.lock")
        XCTAssertTrue(lock.waitForExistence(timeout: 5), "player didn't open")
        XCTAssertEqual(lock.label, "Lock player")

        lock.tap()
        XCTAssertTrue(lock.waitForLabel("Player locked", timeout: 3))
        XCTAssertFalse(app.element("player.speed").isEnabled)
        XCTAssertTrue(app.element("player.playPause").isEnabled, "play and pause still work")

        // A tap while locked does not unlock; it says how to.
        lock.tap()
        XCTAssertTrue(app.staticTexts["Touch and hold the lock to unlock"].waitForExistence(timeout: 3), "the hint shows over the player")
        XCTAssertEqual(lock.label, "Player locked")

        lock.press(forDuration: 1.0)
        XCTAssertTrue(lock.waitForLabel("Lock player", timeout: 3), "a hold unlocks")
        XCTAssertTrue(app.element("player.speed").isEnabled)

        // And it locks and unlocks again.
        lock.tap()
        XCTAssertTrue(lock.waitForLabel("Player locked", timeout: 3))
        lock.press(forDuration: 1.0)
        XCTAssertTrue(lock.waitForLabel("Lock player", timeout: 3))
    }

    func testHomeSectionsCanBeHiddenAndContinueSeriesRemoved() {
        let app = launchHome()
        XCTAssertTrue(app.element("shelf.continueSeries").waitForExistence(timeout: 5))

        // Remove one series from the shelf through its menu.
        let shelf = app.element("shelf.continueSeries")
        let count = shelf.buttons.count
        shelf.buttons.firstMatch.press(forDuration: 1.2)
        let remove = app.buttons["Remove from Continue Series"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(shelf.waitForButtonCount(count - 1, timeout: 5), "one series fewer")

        // Hide the whole section in Settings.
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.homeLayout").waitForExistence(timeout: 5))
        app.element("settings.homeLayout").tap()
        let toggle = app.switches["homeLayout.continueSeries"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        // The tappable part of a SwiftUI toggle is the switch inside it.
        let knob = toggle.switches.firstMatch
        (knob.exists ? knob : toggle).tap()
        app.goBack()
        app.element("settings.done").tap()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 5))
        XCTAssertFalse(app.element("shelf.continueSeries").exists)
    }

    /// A full-cast book: narrator names wrap whole instead of being cut to
    /// a few letters, and a long list collapses behind "and N more".
    func testManyNarratorsWrapAndExpand() {
        let app = launchHome()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Dracula")
        let result = app.element("book.li-dracula")
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 5))

        // The first names are whole, not truncated.
        XCTAssertTrue(app.buttons["Narrated by LibriVox Volunteers"].exists)
        XCTAssertTrue(app.buttons["Narrated by Lantern Lane Reader"].exists)
        XCTAssertFalse(app.buttons["Narrated by Fennel Court Reader"].exists)
        let attachment = XCTAttachment(screenshot: app.activeScreenshot())
        attachment.name = "N1-Narrators-Collapsed"
        attachment.lifetime = .keepAlways
        add(attachment)

        app.element("detail.morePeople").tap()
        XCTAssertTrue(app.buttons["Narrated by Fennel Court Reader"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.element("detail.morePeople").exists)
        let expanded = XCTAttachment(screenshot: app.activeScreenshot())
        expanded.name = "N2-Narrators-Expanded"
        expanded.lifetime = .keepAlways
        add(expanded)
    }

    /// A book's tags: six chips and "3 more" for nine, all nine once
    /// expanded, and a chip opens the books with that tag.
    func testABooksTagsExpandAndOneOpensItsBooks() {
        let app = launchHome()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Pride")
        let result = app.element("book.li-pride-and-prejudice")
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 5))

        let more = app.element("detail.moreTags")
        for _ in 0..<8 where !(more.exists && more.isHittable) { app.scrollUp() }
        XCTAssertEqual(more.label, "Show 3 more tags")
        XCTAssertTrue(app.buttons["Book Club"].exists)
        XCTAssertFalse(app.buttons["Gift Ideas"].exists, "the ninth tag waits behind 3 more")
        more.tap()
        XCTAssertTrue(app.buttons["Gift Ideas"].waitForExistence(timeout: 3))
        XCTAssertFalse(more.exists)

        app.buttons["Book Club"].tap()
        XCTAssertTrue(app.navigationBars["Book Club"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.element("book.li-emma").waitForExistence(timeout: 5), "a book with the tag")
        XCTAssertFalse(app.element("book.li-dracula").exists, "a book without it")
    }

    /// A book's genres sit above its tags; a book with none has no Genres
    /// panel.
    func testABooksGenresShowAboveItsTags() {
        let app = launchHome()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Pride")
        XCTAssertTrue(app.element("book.li-pride-and-prejudice").waitForExistence(timeout: 5))
        app.element("book.li-pride-and-prejudice").tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 5))

        let tags = app.staticTexts["Tags"]
        for _ in 0..<8 where !(tags.exists && tags.isHittable) { app.scrollUp() }
        let genresHeader = app.staticTexts["Genres"]
        XCTAssertTrue(genresHeader.exists)
        let pairedSideBySide = abs(genresHeader.frame.minY - tags.frame.minY) < 8
        for genre in ["Romance", "Classics"] {
            if pairedSideBySide {
                XCTAssertLessThan(app.buttons[genre].frame.maxX, tags.frame.minX, "\(genre) sits in the leading Genres card beside Tags")
            } else {
                XCTAssertLessThan(app.buttons[genre].frame.maxY, tags.frame.minY, "\(genre) above the tags")
            }
        }

        app.goBack()
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5) + "emile")
        XCTAssertTrue(app.element("book.li-emile").waitForExistence(timeout: 5))
        app.element("book.li-emile").tap()
        let details = app.staticTexts["Details"]
        for _ in 0..<8 where !(details.exists && details.isHittable) { app.scrollUp() }
        XCTAssertTrue(details.isHittable)
        XCTAssertFalse(app.staticTexts["Genres"].exists, "no genres, no panel")
    }

    /// A genre chip opens exactly that genre's books.
    func testAGenreChipOpensItsBooks() {
        let app = launchHome()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Pride")
        XCTAssertTrue(app.element("book.li-pride-and-prejudice").waitForExistence(timeout: 5))
        app.element("book.li-pride-and-prejudice").tap()

        let romance = app.buttons["Romance"]
        for _ in 0..<8 where !(romance.exists && romance.isHittable) { app.scrollUp() }
        romance.tap()
        XCTAssertTrue(app.navigationBars["Romance"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.element("book.li-emma").waitForExistence(timeout: 5), "a book in the genre")
        XCTAssertFalse(app.element("book.li-a-study-in-scarlet").exists, "a book not in it")
    }

    /// The leave/sign-out confirmation appears next to the button that asks
    /// for it, not somewhere else in Settings.
    func testSignOutConfirmationAppearsAtItsButton() {
        let app = launchHome()
        app.element("home.settings").tap()
        app.openSettingsPage("settings.server", title: "Server")
        let signOut = app.element("settings.signOut")
        var tries = 0
        while !(signOut.exists && signOut.isHittable) && tries < 10 {
            app.scrollUp()
            tries += 1
        }
        XCTAssertTrue(signOut.isHittable)
        let buttonFrame = signOut.frame
        signOut.tap()
        let title = app.staticTexts["Leave the demo library?"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let confirm = app.buttons.matching(NSPredicate(format: "label == 'Leave Demo'")).allElementsBoundByIndex
            .first { $0.frame != buttonFrame && $0.isHittable }
        let confirmFrame = try? XCTUnwrap(confirm).frame
        XCTAssertNotNil(confirmFrame, "the confirmation has its own Leave Demo button")
        // Close to the row: within a third of the screen of it, vertically.
        if let confirmFrame {
            XCTAssertLessThan(abs(confirmFrame.midY - buttonFrame.midY), app.activeWindow.frame.height / 3,
                              "the confirmation is far from the button that opened it")
        }
        let attachment = XCTAttachment(screenshot: app.activeScreenshot())
        attachment.name = "S1-SignOut-Confirmation"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLongPressMenuOffersTheBookActions() {
        let app = launchHome()
        let shelf = app.element("shelf.continueSeries")
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        shelf.buttons.firstMatch.press(forDuration: 1.2)
        for action in ["Play", "Download", "Add to Up Next", "Mark as Played"] {
            XCTAssertTrue(app.buttons[action].waitForExistence(timeout: 5), "missing \(action)")
        }
        app.buttons["Add to Up Next"].tap()
        XCTAssertTrue(app.staticTexts["Up Next"].waitForExistence(timeout: 5), "Up Next section appears")
    }

    /// A book that has been started offers both: marking it played only
    /// to mark it unplayed was the way to send it back to the start.
    func testAPartlyPlayedBookOffersBothPlayedAndUnplayed() {
        let app = launchHome()
        let shelf = app.element("shelf.continue")
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        shelf.buttons.firstMatch.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Mark as Played"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Mark as Unplayed"].exists, "a started book can be sent back to the start in one step")
        app.buttons["Mark as Unplayed"].tap()
        // Back at the start, it is no longer in progress: only Mark as Played is left.
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        app.element("library.grid").buttons.firstMatch.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Mark as Played"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Mark as Unplayed"].exists, "a book never started has nothing to undo")
    }

    func testLibraryScopesSortAndFilter() {
        let app = launchHome()
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        for (scope, identifier) in [("Series", "series"), ("Authors", "authors"), ("Lists", "collections")] {
            app.buttons[scope].firstMatch.tap()
            XCTAssertTrue(app.element("library.\(identifier)").waitForExistence(timeout: 5), "\(scope) scope")
        }
        app.buttons["Books"].firstMatch.tap()

        app.element("library.options").tap()
        app.buttons["Duration"].firstMatch.tap()
        XCTAssertTrue(app.element("library.options").waitForValue("Duration, All", timeout: 5))
        app.element("library.options").tap()
        app.buttons["Finished"].firstMatch.tap()
        XCTAssertTrue(app.element("library.options").waitForValue("Duration, Finished", timeout: 5))
        XCTAssertTrue(app.element("library.grid").exists)
    }

    /// Several tags ticked in the Tags sheet, which stays open while
    /// ticking, list the books with any of them, work with the
    /// filter, are cleared by All Tags, and are kept across a relaunch.
    func testLibraryFiltersBySeveralTagsWithTheFilterAndRemembersThem() {
        var app = launchHome()
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        let options = app.element("library.options")
        app.tick("Tags", "Kids", "Road Trip")
        XCTAssertTrue(options.waitForValue("Title, All, Kids, Road Trip", timeout: 5))
        XCTAssertTrue(app.element("book.li-the-adventures-of-tom-sawyer").waitForExistence(timeout: 5), "tagged Kids")
        XCTAssertTrue(app.element("book.li-the-hound-of-the-baskervilles").exists, "tagged Road Trip")
        XCTAssertFalse(app.element("book.li-adventures-of-huckleberry-finn").exists, "tagged neither")

        options.tap()
        app.menuItem("label == %@", "In Progress").tap()
        XCTAssertTrue(options.waitForValue("Title, In Progress, Kids, Road Trip", timeout: 5))
        options.tap()
        app.menuItem("label == %@", "Tags…").tap()
        app.pickerRow("Road Trip", in: "Tags").tap()
        let tagsBar = app.navigationBars["Tags"]
        if tagsBar.frame.width < app.windows.firstMatch.frame.width * 0.8 {
            // Toolbar-anchored popover in regular width: dismiss via Done or outside tap.
            app.buttons["Done"].firstMatch.tap()
        } else {
            // Dragged to the bottom and held, not swiped: a swipe's speed
            // can leave the sheet at half height, covering the menu button.
            tagsBar.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: app.activeWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.98)), withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(options.waitForValue("Title, In Progress, Kids", timeout: 5), "kept on dragging the sheet away; the other tag is kept")
        XCTAssertTrue(app.staticTexts["No in progress books tagged Kids."].waitForExistence(timeout: 5))

        app.tick("Tags", "All Tags")
        XCTAssertTrue(options.waitForValue("Title, In Progress", timeout: 5))
        app.tick("Tags", "Road Trip")
        app.tick("Tags", "Book Club")
        XCTAssertTrue(options.waitForValue("Title, In Progress, Book Club, Road Trip", timeout: 5), "in the library's order, not the order ticked")
        options.tap()
        app.menuItem("label == %@", "Tags…").tap()
        let field = app.searchFields.firstMatch
        // On iPhone Duo the field is behind a Search button in the side rail.
        if !field.waitForExistence(timeout: 2) { app.buttons.matching(NSPredicate(format: "label == 'Search' AND identifier != 'tab.search'")).firstMatch.tap() }
        field.tap()
        field.typeText("zzqx")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No Results'")).firstMatch.waitForExistence(timeout: 5), "a search matching no tag says so")

        app.terminate()
        app = XCUIApplication.demo(["-demo-keep"])
        app.launch()
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.options").waitForValue("Title, In Progress, Book Club, Road Trip", timeout: 15), "kept across a relaunch")
        XCTAssertTrue(app.element("book.li-pride-and-prejudice").waitForExistence(timeout: 5))
    }

    /// Several genres ticked in the Genres sheet combine with the filter
    /// and the tags as all-of, the menu's items keep their plain titles
    /// whatever is ticked, and they are offered only for books.
    func testLibraryFiltersBySeveralGenresWithTheFilterAndTheTags() {
        let app = launchHome()
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        let options = app.element("library.options")
        app.tick("Genres", "Holiday", "Romance")
        options.tap()
        app.menuItem("label == %@", "In Progress").tap()
        app.tick("Tags", "Book Club")
        XCTAssertTrue(options.waitForValue("Title, In Progress, Holiday, Romance, Book Club", timeout: 5))
        XCTAssertTrue(app.element("book.li-pride-and-prejudice").waitForExistence(timeout: 5), "in Romance, in progress, in the club")
        XCTAssertFalse(app.element("book.li-the-adventures-of-sherlock-holmes").exists, "in progress, in neither genre")
        XCTAssertFalse(app.element("book.li-emma").exists, "in Romance, not in progress")

        app.tick("Genres", "Romance")
        XCTAssertTrue(app.staticTexts["No in progress books in Holiday tagged Book Club."].waitForExistence(timeout: 5))
        app.tick("Tags", "Kids")
        XCTAssertTrue(app.staticTexts["No in progress books in Holiday tagged Book Club or Kids."].waitForExistence(timeout: 5))

        options.tap()
        XCTAssertTrue(app.buttons["Genres…"].waitForExistence(timeout: 5), "the items keep their plain titles with names ticked")
        app.menuItem("label == %@", "Tags…").tap()
        XCTAssertFalse(app.pickerRow("All Tags", in: "Tags").isSelected)
        XCTAssertTrue(app.pickerRow("Book Club", in: "Tags").isSelected)
        XCTAssertTrue(app.pickerRow("Kids", in: "Tags").isSelected)
        app.buttons["Done"].tap()

        app.buttons["Series"].firstMatch.tap()
        options.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Sorted by name'")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Genres…"].exists, "no Genres outside Books")
    }

    func testSeriesDetailListsBooksInOrder() {
        let app = launchHome()
        app.tab("Library").tap()
        app.buttons["Series"].firstMatch.tap()
        let list = app.element("library.series")
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        list.buttons.firstMatch.tap()
        XCTAssertTrue(app.element("series.detail").waitForExistence(timeout: 5))
        // The summary, one button for the next thing to do, and the books.
        XCTAssertTrue(app.element("series.progress").exists)
        let primary = app.element("series.primary")
        XCTAssertTrue(primary.exists)
        let attachment = XCTAttachment(screenshot: app.activeScreenshot())
        attachment.name = "E1-Series"
        attachment.lifetime = .keepAlways
        add(attachment)
        // The button plays without leaving the page, and becomes Pause.
        primary.tap()
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 10), "the series button didn't start playback")
        XCTAssertTrue(app.element("series.detail").exists)
        primary.tap()
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Play", timeout: 20))

        // A series that is part-way through: finished books are ticked and
        // the bar says how many.
        app.goBack()
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        app.staticTexts["Sherlock Holmes"].firstMatch.tap()
        let progress = app.element("series.progress")
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue((progress.value as? String ?? "").contains("finished"), "progress was \(String(describing: progress.value))")
        let partWay = XCTAttachment(screenshot: app.activeScreenshot())
        partWay.name = "E2-Series-PartWay"
        partWay.lifetime = .keepAlways
        add(partWay)

        // The series menu queues what is left; doing it twice adds nothing.
        app.element("series.more").tap()
        let addRemaining = app.buttons.matching(NSPredicate(format: "label CONTAINS 'to Up Next'")).firstMatch
        XCTAssertTrue(addRemaining.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Download Next Three"].exists)
        XCTAssertTrue(app.buttons["Download Unplayed"].exists)
        XCTAssertTrue(app.buttons["Download All"].isEnabled, "Download All can always be chosen")
        addRemaining.tap()
        app.element("series.more").tap()
        XCTAssertTrue(addRemaining.waitForExistence(timeout: 5))
        XCTAssertFalse(addRemaining.isEnabled, "everything left is already queued")
        // Dismiss the menu.
        app.dismissOpenMenu()
    }

    func testSearchFindsBooksAuthorsAndNarrators() {
        let app = launchHome()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("miserables")
        let book = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Les Mis'")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 5), "book result")
        // An author with one book, so the Authors section is on screen.
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + "rousseau")
        let authors = app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] 'Authors'")).firstMatch
        XCTAssertTrue(authors.waitForExistence(timeout: 5), "author section")
    }

    func testSearchFindsATagAndItsBooks() {
        let app = launchHome()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        // Search, as a listener does, so the keyboard is out of the way.
        field.typeText("road trip\n")
        XCTAssertTrue(app.element("book.li-treasure-island").waitForExistence(timeout: 5), "a book by its tag")
        let tag = app.buttons.matching(NSPredicate(format: "label == 'Road Trip'")).firstMatch
        for _ in 0..<6 where !(tag.exists && tag.isHittable) { app.scrollUp() }
        XCTAssertTrue(tag.isHittable, "the tag under Tags")
        tag.tap()
        XCTAssertTrue(app.navigationBars["Road Trip"].waitForExistence(timeout: 5))
    }

    func testSearchFindsAGenreAndItsBooks() {
        let app = launchHome()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("holiday\n")
        XCTAssertTrue(app.element("book.li-a-christmas-carol").waitForExistence(timeout: 5), "a book by its genre")
        let genre = app.buttons.matching(NSPredicate(format: "label == 'Holiday'")).firstMatch
        for _ in 0..<6 where !(genre.exists && genre.isHittable) { app.scrollUp() }
        XCTAssertTrue(genre.isHittable, "the genre under Genres")
        genre.tap()
        XCTAssertTrue(app.navigationBars["Holiday"].waitForExistence(timeout: 5))
    }

    func testBookDetailPlaysAChapter() {
        let app = launchHome()
        app.tab("Library").tap()
        XCTAssertTrue(app.element("library.grid").waitForExistence(timeout: 10))
        app.element("library.grid").buttons.firstMatch.tap()
        XCTAssertTrue(app.element("detail.play").waitForExistence(timeout: 5))
        let chapter = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Chapter' OR label CONTAINS 'Part'")).firstMatch
        if chapter.waitForExistence(timeout: 5) {
            chapter.tap()
        } else {
            app.element("detail.play").tap()
        }
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 10))
    }

    /// Settings opens on an overview, in the design's order: Look,
    /// Listening, Downloads with Apple Watch, System's two switches with
    /// their footers, Account, About. Sync Settings with iCloud is not in
    /// the demo, which has no settings sync.
    func testSettingsOpensOnAnOverviewOfSixGroups() {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let app = launchHome(["-pretendWatch"])
        app.element("home.settings").tap()
        if isPad {
            XCTAssertTrue(app.element("settings.appearance").waitForExistence(timeout: 5))
            XCTAssertFalse(app.element("settings.watch").exists, "Apple Watch pairing is hidden on iPad")
        } else {
            XCTAssertTrue(app.element("settings.watch").waitForExistence(timeout: 5))
            XCTAssertTrue(app.element("settings.watch").isHittable, "Apple Watch is on the first screenful")
        }
        // A header is the first element with its text and no identifier of its own.
        func header(_ text: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] %@ AND identifier == ''", text)).firstMatch
        }
        var order = [header("Look"), app.element("settings.appearance"), app.element("settings.homeLayout"),
                     header("Listening"), app.element("settings.playback"), app.element("settings.sleepTimer"), app.element("settings.lockScreen"),
                     header("Downloads"), app.element("settings.downloads")]
        if !isPad {
            order.append(app.element("settings.watch"))
        }
        order += [header("System"), app.element("settings.spotlight"),
                  app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Off, nothing about your library is shared with Spotlight or Siri.'")).firstMatch,
                  header("Account"), app.element("settings.server"), header("About"), app.element("settings.about")]
        var previous = order[0]
        for element in order {
            for _ in 0..<4 where !(element.exists && element.isHittable) { app.scrollUp(velocity: .slow) }
            XCTAssertTrue(element.isHittable, "missing \(element)")
            if previous.exists && element != previous {
                XCTAssertLessThan(previous.frame.minY, element.frame.minY, "\(element) is after \(previous)")
            }
            previous = element
        }
        XCTAssertTrue(app.switches["settings.spotlight"].exists, "Show Books in Spotlight is a switch on the overview")
    }

    /// The rows show their page's value and follow it: the sleep timer's
    /// default, play and pause only, the space downloads use, the server
    /// and the version. With no watch there is no Apple Watch row.
    func testSettingsRowsShowTheirValuesAndFollowChanges() {
        let app = launchHome()
        app.element("home.settings").tap()
        XCTAssertTrue(app.element("settings.sleepTimer").waitForExistence(timeout: 5))
        XCTAssertTrue(app.spoken("settings.sleepTimer").contains("30 min"), app.spoken("settings.sleepTimer"))
        XCTAssertFalse(app.spoken("settings.lockScreen").contains("Play and Pause Only"), app.spoken("settings.lockScreen"))
        XCTAssertNotNil(app.spoken("settings.downloads").range(of: #"(KB|MB|GB|bytes)"#, options: .regularExpression), app.spoken("settings.downloads"))
        XCTAssertFalse(app.element("settings.watch").exists, "no Apple Watch row without a watch")

        app.openSettingsPage("settings.sleepTimer", title: "Sleep Timer")
        app.steppers.firstMatch.buttons["Increment"].tap()
        app.goBack()
        XCTAssertTrue(app.element("settings.sleepTimer").waitForExistence(timeout: 5))
        XCTAssertTrue(app.spoken("settings.sleepTimer").contains("35 min"), app.spoken("settings.sleepTimer"))

        app.openSettingsPage("settings.lockScreen", title: "Lock Screen & Remotes")
        let toggle = app.switches["settings.lockScreenControls"]
        let knob = toggle.switches.firstMatch
        (knob.exists ? knob : toggle).tap()
        app.goBack()
        XCTAssertTrue(app.element("settings.lockScreen").waitForExistence(timeout: 5))
        XCTAssertTrue(app.spoken("settings.lockScreen").contains("Play and Pause Only"), app.spoken("settings.lockScreen"))

        let about = app.element("settings.about")
        for _ in 0..<4 where !(about.exists && about.isHittable) { app.scrollUp(velocity: .slow) }
        XCTAssertTrue(app.spoken("settings.server").contains("Demo library"), app.spoken("settings.server"))
        XCTAssertNotNil(app.spoken("settings.about").range(of: #"\d+\.\d+(\.\d+)? \(\d+\)"#, options: .regularExpression), app.spoken("settings.about"))
    }

    func testOfflineShowsDownloadsAndAQuietLine() {
        // First launch syncs the demo library and downloads a book.
        var app = launchHome()
        app.playFromHome()
        XCTAssertTrue(app.element("mini.playPause").waitForLabel("Pause", timeout: 10))
        app.element("mini.playPause").tap()
        // And one more by hand, from the long-press menu.
        app.element("shelf.continueSeries").buttons.firstMatch.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Download"].waitForExistence(timeout: 5))
        app.buttons["Download"].tap()
        sleep(3)  // downloads copy from the bundle in demo mode
        app.terminate()

        app = XCUIApplication.demo(["-demo-keep", "-demo-offline"])
        app.launch()
        XCTAssertTrue(app.element("home.offline").waitForExistence(timeout: 15), "offline line missing")
        XCTAssertTrue(app.element("mini.player").waitForExistence(timeout: 5), "last book restored on relaunch")
        XCTAssertTrue(app.element("shelf.downloaded").waitForExistence(timeout: 5), "Downloaded promoted when offline")
    }
}

extension XCUIElement {
    func waitForLabel(_ label: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }

    func waitForValue(_ value: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }

    func waitForButtonCount(_ count: Int, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate { element, _ in (element as? XCUIElement)?.buttons.count == count }
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }
}
