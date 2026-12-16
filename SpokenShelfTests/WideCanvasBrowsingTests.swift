import SwiftUI
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Home shelves, Library grids, readable-width lists and cover preloading
/// across compact iPhones, unfolded iPhone Duo and iPad canvases.
@MainActor
final class WideCanvasBrowsingTests: XCTestCase {
    // MARK: Home shelf covers

    func test_shelfCoverKeepsTheCompactFormulaUpTo860AndRampsTo196By1150() {
        // Compact: two covers and a quarter of a third, 120...176.
        XCTAssertEqual(CoverSize.shelf(in: 320), 120)
        XCTAssertEqual(CoverSize.shelf(in: 393), 153)
        XCTAssertEqual(CoverSize.shelf(in: 466), 176)
        XCTAssertEqual(CoverSize.shelf(in: 669), 176)
        XCTAssertEqual(CoverSize.shelf(in: 860), 176)
        // Linear 176 → 196 across 860...1150.
        XCTAssertEqual(CoverSize.shelf(in: 1000), 185)
        XCTAssertEqual(CoverSize.shelf(in: 1005), 186)
        XCTAssertEqual(CoverSize.shelf(in: 1150), 196)
        // Capped, still inside the 200pt server bucket.
        XCTAssertEqual(CoverSize.shelf(in: 1376), 196)
        XCTAssertEqual(CoverSize.shelf(in: 2000), 196)
    }

    /// A long title or multi-line author on a Home shelf must not shrink its
    /// square cover artwork, and titles cap at two lines before truncating.
    func test_bookGridCellKeepsFullSquareCoverAndCapsTitleAtTwoLines() {
        XCTAssertEqual(BookGridCell.titleLineLimit, 2)
        let model = AppModel(isDemo: true)
        defer { model.prepareToBeReplaced() }

        let shortBook = book("short", title: "Rama", author: "Arthur C. Clarke")
        let twoLineBook = book(
            "two",
            title: "Large Language Models: The Hard Parts",
            author: "Thársis T. P. Souza, Jonathan K. Regenstein Jr., Simon Guest"
        )
        let veryLongBook = book(
            "long",
            title: "Large Language Models: The Hard Parts — Open Source AI Solutions for Common Production Pitfalls and Beyond",
            author: "Thársis T. P. Souza, Jonathan K. Regenstein Jr., Simon Guest"
        )

        let cellWidth: CGFloat = CoverSize.shelf(in: 393) // 153pt
        let shortHost = UIHostingController(rootView: withEnvironment(BookGridCell(item: shortBook), model: model))
        let twoLineHost = UIHostingController(rootView: withEnvironment(BookGridCell(item: twoLineBook), model: model))
        let veryLongHost = UIHostingController(rootView: withEnvironment(BookGridCell(item: veryLongBook), model: model))

        let shortSize = shortHost.sizeThatFits(in: CGSize(width: cellWidth, height: .greatestFiniteMagnitude))
        let twoLineSize = twoLineHost.sizeThatFits(in: CGSize(width: cellWidth, height: .greatestFiniteMagnitude))
        let veryLongSize = veryLongHost.sizeThatFits(in: CGSize(width: cellWidth, height: .greatestFiniteMagnitude))

        // Titles wrap up to 2 lines and truncate after that.
        XCTAssertGreaterThan(twoLineSize.height, shortSize.height + 10, "a multi-line title/author adds vertical height")
        XCTAssertEqual(veryLongSize.height, twoLineSize.height, accuracy: 1, "titles beyond 2 lines truncate instead of growing a 3rd line")

        // Under a LazyHStack height proposal sized for the shorter neighbor,
        // the longer cell must NOT compress its cover to squeeze into shortSize.height.
        let constrainedLongSize = twoLineHost.sizeThatFits(in: CGSize(width: cellWidth, height: shortSize.height))
        XCTAssertEqual(
            constrainedLongSize.height,
            twoLineSize.height,
            accuracy: 1,
            "BookGridCell keeps its full square cover height even when proposed a shorter neighbor's height"
        )
        XCTAssertEqual(constrainedLongSize.width, cellWidth, accuracy: 1)
    }

    // MARK: Library grid

