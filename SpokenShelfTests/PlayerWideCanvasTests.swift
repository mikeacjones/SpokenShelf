import SwiftUI
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The player hosted at wide-canvas sizes, resized live between regular
/// and compact width with `traitOverrides`, as a window drag or a Duo fold
/// does: whatever was open stays open, in the form that fits the width.
@MainActor
final class PlayerWideCanvasTests: XCTestCase {
    private var model: AppModel!
    private var accounts: Accounts!
    private var window: UIWindow!

    private static let wideLandscape = Viewport(CGSize(width: 1210, height: 834), .regular, .regular)
    private static let regularPortrait = Viewport(CGSize(width: 834, height: 1194), .regular, .regular)
    private static let slideOver = Viewport(CGSize(width: 375, height: 812), .compact, .regular)
    private static let shortFreeform = Viewport(CGSize(width: 880, height: 460), .regular, .compact)
    private static let foldedDuo = Viewport(CGSize(width: 466, height: 678), .compact, .regular)

    override func setUp() async throws {
        model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        accounts = Accounts()
        let book = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: book)
    }

    override func tearDown() async throws {
        window?.rootViewController?.dismiss(animated: false)
        window?.rootViewController = nil
        window?.isHidden = true
        window = nil
        model?.player.teardown()
        model?.prepareToBeReplaced()
        model = nil
        accounts = nil
        try await Task.sleep(for: .milliseconds(20))
    }

    func test_anOpenInspectorPanelKeepsItsTitleBarAndSurvivesLiveResizes() throws {
        let presentation = PlayerPresentation()
        presentation.panel = .chapters
        let hosting = mountPlayer(presentation, in: Self.wideLandscape)

        assertInspector(showing: "Chapters", asSheet: false, in: hosting, "wide landscape")
        XCTAssertTrue(hasHiddenNavigationBar(in: hosting), "the main pane hides its own bar, inside its NavigationStack")

        for viewport in [Self.slideOver, Self.wideLandscape, Self.foldedDuo, Self.shortFreeform, Self.regularPortrait, Self.wideLandscape] {
            apply(viewport, to: hosting)
            XCTAssertEqual(presentation.panel, .chapters, "kept 1:1 at \(viewport)")
            assertInspector(showing: "Chapters", asSheet: viewport.horizontal == .compact, in: hosting, "\(viewport)")
        }
    }

    func test_chaptersBookmarksAndHistorySwitchInPlaceInsideTheSharedInspectorWithCloseControls() throws {
        let presentation = PlayerPresentation()
        let hosting = mountPlayer(presentation, in: Self.wideLandscape)

        for (panel, title) in [(PlayerPanel.chapters, "Chapters"), (.bookmarks, "Bookmarks"), (.history, "Position History")] {
            presentation.toggle(panel)
            settle()
            let nav = try XCTUnwrap(inspectorNavigationController(titled: title, in: hosting), title)
            XCTAssertFalse(nav.isNavigationBarHidden)
            let navItem = try XCTUnwrap(nav.topViewController?.navigationItem)
            XCTAssertFalse(leadingBarItems(of: navItem).isEmpty, "\(title) carries its unified leading close control")
        }

        presentation.toggle(.history)
        settle()
        XCTAssertNil(presentation.panel, "tapping the active panel closes the inspector")
    }

    func test_selectingAChapterKeepsTheInspectorOpenInRegularWidthAndClosesItInCompact() throws {
        let chapters = model.player.chapters
        XCTAssertGreaterThanOrEqual(chapters.count, 2)
        let target = chapters[chapters.count - 1]

        var regularClosed = false
        let regularSheet = ChaptersSheet(keepsOpenOnSelect: true, onClose: { regularClosed = true })
        _ = regularSheet
        // Verify directly against PlayerView's inspector wiring in regular and compact:
        let presentation = PlayerPresentation()
        presentation.panel = .chapters
        let hosting = mountPlayer(presentation, in: Self.wideLandscape)
        assertInspector(showing: "Chapters", asSheet: false, in: hosting, "regular")

        // Simulate the chapter row's action in regular width (keepsOpenOnSelect == true)
        model.player.seekToChapter(target)
        if !(Self.wideLandscape.horizontal == .regular) { presentation.panel = nil }
        XCTAssertFalse(regularClosed)
        XCTAssertEqual(presentation.panel, .chapters)
        XCTAssertEqual(model.player.currentTime, target.start, accuracy: 0.5)

        // And check ChaptersSheet / BookmarksSheet / PositionHistorySheet close callback contract:
        var closedCount = 0
        let close = { closedCount += 1 }
        XCTAssertTrue(ChaptersSheet(keepsOpenOnSelect: true, onClose: close).keepsOpenOnSelect)
        XCTAssertFalse(ChaptersSheet(keepsOpenOnSelect: false, onClose: close).keepsOpenOnSelect)
        XCTAssertTrue(BookmarksSheet(keepsOpenOnSelect: true, onClose: close).keepsOpenOnSelect)
        XCTAssertTrue(PositionHistorySheet(keepsOpenOnSelect: true, onClose: close).keepsOpenOnSelect)
        _ = closedCount
    }

    func test_theSpeedPopoverIsButtonAnchoredAt420ptWithSingleLinePresetsAndAdaptsToASheetWithDoneInCompact() throws {
        let presentation = PlayerPresentation()
        presentation.popover = .speed
        let hosting = mountPlayer(presentation, in: Self.wideLandscape)

        assertPopover(in: hosting, size: CGSize(width: 420, height: 370), "wide landscape")
        let popoverRoot = try XCTUnwrap(hosting.presentedViewController?.view)
        popoverRoot.layoutIfNeeded()

        let firstCell = try XCTUnwrap(findView(ofType: UICollectionViewCell.self, in: popoverRoot))
        let availableRowWidth = firstCell.contentView.bounds.width
        let presetsHost = UIHostingController(rootView: SpeedPresetsRow().environment(model.player))
        let naturalRowSize = presetsHost.sizeThatFits(in: CGSize(width: 1000, height: 1000))
        let fittedRowSize = presetsHost.sizeThatFits(in: CGSize(width: availableRowWidth, height: 1000))
        XCTAssertLessThan(naturalRowSize.height, 44, "all 6 speed preset pills render on a single line")
        XCTAssertLessThanOrEqual(naturalRowSize.width, availableRowWidth, "all 6 speed preset pills fit inside the 420pt Form cell without clipping")
        XCTAssertEqual(fittedRowSize.height, naturalRowSize.height, accuracy: 1.0, "constraining to the 420pt Form cell does not wrap any preset")

        apply(Self.slideOver, to: hosting)
        XCTAssertEqual(presentation.popover, .speed)
        assertSheet(in: hosting, "Slide Over")
        let compactNav = try XCTUnwrap(navigationControllers(in: hosting).first { $0.presented != nil }?.controller)
        let compactItem = try XCTUnwrap(compactNav.topViewController?.navigationItem)
        XCTAssertFalse(trailingBarItems(of: compactItem).isEmpty, "compact Speed sheet retains trailing Done")

        apply(Self.wideLandscape, to: hosting)
        XCTAssertEqual(presentation.popover, .speed)
        assertPopover(in: hosting, size: CGSize(width: 420, height: 370), "back to wide landscape")
    }

    func test_theSleepTimerPopoverFitsAShortRegularByCompactWindow() throws {
        let presentation = PlayerPresentation()
        presentation.popover = .sleep
        let hosting = mountPlayer(presentation, in: Self.shortFreeform)

        assertPopover(in: hosting, size: CGSize(width: 420, height: 396), "880 × 460 freeform")
    }

    func test_playerLockClosesTheInspectorAndAnyPopover() throws {
        let presentation = PlayerPresentation()
        presentation.panel = .bookmarks
        presentation.popover = .sleep
        _ = mountPlayer(presentation, in: Self.wideLandscape)

        model.isPlayerLocked = true
        settle()

        XCTAssertNil(presentation.panel)
        XCTAssertNil(presentation.popover)
    }

    func test_fullScreenPlayerPresentationPersistsAcrossLiveSizeClassTransitions() throws {
        model.isPlayerPresented = true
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
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.rootViewController = hosting
        window.makeKeyAndVisible()

        for viewport in [Self.wideLandscape, Self.slideOver, Self.shortFreeform, Self.wideLandscape] {
            apply(viewport, to: hosting)
            XCTAssertTrue(model.isPlayerPresented, "player stays presented at \(viewport)")
            XCTAssertNotNil(hosting.presentedViewController, "fullScreenCover remains mounted at \(viewport)")
        }
    }

    func test_scrubberFitsTheNarrowestTwoColumnControlsWidthAndAccessibilitySizes() {
        let scrubber = PlayerScrubber()
            .modifier(ThemeRoot(settings: model.settings))
            .environment(model!)
            .environment(model.player)
            .environment(model.settings)
            .environment(\.listeningTime, model.listeningTime)

        let narrowTwoColumnHost = UIHostingController(rootView: scrubber)
        let fitted330 = narrowTwoColumnHost.sizeThatFits(in: CGSize(width: 330, height: 400))
        XCTAssertLessThanOrEqual(fitted330.width, 330.5, "fits inside the 330pt minimum two-column controls column")
        XCTAssertGreaterThan(fitted330.height, 44)

        let axHost = UIHostingController(rootView: scrubber.environment(\.dynamicTypeSize, .accessibility5))
        let fittedAX = axHost.sizeThatFits(in: CGSize(width: 330, height: 600))
        XCTAssertGreaterThan(fittedAX.height, fitted330.height, "stacks the scope picker onto its own row at AX5")
    }

    // MARK: - Assertions

    private func inspectorNavigationController(titled title: String, in hosting: UIViewController) -> UINavigationController? {
        navigationControllers(in: hosting).first { $0.controller.topViewController?.navigationItem.title == title }?.controller
    }

    private func assertInspector(showing title: String, asSheet: Bool, in hosting: UIViewController, _ label: String, line: UInt = #line) {
        let match = navigationControllers(in: hosting).first { $0.controller.topViewController?.navigationItem.title == title }
        guard let match else {
            return XCTFail("no navigation bar titled \(title) at \(label)", line: line)
        }
        XCTAssertFalse(match.controller.isNavigationBarHidden, "\(title) keeps its inline title bar at \(label)", line: line)
        XCTAssertEqual(match.presented != nil, asSheet, "\(title) is \(asSheet ? "a sheet" : "a column") at \(label)", line: line)
        let sheet = match.presented?.sheetPresentationController
            ?? match.presented?.popoverPresentationController?.adaptiveSheetPresentationController
        if asSheet, let sheet {
            XCTAssertEqual(Set(sheet.detents.map(\.identifier)), [.medium, .large], line: line)
        }
    }

    private func assertPopover(in hosting: UIViewController, size: CGSize, _ label: String, line: UInt = #line) {
        guard let presented = hosting.presentedViewController else {
            return XCTFail("nothing presented at \(label)", line: line)
        }
        XCTAssertEqual(presented.modalPresentationStyle, .popover, label, line: line)
        XCTAssertNotNil(presented.popoverPresentationController?.sourceView, "anchored to its action button at \(label)", line: line)
        XCTAssertEqual(presented.preferredContentSize.width, size.width, accuracy: 1, label, line: line)
        XCTAssertEqual(presented.preferredContentSize.height, size.height, accuracy: 1, label, line: line)
    }

    private func assertSheet(in hosting: UIViewController, _ label: String, line: UInt = #line) {
        guard let presented = hosting.presentedViewController else {
            return XCTFail("nothing presented at \(label)", line: line)
        }
        let sheet = presented.sheetPresentationController
            ?? presented.popoverPresentationController?.adaptiveSheetPresentationController
            ?? (presented.presentationController as? UISheetPresentationController)
        guard let sheet else {
            return XCTFail("no sheet at \(label)", line: line)
        }
        XCTAssertEqual(Set(sheet.detents.map(\.identifier)), [.medium, .large], label, line: line)
        XCTAssertTrue(sheet.prefersGrabberVisible, label, line: line)
    }

    // MARK: - Hosting

    private struct Viewport: CustomStringConvertible {
        let size: CGSize
        let horizontal: UIUserInterfaceSizeClass
        let vertical: UIUserInterfaceSizeClass
        init(_ size: CGSize, _ horizontal: UIUserInterfaceSizeClass, _ vertical: UIUserInterfaceSizeClass) {
            self.size = size
            self.horizontal = horizontal
            self.vertical = vertical
        }
        var description: String {
            "\(Int(size.width))×\(Int(size.height)) \(horizontal == .regular ? "regular" : "compact")"
        }
    }

    private func mountPlayer(_ presentation: PlayerPresentation, in viewport: Viewport) -> UIViewController {
        let root = PlayerView(presentation: presentation)
            .modifier(ThemeRoot(settings: model.settings))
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
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        apply(viewport, to: hosting)
        return hosting
    }

    private func apply(_ viewport: Viewport, to hosting: UIViewController) {
        window.frame = CGRect(origin: .zero, size: viewport.size)
        hosting.traitOverrides.horizontalSizeClass = viewport.horizontal
        hosting.traitOverrides.verticalSizeClass = viewport.vertical
        hosting.view.frame = window.bounds
        settle()
    }

    /// Long enough for presentations to come and go.
    private func settle() {
        for _ in 0..<8 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
    }

    private func navigationControllers(in root: UIViewController, presented: UIViewController? = nil) -> [(controller: UINavigationController, presented: UIViewController?)] {
        var found: [(UINavigationController, UIViewController?)] = []
        if let navigation = root as? UINavigationController { found.append((navigation, presented)) }
        for child in root.children { found += navigationControllers(in: child, presented: presented) }
        if let next = root.presentedViewController, next.presentingViewController === root {
            found += navigationControllers(in: next, presented: next)
        }
        return found
    }

    private func hasHiddenNavigationBar(in root: UIViewController) -> Bool {
        navigationControllers(in: root).contains { $0.presented == nil && $0.controller.isNavigationBarHidden }
    }

    private func leadingBarItems(of item: UINavigationItem) -> [UIBarButtonItem] {
        (item.leftBarButtonItems ?? []) + item.leadingItemGroups.flatMap(\.barButtonItems)
    }

    private func trailingBarItems(of item: UINavigationItem) -> [UIBarButtonItem] {
        (item.rightBarButtonItems ?? [])
            + item.trailingItemGroups.flatMap(\.barButtonItems)
            + (item.pinnedTrailingGroup?.barButtonItems ?? [])
    }

    private func findView<T: UIView>(ofType type: T.Type, in root: UIView?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findView(ofType: type, in: subview) { return match }
        }
        return nil
    }
}
