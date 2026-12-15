import XCTest

/// Managing the watch's books from the phone: send a book from its menu,
/// see it waiting and then on the watch in Settings, change the limit,
/// and remove it. The watch is a stand-in (`-pretendWatch`): the phone's
/// side and the link are real.
@MainActor
final class WatchFromPhoneUITests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Apple Watch pairing is iPhone-only")
        continueAfterFailure = false
    }

    func testABookIsSentToTheWatchShownThereAndRemovedAllFromThePhone() {
        continueAfterFailure = false
        let app = XCUIApplication.demo(["-pretendWatch"])
        app.launch()
        let shelf = app.element("shelf.continue")
        XCTAssertTrue(shelf.waitForExistence(timeout: 15))
        shelf.buttons.firstMatch.press(forDuration: 1.2)
        let send = app.buttons["Download to Apple Watch"]
        XCTAssertTrue(send.waitForExistence(timeout: 5), "a book's menu offers the watch")
        send.tap()

        app.element("home.settings").tap()
        let row = app.element("settings.watch")
        for _ in 0..<6 where !row.waitForExistence(timeout: 1) || !row.isHittable { app.scrollUp() }
        XCTAssertEqual(row.frame.minY, app.element("settings.downloads").frame.maxY, accuracy: 2, "a row of its own, directly under Downloads")
        let counted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in "\(row.label) \(row.value ?? "")".contains("1 book") }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [counted], timeout: 10), .completed, "with how many books the watch holds (\(row.label))")
        row.tap()
        let held = app.descendants(matching: .any).matching(identifier: "watch.settings.held")
        XCTAssertTrue(held.firstMatch.waitForExistence(timeout: 10), "the book is listed as on the watch")
        let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !(held.firstMatch.label.contains("Downloading")) }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 10), .completed, "and finishes downloading (\(held.firstMatch.label))")
        let order = [app.staticTexts["On Apple Watch"], held.firstMatch, app.element("watch.settings.addBooks"),
                     app.staticTexts["Lists Kept on Apple Watch"], app.element("watch.settings.addList"), app.element("watch.settings.listDepth"),
                     app.staticTexts["Storage"], app.element("watch.settings.limit")].map(\.frame.minY)
        XCTAssertEqual(order, order.sorted(), "the books, then the kept lists, then storage")
        let elsewhere = NSPredicate(format: "label CONTAINS[c] 'touch and hold' OR label CONTAINS[c] 'from its menu'")
        XCTAssertEqual(app.staticTexts.matching(elsewhere).count, 0, "no footer sends the listener elsewhere")
        XCTAssertTrue(app.element("watch.settings.limit").exists, "the limit can be set from the phone")
        XCTAssertTrue(app.element("watch.settings.removeFinished").exists)

        // Remove it from the phone.
        held.firstMatch.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertFalse(held.firstMatch.waitForExistence(timeout: 3), "gone from the list")
    }

    /// A book's page has a button for the watch beside the iPhone's: a
    /// tap asks the watch for the book, the button follows it until it is
    /// there, and its menu takes it off again. The page's More menu no
    /// longer has the watch item.
    func testTheBookPageDownloadsToTheWatchFromItsOwnButton() {
        continueAfterFailure = false
        let app = XCUIApplication.demo(["-pretendWatch"])
        app.launch()
        let shelf = app.element("shelf.continue")
        XCTAssertTrue(shelf.waitForExistence(timeout: 15))
        shelf.buttons.firstMatch.tap()
        let watch = app.element("detail.watch")
        let phone = app.element("detail.download")
        XCTAssertTrue(watch.waitForExistence(timeout: 10), "the watch has a button on the page")
        XCTAssertEqual(watch.label, "Download to Apple Watch")
        XCTAssertEqual(phone.label, "Download to iPhone")
        XCTAssertEqual(watch.frame.midY, phone.frame.midY, accuracy: 1, "in one row with the iPhone's")

        app.element("detail.more").tap()
        XCTAssertTrue(app.buttons["Add to Playlist…"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Download to Apple Watch'")).count, 1,
                       "only the page's own button: the More menu no longer has the watch item")
        // Closes the menu; a tap outside an open menu does nothing else.
        app.dismissOpenMenu()
        _ = app.buttons["Add to Playlist…"].waitForNonExistence(timeout: 3)

        watch.tap()
        XCTAssertTrue(watch.waitForValue("On your watch", timeout: 10), "it downloads and is on the watch (\(watch.value ?? ""))")
        watch.tap()
        app.buttons["Remove"].tap()
        XCTAssertTrue(watch.waitForValue("Not downloaded", timeout: 10), "and it comes off again")
    }

    /// A playlist kept on the watch: its next unfinished book goes there,
    /// the list shows under Lists Kept on Apple Watch, and turning it off
    /// takes the book back off.
    func testAListKeptOnTheWatchSendsItsNextBookAndStopsWhenTurnedOff() {
        continueAfterFailure = false
        let app = XCUIApplication.demo(["-pretendWatch"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 15))
        app.tab("Library").tap()
        app.buttons["Lists"].firstMatch.tap()
        let list = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'list.playlist' OR identifier BEGINSWITH 'list.collection'")).firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 10), "the demo has a list")
        list.tap()
        XCTAssertTrue(app.element("list.page").waitForExistence(timeout: 5))
        app.element("list.more").tap()
        let keep = app.buttons["Keep on Apple Watch"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5), "a list's menu offers to keep it on the watch")
        keep.tap()

        app.tab("Home").tap()
        app.element("home.settings").tap()
        let row = app.element("settings.watch")
        for _ in 0..<6 where !row.waitForExistence(timeout: 1) || !row.isHittable { app.scrollUp() }
        row.tap()
        XCTAssertTrue(app.element("watch.settings.list").waitForExistence(timeout: 5), "the list is under Lists Kept on Apple Watch")
        XCTAssertTrue(app.element("watch.settings.listDepth").exists)
        let held = app.descendants(matching: .any).matching(identifier: "watch.settings.held")
        XCTAssertTrue(held.firstMatch.waitForExistence(timeout: 10), "its next book is on its way to the watch")
        XCTAssertEqual(held.count, 1, "the next book only, by default")

        // Stop keeping it: the book is taken off again.
        app.element("watch.settings.list").swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertFalse(app.element("watch.settings.list").waitForExistence(timeout: 2))
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in held.count == 0 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 8), .completed, "and its book leaves the watch")
    }

    /// A book sent to the watch is marked on its cover and in its row, and
    /// the Library's "On Apple Watch" filter lists it alone.
    func testTheBooksOnTheWatchAreMarkedAndCanBeListed() {
        continueAfterFailure = false
        let app = XCUIApplication.demo(["-pretendWatch"])
        app.launch()
        let shelf = app.element("shelf.continue")
        XCTAssertTrue(shelf.waitForExistence(timeout: 15))
        let cover = shelf.buttons.firstMatch
        let id = cover.identifier
        XCTAssertFalse(cover.label.contains("Apple Watch"), "not marked before it is sent")
        cover.press(forDuration: 1.2)
        app.buttons["Download to Apple Watch"].tap()
        let onWatch = NSPredicate(format: "label CONTAINS 'on Apple Watch'")
        let marked = XCTNSPredicateExpectation(predicate: onWatch, object: app.element(id))
        XCTAssertEqual(XCTWaiter().wait(for: [marked], timeout: 10), .completed, "the cover says it is on the watch")

        app.tab("Library").tap()
        app.element("library.options").tap()
        app.buttons["On Apple Watch"].firstMatch.tap()
        XCTAssertTrue(app.element("library.options").waitForValue("Title, On Apple Watch", timeout: 5))
        XCTAssertTrue(app.element("library.grid").waitForButtonCount(1, timeout: 5), "only the book on the watch")
        XCTAssertTrue(app.element(id).label.contains("on Apple Watch"))
        app.element("books.layout").tap()
        let row = XCTNSPredicateExpectation(predicate: onWatch, object: app.element(id))
        XCTAssertEqual(XCTWaiter().wait(for: [row], timeout: 5), .completed, "and so does its row")
    }

    /// Add Books: a tap asks the watch for a book and the picker stays
    /// open for the next. The stand-in watch holds four books and turns
    /// the fifth down for want of space; the page lists it first,
    /// with why. A second tap takes the turned-down one back; a tap on one
    /// the watch has does not remove it. Search narrows the picker to one
    /// flat list. Removing through Edit still works.
    func testBooksAreAddedFromSettingsAndOneTurnedDownIsTakenBack() {
        continueAfterFailure = false
        let app = XCUIApplication.demo(["-pretendWatch"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 15))
        openWatchPage(app)
        XCTAssertTrue(app.staticTexts["No books on your Apple Watch."].waitForExistence(timeout: 5))
        app.element("watch.settings.limit").tap()
        app.buttons["1 GB"].firstMatch.tap()

        app.element("watch.settings.addBooks").tap()
        XCTAssertTrue(app.navigationBars["Add Books"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.element("watch.add.room").waitForExistence(timeout: 10), "the room left, once the watch has reported")
        XCTAssertEqual(app.element("watch.add.room").label, "1 GB left of 1 GB")
        let rows = app.buttons.matching(identifier: "watch.add.book")
        XCTAssertLessThan(app.staticTexts["In Progress"].frame.minY, rows.firstMatch.frame.minY, "books in progress come first")
        var fifthTitlePrefix = ""
        for index in 0..<5 {
            let unselected = app.buttons.matching(NSPredicate(format: "identifier == 'watch.add.book' AND selected == false")).firstMatch
            for _ in 0..<4 {
                let maxY = app.floatingSheetViewport?.maxY ?? app.activeWindow.frame.maxY
                if unselected.exists && unselected.isHittable && unselected.frame.maxY <= maxY - 90 { break }
                app.scrollUp(velocity: .slow)
            }
            let prefix = String((unselected.label.split(separator: ",").first ?? Substring(unselected.label)).prefix(24))
            if index == 4 { fifthTitlePrefix = prefix }
            unselected.tap()
            let tapped = app.buttons.matching(NSPredicate(format: "identifier == 'watch.add.book' AND label BEGINSWITH %@", prefix)).firstMatch
            XCTAssertTrue(tapped.waitForSelected(true), "checked at once (\(index))")
        }
        XCTAssertTrue(app.navigationBars["Add Books"].exists, "the picker stays open")

        app.goBack()
        let held = app.descendants(matching: .any).matching(identifier: "watch.settings.held")
        let refused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in held.count == 5 && held.firstMatch.label.contains("space") }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [refused], timeout: 15), .completed, "one list, the turned-down book first (\(held.firstMatch.label))")

        app.element("watch.settings.addBooks").tap()
        let room = app.element("watch.add.room").label
        XCTAssertTrue(room.hasPrefix("99"), "four books of a few hundred KB leave nearly all of 1 GB (\(room))")
        let fifth = app.buttons.matching(NSPredicate(format: "identifier == 'watch.add.book' AND label BEGINSWITH %@", fifthTitlePrefix)).firstMatch
        for _ in 0..<4 {
            let maxY = app.floatingSheetViewport?.maxY ?? app.activeWindow.frame.maxY
            if fifth.exists && fifth.isHittable && fifth.frame.maxY <= maxY - 90 { break }
            app.scrollUp(velocity: .slow)
        }
        XCTAssertTrue(fifth.label.contains("space"), "the picker says why it is not coming (\(fifth.label))")
        fifth.tap()
        XCTAssertTrue(fifth.waitForSelected(false), "a second tap takes back an asking not met")
        let onWatchRow = app.buttons.matching(NSPredicate(format: "identifier == 'watch.add.book' AND label CONTAINS 'On Apple Watch'")).firstMatch
        for _ in 0..<4 {
            let minY = app.floatingSheetViewport?.minY ?? 0
            if onWatchRow.exists && onWatchRow.frame.minY >= minY + 48 && onWatchRow.isHittable { break }
            app.scrollDown(velocity: .slow)
        }
        onWatchRow.tap()
        XCTAssertTrue(onWatchRow.label.contains("On Apple Watch"))
        XCTAssertFalse(onWatchRow.waitForSelected(false, timeout: 2), "a book the watch has is not removed from the picker")

        app.goBack()
        let four = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in held.count == 4 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [four], timeout: 10), .completed)

        // Remove a book through Edit, with no swipe.
        app.buttons["Edit"].firstMatch.tap()
        sleep(1)
        app.images["minus.circle.fill"].firstMatch.tap()
        app.buttons["Delete"].firstMatch.tap()
        let three = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in held.count == 3 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [three], timeout: 10), .completed, "removed through Edit")

        app.buttons["Done"].firstMatch.tap()
        app.element("watch.settings.addBooks").tap()
        let field = app.searchFields.firstMatch
        if !field.waitForExistence(timeout: 3) { app.scrollDown() }
        // On iPhone Duo the field is behind a Search button in the side rail.
        if !field.waitForExistence(timeout: 2) { app.buttons.matching(NSPredicate(format: "label == 'Search' AND identifier != 'tab.search'")).firstMatch.tap() }
        field.tap()
        field.typeText("Persuasion")
        let narrowed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            rows.count > 0 && rows.allElementsBoundByIndex.allSatisfy { $0.label.contains("Persuasion") }
        }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [narrowed], timeout: 5), .completed, "search narrows to matching books")
        XCTAssertFalse(app.staticTexts["In Progress"].exists, "in one flat list")
    }

    /// Add List: a tap keeps a playlist or collection on the watch; the
    /// page lists it, and Edit stops keeping it.
    func testAListIsKeptFromSettingsAndStoppedThroughEdit() {
        continueAfterFailure = false
        let app = XCUIApplication.demo(["-pretendWatch"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 15))
        openWatchPage(app)
        app.element("watch.settings.addList").tap()
        XCTAssertTrue(app.navigationBars["Add List"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Playlists"].exists || app.staticTexts["Collections"].exists)
        let list = app.buttons.matching(identifier: "watch.add.list").firstMatch
        list.tap()
        XCTAssertTrue(list.waitForSelected(true), "checked once kept")

        app.goBack()
        let kept = app.element("watch.settings.list")
        XCTAssertTrue(kept.waitForExistence(timeout: 5), "listed under Lists Kept on Apple Watch")
        XCTAssertTrue(app.element("watch.settings.held").waitForExistence(timeout: 10), "and its next book is on its way")
        app.buttons["Edit"].firstMatch.tap()
        kept.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 22, dy: 0)).tap()
        app.buttons["Delete"].firstMatch.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !kept.exists }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 5), .completed, "no longer kept")
    }

    /// At the largest text size a book found by search is wholly in view
    /// above the keyboard, where it can be tapped.
    func testASearchedBookIsInViewAboveTheKeyboardAtTheLargestTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication.demo(["-pretendWatch", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 15))
        openWatchPage(app)
        app.element("watch.settings.addBooks").tap()
        let field = app.searchFields.firstMatch
        if !field.waitForExistence(timeout: 3) { app.scrollDown() }
        if !field.waitForExistence(timeout: 2) {
            app.buttons.matching(NSPredicate(format: "label == 'Search' AND identifier != 'tab.search'")).firstMatch.tap()
        }
        field.tap()
        field.typeText("Eighty")
        let row = app.buttons.matching(identifier: "watch.add.book").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.label.contains("Around the World in Eighty Days"))
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists, keyboard.frame.height > 80 {
            XCTAssertLessThanOrEqual(row.frame.maxY, keyboard.frame.minY, "above the keyboard")
        }
        XCTAssertTrue(row.isHittable)
    }

    private func openWatchPage(_ app: XCUIApplication) {
        app.element("home.settings").tap()
        let row = app.element("settings.watch")
        for _ in 0..<12 where !row.waitForExistence(timeout: 1) || !row.isHittable { app.scrollUp(velocity: .slow) }
        row.tap()
        XCTAssertTrue(app.element("watch.settings.addBooks").waitForExistence(timeout: 5))
    }
}

private extension XCUIElement {
    func waitForSelected(_ selected: Bool, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == %@", NSNumber(value: selected)), object: self)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}
