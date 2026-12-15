import ShelfCore
import SwiftUI
import UIKit
import XCTest
import ShelfPhoneCore
@testable import SpokenShelf

/// Book Detail hosted at live sizes through `UIHostingController.traitOverrides`:
/// - Single unified `UIScrollView` keeps identity across `.regular` (1210×834),
///   `< 760pt` `.regular` (669×951), short freeform `.regular × .compact` (880×460),
///   `.compact` (375×812), and accessibility Dynamic Type.
/// - Two-column vs single-column geometry, 15 vs 8 chapter preview, 2-up Genres & Tags
///   pairing at `>= 520pt` trailing width.
/// - Real SwiftUI CoreText truncation measurement in `AboutCard` (8 lines in `.regular`,
///   4 in `.compact`, "More" rendered only when text actually truncates).
/// - All 6 hoisted disclosure `@State` flags survive live `.regular` ↔ `< 760pt` ↔ `.compact`
///   resizes 1:1.
@MainActor
final class BookDetailWideCanvasTests: XCTestCase {
    private var model: AppModel!
    private var accounts: Accounts!
    private var window: UIWindow!

    private struct Viewport {
        let size: CGSize
        let horizontal: UIUserInterfaceSizeClass
        let vertical: UIUserInterfaceSizeClass
        let contentSize: UIContentSizeCategory

        init(
            width: CGFloat,
            height: CGFloat,
            horizontal: UIUserInterfaceSizeClass,
            vertical: UIUserInterfaceSizeClass = .regular,
            contentSize: UIContentSizeCategory = .large
        ) {
            self.size = CGSize(width: width, height: height)
            self.horizontal = horizontal
            self.vertical = vertical
            self.contentSize = contentSize
        }
    }

    private static let wide = Viewport(width: 1210, height: 834, horizontal: .regular)
    private static let narrowTwoCol = Viewport(width: 840, height: 834, horizontal: .regular)
    private static let shortFreeform = Viewport(width: 880, height: 460, horizontal: .regular, vertical: .compact)
    private static let narrowRegular = Viewport(width: 669, height: 951, horizontal: .regular)
    private static let compact = Viewport(width: 375, height: 812, horizontal: .compact)
    private static let wideAX = Viewport(width: 1210, height: 834, horizontal: .regular, contentSize: .accessibilityExtraExtraLarge)

    override func setUp() async throws {
        model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        accounts = Accounts()
    }

    override func tearDown() async throws {
        window?.rootViewController = nil
        window?.isHidden = true
        window = nil
        model?.prepareToBeReplaced()
        model = nil
        accounts = nil
        try await Task.sleep(for: .milliseconds(20))
    }

    // MARK: - Live layout transitions & unified ScrollView identity