    func test_regularGridUses160MinimumForThreeToSevenColumnsAcrossDuoAndIPadWidths() {
        let expected: [(width: CGFloat, columns: Int)] = [
            (669, 3), (683, 3), (744, 4), (834, 4), (867, 4),
            (1024, 5), (1032, 5), (1133, 6), (1210, 6), (1366, 7), (1376, 7),
        ]
        for (width, columns) in expected {
            XCTAssertEqual(CoverSize.gridColumns(containerWidth: width, isRegular: true, isAccessibilitySize: false), columns,
                           "\(width)pt regular container")
        }
        XCTAssertEqual(CoverSize.gridMinimum(isRegular: true, isAccessibilitySize: false), 160)
        XCTAssertEqual(CoverSize.gridMinimum(isRegular: false, isAccessibilitySize: false), 150)
        XCTAssertEqual(CoverSize.gridMinimum(isRegular: true, isAccessibilitySize: true), 260)
        XCTAssertEqual(CoverSize.gridMinimum(isRegular: false, isAccessibilitySize: true), 260)
    }

    func test_compactAndAccessibilityGridsKeepTheirMinimums() {
        // iPhone 17: two columns, as before.
        XCTAssertEqual(CoverSize.gridColumns(containerWidth: 402, isRegular: false, isAccessibilitySize: false), 2)
        // A 150pt minimum would fit five columns in a 834pt compact container; 160 would fit four.
        XCTAssertEqual(CoverSize.gridColumns(containerWidth: 834, isRegular: false, isAccessibilitySize: false), 4)
        XCTAssertEqual(CoverSize.gridColumns(containerWidth: 870, isRegular: false, isAccessibilitySize: false), 5)
        XCTAssertEqual(CoverSize.gridColumns(containerWidth: 1210, isRegular: true, isAccessibilitySize: true), 4)
        XCTAssertEqual(CoverSize.gridColumns(containerWidth: 320, isRegular: false, isAccessibilitySize: true), 1)
    }

    func test_outerMarginIs24InRegularAnd16InCompact() {
        XCTAssertEqual(Spacing.margin(isRegular: true), 24)
        XCTAssertEqual(Spacing.margin(isRegular: false), 16)
    }

    // MARK: Readable-width lists

