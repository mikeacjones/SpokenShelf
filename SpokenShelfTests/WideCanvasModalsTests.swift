import SwiftUI
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class WideCanvasModalsTests: XCTestCase {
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

    // MARK: Slice 1 — Hoisted isSigningInAgain, coversPages, dismissModals, signOut

    func test_isSigningInAgainCountsInCoversPagesAndClearsOnDismissModalsAndSignOut() {
        XCTAssertFalse(model.isSigningInAgain)
        XCTAssertFalse(model.coversPages)

        model.isSigningInAgain = true
        XCTAssertTrue(model.coversPages, "re-auth modal must set coversPages so global shortcuts pause")

        model.dismissModals()
        XCTAssertFalse(model.isSigningInAgain)
        XCTAssertFalse(model.coversPages)

        model.isSigningInAgain = true
        model.showSearch()
        XCTAssertFalse(model.isSigningInAgain, "global route clears hoisted re-auth sheet")

        model.isSigningInAgain = true
        model.signOut()
        XCTAssertFalse(model.isSigningInAgain, "signOut clears hoisted re-auth sheet")
        XCTAssertFalse(model.coversPages)
    }

    // MARK: Slice 2 — 520pt Sign In & Custom Headers forms

    func test_readableFormWidthCentersFullWindowAndLeavesNarrowFormSheetUntouched() {
        XCTAssertEqual(ReadableListWidth.formMaxWidth, 520)
        // Full-window regular canvases (Duo portrait 669, iPad 1024/1210/1376) center at 520pt.
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 669, maxWidth: ReadableListWidth.formMaxWidth, isRegular: true), 74)
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 1024, maxWidth: ReadableListWidth.formMaxWidth, isRegular: true), 252)
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 1210, maxWidth: ReadableListWidth.formMaxWidth, isRegular: true), 345)
        // Narrow regular .form sheet (~540pt, <= 520 + 48 = 568pt) preserves standard margins.
        XCTAssertNil(ReadableListWidth.margin(containerWidth: 540, maxWidth: ReadableListWidth.formMaxWidth, isRegular: true))
        XCTAssertNil(ReadableListWidth.margin(containerWidth: 568, maxWidth: ReadableListWidth.formMaxWidth, isRegular: true))
        XCTAssertEqual(ReadableListWidth.margin(containerWidth: 569, maxWidth: ReadableListWidth.formMaxWidth, isRegular: true), 24)
        // Compact width is untouched.
        XCTAssertNil(ReadableListWidth.margin(containerWidth: 1210, maxWidth: ReadableListWidth.formMaxWidth, isRegular: false))
    }

    func test_loginViewRendersCentered520ColumnAndInlineHeaderOnlyInRegularWidth() throws {
        let hosting = mount(
            LoginView(onTryDemo: {}),
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular
        )

        let collection = try XCTUnwrap(findView(ofType: UICollectionView.self, in: window))
        let urlField = try XCTUnwrap(findView(ofType: UITextField.self, in: collection))
        let urlFrame = urlField.convert(urlField.bounds, to: window)
        XCTAssertLessThanOrEqual(urlFrame.width, 520, "Sign In Server field stays within the 520pt column on wide canvases")
        XCTAssertEqual(urlFrame.midX, window.bounds.midX, accuracy: 24, "Sign In column is centered on the wide canvas")

        let nav = try XCTUnwrap(findViewController(ofType: UINavigationController.self, in: hosting))
        XCTAssertEqual(nav.topViewController?.navigationItem.title, "SpokenShelf", "keeps navigationTitle for < SpokenShelf back button")
        XCTAssertEqual(nav.topViewController?.navigationItem.largeTitleDisplayMode, .never, "uses inline bar display mode in regular width")

        let regularSections = collection.numberOfSections
        let headerCell = try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 0, section: 0)), "regular width renders aligned SpokenShelf header section above Server")
        let headerFrame = headerCell.convert(headerCell.bounds, to: window)
        XCTAssertLessThanOrEqual(headerFrame.width, 520, "inline SpokenShelf header aligns over the 520pt column")
        XCTAssertEqual(headerFrame.midX, window.bounds.midX, accuracy: 8)
        XCTAssertLessThan(headerFrame.maxY, urlFrame.minY, "SpokenShelf header sits above the Server section")
        XCTAssertEqual(collection.numberOfItems(inSection: 0), 1)

        // Switch to compact: inline header disappears and navigation bar returns to standard compact mode.
        applyViewport(to: hosting, size: CGSize(width: 375, height: 812), horizontal: .compact)
        XCTAssertEqual(nav.topViewController?.navigationItem.title, "SpokenShelf")
        XCTAssertNotEqual(nav.topViewController?.navigationItem.largeTitleDisplayMode, .never, "compact keeps default large navigation title")
        XCTAssertEqual(collection.numberOfSections, regularSections - 1, "removing the inline header section restores compact section count")
    }

    func test_customHeadersCentersAt520InFullWindowRegularAndKeepsSheetMarginsIn540Form() throws {
        let hosting = mount(
            NavigationStack { CustomHeadersView() },
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular
        )

        let collection = try XCTUnwrap(findView(ofType: UICollectionView.self, in: window))
        let wideCell = try XCTUnwrap(collection.visibleCells.first)
        let wideFrame = wideCell.convert(wideCell.bounds, to: window)
        XCTAssertLessThanOrEqual(wideFrame.width, 520, "full-window Custom Headers centers within 520pt")
        XCTAssertEqual(wideFrame.midX, window.bounds.midX, accuracy: 8, "full-window Custom Headers is centered")

        // Inside Settings > Server (.form sheet ~540pt): standard margins preserved.
        applyViewport(to: hosting, size: CGSize(width: 540, height: 620), horizontal: .regular)
        let sheetCell = try XCTUnwrap(collection.visibleCells.first)
        let sheetFrame = sheetCell.convert(sheetCell.bounds, to: window)
        XCTAssertLessThan(sheetFrame.minX, 60, "narrow .form sheet keeps standard insetGrouped margins")
        XCTAssertGreaterThan(sheetFrame.width, 440, "narrow .form sheet does not double-inset Custom Headers")
    }

    // MARK: Slice 3 — Hoisted Up Next editor clear-and-dismiss + zero stacked sheets in Settings

    func test_upNextClearEmptiesQueueAndRequestsDismissal() {
        let books = Array(model.cache.books.prefix(2))
        XCTAssertEqual(books.count, 2)
        books.map(\.id).forEach(model.queue.append)
        XCTAssertEqual(model.queue.itemIDs.count, 2)

        var dismissed = false
        UpNextEditor.clearQueue(model.queue) { dismissed = true }

        XCTAssertTrue(model.queue.itemIDs.isEmpty, "Clear empties Up Next queue")
        XCTAssertTrue(dismissed, "Clear dismisses the hoisted Up Next sheet cleanly")
    }

    func test_reauthSheetPresentsOnAppShellAndSettingsPushesInPlaceWithoutStackedSheet() throws {
        let hosting = mount(
            AppShell(),
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular
        )

        model.isSigningInAgain = true
        settle(hosting)
        let reauthPresented = try XCTUnwrap(hosting.presentedViewController, "AppShell presents SignInAgainSheet when model.isSigningInAgain is true")
        XCTAssertNil(reauthPresented.presentedViewController, "re-auth sheet has no stacked child modal")

        model.isSigningInAgain = false
        settle(hosting)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))

        // Inside Settings, pushing SignInAgainForm stays on Settings's NavigationStack with zero stacked sheets.
        var path = NavigationPath()
        let settingsHosting = mount(
            NavigationStack(path: Binding(get: { path }, set: { path = $0 })) {
                ThemedForm {
                    NavigationLink("Re-auth", value: "reauth")
                }
                .navigationDestination(for: String.self) { _ in
                    SignInAgainForm(isModal: false)
                }
            },
            size: CGSize(width: 540, height: 620),
            horizontal: .regular
        )
        let nav = try XCTUnwrap(findViewController(ofType: UINavigationController.self, in: settingsHosting))
        XCTAssertEqual(nav.viewControllers.count, 1)
        path.append("reauth")
        settingsHosting.rootView = AnyView(
            NavigationStack(path: Binding(get: { path }, set: { path = $0 })) {
                ThemedForm {
                    NavigationLink("Re-auth", value: "reauth")
                }
                .navigationDestination(for: String.self) { _ in
                    SignInAgainForm(isModal: false)
                }
            }
            .environment(model)
            .environment(model.auth)
            .environment(model.settings)
            .environment(model.cache)
            .environment(model.player)
            .environment(model.downloads)
            .environment(model.queue)
            .environment(model.bookmarks)
            .environment(model.bookLists)
            .environment(model.sleepTimer)
            .environment(accounts)
            .themed()
        )
        settle(settingsHosting)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(nav.viewControllers.count, 2, "SignInAgainForm pushes onto Settings NavigationStack")
        XCTAssertNil(settingsHosting.presentedViewController, "zero stacked modal sheets")
        XCTAssertEqual(nav.topViewController?.navigationItem.title, "Sign In Again")
        XCTAssertNil(nav.topViewController?.navigationItem.leftBarButtonItem, "pushed form omits modal Cancel in favor of native back button")
    }

    // MARK: Slice 4 — Downloads & Genres/Tags popover sizing and anchor persistence

    func test_downloadsAndLabelPickerPopoverSizingMatchesSpecAcrossRegularAccessibilityAndCompact() {
        let downloadsRegular = DownloadsSheet.popoverSize(isRegular: true, isAccessibilitySize: false)
        XCTAssertEqual(downloadsRegular, PopoverSize(minWidth: 360, idealWidth: 380, minHeight: 260, idealHeight: 380))

        let downloadsAX = DownloadsSheet.popoverSize(isRegular: true, isAccessibilitySize: true)
        XCTAssertEqual(downloadsAX, PopoverSize(minWidth: 360, idealWidth: 480, minHeight: 260, idealHeight: 520))

        XCTAssertNil(DownloadsSheet.popoverSize(isRegular: false, isAccessibilitySize: false))
        XCTAssertNil(DownloadsSheet.popoverSize(isRegular: false, isAccessibilitySize: true))

        let labelsRegular = LibraryView.labelPickerPopoverSize(isRegular: true, isAccessibilitySize: false)
        XCTAssertEqual(labelsRegular, PopoverSize(minWidth: 340, idealWidth: 380, minHeight: 360, idealHeight: 460))

        let labelsAX = LibraryView.labelPickerPopoverSize(isRegular: true, isAccessibilitySize: true)
        XCTAssertEqual(labelsAX, PopoverSize(minWidth: 340, idealWidth: 480, minHeight: 360, idealHeight: 520))

        XCTAssertNil(LibraryView.labelPickerPopoverSize(isRegular: false, isAccessibilitySize: false))
        XCTAssertNil(LibraryView.labelPickerPopoverSize(isRegular: false, isAccessibilitySize: true))
    }

    func test_downloadsIndicatorStaysMountedWhilePopoverIsOpenEvenAfterLastTransferEnds() {
        let empty = DownloadsInProgress([])
        let activeRecord = DownloadRecord(
            id: "b1", title: "Book 1", author: "Author", duration: 60,
            fileName: "b1.mp3", remoteURL: "https://example.com/b1",
            totalBytes: 1000, downloadedBytes: 250, status: .downloading,
            lastError: nil, startedAt: .now, completedAt: nil
        )
        let active = DownloadsInProgress([activeRecord])

        XCTAssertFalse(DownloadsIndicator.isVisible(inProgress: empty, isShowingList: false))
        XCTAssertFalse(DownloadsIndicator.showsFallbackGlyph(inProgress: empty, isShowingList: false))

        XCTAssertTrue(DownloadsIndicator.isVisible(inProgress: active, isShowingList: false))
        XCTAssertFalse(DownloadsIndicator.showsFallbackGlyph(inProgress: active, isShowingList: false))

        XCTAssertTrue(DownloadsIndicator.isVisible(inProgress: active, isShowingList: true))
        XCTAssertFalse(DownloadsIndicator.showsFallbackGlyph(inProgress: active, isShowingList: true))

        XCTAssertTrue(DownloadsIndicator.isVisible(inProgress: empty, isShowingList: true),
                      "anchor stays mounted while Downloads popover is open after last transfer ends")
        XCTAssertTrue(DownloadsIndicator.showsFallbackGlyph(inProgress: empty, isShowingList: true),
                      "empty-while-open anchor falls back to arrow.down.circle glyph")
    }

    func test_downloadsIndicatorViewStaysMountedWhenLastDownloadFinishesWhileOpenAndUnmountsOnClose() throws {
        final class Box: ObservableObject {
            @Published var isShowing = false
        }
        struct Host: View {
            @ObservedObject var box: Box
            var body: some View {
                DownloadsIndicator(isShowingList: $box.isShowing)
            }
        }

        let box = Box()
        let activeRecord = DownloadRecord(
            id: "b1", title: "Book 1", author: "Author", duration: 60,
            fileName: "b1.mp3", remoteURL: "https://example.com/b1",
            totalBytes: 1000, downloadedBytes: 500, status: .downloading,
            lastError: nil, startedAt: .now, completedAt: nil
        )
        model.downloads.upsert(activeRecord)

        let hosting = mount(
            Host(box: box),
            size: CGSize(width: 200, height: 100),
            horizontal: .regular
        )
        XCTAssertTrue(DownloadsIndicator.isVisible(inProgress: DownloadsInProgress(Array(model.downloads.records.values)), isShowingList: box.isShowing))

        // Open the popover, then remove the last transfer while open: anchor stays mounted so the popover remains presented!
        box.isShowing = true
        XCTAssertTrue(waitUntil { hosting.presentedViewController != nil }, "Downloads popover presents from DownloadsIndicator")
        model.downloads.remove(id: activeRecord.id)
        settle(hosting)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertNotNil(hosting.presentedViewController, "popover stays alive when last download ends because DownloadsIndicator remains mounted")
        XCTAssertTrue(DownloadsIndicator.showsFallbackGlyph(inProgress: DownloadsInProgress(Array(model.downloads.records.values)), isShowingList: box.isShowing))

        // Closing the popover dismisses it cleanly and lets the empty indicator unmount.
        box.isShowing = false
        XCTAssertTrue(waitUntil { hosting.presentedViewController == nil }, "popover dismisses cleanly on close")
        XCTAssertFalse(DownloadsIndicator.isVisible(inProgress: DownloadsInProgress(Array(model.downloads.records.values)), isShowingList: box.isShowing))
    }

    func test_appShellUtilitySheetsPresentInRegularWidthAndClearOnDismissModals() throws {
        let book = try XCTUnwrap(model.cache.books.first)
        let hosting = mount(
            AppShell(),
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular
        )

        let cases: [(name: String, present: () -> Void)] = [
            ("Settings", { self.model.isSettingsPresented = true }),
            ("SignInAgain", { self.model.isSigningInAgain = true }),
            ("UpNext", { self.model.isEditingUpNext = true }),
            ("FixMatch", { self.model.fixingMatch = book }),
            ("EditTags", { self.model.editingTags = book }),
            ("AddToList", { self.model.addingToList = book }),
        ]

        for (name, present) in cases {
            present()
            XCTAssertTrue(model.coversPages, "\(name) sets coversPages")
            XCTAssertTrue(waitUntil { hosting.presentedViewController != nil }, "\(name) presents on AppShell")

            model.dismissModals()
            XCTAssertFalse(model.coversPages, "dismissModals clears \(name)")
            XCTAssertTrue(waitUntil { hosting.presentedViewController == nil }, "\(name) dismisses cleanly")
        }
    }

    func test_dismissModalsClearsHomeUpNextSheetDownloadsPopoverAndLibraryLabelPicker() throws {
        // 1. Up Next editor sheet clears on dismissModals().
        let shellHosting = mount(
            AppShell(),
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular
        )
        model.isEditingUpNext = true
        XCTAssertTrue(model.coversPages)
        XCTAssertTrue(waitUntil { self.presentedController(in: shellHosting) != nil }, "UpNextEditor sheet presents on AppShell")
        model.dismissModals()
        XCTAssertFalse(model.isEditingUpNext)
        XCTAssertFalse(model.coversPages)
        XCTAssertTrue(waitUntil { self.presentedController(in: shellHosting) == nil }, "dismissModals clears UpNextEditor sheet")

        // 2. HomeView's Downloads toolbar popover clears on dismissModals().
        let downloadsHosting = mount(
            NavigationStack { HomeView() },
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular
        )
        settle(downloadsHosting)
        model.isShowingDownloads = true
        XCTAssertTrue(
            waitUntil { self.settledPresentedController(in: downloadsHosting) != nil },
            "Downloads popover presents from HomeView"
        )
        XCTAssertEqual(
            settledPresentedController(in: downloadsHosting)?.modalPresentationStyle,
            .popover,
            "regular width presents Downloads as an anchored popover"
        )
        model.dismissModals()
        XCTAssertFalse(model.isShowingDownloads)
        XCTAssertTrue(waitUntil { self.presentedController(in: downloadsHosting) == nil }, "dismissModals clears HomeView Downloads popover")

        // 3. LibraryView's LabelPicker popover clears on dismissModals().
        let libraryHosting = mount(
            NavigationStack { LibraryView() },
            size: CGSize(width: 1210, height: 834),
            horizontal: .regular
        )
        settle(libraryHosting)
        model.libraryLabelPicker = .genres
        XCTAssertTrue(
            waitUntil { self.settledPresentedController(in: libraryHosting) != nil },
            "LabelPicker popover presents from LibraryView"
        )
        model.dismissModals()
        XCTAssertNil(model.libraryLabelPicker)
        XCTAssertTrue(waitUntil { self.presentedController(in: libraryHosting) == nil }, "dismissModals clears LibraryView LabelPicker popover")
    }

    func test_compactHomeViewPresentsDownloadsAsPlainSheetAndClearsOnDismissModals() throws {
        XCTAssertFalse(DownloadsIndicator.usesPopover(isRegular: false))
        XCTAssertTrue(DownloadsIndicator.usesPopover(isRegular: true))
        let hosting = mount(
            NavigationStack { HomeView() },
            size: CGSize(width: 393, height: 852),
            horizontal: .compact
        )
        settle(hosting)
        model.isShowingDownloads = true
        XCTAssertTrue(
            waitUntil { self.settledPresentedController(in: hosting) != nil },
            "Downloads sheet presents from HomeView on compact width"
        )
        XCTAssertNotEqual(
            settledPresentedController(in: hosting)?.modalPresentationStyle,
            .popover,
            "compact width presents Downloads as a regular sheet, not a toolbar-adapted popover"
        )
        model.dismissModals()
        XCTAssertFalse(model.isShowingDownloads)
        XCTAssertTrue(waitUntil { self.presentedController(in: hosting) == nil }, "dismissModals clears compact HomeView Downloads sheet")
    }

    private func presentedController(in controller: UIViewController) -> UIViewController? {
        if let presented = controller.presentedViewController { return presented }
        for child in controller.children {
            if let presented = presentedController(in: child) { return presented }
        }
        return nil
    }

    private func settledPresentedController(in controller: UIViewController) -> UIViewController? {
        guard let presented = presentedController(in: controller),
              !presented.isBeingPresented,
              presented.transitionCoordinator == nil else {
            return nil
        }
        return presented
    }

    private func waitUntil(timeout: TimeInterval = 2.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            window?.layoutIfNeeded()
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    // MARK: View hosting helpers

    @discardableResult
    private func mount<V: View>(
        _ root: V,
        size: CGSize,
        horizontal: UIUserInterfaceSizeClass,
        vertical: UIUserInterfaceSizeClass = .regular
    ) -> UIHostingController<AnyView> {
        let wrapped = AnyView(
            root
                .environment(model)
                .environment(model.auth)
                .environment(model.settings)
                .environment(model.cache)
                .environment(model.player)
                .environment(model.downloads)
                .environment(model.queue)
                .environment(model.bookmarks)
                .environment(model.bookLists)
                .environment(model.sleepTimer)
                .environment(accounts)
                .themed()
        )
        let hosting = UIHostingController(rootView: wrapped)
        let hostScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        let win = UIWindow(windowScene: hostScene)
        win.frame = CGRect(origin: .zero, size: size)
        win.rootViewController = hosting
        win.makeKeyAndVisible()
        window = win
        applyViewport(to: hosting, size: size, horizontal: horizontal, vertical: vertical)
        return hosting
    }

    private func applyViewport(
        to hosting: UIViewController,
        size: CGSize,
        horizontal: UIUserInterfaceSizeClass,
        vertical: UIUserInterfaceSizeClass = .regular
    ) {
        window?.frame = CGRect(origin: .zero, size: size)
        hosting.traitOverrides.horizontalSizeClass = horizontal
        hosting.traitOverrides.verticalSizeClass = vertical
        hosting.view.frame = window?.bounds ?? CGRect(origin: .zero, size: size)
        settle(hosting)
    }

    private func settle(_ hosting: UIViewController) {
        window?.setNeedsLayout()
        window?.layoutIfNeeded()
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        window?.layoutIfNeeded()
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

    private func findAccessibilityElement(identifier: String, in root: Any?) -> NSObject? {
        guard let object = root as? NSObject else { return nil }
        if let ident = object as? UIAccessibilityIdentification, ident.accessibilityIdentifier == identifier {
            return object
        }
        if let elements = object.accessibilityElements {
            for element in elements {
                if let match = findAccessibilityElement(identifier: identifier, in: element) {
                    return match
                }
            }
        }
        if let view = object as? UIView {
            for subview in view.subviews {
                if let match = findAccessibilityElement(identifier: identifier, in: subview) {
                    return match
                }
            }
        }
        return nil
    }
}