    func test_liveResizesSwitchBetweenTwoColumnsAndOneColumnWhilePreservingScrollViewIdentity() throws {
        let book = try addBook(id: "layout", description: "A concise description.", chapters: 6)
        let hosting = mount(BookDetailView(itemID: book.id), viewport: Self.wide)

        let scrollView = try mainScrollView()
        let scrollID = ObjectIdentifier(scrollView)
        let wideHeight = scrollView.contentSize.height
        XCTAssertGreaterThan(wideHeight, 400)

        // Short freeform window (>= 760pt regular x compact): stays two-column (same ScrollView),
        // much shorter than stacked single-column even when trailing width < 520pt stacks Genres & Tags.
        apply(Self.shortFreeform, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        let shortFreeformHeight = try mainScrollView().contentSize.height

        // Below 760pt regular (669x951): collapses to one column; leading cover/actions/details stack vertically.
        apply(Self.narrowRegular, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        let narrowRegularHeight = try mainScrollView().contentSize.height
        XCTAssertGreaterThan(narrowRegularHeight, wideHeight + 250,
                             "collapsing below 760pt stacks the 300pt leading column above the main column")
        XCTAssertLessThan(shortFreeformHeight, narrowRegularHeight - 150,
                          "short freeform >= 760pt stays in two-column layout rather than collapsing")

        // Compact Slide Over (375x812): single column, same ScrollView.
        apply(Self.compact, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        let compactHeight = try mainScrollView().contentSize.height
        XCTAssertGreaterThan(compactHeight, wideHeight + 250)

        // Wide accessibility Dynamic Type: collapses to single column, same ScrollView.
        apply(Self.wideAX, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        XCTAssertGreaterThan(try mainScrollView().contentSize.height, wideHeight + 350,
                             "accessibility text sizes collapse to single column even at 1210pt")

        // Back to wide regular: returns to original two-column height with the same ScrollView.
        apply(Self.wide, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        XCTAssertEqual(try mainScrollView().contentSize.height, wideHeight, accuracy: 2)
    }

    // MARK: - Truncation-gated About card

    func test_aboutCardShowsMoreButtonOnlyWhenCollapsedTextActuallyTruncates() throws {
        // Short text: fits on 1 line in both 740pt regular (8-line limit) and 343pt compact (4-line limit).
        let short = "A short blurb about a book."
        let shortWideCollapsed = try aboutCardHeight(text: short, width: 740, lineLimit: 8, expanded: false)
        let shortWideExpanded = try aboutCardHeight(text: short, width: 740, lineLimit: 8, expanded: true)
        XCTAssertEqual(shortWideCollapsed, shortWideExpanded, accuracy: 1, "short text does not expand in regular")
        XCTAssertLessThan(shortWideCollapsed, 105, "no 44pt More button rendered when short text fits")

        let shortCompactCollapsed = try aboutCardHeight(text: short, width: 343, lineLimit: 4, expanded: false)
        let shortCompactExpanded = try aboutCardHeight(text: short, width: 343, lineLimit: 4, expanded: true)
        XCTAssertEqual(shortCompactCollapsed, shortCompactExpanded, accuracy: 1, "short text does not expand in compact")
        XCTAssertLessThan(shortCompactCollapsed, 105, "no 44pt More button rendered in compact when text fits")

        // Medium text: ~5 lines at 708pt (fits under 8-line regular limit), ~11 lines at 311pt (truncates under 4-line compact limit).
        let medium = String(repeating: "The quick brown fox jumps over a lazy dog. ", count: 12)
        let mediumWideCollapsed = try aboutCardHeight(text: medium, width: 740, lineLimit: 8, expanded: false)
        let mediumWideExpanded = try aboutCardHeight(text: medium, width: 740, lineLimit: 8, expanded: true)
        XCTAssertEqual(mediumWideCollapsed, mediumWideExpanded, accuracy: 1,
                       "8-line regular limit holds medium description without truncating or adding a More button")

        let mediumCompactCollapsed = try aboutCardHeight(text: medium, width: 343, lineLimit: 4, expanded: false)
        let mediumCompactExpanded = try aboutCardHeight(text: medium, width: 343, lineLimit: 4, expanded: true)
        XCTAssertGreaterThan(mediumCompactExpanded, mediumCompactCollapsed + 40,
                             "4-line compact limit truncates medium description and expands when opened")

        // Long text: truncates even at 8 lines in regular width, so More/Less button renders and expansion grows card.
        let long = String(repeating: "The quick brown fox jumps over a lazy dog. ", count: 60)
        let longWideCollapsed = try aboutCardHeight(text: long, width: 740, lineLimit: 8, expanded: false)
        let longWideExpanded = try aboutCardHeight(text: long, width: 740, lineLimit: 8, expanded: true)
        XCTAssertGreaterThan(longWideExpanded, longWideCollapsed + 100,
                             "long description truncates at 8 lines in regular and expands when opened")
    }

    // MARK: - Chapter preview (15 in two-column vs 8 in single-column)

    func test_twoColumnPreviews15ChaptersBeforeExpansionWhileSingleColumnPreviews8() throws {
        let book = try addBook(id: "chapters", description: nil, chapters: 20, authors: ["Jane Austen"], narrators: [], genres: [], tags: [])

        let collapsedWide = try measuredHeight(of: BookDetailView(itemID: book.id), at: Self.wide)
        let expandedWide = try measuredHeight(
            of: BookDetailView(itemID: book.id, initialDisclosures: BookDetailDisclosures(chapters: true)),
            at: Self.wide
        )
        // Expanding 15 -> 20 chapters adds 5 rows (~44.5pt each = ~222pt), well under 12 rows (~534pt).
        let wideDelta = expandedWide - collapsedWide
        XCTAssertGreaterThan(wideDelta, 180, "two-column expands the remaining 5 chapters")
        XCTAssertLessThan(wideDelta, 320, "two-column already previews 15 chapters (not 8)")

        let collapsedSingle = try measuredHeight(of: BookDetailView(itemID: book.id), at: Self.narrowRegular)
        let expandedSingle = try measuredHeight(
            of: BookDetailView(itemID: book.id, initialDisclosures: BookDetailDisclosures(chapters: true)),
            at: Self.narrowRegular
        )
        // Expanding 8 -> 20 chapters adds 12 rows (~44.5pt each = ~534pt).
        let singleDelta = expandedSingle - collapsedSingle
        XCTAssertGreaterThan(singleDelta, 460, "single-column previews 8 chapters so expanding reveals 12 more")
    }

    // MARK: - 2-up Genres & Tags pairing at >= 520pt trailing width

    func test_genresAndTagsPairSideBySideAt520TrailingWidthAndStackBelow520() throws {
        let genresOnly = try addBook(
            id: "genres-only",
            description: "Description.",
            chapters: 15,
            authors: ["Jane Austen"],
            narrators: [],
            genres: ["Romance", "Classics"],
            tags: []
        )
        let genresAndTags = try addBook(
            id: "genres-and-tags",
            description: "Description.",
            chapters: 15,
            authors: ["Jane Austen"],
            narrators: [],
            genres: ["Romance", "Classics"],
            tags: ["Book Club", "Favourites"]
        )

        // At 1210pt, trailing column is 740pt (>= 520pt): Tags sits beside Genres in an equal-height HStack.
        let wideGenresOnly = try measuredHeight(of: BookDetailView(itemID: genresOnly.id), at: Self.wide)
        let wideBoth = try measuredHeight(of: BookDetailView(itemID: genresAndTags.id), at: Self.wide)
        XCTAssertEqual(wideBoth, wideGenresOnly, accuracy: 2,
                       "Genres and Tags sit 2-up side-by-side at 740pt trailing width without adding vertical height")

        // At 840pt, trailing column is 460pt (< 520pt): Tags stacks below Genres.
        let narrowTwoColGenresOnly = try measuredHeight(of: BookDetailView(itemID: genresOnly.id), at: Self.narrowTwoCol)
        let narrowTwoColBoth = try measuredHeight(of: BookDetailView(itemID: genresAndTags.id), at: Self.narrowTwoCol)
        XCTAssertGreaterThan(narrowTwoColBoth, narrowTwoColGenresOnly + 80,
                             "Genres and Tags stack vertically when trailing width is < 520pt")
    }

    // MARK: - 1:1 hoisted disclosure state survival across live resizes

    func test_allSixHoistedDisclosureFlagsSurviveLiveResizesAcross760ptAndIntoCompact() throws {
        let book = try addBook(
            id: "disclosures",
            description: String(repeating: "The quick brown fox jumps over a lazy dog. ", count: 60),
            chapters: 20,
            authors: (1...10).map { "Distinguished Author Number \($0)" },
            narrators: (1...10).map { "Acclaimed Narrator Number \($0)" },
            genres: (1...12).map { "Literary Genre Category \($0)" },
            tags: (1...12).map { "Personal Reading Tag \($0)" }
        )

        let cases: [(name: String, disclosures: BookDetailDisclosures)] = [
            ("description", BookDetailDisclosures(description: true)),
            ("chapters", BookDetailDisclosures(chapters: true)),
            ("authors", BookDetailDisclosures(authors: true)),
            ("narrators", BookDetailDisclosures(narrators: true)),
            ("genres", BookDetailDisclosures(genres: true)),
            ("tags", BookDetailDisclosures(tags: true)),
            ("all six", BookDetailDisclosures(description: true, chapters: true, authors: true, narrators: true, genres: true, tags: true)),
        ]

        // Baseline collapsed heights at each viewport.
        let collapsedHosting = mount(BookDetailView(itemID: book.id), viewport: Self.wide)
        let collapsedWide = try mainScrollView().contentSize.height
        apply(Self.narrowRegular, to: collapsedHosting)
        let collapsedNarrowRegular = try mainScrollView().contentSize.height
        apply(Self.compact, to: collapsedHosting)
        let collapsedCompact = try mainScrollView().contentSize.height

        for (name, disclosures) in cases {
            let hosting = mount(BookDetailView(itemID: book.id, initialDisclosures: disclosures), viewport: Self.wide)
            let scrollID = ObjectIdentifier(try mainScrollView())

            let expandedWideBefore = try mainScrollView().contentSize.height
            XCTAssertGreaterThan(expandedWideBefore, collapsedWide + 30, "\(name) is expanded at 1210pt")

            // Live resize: 1210pt (2-col) -> 669pt (<760pt regular 1-col)
            apply(Self.narrowRegular, to: hosting)
            XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID, "\(name) preserves ScrollView identity at 669pt")
            XCTAssertGreaterThan(try mainScrollView().contentSize.height, collapsedNarrowRegular + 30,
                                 "\(name) stays expanded after crossing 760pt into single-column regular")

            // Live resize: 669pt -> 375pt (compact)
            apply(Self.compact, to: hosting)
            XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID, "\(name) preserves ScrollView identity at 375pt")
            XCTAssertGreaterThan(try mainScrollView().contentSize.height, collapsedCompact + 30,
                                 "\(name) stays expanded after transitioning to compact width")

            // Live resize: 375pt -> back to 1210pt (2-col)
            apply(Self.wide, to: hosting)
            XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID, "\(name) preserves ScrollView identity back at 1210pt")
            XCTAssertEqual(try mainScrollView().contentSize.height, expandedWideBefore, accuracy: 2,
                           "\(name) returns to exact expanded two-column height 1:1")
        }
    }

    // MARK: - Viewport-safe sticky leading column

    func test_detailSplitPinsLeadingColumnWhileItFitsViewportAndScrollsNormallyInShortWindow() throws {
        var leadingGlobalMinY: CGFloat = 0
        var trailingGlobalMinY: CGFloat = 0
        let probe = DetailScroll { columns, viewport in
            if columns.isTwoColumn {
                DetailSplit(columns: columns, viewport: viewport) {
                    Color.clear
                        .frame(height: 500)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { leadingGlobalMinY = $0 }
                } trailing: {
                    Color.clear
                        .frame(height: 1800)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { trailingGlobalMinY = $0 }
                }
            } else {
                Color.clear.frame(maxWidth: .infinity, minHeight: 1)
            }
        }

        // Tall 1210x834 window: 500pt leading column fits inside visibleSafeHeight -> pins while scrolling.
        let hosting = mount(probe, viewport: Self.wide)
        let scrollView = try mainScrollView()
        let leadingRestY = leadingGlobalMinY
        let trailingRestY = trailingGlobalMinY

        scrollView.setContentOffset(CGPoint(x: 0, y: scrollView.contentOffset.y + 300), animated: false)
        settle()
        XCTAssertLessThan(trailingGlobalMinY, trailingRestY - 250, "trailing column scrolled upward")
        XCTAssertEqual(leadingGlobalMinY, leadingRestY, accuracy: 2, "leading column stayed pinned below top safe area")

        // Short 880x460 window: 500pt leading column exceeds visibleSafeHeight -> degrades to normal scrolling.
        scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.adjustedContentInset.top), animated: false)
        apply(Self.shortFreeform, to: hosting)
        let shortLeadingRestY = leadingGlobalMinY
        scrollView.setContentOffset(CGPoint(x: 0, y: scrollView.contentOffset.y + 200), animated: false)
        settle()
        XCTAssertLessThan(leadingGlobalMinY, shortLeadingRestY - 150,
                          "leading column taller than short freeform viewport scrolls normally with zero clipping")
    }

