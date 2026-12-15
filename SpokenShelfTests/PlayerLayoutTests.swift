import CoreGraphics
import XCTest
@testable import SpokenShelf

/// The player's main-pane geometry: when it splits into two columns, and
/// how large the cover and the controls are. Expected values are worked by
/// hand from the player's wide-canvas layout formulas.
final class PlayerLayoutTests: XCTestCase {
    func test_wideIPadLandscapeSplitsIntoTwoColumnsWithTheCoverAndControlsAtTheirCaps() {
        let layout = PlayerLayout(isRegular: true, pane: CGSize(width: 1210, height: 800))

        XCTAssertTrue(layout.isTwoColumn)
        XCTAssertEqual(layout.gutter, 40)
        XCTAssertEqual(layout.coverSide, 460, accuracy: 0.01)
        XCTAssertEqual(layout.controlsWidth, 500, accuracy: 0.01)
    }

    func test_elevenInchLandscapeStaysTwoColumnWithTheInspectorDraggedTo420() {
        // 1210 - 420 = 790pt main pane.
        let layout = PlayerLayout(isRegular: true, pane: CGSize(width: 790, height: 800))

        XCTAssertTrue(layout.isTwoColumn)
        XCTAssertEqual(layout.gutter, 24)
        XCTAssertEqual(layout.coverSide, 316, accuracy: 0.01)
        XCTAssertEqual(layout.controlsWidth, 402, accuracy: 0.01)
    }

    func test_miniLandscapeStaysTwoColumnWithTheInspectorDraggedTo420AndKeepsControlsAbove330() {
        // 1133 - 420 = 713pt main pane.
        let layout = PlayerLayout(isRegular: true, pane: CGSize(width: 713, height: 700))

        XCTAssertTrue(layout.isTwoColumn)
        XCTAssertEqual(layout.gutter, 24)
        XCTAssertEqual(layout.coverSide, 285.2, accuracy: 0.01)
        XCTAssertEqual(layout.controlsWidth, 355.8, accuracy: 0.01)
    }

    func test_regularPortraitIsOneCenteredColumnWithA440CoverAnd520Controls() {
        let layout = PlayerLayout(isRegular: true, pane: CGSize(width: 834, height: 1150))

        XCTAssertFalse(layout.isTwoColumn, "834 < 1150 × 0.8")
        XCTAssertEqual(layout.coverSide, 440, accuracy: 0.01)
        XCTAssertEqual(layout.controlsWidth, 520, accuracy: 0.01)
    }

    func test_duoLandscapeWithTheInspectorOpenDropsToOneColumn() {
        // 867 - 360 = 507pt main pane.
        let layout = PlayerLayout(isRegular: true, pane: CGSize(width: 507, height: 600))

        XCTAssertFalse(layout.isTwoColumn)
        XCTAssertEqual(layout.coverSide, 180, accuracy: 0.01, "600 - 420 left over for the controls")
        XCTAssertEqual(layout.controlsWidth, 459, accuracy: 0.01)
    }

    func test_shortAndNarrowCompactWindowStaysOneColumnWhateverItsAspect() {
        // The legacy width / height > 0.8 fallback put this in two columns.
        let layout = PlayerLayout(isRegular: false, pane: CGSize(width: 600, height: 500))

        XCTAssertFalse(layout.isTwoColumn)
        XCTAssertEqual(layout.coverSide, 140, accuracy: 0.01, "floored at 140")
        XCTAssertEqual(layout.controlsWidth, 520, accuracy: 0.01)
    }

    func test_compactPhoneKeepsThe340CoverCap() {
        let layout = PlayerLayout(isRegular: false, pane: CGSize(width: 402, height: 874 - 60))

        XCTAssertFalse(layout.isTwoColumn)
        XCTAssertEqual(layout.coverSide, 294, accuracy: 0.01, "814 - 520 left over for the controls")
        XCTAssertEqual(layout.controlsWidth, 354, accuracy: 0.01)
    }

