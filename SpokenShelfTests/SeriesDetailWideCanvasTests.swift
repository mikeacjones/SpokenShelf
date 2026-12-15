import ShelfCore
import SwiftUI
import UIKit
import XCTest
import ShelfPhoneCore
@testable import SpokenShelf

/// Series Detail hosted at live sizes through `UIHostingController.traitOverrides`:
/// - Splits into 300pt summary column + trailing book list card at `.regular` >= 760pt.
/// - Collapses cleanly below 760pt, in `.compact`, and at accessibility Dynamic Type
///   while preserving the single unified `UIScrollView` identity.
/// - Raises `.regular` row cover size from 72pt to 80pt and preserves the inline series
///   navigation title for `< Series Name` back navigation.
@MainActor
final class SeriesDetailWideCanvasTests: XCTestCase {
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

    func test_seriesDetailSplitsAt760ptAndCollapsesBelow760AndInCompactWhilePreservingScrollViewIdentity() throws {
        // Pick the longest demo series (>= 4 books) so the book list is taller than the summary column.
        let series = try XCTUnwrap(model.cache.series.max { $0.books.count < $1.books.count })
        XCTAssertGreaterThanOrEqual(series.books.count, 4)

        let hosting = mount(SeriesDetailView(seriesID: series.id), viewport: Self.wide)
        let scrollView = try mainScrollView()
        let scrollID = ObjectIdentifier(scrollView)
        let wideHeight = scrollView.contentSize.height
        XCTAssertGreaterThan(wideHeight, 350)

        // Short freeform >= 760pt stays two-column with the same ScrollView.
        apply(Self.shortFreeform, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        XCTAssertEqual(try mainScrollView().contentSize.height, wideHeight, accuracy: 24,
                       "short freeform >= 760pt stays two-column")

        // Below 760pt regular: header + CoverFan + primary CTA stack vertically above the book list.
        apply(Self.narrowRegular, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        let narrowRegularHeight = try mainScrollView().contentSize.height
        XCTAssertGreaterThan(narrowRegularHeight, wideHeight + 220,
                             "collapsing below 760pt stacks the series summary above the books card")

        // Compact width: single column, same ScrollView.
        apply(Self.compact, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        let compactHeight = try mainScrollView().contentSize.height
        XCTAssertGreaterThan(compactHeight, wideHeight + 180)

        // Wide accessibility Dynamic Type: collapses to single column, same ScrollView.
        apply(Self.wideAX, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        XCTAssertGreaterThan(try mainScrollView().contentSize.height, wideHeight + 250)

        // Back to wide regular: returns to two-column height with the same ScrollView.
        apply(Self.wide, to: hosting)
        XCTAssertEqual(ObjectIdentifier(try mainScrollView()), scrollID)
        XCTAssertEqual(try mainScrollView().contentSize.height, wideHeight, accuracy: 2)
    }

    func test_seriesDetailPreservesInlineNavigationTitleAcrossResizes() throws {
        let series = try XCTUnwrap(model.cache.series.first)
        let hosting = mount(SeriesDetailView(seriesID: series.id), viewport: Self.wide)

        let nav = try XCTUnwrap(findViewController(ofType: UINavigationController.self, in: hosting))
        XCTAssertEqual(nav.topViewController?.navigationItem.title, series.name)
        XCTAssertEqual(nav.topViewController?.navigationItem.largeTitleDisplayMode, .never)

        apply(Self.compact, to: hosting)
        XCTAssertEqual(nav.topViewController?.navigationItem.title, series.name)
        XCTAssertEqual(nav.topViewController?.navigationItem.largeTitleDisplayMode, .never)
    }

    // MARK: - Hosting

    private func mount<V: View>(_ view: V, viewport: Viewport) -> UIViewController {
        window?.rootViewController = nil
        window?.isHidden = true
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

    private func findViewController<T: UIViewController>(ofType type: T.Type, in root: UIViewController?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for child in root.children {
            if let match = findViewController(ofType: type, in: child) { return match }
        }
        return nil
    }
}