    // MARK: - Fixtures

    private func addBook(
        id: String,
        description: String?,
        chapters: Int = 0,
        authors: [String] = (1...6).map { "Author \($0)" },
        narrators: [String] = (1...6).map { "Narrator \($0)" },
        genres: [String] = (1...9).map { "Genre \($0)" },
        tags: [String] = (1...9).map { "Tag \($0)" }
    ) throws -> ShelfCore.LibraryItem {
        let library = try XCTUnwrap(model.cache.books.first?.libraryId)
        let metadata = MediaMetadata(
            title: "A Wide Book \(id)", subtitle: nil,
            authorName: authors.joined(separator: ", "),
            narratorName: narrators.isEmpty ? nil : narrators.joined(separator: ", "),
            seriesName: nil, genres: genres, publishedYear: "1900",
            description: description, isbn: nil, asin: nil, language: nil, explicit: nil, abridged: nil
        )
        let media = Media(id: "media-\(id)", metadata: metadata, coverPath: nil, tags: tags,
                          numTracks: 1, numAudioFiles: 1, numChapters: chapters, duration: Double(max(chapters, 1)) * 180, size: 1000)
        let item = ShelfCore.LibraryItem(id: "li-test-\(id)", libraryId: library, mediaType: "book", addedAt: 0, updatedAt: 0,
                                         media: media, numFiles: 1, size: 1000)
        model.cache.upsert(items: [item])
        if chapters > 0 {
            let list = (0..<chapters).map { BookChapter(id: $0, start: Double($0) * 180, end: Double($0 + 1) * 180, title: "Chapter \($0 + 1)") }
            model.cache.save(details: ItemDetails(itemId: item.id, chapters: list, tracks: [], fetchedAt: Date()))
        }
        XCTAssertNotNil(model.cache.book(id: item.id))
        return item
    }