    func test_regularWindowNarrowerThan700StaysOneColumnEvenWhenWide() {
        let layout = PlayerLayout(isRegular: true, pane: CGSize(width: 690, height: 400))

        XCTAssertFalse(layout.isTwoColumn)
    }

    // MARK: - Speed and Sleep Timer popovers

    func test_popoversAre420WideAndCappedInATallRegularWindow() {
        XCTAssertEqual(PlayerPopover.speed.size(isRegular: true, windowHeight: 834), CGSize(width: 420, height: 370))
        XCTAssertEqual(PlayerPopover.sleep.size(isRegular: true, windowHeight: 834), CGSize(width: 420, height: 440))
    }

    func test_popoversShrinkToFitAShortRegularByCompactWindow() {
        // 880 × 460 freeform: an arrow popover still, so it must fit.
        XCTAssertEqual(PlayerPopover.speed.size(isRegular: true, windowHeight: 400), CGSize(width: 420, height: 336))
        XCTAssertEqual(PlayerPopover.sleep.size(isRegular: true, windowHeight: 400), CGSize(width: 420, height: 336))
        XCTAssertEqual(PlayerPopover.speed.size(isRegular: true, windowHeight: 300), CGSize(width: 420, height: 260), "floored")
        XCTAssertEqual(PlayerPopover.sleep.size(isRegular: true, windowHeight: 300), CGSize(width: 420, height: 280), "floored")
    }

    func test_popoversLeaveTheirSizeToTheSheetInCompactWidth() {
        XCTAssertNil(PlayerPopover.speed.size(isRegular: false, windowHeight: 834))
        XCTAssertNil(PlayerPopover.sleep.size(isRegular: false, windowHeight: 834))
    }

    // MARK: - iPhone Duo fold crease

    func test_partiallyOpenDuoPutsTheCoverOnTheLeftPageAndTheControlsOnTheRight() throws {
        // Measured in the simulator at 130°: a 40pt vertical band at
        // x = 455.5...495.5 with 20pt margins either side.
        let stage = CGSize(width: 951, height: 560)
        let crease = try XCTUnwrap(PlayerCreaseLayout(
            division: CGRect(x: 455.5, y: 0, width: 40, height: 600),
            leadingMargin: 20, trailingMargin: 20,
            stage: stage, coverSide: 418.44
        ))

        XCTAssertEqual(crease.leadingPageWidth, 411.5, accuracy: 0.01)
        XCTAssertEqual(crease.creaseWidth, 80, accuracy: 0.01)
        XCTAssertEqual(crease.trailingPageWidth, 411.5, accuracy: 0.01)
        XCTAssertEqual(crease.coverSide, 395.5, accuracy: 0.01, "fits inside the left page")
        XCTAssertEqual(crease.controlsWidth, 395.5, accuracy: 0.01, "fits inside the right page")
        XCTAssertEqual(
            PlayerLayout.margin + crease.leadingPageWidth + crease.creaseWidth + crease.trailingPageWidth + PlayerLayout.margin,
            stage.width, accuracy: 0.01, "the two pages and the crease span the stage exactly"
        )
    }

    func test_creaseKeepsTheCoverAtItsLayoutSizeWhenThePageHasRoom() throws {
        let crease = try XCTUnwrap(PlayerCreaseLayout(
            division: CGRect(x: 455.5, y: 0, width: 40, height: 600),
            leadingMargin: 20, trailingMargin: 20,
            stage: CGSize(width: 951, height: 560), coverSide: 300
        ))

        XCTAssertEqual(crease.coverSide, 300, accuracy: 0.01)
    }

    func test_horizontalOrEmptyDivisionsDoNotSplitThePlayer() {
        let stage = CGSize(width: 951, height: 560)
        XCTAssertNil(PlayerCreaseLayout(
            division: CGRect(x: 0, y: 300, width: 951, height: 40),
            leadingMargin: 0, trailingMargin: 0, stage: stage, coverSide: 400
        ), "a tabletop crease runs across the controls, not between the columns")
        XCTAssertNil(PlayerCreaseLayout(
            division: .zero,
            leadingMargin: 20, trailingMargin: 20, stage: stage, coverSide: 400
        ))
    }
}
