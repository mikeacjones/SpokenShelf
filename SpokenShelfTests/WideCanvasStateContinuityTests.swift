import SwiftUI
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class WideCanvasStateContinuityTests: XCTestCase {
    private var model: AppModel!
    private var accounts: Accounts!
    private var window: UIWindow!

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

    func test_libraryScopePickerIsCenteredAndCappedAt480InRegularAndFillsCompactWidth() throws {
        model.selectedTab = .library
        let hosting = mountShell(
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular,
            vertical: .regular
        )

        let regularPicker = try XCTUnwrap(findView(ofType: UISegmentedControl.self, in: window))
        let regularFrameInWindow = regularPicker.convert(regularPicker.bounds, to: window)
        XCTAssertEqual(regularPicker.bounds.width, 480, accuracy: 1.0, "capped at 480pt on wide regular canvas")
        XCTAssertEqual(regularFrameInWindow.midX, window.bounds.midX, accuracy: 1.0, "centered inside full-width safeAreaBar")

        applyViewport(
            to: hosting,
            size: CGSize(width: 375, height: 812),
            horizontal: .compact,
            vertical: .regular
        )

        let compactPicker = try XCTUnwrap(findView(ofType: UISegmentedControl.self, in: window))
        let compactFrameInWindow = compactPicker.convert(compactPicker.bounds, to: window)
        XCTAssertLessThan(compactPicker.bounds.width, 375)
        XCTAssertEqual(compactPicker.bounds.width, 375 - 32, accuracy: 4.0, "fills compact width inside standard horizontal margins")
        XCTAssertEqual(compactFrameInWindow.midX, window.bounds.midX, accuracy: 1.0)
    }

    func test_libraryViewUsesInlineNavigationTitleWithTopSafeAreaBar() throws {
        model.selectedTab = .library
        let hosting = mountShell(
            size: CGSize(width: 375, height: 812),
            horizontal: .compact,
            vertical: .regular
        )

        let tabBarController = try XCTUnwrap(findViewController(ofType: UITabBarController.self, in: hosting))
        let nav = try XCTUnwrap(activeNavigationController(in: tabBarController))
        XCTAssertEqual(nav.topViewController?.navigationItem.largeTitleDisplayMode, .never, "compact LibraryView must stay inline above safeAreaBar(edge: .top)")

        applyViewport(
            to: hosting,
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular,
            vertical: .regular
        )
        XCTAssertEqual(nav.topViewController?.navigationItem.largeTitleDisplayMode, .never, "regular LibraryView stays inline above safeAreaBar(edge: .top)")
    }

    func test_appShellUsesTabBarOnlyBottomAccessoryAndPreservesTabAndNavigationPathsAcrossLiveResizes() async throws {
        let books = Array(model.cache.books.prefix(3))
        XCTAssertEqual(books.count, 3)
        let series = try XCTUnwrap(model.cache.series.first)
        let author = try XCTUnwrap(model.cache.authors.first)

        // Load a book so MiniPlayer is active via .tabViewBottomAccessory.
        await model.player.load(item: books[0])
        XCTAssertEqual(model.player.loadedItem?.id, books[0].id)

        let expectedHomePath = NavigationPath([Route.book(books[0].id)])
        let expectedLibraryPath = NavigationPath([Route.series(series.id), Route.book(books[1].id)])
        let expectedSearchPath = NavigationPath([Route.author(author.name)])

        model.homePath = expectedHomePath
        model.libraryPath = expectedLibraryPath
        model.searchPath = expectedSearchPath
        model.selectedTab = .library

        let hosting = mountShell(
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular,
            vertical: .regular
        )

        let initialTabBarController = try XCTUnwrap(findViewController(ofType: UITabBarController.self, in: hosting))
        let initialTabBarID = ObjectIdentifier(initialTabBarController)
        XCTAssertEqual(initialTabBarController.mode, .tabBar, "AppShell must explicitly enforce .tabViewStyle(.tabBarOnly)")
        let initialBottomAccessory = try XCTUnwrap(initialTabBarController.bottomAccessory, "MiniPlayer attached via .tabViewBottomAccessory")
        let initialBottomAccessoryID = ObjectIdentifier(initialBottomAccessory)

        let initialNavController = try XCTUnwrap(activeNavigationController(in: initialTabBarController))
        XCTAssertEqual(initialNavController.viewControllers.count, 3, "LibraryView + SeriesDetailView + BookDetailView")

        let viewports: [(label: String, size: CGSize, horizontal: UIUserInterfaceSizeClass, vertical: UIUserInterfaceSizeClass)] = [
            ("unfolded Duo portrait / 50-50 Split View (<760pt regular)", CGSize(width: 669, height: 951), .regular, .regular),
            ("short freeform window (regular x compact)", CGSize(width: 880, height: 460), .regular, .compact),
            ("Slide Over (compact x regular)", CGSize(width: 375, height: 812), .compact, .regular),
            ("folded Duo outer (compact x regular)", CGSize(width: 466, height: 678), .compact, .regular),
            ("back to wide iPad landscape (regular x regular)", CGSize(width: 1210, height: 834), .regular, .regular),
        ]

        for viewport in viewports {
            applyViewport(to: hosting, size: viewport.size, horizontal: viewport.horizontal, vertical: viewport.vertical)

            XCTAssertEqual(model.selectedTab, .library, "selectedTab preserved across \(viewport.label)")
            XCTAssertEqual(model.homePath, expectedHomePath, "homePath preserved 1:1 across \(viewport.label)")
            XCTAssertEqual(model.libraryPath, expectedLibraryPath, "libraryPath preserved 1:1 across \(viewport.label)")
            XCTAssertEqual(model.searchPath, expectedSearchPath, "searchPath preserved 1:1 across \(viewport.label)")
            XCTAssertFalse(model.isPlayerPresented, "compact resize never auto-forces player presentation in \(viewport.label)")
            XCTAssertEqual(model.player.loadedItem?.id, books[0].id)

            let currentTabBarController = try XCTUnwrap(findViewController(ofType: UITabBarController.self, in: hosting))
            XCTAssertEqual(
                ObjectIdentifier(currentTabBarController),
                initialTabBarID,
                "TabView root controller identity must never reset on \(viewport.label)"
            )
            XCTAssertEqual(currentTabBarController.mode, .tabBar)
            XCTAssertEqual(currentTabBarController.selectedIndex, 1)

            let currentBottomAccessory = try XCTUnwrap(currentTabBarController.bottomAccessory)
            XCTAssertEqual(
                ObjectIdentifier(currentBottomAccessory),
                initialBottomAccessoryID,
                "MiniPlayer bottom accessory identity preserved across \(viewport.label)"
            )

            let currentNavController = try XCTUnwrap(activeNavigationController(in: currentTabBarController))
            XCTAssertEqual(
                currentNavController.viewControllers.count,
                3,
                "pushed NavigationStack view controllers preserved 1:1 across \(viewport.label)"
            )
        }
    }

    // MARK: - Hosting & Inspection Helpers

    private func mountShell(
        size: CGSize,
        horizontal: UIUserInterfaceSizeClass,
        vertical: UIUserInterfaceSizeClass
    ) -> UIHostingController<some View> {
        let root = AppShell()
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
        window = makeTestWindow(size: size)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        applyViewport(to: hosting, size: size, horizontal: horizontal, vertical: vertical)
        return hosting
    }

    private func makeTestWindow(size: CGSize) -> UIWindow {
        let hostScene = try! XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let win = UIWindow(windowScene: hostScene)
        win.frame = CGRect(origin: .zero, size: size)
        return win
    }

    private func applyViewport(
        to hosting: UIViewController,
        size: CGSize,
        horizontal: UIUserInterfaceSizeClass,
        vertical: UIUserInterfaceSizeClass
    ) {
        window.frame = CGRect(origin: .zero, size: size)
        hosting.traitOverrides.horizontalSizeClass = horizontal
        hosting.traitOverrides.verticalSizeClass = vertical
        hosting.view.frame = window.bounds
        window.setNeedsLayout()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()
    }

    private func findView<T: UIView>(ofType type: T.Type, in root: UIView?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findView(ofType: type, in: subview) { return match }
        }
        return nil
    }

    private func findViewController<T: UIViewController>(ofType type: T.Type, in root: UIViewController?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for child in root.children {
            if let match = findViewController(ofType: type, in: child) { return match }
        }
        if let presented = root.presentedViewController {
            if let match = findViewController(ofType: type, in: presented) { return match }
        }
        return nil
    }

    private func activeNavigationController(in tabBarController: UITabBarController) -> UINavigationController? {
        findViewController(ofType: UINavigationController.self, in: tabBarController.selectedViewController)
    }
}