    // MARK: - Hosting & Measurement

    private func measuredHeight<V: View>(of view: V, at viewport: Viewport) throws -> CGFloat {
        _ = mount(view, viewport: viewport)
        return try mainScrollView().contentSize.height
    }

    private func aboutCardHeight(text: String, width: CGFloat, lineLimit: Int, expanded: Bool) throws -> CGFloat {
        var measured: CGFloat = 0
        let root = ScrollView {
            AboutCard(text: text, lineLimit: lineLimit, expanded: .constant(expanded))
                .frame(width: width)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured = $0 }
        }
        .modifier(ThemeRoot(settings: model.settings))
        _ = mountRaw(root, viewport: Viewport(width: width, height: 1200, horizontal: lineLimit == 8 ? .regular : .compact))
        XCTAssertGreaterThan(measured, 0, "AboutCard laid out and measured")
        return measured
    }

    private func mount<V: View>(_ view: V, viewport: Viewport) -> UIViewController {
        let root = NavigationStack { view }
            .modifier(ThemeRoot(settings: model.settings))
            .environment(accounts!)
            .environment(model!)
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
        return mountRaw(root, viewport: viewport)
    }

    private func mountRaw<V: View>(_ root: V, viewport: Viewport) -> UIViewController {
        window?.rootViewController = nil
        window?.isHidden = true
        let hosting = UIHostingController(rootView: root)
        let scene = try! XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: viewport.size)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        apply(viewport, to: hosting)
        return hosting
    }

    private func apply(_ viewport: Viewport, to hosting: UIViewController) {
        window.frame = CGRect(origin: .zero, size: viewport.size)
        hosting.traitOverrides.horizontalSizeClass = viewport.horizontal
        hosting.traitOverrides.verticalSizeClass = viewport.vertical
        hosting.traitOverrides.preferredContentSizeCategory = viewport.contentSize
        hosting.view.frame = window.bounds
        settle()
    }

    private func settle() {
        for _ in 0..<4 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func mainScrollView() throws -> UIScrollView {
        try XCTUnwrap(findView(ofType: UIScrollView.self, in: window) { $0.bounds.width >= window.bounds.width - 1 })
    }

    private func findView<T: UIView>(ofType type: T.Type, in root: UIView?, where predicate: (T) -> Bool = { _ in true }) -> T? {
        guard let root else { return nil }
        if let match = root as? T, predicate(match) { return match }
        for subview in root.subviews {
            if let match = findView(ofType: type, in: subview, where: predicate) { return match }
        }
        return nil
    }
}
