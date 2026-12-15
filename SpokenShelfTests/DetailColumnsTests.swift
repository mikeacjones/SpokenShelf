import CoreGraphics
import XCTest
@testable import SpokenShelf

/// Book Detail and Series Detail on wide canvases: when they split into a
/// 300pt summary column beside a main column, where the columns go (also
/// across a partly open iPhone Duo's fold), and when the summary column
/// stays pinned while the page scrolls. Expected figures are worked from
/// the layout specification, not from the code.
final class DetailColumnsTests: XCTestCase {

    // MARK: - Two columns at 760pt and wider

    func test_aWideRegularCanvasSplitsIntoA300ptColumnAndAMainColumnInside1120() {
        // 13-inch iPad landscape inside the tab bar: 1210pt.
        let columns = DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false)
        XCTAssertTrue(columns.isTwoColumn)
        XCTAssertEqual(columns.margin, 24)
        // (1210 - 1120) / 2 + 24
        XCTAssertEqual(columns.leading.minX, 69)
        XCTAssertEqual(columns.leading.width, 300)
        // 69 + 300 + 32
        XCTAssertEqual(columns.trailing.minX, 401)
        // 1120 - 48 - 300 - 32
        XCTAssertEqual(columns.trailing.width, 740)
    }

    func test_exactly760ptSplitsWithA380ptMainColumn() {
        let columns = DetailColumns(width: 760, isRegular: true, isAccessibilitySize: false)
        XCTAssertTrue(columns.isTwoColumn)
        XCTAssertEqual(columns.leading.minX, 24)
        XCTAssertEqual(columns.trailing.minX, 356)
        XCTAssertEqual(columns.trailing.width, 380)
    }

    func test_narrowerRegularPanesStayOneColumnWith24ptMargins() {
        // Just under, iPad mini portrait, and unfolded Duo portrait.
        for width: CGFloat in [759, 744, 669] {
            let columns = DetailColumns(width: width, isRegular: true, isAccessibilitySize: false)
            XCTAssertFalse(columns.isTwoColumn, "\(width)pt")
            XCTAssertEqual(columns.margin, 24, "\(width)pt")
        }
    }

    func test_compactWidthIsAlwaysOneColumnWith16ptMargins() {
        for width: CGFloat in [375, 466, 900] {
            let columns = DetailColumns(width: width, isRegular: false, isAccessibilitySize: false)
            XCTAssertFalse(columns.isTwoColumn, "\(width)pt")
            XCTAssertEqual(columns.margin, 16, "\(width)pt")
        }
    }

    func test_accessibilityTextSizesStayOneColumnEvenOnTheWidestCanvas() {
        let columns = DetailColumns(width: 1376, isRegular: true, isAccessibilitySize: true)
        XCTAssertFalse(columns.isTwoColumn)
        XCTAssertEqual(columns.margin, 24)
    }

    func test_anUnmeasuredWidthIsOneColumn() {
        XCTAssertFalse(DetailColumns(width: 0, isRegular: true, isAccessibilitySize: false).isTwoColumn)
    }

    // MARK: - A partly open iPhone Duo's fold

    func test_aFoldCentresThe300ptColumnOnTheLeftPageAndStartsTheMainColumnPastIt() {
        // Duo landscape at 130°: a 40pt band at x = 455.5...495.5.
        let columns = DetailColumns(width: 951, isRegular: true, isAccessibilitySize: false, fold: 455.5...495.5)
        XCTAssertTrue(columns.isTwoColumn)
        // Left page 24 ..< 439.5 is 415.5 wide; 300 centred in it.
        XCTAssertEqual(columns.leading.width, 300)
        XCTAssertEqual(columns.leading.minX, 81.75)
        // 495.5 + 16 ..< 951 - 24
        XCTAssertEqual(columns.trailing.minX, 511.5)
        XCTAssertEqual(columns.trailing.width, 415.5)
    }

    func test_aLeftPageNarrowerThan300ptGivesTheSummaryColumnThePageWidth() {
        let columns = DetailColumns(width: 951, isRegular: true, isAccessibilitySize: false, fold: 300...340)
        XCTAssertTrue(columns.isTwoColumn)
        // 24 ..< 284
        XCTAssertEqual(columns.leading.minX, 24)
        XCTAssertEqual(columns.leading.width, 260)
        XCTAssertEqual(columns.trailing.minX, 356)
        XCTAssertEqual(columns.trailing.width, 571)
    }

    func test_aRightPageUnder350ptCollapsesToOneColumn() {
        // 883 - 24 - (495.5 + 16) = 347.5
        let columns = DetailColumns(width: 883, isRegular: true, isAccessibilitySize: false, fold: 455.5...495.5)
        XCTAssertFalse(columns.isTwoColumn)
        XCTAssertEqual(columns.margin, 24)
    }

    func test_aTrailingVerticalRailUsesTheRailAsOuterMarginSoPartiallyOpenDuoStaysTwoColumn() {
        // Real iPhone Duo at 130° (951×669pt): the 84pt trailing vertical rail leaves an 867pt
        // scroll container with the 40pt physical fold crease still at x = 455.5...495.5.
        let withoutRail = DetailColumns(width: 867, isRegular: true, isAccessibilitySize: false, fold: 455.5...495.5)
        XCTAssertFalse(withoutRail.isTwoColumn)

        let withRail = DetailColumns(
            width: 867,
            isRegular: true,
            isAccessibilitySize: false,
            fold: 455.5...495.5,
            hasTrailingRail: true
        )
        XCTAssertTrue(withRail.isTwoColumn)
        XCTAssertEqual(withRail.leading.minX, 81.75)
        XCTAssertEqual(withRail.leading.width, 300)
        XCTAssertEqual(withRail.trailing.minX, 511.5)
        // 867 - 4 - 511.5 = 351.5 >= 350
        XCTAssertEqual(withRail.trailing.width, 351.5)
    }

    func test_aFoldOutsideTheCanvasIsIgnored() {
        let columns = DetailColumns(width: 900, isRegular: true, isAccessibilitySize: false, fold: 1000...1040)
        XCTAssertTrue(columns.isTwoColumn)
        // (900 - 900) / 2 + 24; no 1120 cap reached.
        XCTAssertEqual(columns.leading.minX, 24)
        XCTAssertEqual(columns.trailing.minX, 356)
        XCTAssertEqual(columns.trailing.width, 520)
    }

    // MARK: - Proportions in each arrangement

    func test_heroCoverIs300InTwoColumns260InNarrowRegularAnd220InCompact() {
        XCTAssertEqual(DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false).heroCover, 300)
        XCTAssertEqual(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false).heroCover, 260)
        XCTAssertEqual(DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: true).heroCover, 260)
        XCTAssertEqual(DetailColumns(width: 375, isRegular: false, isAccessibilitySize: false).heroCover, 220)
    }

    func test_primaryActionsAreCappedAt420OnlyInNarrowRegularAtStandardTextSizes() {
        XCTAssertEqual(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false).primaryActionsMaxWidth, 420)
        XCTAssertNil(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: true).primaryActionsMaxWidth)
        XCTAssertNil(DetailColumns(width: 375, isRegular: false, isAccessibilitySize: false).primaryActionsMaxWidth)
        // The 300pt column bounds it already.
        XCTAssertNil(DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false).primaryActionsMaxWidth)
    }

    func test_aboutCollapsesTo8LinesInRegularAnd4InCompact() {
        XCTAssertEqual(DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false).aboutLineLimit, 8)
        XCTAssertEqual(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false).aboutLineLimit, 8)
        XCTAssertEqual(DetailColumns(width: 375, isRegular: false, isAccessibilitySize: false).aboutLineLimit, 4)
    }

    func test_twoColumnsShow15ChaptersBeforeShowAllAndOneColumnShows8() {
        XCTAssertEqual(DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false).chapterPreview, 15)
        XCTAssertEqual(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false).chapterPreview, 8)
        XCTAssertEqual(DetailColumns(width: 375, isRegular: false, isAccessibilitySize: false).chapterPreview, 8)
    }

    func test_genresAndTagsPairOnlyWhenBothHaveChipsAndTheMainColumnIsAtLeast520() {
        let wide = DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false)
        XCTAssertTrue(wide.pairsLabels(genres: 2, tags: 9))
        XCTAssertFalse(wide.pairsLabels(genres: 0, tags: 9))
        XCTAssertFalse(wide.pairsLabels(genres: 2, tags: 0))
        // 900pt: main column exactly 520.
        XCTAssertTrue(DetailColumns(width: 900, isRegular: true, isAccessibilitySize: false).pairsLabels(genres: 2, tags: 9))
        // 899pt: main column 519.
        XCTAssertFalse(DetailColumns(width: 899, isRegular: true, isAccessibilitySize: false).pairsLabels(genres: 2, tags: 9))
        XCTAssertFalse(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false).pairsLabels(genres: 2, tags: 9))
    }

    func test_moreInTheSeriesCoversAreCappedAt160InTwoColumnsAndUnchangedInOne() {
        XCTAssertEqual(DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false).seriesShelfCover, 160)
        // A 380pt main column: (380 - 48) / 2.25, rounded down.
        XCTAssertEqual(DetailColumns(width: 760, isRegular: true, isAccessibilitySize: false).seriesShelfCover, 147)
        XCTAssertNil(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false).seriesShelfCover)
    }

    func test_seriesCoverFanIs120InTwoColumns116InNarrowRegularAnd104InCompact() {
        XCTAssertEqual(DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false).coverFanTile, 120)
        XCTAssertEqual(DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false).coverFanTile, 116)
        XCTAssertEqual(DetailColumns(width: 375, isRegular: false, isAccessibilitySize: false).coverFanTile, 104)
    }

    func test_seriesBookRowsGrowInRegularWidth() {
        let regularWide = DetailColumns(width: 1210, isRegular: true, isAccessibilitySize: false)
        let regularNarrow = DetailColumns(width: 669, isRegular: true, isAccessibilitySize: false)
        let compact = DetailColumns(width: 375, isRegular: false, isAccessibilitySize: false)

        XCTAssertEqual(regularWide.seriesRowCover, 80)
        XCTAssertEqual(regularWide.seriesRowProgressMaxWidth, 220)
        XCTAssertEqual(regularNarrow.seriesRowCover, 80)
        XCTAssertEqual(regularNarrow.seriesRowProgressMaxWidth, 220)
        XCTAssertEqual(compact.seriesRowCover, 72)
        XCTAssertEqual(compact.seriesRowProgressMaxWidth, 160)
    }

    // MARK: - The pinned summary column

    func test_theSummaryColumnPinsOnlyWhileItFitsTheVisibleHeight() {
        XCTAssertTrue(DetailSticky.pins(leadingHeight: 600, visibleSafeHeight: 700))
        XCTAssertTrue(DetailSticky.pins(leadingHeight: 700, visibleSafeHeight: 700))
        XCTAssertFalse(DetailSticky.pins(leadingHeight: 701, visibleSafeHeight: 700), "taller than the window: scrolls")
        XCTAssertFalse(DetailSticky.pins(leadingHeight: 0, visibleSafeHeight: 700), "not yet measured")
    }

    func test_aPinnedColumnFollowsTheScrollUntilTheBottomOfTheTwoColumns() {
        // At rest: no offset.
        XCTAssertEqual(DetailSticky.offset(scrollOffset: 0, leadingHeight: 600, rowHeight: 1000, visibleSafeHeight: 700), 0)
        // Overscrolled above top: no offset.
        XCTAssertEqual(DetailSticky.offset(scrollOffset: -40, leadingHeight: 600, rowHeight: 1000, visibleSafeHeight: 700), 0)
        // Scrolled 200pt: held below the top safe area.
        XCTAssertEqual(DetailSticky.offset(scrollOffset: 200, leadingHeight: 600, rowHeight: 1000, visibleSafeHeight: 700), 200)
        // Never past the bottom of the taller main column (travel = 400).
        XCTAssertEqual(DetailSticky.offset(scrollOffset: 900, leadingHeight: 600, rowHeight: 1000, visibleSafeHeight: 700), 400)
        // Main column shorter than or equal to summary: no travel.
        XCTAssertEqual(DetailSticky.offset(scrollOffset: 200, leadingHeight: 600, rowHeight: 580, visibleSafeHeight: 700), 0)
        // Short window where summary is taller than viewport: degrades to normal scrolling (offset 0).
        XCTAssertEqual(DetailSticky.offset(scrollOffset: 200, leadingHeight: 600, rowHeight: 1000, visibleSafeHeight: 400), 0)
    }

    // MARK: - About

    func test_moreShowsOnlyWhenTheCollapsedTextIsShorterThanTheWholeText() {
        XCTAssertTrue(DetailColumns.truncates(fullHeight: 160, collapsedHeight: 80))
        XCTAssertFalse(DetailColumns.truncates(fullHeight: 80, collapsedHeight: 80))
        XCTAssertFalse(DetailColumns.truncates(fullHeight: 80.4, collapsedHeight: 80), "sub-point rounding")
        XCTAssertFalse(DetailColumns.truncates(fullHeight: 0, collapsedHeight: 0), "not yet measured")
    }
}
