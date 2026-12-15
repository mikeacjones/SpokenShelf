import XCTest
@testable import SpokenShelf

/// What the player has open beside or over it: one inspector panel and
/// one popover at most, both closed when the player opens.
@MainActor
final class PlayerPresentationTests: XCTestCase {
    func test_startsWithNothingOpen() {
        let presentation = PlayerPresentation()

        XCTAssertNil(presentation.panel)
        XCTAssertNil(presentation.popover)
    }

    func test_tappingAPanelOpensItTappingItAgainClosesItAndAnotherSwitchesInPlace() {
        let presentation = PlayerPresentation()

        presentation.toggle(.chapters)
        XCTAssertEqual(presentation.panel, .chapters)

        presentation.toggle(.bookmarks)
        XCTAssertEqual(presentation.panel, .bookmarks, "switches the open column's content")

        presentation.toggle(.bookmarks)
        XCTAssertNil(presentation.panel, "the active button closes the column")
    }

    func test_theClosingInspectorKeepsShowingItsLastPanel() {
        let presentation = PlayerPresentation()
        presentation.toggle(.history)
        presentation.toggle(.history)

        XCTAssertNil(presentation.panel)
        XCTAssertEqual(presentation.shownPanel, .history, "no flash of another panel while the column slides away")
    }

    func test_tappingAPopoverButtonOpensItAndTappingItAgainClosesIt() {
        let presentation = PlayerPresentation()

        presentation.toggle(.speed)
        XCTAssertEqual(presentation.popover, .speed)
        presentation.toggle(.sleep)
        XCTAssertEqual(presentation.popover, .sleep)
        presentation.toggle(.sleep)
        XCTAssertNil(presentation.popover)
    }

    func test_closeAllClosesTheInspectorAndThePopover() {
        let presentation = PlayerPresentation()
        presentation.toggle(.bookmarks)
        presentation.toggle(.speed)

        presentation.closeAll()

        XCTAssertNil(presentation.panel)
        XCTAssertNil(presentation.popover)
    }

    func test_inspectorReopeningAcrossASizeClassHandoffRestoresTheSamePanel() {
        // SwiftUI's .inspector sets isPresented false when tearing down the
        // regular column and true right after to present the compact sheet.
        let presentation = PlayerPresentation()
        presentation.toggle(.bookmarks)

        presentation.isInspectorPresented = false
        XCTAssertNil(presentation.panel)

        presentation.isInspectorPresented = true
        XCTAssertEqual(presentation.panel, .bookmarks)
    }
}