    func test_readableListMarginsCenterA760ColumnOnlyInWideRegularContainers() {
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 1210, maxWidth: 760, isRegular: true), 225)
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 1376, maxWidth: 760, isRegular: true), 308)
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 809, maxWidth: 760, isRegular: true), 24)
        // Narrow regular containers (Duo portrait, Split View, sheets) keep the system margins.
        XCTAssertNil(ReadableListWidth.margin(containerWidth: 808, maxWidth: 760, isRegular: true))
        XCTAssertNil(ReadableListWidth.margin(containerWidth: 669, maxWidth: 760, isRegular: true))
        // Compact is untouched at any width.
        XCTAssertNil(ReadableListWidth.margin(containerWidth: 1210, maxWidth: 760, isRegular: false))
        // Other columns.
        XCTAssertNil(ReadableListWidth.margin(containerWidth: 540, maxWidth: 520, isRegular: true))
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 1000, maxWidth: 520, isRegular: true), 240)
    }

    // MARK: Empty states

    func test_regularEmptyStatesOffsetForTheMiniPlayerOnlyWhileABookIsLoaded() {
        XCTAssertEqual(EmptyStateOffset.bottom(isRegular: true, hasLoadedItem: true), 48)
        XCTAssertEqual(EmptyStateOffset.bottom(isRegular: true, hasLoadedItem: false), 0)
        // Compact keeps each screen's own offset.
        XCTAssertEqual(EmptyStateOffset.bottom(isRegular: false, hasLoadedItem: false, compact: 48), 48)
        XCTAssertEqual(EmptyStateOffset.bottom(isRegular: false, hasLoadedItem: true, compact: 48), 48)
        XCTAssertEqual(EmptyStateOffset.bottom(isRegular: false, hasLoadedItem: true), 0)
    }

    func test_searchShowsItsIdlePromptOnlyWithNoQueryAndNoRecents() {
        XCTAssertTrue(SearchView.showsIdlePrompt(query: "", recents: []))
        XCTAssertTrue(SearchView.showsIdlePrompt(query: "   ", recents: []))
        XCTAssertFalse(SearchView.showsIdlePrompt(query: "", recents: ["dune"]))
        XCTAssertFalse(SearchView.showsIdlePrompt(query: "dune", recents: []))
    }

    // MARK: Cover preloading budgets

    private func canvas(_ width: CGFloat, regular: Bool, accessibility: Bool = false, list: Bool = false) -> CoverPreloader.Canvas {
        CoverPreloader.Canvas(width: width, isRegular: regular, isAccessibilitySize: accessibility, homeShowsList: list)
    }

    func test_homePreloadUsesTheDisplayedCoverWidth() {
        XCTAssertEqual(canvas(393, regular: false).homeCoverWidth, 153)
        XCTAssertEqual(canvas(1376, regular: true).homeCoverWidth, 196)
        XCTAssertEqual(canvas(1376, regular: true, list: true).homeCoverWidth, 56)
        XCTAssertEqual(canvas(393, regular: false, accessibility: true).homeCoverWidth, 56)
    }

    func test_perShelfScalesWithVisibleCoversBetweenSixAndTen() {
        XCTAssertEqual(canvas(393, regular: false).perShelf, 6)
        XCTAssertEqual(canvas(1024, regular: true).perShelf, 8)
        XCTAssertEqual(canvas(1210, regular: true).perShelf, 9)
        XCTAssertEqual(canvas(1376, regular: true).perShelf, 10)
        // List mode, whatever the width.
        XCTAssertEqual(canvas(1376, regular: true, list: true).perShelf, 8)
        XCTAssertEqual(canvas(393, regular: false, accessibility: true).perShelf, 8)
        XCTAssertEqual(CoverPreloader.shelfScrollAhead, 4)
    }

    func test_libraryBudgetsScaleWithGridColumnsAndStayFixedForLists() {
        XCTAssertEqual(CoverPreloader.libraryCount(columns: 2), 16)
        XCTAssertEqual(CoverPreloader.libraryCount(columns: 3), 18)
        XCTAssertEqual(CoverPreloader.libraryCount(columns: 7), 42)
        XCTAssertEqual(CoverPreloader.libraryCount(columns: nil), 16)
        XCTAssertEqual(CoverPreloader.scrollAhead(columns: 2), 12)
        XCTAssertEqual(CoverPreloader.scrollAhead(columns: 5), 15)
        XCTAssertEqual(CoverPreloader.scrollAhead(columns: 7), 21)
        XCTAssertEqual(CoverPreloader.scrollAhead(columns: nil), 12)
        XCTAssertEqual(canvas(1376, regular: true).gridColumns, 7)
        XCTAssertEqual(canvas(402, regular: false).gridColumns, 2)
    }

    func test_aheadReturnsTheItemsAfterTheOneThatAppeared() {
        let items = (1...10).map { book("\($0)") }
        XCTAssertEqual(CoverPreloader.ahead(of: items[2], in: items, count: 4).map(\.id), ["4", "5", "6", "7"])
        XCTAssertEqual(CoverPreloader.ahead(of: items[8], in: items, count: 4).map(\.id), ["10"])
        XCTAssertTrue(CoverPreloader.ahead(of: items[9], in: items, count: 4).isEmpty)
        XCTAssertTrue(CoverPreloader.ahead(of: book("elsewhere"), in: items, count: 4).isEmpty)
    }

    func test_preloadRequestsWalkShelvesInOrderAtTheCanvasBudgets() {
        LibraryService.coverBase = URL(string: "https://example.test")
        let first = (1...12).map { book("a\($0)") }
        let second = (1...12).map { book("b\($0)") }
        let library = (1...60).map { book("l\($0)") }
        let wide = canvas(1376, regular: true)
        let requests = CoverPreloader.requests(shelves: [first, second], library: library, libraryIsGrid: true,
                                               gridWidth: 176, canvas: wide, scale: 2)
        XCTAssertEqual(requests.count, 10 + 10 + 42)
        XCTAssertEqual(requests[0].url, CoverURL.url(base: LibraryService.coverURL(for: first[0]), width: 196, scale: 2))
        XCTAssertEqual(requests[0].maxPixel, 392)
        XCTAssertTrue(requests[0].url.absoluteString.contains("width=400"))
        XCTAssertEqual(requests[10].url, CoverURL.url(base: LibraryService.coverURL(for: second[0]), width: 196, scale: 2))
        XCTAssertEqual(requests[20].url, CoverURL.url(base: LibraryService.coverURL(for: library[0]), width: 176, scale: 2))

        let listHome = CoverPreloader.requests(shelves: [first], library: library, libraryIsGrid: false,
                                               gridWidth: nil, canvas: canvas(1376, regular: true, list: true), scale: 3)
        XCTAssertEqual(listHome.count, 8 + 16)
        XCTAssertTrue(listHome.allSatisfy { $0.url.absoluteString.contains("width=240") })
    }

    func test_modelPreloadsHomeSectionsInTheirShownOrder() async throws {
        let model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.updateCoverBase()
        await model.syncNow()
        defer { model.prepareToBeReplaced() }

        XCTAssertFalse(model.cache.isOffline)
        let home = model.homeSections()
        XCTAssertFalse(home.recentlyAdded.isEmpty)
        XCTAssertFalse(home.continueListening.isEmpty, "demo has books in progress")
        // Recently Added moved above Continue; Up Next and Continue Series hidden.
        model.settings.homeLayout = HomeLayout(order: [.recentlyAdded, .continueListening, .upNext, .continueSeries, .downloaded],
                                               hidden: [.upNext, .continueSeries, .downloaded])
        let wide = canvas(1210, regular: true)
        func urls(_ items: [ShelfCore.LibraryItem]) -> [URL] {
            items.prefix(wide.perShelf).compactMap { CoverURL.url(base: LibraryService.coverURL(for: $0), width: 196, scale: 2) }
        }
        let expected = urls(home.recentlyAdded) + urls(home.continueListening)
        XCTAssertFalse(expected.isEmpty)
        let requests = model.coverPreloadRequests(canvas: wide, scale: 2)
        XCTAssertEqual(Array(requests.prefix(expected.count).map(\.url)), expected)
        XCTAssertEqual(requests.first?.maxPixel, 392)

        // List mode loads the 56pt row bucket, 8 per section.
        let list = canvas(1210, regular: true, list: true)
        let rows = model.coverPreloadRequests(canvas: list, scale: 2)
        let firstRow = try XCTUnwrap(home.recentlyAdded.first)
        XCTAssertEqual(rows.first?.url, CoverURL.url(base: LibraryService.coverURL(for: firstRow), width: 56, scale: 2))
        XCTAssertEqual(rows.first?.maxPixel, 112)

        // Offline layout promotes Downloaded to the front even when hidden online.
        let shownOffline = model.settings.homeLayout.shown(offline: true)
        XCTAssertEqual(shownOffline.first, .downloaded)
    }

    // MARK: Readable-width list layout

    func test_readableListWidthCentersRowsInRegularAndKeepsTheSameListAcrossResizes() throws {
        let root = List(0..<6, id: \.self) { Text("Row \($0)") }
            .listStyle(.plain)
            .readableListWidth()
        let hosting = UIHostingController(rootView: root)
        let window = makeWindow(CGSize(width: 1210, height: 834))
        defer { window.rootViewController = nil; window.isHidden = true }
        window.rootViewController = hosting
        window.makeKeyAndVisible()

        apply(hosting, window, CGSize(width: 1210, height: 834), .regular)
        let collection = try XCTUnwrap(findView(UICollectionView.self, in: window))
        let wideCell = try XCTUnwrap(firstCell(in: collection))
        let wideFrame = wideCell.convert(wideCell.bounds, to: window)
        XCTAssertEqual(wideFrame.minX, 225, accuracy: 1)
        XCTAssertEqual(wideFrame.width, 760, accuracy: 1)

        apply(hosting, window, CGSize(width: 669, height: 951), .regular)
        let duoCell = try XCTUnwrap(firstCell(in: collection))
        XCTAssertEqual(duoCell.convert(duoCell.bounds, to: window).minX, 0, accuracy: 1, "narrow regular keeps system margins")

        apply(hosting, window, CGSize(width: 375, height: 812), .compact)
        let compactCell = try XCTUnwrap(firstCell(in: collection))
        XCTAssertEqual(compactCell.convert(compactCell.bounds, to: window).width, 375, accuracy: 1)
        XCTAssertTrue(findView(UICollectionView.self, in: window) === collection, "the List is never rebuilt")
    }

    func test_bookmarksViewAppliesReadableWidthWhileStandaloneBookmarkListKeepsCompactInspectorWidth() async throws {
        let model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.updateCoverBase()
        await model.syncNow()
        defer { model.prepareToBeReplaced() }

        let sampleBook = try XCTUnwrap(model.cache.books.first)
        _ = await model.bookmarks.add(itemID: sampleBook.id, time: 120, title: "Wide test note")

        // Top-level BookmarksView centers to 760pt on a 1210pt regular canvas.
        let bookmarksRoot = NavigationStack { BookmarksView() }
            .modifier(ThemeRoot(settings: model.settings))
            .environment(model)
            .environment(model.cache)
            .environment(model.bookmarks)
            .environment(model.player)
            .environment(model.downloads)
            .environment(model.settings)
        let wideHost = UIHostingController(rootView: bookmarksRoot)
        let wideWindow = makeWindow(CGSize(width: 1210, height: 834))
        defer { wideWindow.rootViewController = nil; wideWindow.isHidden = true }
        wideWindow.rootViewController = wideHost
        wideWindow.makeKeyAndVisible()
        apply(wideHost, wideWindow, CGSize(width: 1210, height: 834), .regular)

        let wideCollection = try XCTUnwrap(findView(UICollectionView.self, in: wideWindow))
        let wideCell = try XCTUnwrap(firstCell(in: wideCollection))
        let wideFrame = wideCell.convert(wideCell.bounds, to: wideWindow)
        XCTAssertLessThanOrEqual(wideFrame.width, 760 + 2, "BookmarksView caps grouped list rows inside 760pt")
        XCTAssertEqual(wideFrame.midX, wideWindow.bounds.midX, accuracy: 2, "BookmarksView centers rows")

        // Inner BookmarkList inside a 360pt inspector container keeps compact margins (not narrowed by 760pt logic).
        let groups = BookmarkGroup.byBook(model.bookmarks.all())
        let inspectorRoot = BookmarkList(groups: groups) { _ in }
            .modifier(ThemeRoot(settings: model.settings))
            .environment(model)
            .environment(model.cache)
            .environment(model.bookmarks)
            .environment(model.player)
            .environment(model.downloads)
            .environment(model.settings)
        let inspectorHost = UIHostingController(rootView: inspectorRoot)
        let inspectorWindow = makeWindow(CGSize(width: 360, height: 834))
        defer { inspectorWindow.rootViewController = nil; inspectorWindow.isHidden = true }
        inspectorWindow.rootViewController = inspectorHost
        inspectorWindow.makeKeyAndVisible()
        apply(inspectorHost, inspectorWindow, CGSize(width: 360, height: 834), .regular)

        let inspectorCollection = try XCTUnwrap(findView(UICollectionView.self, in: inspectorWindow))
        let inspectorCell = try XCTUnwrap(firstCell(in: inspectorCollection))
        let inspectorFrame = inspectorCell.convert(inspectorCell.bounds, to: inspectorWindow)
        XCTAssertGreaterThan(inspectorFrame.width, 300, "360pt inspector keeps standard insetGrouped width")
    }

    func test_searchViewCentersReadableListAndRendersEmptyOverlayWithoutBreakingListIdentity() async throws {
        let model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.updateCoverBase()
        await model.syncNow()
        defer { model.prepareToBeReplaced() }

        let recents = RecentSearches(defaults: model.defaults)
        recents.clear()
        let root = withEnvironment(NavigationStack { SearchView() }, model: model)
        let host = UIHostingController(rootView: root)
        let window = makeWindow(CGSize(width: 1210, height: 834))
        defer { window.rootViewController = nil; window.isHidden = true }
        window.rootViewController = host
        window.makeKeyAndVisible()
        apply(host, window, CGSize(width: 1210, height: 834), .regular)

        let collection = try XCTUnwrap(findView(UICollectionView.self, in: window))
        XCTAssertEqual(collection.numberOfSections, 0, "idle SearchView keeps List empty behind centered Search Your Library overlay")

        // Adding a recent query and remounting renders the Recent section centered inside 760pt.
        recents.add("Dune")
        let recentHost = UIHostingController(rootView: withEnvironment(NavigationStack { SearchView() }, model: model))
        window.rootViewController = recentHost
        apply(recentHost, window, CGSize(width: 1210, height: 834), .regular)
        let recentCollection = try XCTUnwrap(findView(UICollectionView.self, in: window))
        let recentCell = try XCTUnwrap(firstCell(in: recentCollection))
        let recentFrame = recentCell.convert(recentCell.bounds, to: window)
        XCTAssertLessThanOrEqual(recentFrame.width, 760 + 2, "SearchView Recent list centers within 760pt on wide regular canvas")
        XCTAssertEqual(recentFrame.midX, window.bounds.midX, accuracy: 2)
    }

    func test_bookListPlayButtonCapsAt320InRegularNonAXAndFillsCompactAndAX() async throws {
        XCTAssertEqual(BookListView.playButtonMaxWidth(isRegular: true, isAccessibilitySize: false), 320)
        XCTAssertEqual(BookListView.playButtonMaxWidth(isRegular: true, isAccessibilitySize: true), .infinity)
        XCTAssertEqual(BookListView.playButtonMaxWidth(isRegular: false, isAccessibilitySize: false), .infinity)
        XCTAssertEqual(BookListView.playButtonMaxWidth(isRegular: false, isAccessibilitySize: true), .infinity)

        let model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.updateCoverBase()
        await model.syncNow()
        defer { model.prepareToBeReplaced() }

        let book = try XCTUnwrap(model.cache.books.first)
        let libraryID = try XCTUnwrap(model.cache.selectedLibraryID)
        let list = try XCTUnwrap(
            model.bookLists.lists(libraryID: libraryID).first
                ?? model.bookLists.create(kind: .playlist, name: "Road Trip", libraryID: libraryID, bookIDs: [book.id])
        )
        let host = UIHostingController(rootView: withEnvironment(NavigationStack { BookListView(listID: list.id) }, model: model))
        let window = makeWindow(CGSize(width: 1210, height: 834))
        defer { window.rootViewController = nil; window.isHidden = true }
        window.rootViewController = host
        window.makeKeyAndVisible()

        // BookListView applies .readableListWidth(maxWidth: 760) on wide regular canvases.
        apply(host, window, CGSize(width: 1210, height: 834), .regular)
        let collection = try XCTUnwrap(findView(UICollectionView.self, in: window))
        let cell = try XCTUnwrap(firstCell(in: collection))
        let frame = cell.convert(cell.bounds, to: window)
        XCTAssertEqual(frame.width, 760, accuracy: 2, "BookListView rows center to 760pt on wide regular canvas")
        XCTAssertEqual(frame.midX, window.bounds.midX, accuracy: 2)
    }

    func test_emptyStateBottomOffsetAppliesInRegularOnlyWhenMiniPlayerHasLoadedItem() async throws {
        let model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.updateCoverBase()
        await model.syncNow()
        defer { model.prepareToBeReplaced() }

        var measuredMidY: CGFloat = 0
        let root = Color.clear
            .overlay {
                ContentUnavailableView("Empty", systemImage: "books.vertical")
                    .background {
                        GeometryReader { geo in
                            Color.clear.onChange(of: geo.frame(in: .global).midY, initial: true) { _, y in
                                measuredMidY = y
                            }
                        }
                    }
                    .emptyStateBottomOffset()
            }
            .environment(model.player)
        let host = UIHostingController(rootView: root)
        let window = makeWindow(CGSize(width: 1210, height: 834))
        defer { window.rootViewController = nil; window.isHidden = true }
        window.rootViewController = host
        window.makeKeyAndVisible()

        apply(host, window, CGSize(width: 1210, height: 834), .regular)
        let unloadedY = measuredMidY
        XCTAssertGreaterThan(unloadedY, 0)

        let sampleBook = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: sampleBook)
        apply(host, window, CGSize(width: 1210, height: 834), .regular)
        let loadedY = measuredMidY

        // 48pt bottom padding shifts the vertically centered ContentUnavailableView up by 24pt.
        XCTAssertEqual(unloadedY - loadedY, 24, accuracy: 2, "48pt bottom offset shifts centered empty state up by 24pt when MiniPlayer is active")
    }

    // MARK: Wide-canvas Library rows (Series, Authors, Lists)

    func test_coverStackAndMonogramScaleFramesAcrossCompactAndRegular() {
        var coverSize: CGSize = .zero
        let coverRoot = Color.clear.overlay {
            CoverStack(items: [book("1"), book("2"), book("3")])
                .onGeometryChange(for: CGSize.self) { $0.size } action: { coverSize = $0 }
        }
        let coverHost = UIHostingController(rootView: coverRoot)
        let window = makeWindow(CGSize(width: 375, height: 812))
        defer { window.rootViewController = nil; window.isHidden = true }
        window.rootViewController = coverHost
        window.makeKeyAndVisible()

        apply(coverHost, window, CGSize(width: 375, height: 812), .compact)
        XCTAssertEqual(coverSize.width, 72, accuracy: 0.5)
        XCTAssertEqual(coverSize.height, 64, accuracy: 0.5)

        apply(coverHost, window, CGSize(width: 1210, height: 834), .regular)
        XCTAssertEqual(coverSize.width, 116, accuracy: 0.5)
        XCTAssertEqual(coverSize.height, 100, accuracy: 0.5)

        apply(coverHost, window, CGSize(width: 375, height: 812), .compact)
        XCTAssertEqual(coverSize.width, 72, accuracy: 0.5)
        XCTAssertEqual(coverSize.height, 64, accuracy: 0.5)

        var monogramSize: CGSize = .zero
        let monogramRoot = Color.clear.overlay {
            Monogram(name: "Frank Herbert")
                .onGeometryChange(for: CGSize.self) { $0.size } action: { monogramSize = $0 }
        }
        let monogramHost = UIHostingController(rootView: monogramRoot)
        window.rootViewController = monogramHost

        apply(monogramHost, window, CGSize(width: 375, height: 812), .compact)
        XCTAssertEqual(monogramSize.width, 44, accuracy: 0.5)
        XCTAssertEqual(monogramSize.height, 44, accuracy: 0.5)

        apply(monogramHost, window, CGSize(width: 1210, height: 834), .regular)
        XCTAssertEqual(monogramSize.width, 64, accuracy: 0.5)
        XCTAssertEqual(monogramSize.height, 64, accuracy: 0.5)

        apply(monogramHost, window, CGSize(width: 375, height: 812), .compact)
        XCTAssertEqual(monogramSize.width, 44, accuracy: 0.5)
        XCTAssertEqual(monogramSize.height, 44, accuracy: 0.5)

        let compactMetrics = CoverStack.Metrics.forSizeClass(isRegular: false)
        XCTAssertEqual(compactMetrics, CoverStack.Metrics(frameSize: CGSize(width: 72, height: 64), coverSize: 52, cornerRadius: 5, offsetX: 9, offsetY: -3, shadowRadius: 2))
        let regularMetrics = CoverStack.Metrics.forSizeClass(isRegular: true)
        XCTAssertEqual(regularMetrics, CoverStack.Metrics(frameSize: CGSize(width: 116, height: 100), coverSize: 84, cornerRadius: 8, offsetX: 14, offsetY: -5, shadowRadius: 3))
    }

    func test_seriesRowAuthorListAndListsOverviewAdaptLiveBetweenRegularAndCompact() async throws {
        let model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        model.updateCoverBase()
        await model.syncNow()
        defer { model.prepareToBeReplaced() }

        let window = makeWindow(CGSize(width: 1210, height: 834))
        defer { window.rootViewController = nil; window.isHidden = true }
        window.makeKeyAndVisible()

        // 1. SeriesRow adapts live across .compact <-> .regular.
        let series = try XCTUnwrap(model.cache.series.first)
        var seriesSize: CGSize = .zero
        let seriesRoot = Color.clear.overlay(alignment: .topLeading) {
            withEnvironment(SeriesRow(series: series), model: model)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { seriesSize = $0 }
        }
        let seriesHost = UIHostingController(rootView: seriesRoot)
        window.rootViewController = seriesHost

        apply(seriesHost, window, CGSize(width: 375, height: 812), .compact)
        let compactSeriesHeight = seriesSize.height
        XCTAssertEqual(compactSeriesHeight, 64, accuracy: 2, "compact SeriesRow matches 64pt CoverStack height")

        apply(seriesHost, window, CGSize(width: 1210, height: 834), .regular)
        let regularSeriesHeight = seriesSize.height
        XCTAssertGreaterThanOrEqual(regularSeriesHeight, 112, "regular SeriesRow scales to 100pt CoverStack plus vertical padding")
        XCTAssertGreaterThanOrEqual(regularSeriesHeight - compactSeriesHeight, 44)

        apply(seriesHost, window, CGSize(width: 375, height: 812), .compact)
        XCTAssertEqual(seriesSize.height, compactSeriesHeight, accuracy: 1, "SeriesRow shrinks back cleanly to compact height")

        // 2. AuthorList keeps its List identity and adapts cell width + row height live.
        XCTAssertFalse(model.cache.authors.isEmpty, "demo library has authors")
        let authorHost = UIHostingController(rootView: withEnvironment(NavigationStack { AuthorList() }, model: model))
        window.rootViewController = authorHost

        apply(authorHost, window, CGSize(width: 1210, height: 834), .regular)
        let authorCollection = try XCTUnwrap(findView(UICollectionView.self, in: window))
        let regularAuthorCell = try XCTUnwrap(firstCell(in: authorCollection))
        let regularAuthorFrame = regularAuthorCell.convert(regularAuthorCell.bounds, to: window)
        XCTAssertEqual(regularAuthorFrame.width, 760, accuracy: 2)
        XCTAssertEqual(regularAuthorFrame.midX, window.bounds.midX, accuracy: 2)

        apply(authorHost, window, CGSize(width: 375, height: 812), .compact)
        XCTAssertTrue(findView(UICollectionView.self, in: window) === authorCollection, "AuthorList is never rebuilt across resize")
        let compactAuthorCell = try XCTUnwrap(firstCell(in: authorCollection))
        let compactAuthorFrame = compactAuthorCell.convert(compactAuthorCell.bounds, to: window)
        XCTAssertEqual(compactAuthorFrame.width, 375, accuracy: 2)
        XCTAssertGreaterThanOrEqual(regularAuthorFrame.height - compactAuthorFrame.height, 30,
                                    "regular AuthorList rows scale Monogram (+20pt) plus vertical padding (+12pt)")

        apply(authorHost, window, CGSize(width: 1210, height: 834), .regular)
        XCTAssertTrue(findView(UICollectionView.self, in: window) === authorCollection)
        let returnedAuthorCell = try XCTUnwrap(firstCell(in: authorCollection))
        XCTAssertEqual(returnedAuthorCell.bounds.height, regularAuthorFrame.height, accuracy: 1)

        // 3. ListsOverview keeps its List identity and adapts cell width + row height live.
        let libraryID = try XCTUnwrap(model.cache.selectedLibraryID)
        if model.bookLists.lists(libraryID: libraryID).isEmpty, let firstBook = model.cache.books.first {
            _ = model.bookLists.create(kind: .playlist, name: "Wide Row Test", libraryID: libraryID, bookIDs: [firstBook.id])
        }
        XCTAssertFalse(model.bookLists.lists(libraryID: libraryID).isEmpty, "demo library has at least one list")
        let listsHost = UIHostingController(rootView: withEnvironment(NavigationStack { ListsOverview() }, model: model))
        window.rootViewController = listsHost

        apply(listsHost, window, CGSize(width: 1210, height: 834), .regular)
        let listsCollection = try XCTUnwrap(findView(UICollectionView.self, in: window))
        let regularListCell = try XCTUnwrap(listsCollection.visibleCells.max { $0.bounds.height < $1.bounds.height })
        let regularListFrame = regularListCell.convert(regularListCell.bounds, to: window)
        XCTAssertEqual(regularListFrame.width, 760, accuracy: 2)
        XCTAssertEqual(regularListFrame.midX, window.bounds.midX, accuracy: 2)
        XCTAssertGreaterThanOrEqual(regularListFrame.height, 112, "regular ListRow scales to 100pt CoverStack plus vertical padding")

        apply(listsHost, window, CGSize(width: 375, height: 812), .compact)
        XCTAssertTrue(findView(UICollectionView.self, in: window) === listsCollection, "ListsOverview is never rebuilt across resize")
        let compactListCell = try XCTUnwrap(listsCollection.visibleCells.max { $0.bounds.height < $1.bounds.height })
        let compactListFrame = compactListCell.convert(compactListCell.bounds, to: window)
        XCTAssertEqual(compactListFrame.width, 375, accuracy: 2)
        XCTAssertGreaterThanOrEqual(regularListFrame.height - compactListFrame.height, 44,
                                    "regular ListRow scales CoverStack (+36pt) plus vertical padding (+12pt)")

        apply(listsHost, window, CGSize(width: 1210, height: 834), .regular)
        XCTAssertTrue(findView(UICollectionView.self, in: window) === listsCollection)
        let returnedListCell = try XCTUnwrap(listsCollection.visibleCells.max { $0.bounds.height < $1.bounds.height })
        XCTAssertEqual(returnedListCell.bounds.height, regularListFrame.height, accuracy: 1)
    }

    // MARK: Helpers

    private func book(_ id: String, title: String? = nil, author: String = "A") -> ShelfCore.LibraryItem {
        let media: [String: Any] = ["id": "m\(id)", "duration": 10, "coverPath": "/metadata/items/cover.jpg",
                                    "metadata": ["title": title ?? "Book \(id)", "authorName": author]]
        let json: [String: Any] = ["id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": media]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func makeWindow(_ size: CGSize) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        return window
    }

    private func apply(_ hosting: UIViewController, _ window: UIWindow, _ size: CGSize, _ sizeClass: UIUserInterfaceSizeClass) {
        window.frame = CGRect(origin: .zero, size: size)
        hosting.traitOverrides.horizontalSizeClass = sizeClass
        hosting.view.frame = window.bounds
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        window.layoutIfNeeded()
    }

    private func findView<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findView(type, in: subview) { return match }
        }
        return nil
    }

    private func withEnvironment<V: View>(_ view: V, model: AppModel) -> some View {
        view
            .modifier(ThemeRoot(settings: model.settings))
            .environment(model)
            .environment(model.auth)
            .environment(model.settings)
            .environment(\.listeningTime, model.listeningTime)
            .environment(model.cache)
            .environment(model.player)
            .environment(model.downloads)
            .environment(model.history)
            .environment(model.queue)
            .environment(model.bookmarks)
            .environment(model.bookLists)
            .environment(model.sleepTimer)
    }

    private func firstCell(in collection: UICollectionView) -> UICollectionViewCell? {
        collection.visibleCells.min { $0.frame.minY < $1.frame.minY }
    }
}
