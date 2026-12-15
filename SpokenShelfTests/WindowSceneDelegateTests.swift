import CarPlay
import CoreSpotlight
import ObjectiveC.runtime
import SwiftUI
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class WindowSceneDelegateTests: XCTestCase {
    func test_infoPlistDeclaresPortraitPhoneAndAllFourIPadOrientationsWithoutRequiresFullScreen() throws {
        // CFBundle collapses ~ipad suffixes in Bundle.main.infoDictionary
        // on iPhone; read the packaged Info.plist directly so both keys are
        // verified on any simulator idiom.
        let plistURL = try XCTUnwrap(Bundle.main.url(forResource: "Info", withExtension: "plist"))
        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any]
        )
        XCTAssertEqual(
            info["UISupportedInterfaceOrientations"] as? [String],
            ["UIInterfaceOrientationPortrait"]
        )
        XCTAssertEqual(
            info["UISupportedInterfaceOrientations~ipad"] as? [String],
            [
                "UIInterfaceOrientationPortrait",
                "UIInterfaceOrientationPortraitUpsideDown",
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            ]
        )
        XCTAssertNil(info["UIRequiresFullScreen"], "deprecated UIRequiresFullScreen must be omitted")
        let manifest = try XCTUnwrap(info["UIApplicationSceneManifest"] as? [String: Any])
        XCTAssertEqual(manifest["UIApplicationSupportsMultipleScenes"] as? Bool, true)
        XCTAssertFalse(
            WindowSceneDelegate.instancesRespond(to: NSSelectorFromString("supportedInterfaceOrientationsForWindowScene:")),
            "orientation rules are strictly declarative in Info.plist"
        )

        let urlTypes = try XCTUnwrap(info["CFBundleURLTypes"] as? [[String: Any]], "CFBundleURLTypes registered in Info.plist")
        let schemeEntry = try XCTUnwrap(urlTypes.first { ($0["CFBundleURLSchemes"] as? [String])?.contains("spokenshelf") == true })
        XCTAssertEqual(schemeEntry["CFBundleURLName"] as? String, "tv.cruzjones.spokenshelf")
        XCTAssertEqual(schemeEntry["CFBundleURLSchemes"] as? [String], ["spokenshelf"])

        XCTAssertEqual(info["UIDeviceFamily"] as? [Int], [1, 2], "SpokenShelf.app must declare universal iPhone + iPad UIDeviceFamily")
        let widgetPlistURL = try XCTUnwrap(
            Bundle.main.builtInPlugInsURL?.appendingPathComponent("SpokenShelfWidgets.appex/Info.plist")
        )
        let widgetInfo = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: widgetPlistURL), format: nil) as? [String: Any]
        )
        XCTAssertEqual(widgetInfo["UIDeviceFamily"] as? [Int], [1, 2], "SpokenShelfWidgets.appex must declare universal iPhone + iPad UIDeviceFamily")
    }

    func test_spokenshelfDeepLinksRouteIdleHomeLoadedPlayerChaptersInspectorAndBooksAcrossScenes() async throws {
        let model = try await makeSignedInDemoModel()
        defer { model.player.teardown() }
        let book = try XCTUnwrap(model.cache.books.first)

        let harness = SceneHarness(model: model)
        let (primaryScene, primarySession) = WindowSceneStandIn.makeWindowScene(id: "primary-dl")
        harness.connectedScenes = [primaryScene]
        harness.openSessions = [primarySession]
        let primaryDelegate = WindowSceneDelegate(coordinator: harness.coordinator)
        primaryDelegate.scene(primaryScene, willConnectTo: primarySession, options: WindowSceneStandIn.makeConnectionOptions())

        // 1. Idle (no book loaded): spokenshelf://player and spokenshelf://player/chapters dismiss modals and land on Home.
        XCTAssertNil(model.player.loadedItem)
        model.selectedTab = .search
        model.isSettingsPresented = true
        primaryDelegate.scene(
            primaryScene,
            openURLContexts: [WindowSceneStandIn.makeOpenURLContext(url: URL(string: "spokenshelf://player")!)]
        )
        XCTAssertFalse(model.isSettingsPresented)
        XCTAssertFalse(model.isPlayerPresented)
        XCTAssertEqual(model.selectedTab, .home)

        model.selectedTab = .library
        model.fixingMatch = book
        primaryDelegate.scene(
            primaryScene,
            openURLContexts: [WindowSceneStandIn.makeOpenURLContext(url: URL(string: "spokenshelf://player/chapters")!)]
        )
        XCTAssertNil(model.fixingMatch)
        XCTAssertFalse(model.isPlayerPresented)
        XCTAssertNil(model.playerPresentation.panel)
        XCTAssertEqual(model.selectedTab, .home)

        // 2. Loaded book: forwarding spokenshelf://player/chapters from a rejected secondary scene opens Player with Chapters panel.
        await model.player.load(item: book)
        XCTAssertFalse(model.player.chapters.isEmpty)
        model.isSettingsPresented = true
        model.editingTags = book
        let chaptersContext = WindowSceneStandIn.makeOpenURLContext(url: WidgetSnapshot.playerChaptersDeepLink)
        let (dupScene, dupSession) = WindowSceneStandIn.makeWindowScene(id: "dup-chapters")
        WindowSceneDelegate(coordinator: harness.coordinator).scene(
            dupScene,
            willConnectTo: dupSession,
            options: WindowSceneStandIn.makeConnectionOptions(urlContexts: [chaptersContext])
        )
        XCTAssertFalse(model.isSettingsPresented)
        XCTAssertNil(model.editingTags)
        XCTAssertTrue(model.isPlayerPresented)
        XCTAssertEqual(model.playerPresentation.panel, .chapters)
        XCTAssertEqual(harness.activatedSessionIDs, ["primary-dl"])
        XCTAssertEqual(harness.destructions.map(\.sessionID), ["dup-chapters"])

        // Verify AppShell mounts PlayerView with the Chapters inspector open in both regular (column) and compact (sheet).
        try await assertAppShellMountsChaptersInspector(model: model, horizontalSizeClass: .regular)
        try await assertAppShellMountsChaptersInspector(model: model, horizontalSizeClass: .compact)

        // Closing the player resets playerPresentation so reopening from MiniPlayer starts closed.
        model.isPlayerPresented = false
        XCTAssertNil(model.playerPresentation.panel)

        // Locked player presents PlayerView on spokenshelf://player/chapters without opening Chapters.
        model.isPlayerLocked = true
        XCTAssertTrue(model.openURL(WidgetSnapshot.playerChaptersDeepLink))
        XCTAssertTrue(model.isPlayerPresented)
        XCTAssertNil(model.playerPresentation.panel)
        model.isPlayerLocked = false

        // Unknown paths, unknown book IDs, and OIDC callbacks return false without dismissing modals.
        model.isPlayerPresented = false
        model.isSettingsPresented = true
        XCTAssertFalse(model.openURL(URL(string: "spokenshelf://player/unknown")!))
        XCTAssertFalse(model.openURL(URL(string: "spokenshelf://book/does-not-exist")!))
        XCTAssertFalse(model.openURL(URL(string: "spokenshelf://oauth?code=abc&state=123")!))
        XCTAssertTrue(model.isSettingsPresented)
    }

    private func assertAppShellMountsChaptersInspector(
        model: AppModel,
        horizontalSizeClass: UIUserInterfaceSizeClass,
        line: UInt = #line
    ) async throws {
        model.isPlayerPresented = false
        let size = horizontalSizeClass == .regular ? CGSize(width: 1210, height: 834) : CGSize(width: 393, height: 852)
        let accounts = Accounts()
        let window = try makeTestWindow(size: size)
        window.traitOverrides.horizontalSizeClass = horizontalSizeClass
        window.traitOverrides.verticalSizeClass = .regular
        let wasAnimated = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        let hosting = UIHostingController(
            rootView: AppShell()
                .modifier(ThemeRoot(settings: model.settings))
                .environment(accounts)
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
        )
        hosting.traitOverrides.horizontalSizeClass = horizontalSizeClass
        hosting.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        try await settleWindow(window)

        XCTAssertTrue(model.openURL(WidgetSnapshot.playerChaptersDeepLink), line: line)
        try await settleWindow(window)

        let presentedPlayer = try XCTUnwrap(hosting.presentedViewController, line: line)
        XCTAssertTrue(
            containsNavigationTitle("Chapters", in: presentedPlayer),
            "Chapters inspector mounted on PlayerView (\(horizontalSizeClass == .regular ? "regular" : "compact"))",
            line: line
        )

        model.isPlayerPresented = false
        try await settleWindow(window)
        UIView.setAnimationsEnabled(wasAnimated)
        window.rootViewController = nil
        window.isHidden = true
    }

    private func settleWindow(_ window: UIWindow) async throws {
        for _ in 0..<8 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            pumpMainRunLoop()
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func containsNavigationTitle(_ title: String, in root: UIViewController) -> Bool {
        if let nav = root as? UINavigationController, nav.topViewController?.navigationItem.title == title {
            return true
        }
        for child in root.children where containsNavigationTitle(title, in: child) {
            return true
        }
        if let presented = root.presentedViewController, presented.presentingViewController === root {
            return containsNavigationTitle(title, in: presented)
        }
        return false
    }

    func test_globalNavigationRoutesDismissAllPresentedModals() async throws {
        let model = try await makeSignedInDemoModel()
        defer { model.player.teardown() }
        let book = try XCTUnwrap(model.cache.books.first)

        func presentEveryModal() {
            model.isPlayerPresented = true
            model.isSettingsPresented = true
            model.isSigningInAgain = true
            model.isEditingUpNext = true
            model.isShowingDownloads = true
            model.libraryLabelPicker = .genres
            model.fixingMatch = book
            model.editingTags = book
            model.addingToList = book
            model.isExplainingWatchInstall = true
            XCTAssertTrue(model.coversPages)
        }

        func assertAllModalsDismissed(_ context: String) {
            XCTAssertFalse(model.isPlayerPresented, context)
            XCTAssertFalse(model.isSettingsPresented, context)
            XCTAssertFalse(model.isSigningInAgain, context)
            XCTAssertFalse(model.isEditingUpNext, context)
            XCTAssertFalse(model.isShowingDownloads, context)
            XCTAssertNil(model.libraryLabelPicker, context)
            XCTAssertNil(model.fixingMatch, context)
            XCTAssertNil(model.editingTags, context)
            XCTAssertNil(model.addingToList, context)
            XCTAssertFalse(model.isExplainingWatchInstall, context)
            XCTAssertFalse(model.coversPages, context)
        }

        presentEveryModal()
        model.dismissModals()
        assertAllModalsDismissed("dismissModals()")

        presentEveryModal()
        model.showSearch()
        assertAllModalsDismissed("showSearch()")
        XCTAssertEqual(model.selectedTab, .search)

        presentEveryModal()
        model.showDownloads()
        assertAllModalsDismissed("showDownloads()")
        XCTAssertEqual(model.selectedTab, .library)
        XCTAssertEqual(model.libraryPath, NavigationPath([Route.downloaded]))

        presentEveryModal()
        model.showBookmarks()
        assertAllModalsDismissed("showBookmarks()")
        XCTAssertEqual(model.selectedTab, .library)
        XCTAssertEqual(model.libraryPath, NavigationPath([Route.bookmarks]))

        presentEveryModal()
        model.showAllAccounts()
        assertAllModalsDismissed("showAllAccounts()")
        XCTAssertEqual(model.selectedTab, .library)
        XCTAssertEqual(model.libraryPath, NavigationPath([Route.allAccounts]))
    }

    func test_primaryWindowSceneConfiguresActivationConditionsAndPurgesOnlyWindowGhostSessions() {
        let harness = SceneHarness()
        let (primaryScene, primarySession) = WindowSceneStandIn.makeWindowScene(id: "primary-1")
        let ghostWindowSession = WindowSceneStandIn.makeSession(id: "ghost-window", role: .windowApplication, scene: nil)
        let (carPlayScene, carPlaySession) = WindowSceneStandIn.makeCarPlayScene(id: "carplay-1")

        harness.connectedScenes = [primaryScene, carPlayScene]
        harness.openSessions = [primarySession, ghostWindowSession, carPlaySession]

        XCTAssertEqual(
            primaryScene.activationConditions.prefersToActivateForTargetContentIdentifierPredicate,
            NSPredicate(value: false),
            "UIKit defaults prefersToActivate to NO until configured"
        )

        let delegate = WindowSceneDelegate(coordinator: harness.coordinator)
        delegate.scene(primaryScene, willConnectTo: primarySession, options: WindowSceneStandIn.makeConnectionOptions())

        XCTAssertEqual(harness.coordinator.primarySessionID, "primary-1")
        XCTAssertEqual(
            primaryScene.activationConditions.canActivateForTargetContentIdentifierPredicate,
            NSPredicate(value: true)
        )
        XCTAssertEqual(
            primaryScene.activationConditions.prefersToActivateForTargetContentIdentifierPredicate,
            NSPredicate(value: true)
        )
        XCTAssertEqual(harness.activatedSessionIDs, [])
        XCTAssertEqual(harness.destructions.map(\.sessionID), ["ghost-window"], "only disconnected .windowApplication ghosts are purged")
        XCTAssertEqual(harness.destructions.map(\.animation), [.decline])
    }

    func test_secondaryWindowSceneIsRejectedWithDeclineFocusesPrimaryGatesPlaceholderAndSkipsBackgroundTeardown() async throws {
        let model = try await makeSignedInDemoModel()
        defer { model.player.teardown() }
        let book = try XCTUnwrap(model.cache.books.first)
        await model.player.load(item: book)
        model.player.seek(to: 42)
        await model.player.waitForPendingServerCalls()
        let baselineWidgetReload = WidgetReloads.last

        let harness = SceneHarness(model: model)
        let (primaryScene, primarySession) = WindowSceneStandIn.makeWindowScene(id: "primary-A")
        let (secondaryScene, secondarySession) = WindowSceneStandIn.makeWindowScene(id: "secondary-B")

        let primaryWindow = try makeTestWindow(size: CGSize(width: 1024, height: 768))
        let secondaryWindow = try makeTestWindow(size: CGSize(width: 512, height: 768))
        defer {
            primaryWindow.isHidden = true
            secondaryWindow.isHidden = true
        }
        harness.windowSessionIDs[ObjectIdentifier(primaryWindow)] = "primary-A"
        harness.windowSessionIDs[ObjectIdentifier(secondaryWindow)] = "secondary-B"

        var mountedRootCount = 0
        let accounts = Accounts()

        // Connect and mount the primary window scene.
        harness.connectedScenes = [primaryScene]
        harness.openSessions = [primarySession]
        let primaryDelegate = WindowSceneDelegate(coordinator: harness.coordinator)
        primaryDelegate.scene(primaryScene, willConnectTo: primarySession, options: WindowSceneStandIn.makeConnectionOptions())

        primaryWindow.rootViewController = UIHostingController(
            rootView: PrimaryWindowGate(coordinator: harness.coordinator) {
                MountProbe(onMount: { mountedRootCount += 1 }) {
                    RootView(model: model, onEnterDemo: {}, onLeaveDemo: {})
                        .environment(accounts)
                }
            }
        )
        primaryWindow.makeKeyAndVisible()
        primaryWindow.layoutIfNeeded()
        pumpMainRunLoop()
        XCTAssertEqual(mountedRootCount, 1, "primary window mounts RootView immediately")

        // Connect and mount a second .windowApplication scene (with its own delegate instance, matching UIKit).
        harness.connectedScenes = [primaryScene, secondaryScene]
        harness.openSessions = [primarySession, secondarySession]
        let secondaryDelegate = WindowSceneDelegate(coordinator: harness.coordinator)
        secondaryDelegate.scene(secondaryScene, willConnectTo: secondarySession, options: WindowSceneStandIn.makeConnectionOptions())

        secondaryWindow.rootViewController = UIHostingController(
            rootView: PrimaryWindowGate(coordinator: harness.coordinator) {
                MountProbe(onMount: { mountedRootCount += 1 }) {
                    RootView(model: model, onEnterDemo: {}, onLeaveDemo: {})
                        .environment(accounts)
                }
            }
        )
        secondaryWindow.makeKeyAndVisible()
        secondaryWindow.layoutIfNeeded()
        pumpMainRunLoop()

        XCTAssertEqual(harness.coordinator.primarySessionID, "primary-A")
        XCTAssertEqual(harness.activatedSessionIDs, ["primary-A"], "focuses primary window")
        XCTAssertEqual(harness.destructions.map(\.sessionID), ["secondary-B"], "destroys duplicate session")
        XCTAssertEqual(harness.destructions.map(\.animation), [.decline])
        XCTAssertEqual(mountedRootCount, 1, "secondary window renders Color.clear and never mounts RootView")

        // Tear down the rejected secondary window and disconnect its scene; verify didEnterBackground() never fires.
        try await Task.sleep(for: .milliseconds(30))
        let reloadBeforeSecondaryTeardown = WidgetReloads.last
        let _ = baselineWidgetReload
        secondaryWindow.rootViewController = nil
        secondaryWindow.isHidden = true
        harness.connectedScenes = [primaryScene]
        harness.openSessions = [primarySession]
        secondaryDelegate.sceneDidDisconnect(secondaryScene)
        pumpMainRunLoop()

        XCTAssertEqual(harness.coordinator.primarySessionID, "primary-A", "primary tracking survives secondary disconnect")
        XCTAssertEqual(
            WidgetReloads.last,
            reloadBeforeSecondaryTeardown,
            "tearing down a rejected secondary window must not trigger didEnterBackground() widget reload"
        )
    }

    func test_rejectedSecondarySceneForwardsQuickActionsSpotlightActivitiesAndURLContextsToPrimaryModel() async throws {
        let model = try await makeSignedInDemoModel()
        defer { model.player.teardown() }
        let books = Array(model.cache.books.prefix(2))
        XCTAssertEqual(books.count, 2)
        let spotlightBook = books[0]
        let urlBook = books[1]

        let harness = SceneHarness(model: model)
        let (primaryScene, primarySession) = WindowSceneStandIn.makeWindowScene(id: "primary-main")
        harness.connectedScenes = [primaryScene]
        harness.openSessions = [primarySession]
        let primaryDelegate = WindowSceneDelegate(coordinator: harness.coordinator)
        primaryDelegate.scene(primaryScene, willConnectTo: primarySession, options: WindowSceneStandIn.makeConnectionOptions())

        // 1. Forward Quick Action shortcutItem from rejected secondary scene.
        model.isSettingsPresented = true
        model.fixingMatch = spotlightBook
        let (dup1Scene, dup1Session) = WindowSceneStandIn.makeWindowScene(id: "dup-shortcut")
        let shortcut = UIApplicationShortcutItem(type: QuickAction.bookmarks.type, localizedTitle: "Bookmarks")
        WindowSceneDelegate(coordinator: harness.coordinator).scene(
            dup1Scene,
            willConnectTo: dup1Session,
            options: WindowSceneStandIn.makeConnectionOptions(shortcutItem: shortcut)
        )
        pumpMainRunLoop()
        XCTAssertFalse(model.coversPages, "forwarded quick action dismisses open modals")
        XCTAssertEqual(model.selectedTab, .library)
        XCTAssertEqual(model.libraryPath, NavigationPath([Route.bookmarks]))

        // 2. Forward Spotlight CSSearchableItemActionType activity from rejected secondary scene.
        model.selectedTab = .home
        model.homePath = NavigationPath()
        model.isSettingsPresented = true
        model.editingTags = spotlightBook
        let spotlightActivity = NSUserActivity(activityType: CSSearchableItemActionType)
        spotlightActivity.userInfo = [CSSearchableItemActivityIdentifier: spotlightBook.id]
        let (dup2Scene, dup2Session) = WindowSceneStandIn.makeWindowScene(id: "dup-spotlight")
        let dup2Delegate = WindowSceneDelegate(coordinator: harness.coordinator)
        dup2Delegate.scene(
            dup2Scene,
            willConnectTo: dup2Session,
            options: WindowSceneStandIn.makeConnectionOptions(userActivities: [spotlightActivity])
        )
        // Delivering the exact same NSUserActivity instance again (e.g. via scene(_:continue:)) must not double-push.
        primaryDelegate.scene(primaryScene, continue: spotlightActivity)

        XCTAssertFalse(model.coversPages, "forwarded Spotlight activity dismisses open modals")
        XCTAssertEqual(model.homePath, NavigationPath([Route.book(spotlightBook.id)]))

        // 3. Forward spokenshelf:// URL context from rejected secondary scene + live openURLContexts.
        model.homePath = NavigationPath()
        model.isSettingsPresented = true
        model.addingToList = urlBook
        let bookURLContext = WindowSceneStandIn.makeOpenURLContext(url: URL(string: "spokenshelf://book/\(urlBook.id)")!)
        let (dup3Scene, dup3Session) = WindowSceneStandIn.makeWindowScene(id: "dup-url")
        WindowSceneDelegate(coordinator: harness.coordinator).scene(
            dup3Scene,
            willConnectTo: dup3Session,
            options: WindowSceneStandIn.makeConnectionOptions(urlContexts: [bookURLContext])
        )
        XCTAssertFalse(model.coversPages, "forwarded URL context dismisses open modals")
        XCTAssertEqual(model.homePath, NavigationPath([Route.book(urlBook.id)]))

        // Live openURLContexts on primary scene opens player when a book is loaded.
        await model.player.load(item: urlBook)
        model.isSettingsPresented = true
        let playerURLContext = WindowSceneStandIn.makeOpenURLContext(url: URL(string: "spokenshelf://player")!)
        primaryDelegate.scene(primaryScene, openURLContexts: [playerURLContext])
        XCTAssertFalse(model.isSettingsPresented)
        XCTAssertTrue(model.isPlayerPresented)

        // OIDC callback URLs and signed-out state are ignored by deep-link routing.
        let oauthURLContext = WindowSceneStandIn.makeOpenURLContext(url: URL(string: "spokenshelf://oauth/callback?code=123")!)
        model.isSettingsPresented = true
        primaryDelegate.scene(primaryScene, openURLContexts: [oauthURLContext])
        XCTAssertTrue(model.isSettingsPresented, "spokenshelf://oauth callback is left untouched")

        model.signOut()
        primaryDelegate.scene(primaryScene, openURLContexts: [bookURLContext, playerURLContext])
        XCTAssertFalse(model.isPlayerPresented)
        XCTAssertEqual(model.homePath, NavigationPath())

        XCTAssertEqual(harness.activatedSessionIDs, ["primary-main", "primary-main", "primary-main"])
        XCTAssertEqual(harness.destructions.map(\.sessionID), ["dup-shortcut", "dup-spotlight", "dup-url"])
        XCTAssertTrue(harness.destructions.allSatisfy { $0.animation == .decline })
    }

    func test_primaryDisconnectWhileCarPlayStaysConnectedAllowsFreshPrimaryWindowToReopen() async throws {
        let model = try await makeSignedInDemoModel()
        defer { model.player.teardown() }

        let harness = SceneHarness(model: model)
        let (carPlayScene, carPlaySession) = WindowSceneStandIn.makeCarPlayScene(id: "carplay-active")
        let (firstScene, firstSession) = WindowSceneStandIn.makeWindowScene(id: "window-first")

        harness.connectedScenes = [carPlayScene, firstScene]
        harness.openSessions = [carPlaySession, firstSession]

        let firstDelegate = WindowSceneDelegate(coordinator: harness.coordinator)
        firstDelegate.scene(firstScene, willConnectTo: firstSession, options: WindowSceneStandIn.makeConnectionOptions())

        let firstWindow = try makeTestWindow(size: CGSize(width: 1024, height: 768))
        defer { firstWindow.isHidden = true }
        harness.windowSessionIDs[ObjectIdentifier(firstWindow)] = "window-first"
        var mountedCount = 0
        firstWindow.rootViewController = UIHostingController(
            rootView: PrimaryWindowGate(coordinator: harness.coordinator) {
                MountProbe(onMount: { mountedCount += 1 }) { Color.blue }
            }
        )
        firstWindow.makeKeyAndVisible()
        firstWindow.layoutIfNeeded()
        XCTAssertEqual(harness.coordinator.primarySessionID, "window-first")
        XCTAssertEqual(mountedCount, 1)

        // User closes the UI window while CarPlay stays connected.
        firstWindow.rootViewController = nil
        firstWindow.isHidden = true
        harness.connectedScenes = [carPlayScene]
        // UIKit often keeps the closed window session as a disconnected entry in openSessions alongside CarPlay.
        harness.openSessions = [carPlaySession, firstSession]
        firstDelegate.sceneDidDisconnect(firstScene)

        XCTAssertNil(harness.coordinator.primarySessionID, "closing primary UI window clears primary tracking")
        XCTAssertTrue(harness.destructions.isEmpty, "CarPlay session is untouched")

        // User reopens SpokenShelf later while CarPlay is still connected.
        let (reopenedScene, reopenedSession) = WindowSceneStandIn.makeWindowScene(id: "window-reopened")
        harness.connectedScenes = [carPlayScene, reopenedScene]
        harness.openSessions = [carPlaySession, firstSession, reopenedSession]

        let reopenedDelegate = WindowSceneDelegate(coordinator: harness.coordinator)
        reopenedDelegate.scene(reopenedScene, willConnectTo: reopenedSession, options: WindowSceneStandIn.makeConnectionOptions())

        let reopenedWindow = try makeTestWindow(size: CGSize(width: 1024, height: 768))
        defer { reopenedWindow.isHidden = true }
        harness.windowSessionIDs[ObjectIdentifier(reopenedWindow)] = "window-reopened"
        reopenedWindow.rootViewController = UIHostingController(
            rootView: PrimaryWindowGate(coordinator: harness.coordinator) {
                MountProbe(onMount: { mountedCount += 1 }) { Color.green }
            }
        )
        reopenedWindow.makeKeyAndVisible()
        reopenedWindow.layoutIfNeeded()

        XCTAssertEqual(harness.coordinator.primarySessionID, "window-reopened")
        XCTAssertEqual(mountedCount, 2, "fresh primary UI window mounts root content normally")
        XCTAssertEqual(
            reopenedScene.activationConditions.prefersToActivateForTargetContentIdentifierPredicate,
            NSPredicate(value: true)
        )
        XCTAssertEqual(harness.activatedSessionIDs, [])
        XCTAssertEqual(
            harness.destructions.map(\.sessionID),
            ["window-first"],
            "disconnected previous window ghost session is purged while CarPlay stays intact"
        )
        XCTAssertEqual(harness.destructions.map(\.animation), [.decline])
    }

    // MARK: - Helpers

    private func makeSignedInDemoModel() async throws -> AppModel {
        let model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        return model
    }

    private func makeTestWindow(size: CGSize) throws -> UIWindow {
        let hostScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let win = UIWindow(windowScene: hostScene)
        win.frame = CGRect(origin: .zero, size: size)
        return win
    }

    private func pumpMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
}

private struct MountProbe<Content: View>: View {
    let onMount: @MainActor () -> Void
    @ViewBuilder let content: () -> Content
    @State private var box = MountCountBox()

    var body: some View {
        let _ = recordMountIfNeeded()
        content()
    }

    @MainActor
    private func recordMountIfNeeded() {
        guard !box.counted else { return }
        box.counted = true
        onMount()
    }
}

@MainActor
private final class MountCountBox {
    var counted = false
}

@MainActor
private final class SceneHarness {
    struct Destruction: Equatable {
        let sessionID: String
        let animation: UIWindowScene.DismissalAnimation
    }

    var connectedScenes: Set<UIScene> = []
    var openSessions: Set<UISceneSession> = []
    var windowSessionIDs: [ObjectIdentifier: String] = [:]
    var activatedSessionIDs: [String] = []
    var destructions: [Destruction] = []
    weak var model: AppModel?

    lazy var coordinator = WindowSceneCoordinator(
        environment: WindowSceneEnvironment(
            connectedScenes: { [unowned self] in self.connectedScenes },
            openSessions: { [unowned self] in self.openSessions },
            activateSession: { [unowned self] session in
                self.activatedSessionIDs.append(session.persistentIdentifier)
            },
            destroySession: { [unowned self] session, options in
                self.destructions.append(
                    Destruction(sessionID: session.persistentIdentifier, animation: options.windowDismissalAnimation)
                )
            },
            sessionIDForWindow: { [unowned self] window in
                self.windowSessionIDs[ObjectIdentifier(window)]
            },
            currentModel: { [unowned self] in self.model }
        )
    )

    init(model: AppModel? = nil) {
        self.model = model
    }
}

/// Objective-C runtime stand-ins for UIKit scene types that provide no public
/// Swift initializers, following the same pattern as `CarPlayStandIn`.
@MainActor
enum WindowSceneStandIn {
    private static var keepAlive: [AnyObject] = []

    private static var idKey: UInt8 = 0
    private static var roleKey: UInt8 = 0
    private static var sceneKey: UInt8 = 0
    private static var sessionKey: UInt8 = 0
    private static var conditionsKey: UInt8 = 0
    private static var shortcutKey: UInt8 = 0
    private static var activitiesKey: UInt8 = 0
    private static var urlContextsKey: UInt8 = 0
    private static var urlKey: UInt8 = 0

    private static let sessionClass: AnyClass = {
        let base: AnyClass = UISceneSession.self
        let sub: AnyClass = objc_allocateClassPair(base, "SpokenShelfTestSceneSession", 0)!
        addPointerIdentity(to: sub, base: NSObject.self)
        replace(on: sub, base: base, "persistentIdentifier", { obj in
            (objc_getAssociatedObject(obj, &idKey) as? NSString) ?? ""
        } as @convention(block) (AnyObject) -> NSString)
        replace(on: sub, base: base, "role", { obj in
            let role = (objc_getAssociatedObject(obj, &roleKey) as? UISceneSession.Role) ?? .windowApplication
            return role.rawValue as NSString
        } as @convention(block) (AnyObject) -> NSString)
        replace(on: sub, base: base, "scene", { obj in
            objc_getAssociatedObject(obj, &sceneKey) as? UIScene
        } as @convention(block) (AnyObject) -> UIScene?)
        objc_registerClassPair(sub)
        return sub
    }()

    private static let windowSceneClass: AnyClass = {
        let base: AnyClass = UIWindowScene.self
        let sub: AnyClass = objc_allocateClassPair(base, "SpokenShelfTestWindowScene", 0)!
        addPointerIdentity(to: sub, base: NSObject.self)
        replace(on: sub, base: base, "session", { obj in
            objc_getAssociatedObject(obj, &sessionKey) as! UISceneSession
        } as @convention(block) (AnyObject) -> UISceneSession)
        replace(on: sub, base: base, "activationConditions", { obj in
            if let existing = objc_getAssociatedObject(obj, &conditionsKey) as? UISceneActivationConditions {
                return existing
            }
            let created = UISceneActivationConditions()
            objc_setAssociatedObject(obj, &conditionsKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return created
        } as @convention(block) (AnyObject) -> UISceneActivationConditions)
        replace(on: sub, base: base, "setActivationConditions:", { obj, newValue in
            objc_setAssociatedObject(obj, &conditionsKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        } as @convention(block) (AnyObject, UISceneActivationConditions) -> Void)
        objc_registerClassPair(sub)
        return sub
    }()

    private static let carPlaySceneClass: AnyClass = {
        let base: AnyClass = CPTemplateApplicationScene.self
        let sub: AnyClass = objc_allocateClassPair(base, "SpokenShelfTestCarPlayScene", 0)!
        addPointerIdentity(to: sub, base: NSObject.self)
        replace(on: sub, base: base, "session", { obj in
            objc_getAssociatedObject(obj, &sessionKey) as! UISceneSession
        } as @convention(block) (AnyObject) -> UISceneSession)
        objc_registerClassPair(sub)
        return sub
    }()

    private static let connectionOptionsClass: AnyClass = {
        let base: AnyClass = UIScene.ConnectionOptions.self
        let sub: AnyClass = objc_allocateClassPair(base, "SpokenShelfTestConnectionOptions", 0)!
        replace(on: sub, base: base, "shortcutItem", { obj in
            objc_getAssociatedObject(obj, &shortcutKey) as? UIApplicationShortcutItem
        } as @convention(block) (AnyObject) -> UIApplicationShortcutItem?)
        replace(on: sub, base: base, "userActivities", { obj in
            (objc_getAssociatedObject(obj, &activitiesKey) as? NSSet) ?? NSSet()
        } as @convention(block) (AnyObject) -> NSSet)
        replace(on: sub, base: base, "URLContexts", { obj in
            (objc_getAssociatedObject(obj, &urlContextsKey) as? NSSet) ?? NSSet()
        } as @convention(block) (AnyObject) -> NSSet)
        objc_registerClassPair(sub)
        return sub
    }()

    private static let urlContextClass: AnyClass = {
        let base: AnyClass = UIOpenURLContext.self
        let sub: AnyClass = objc_allocateClassPair(base, "SpokenShelfTestOpenURLContext", 0)!
        addPointerIdentity(to: sub, base: NSObject.self)
        replace(on: sub, base: base, "URL", { obj in
            objc_getAssociatedObject(obj, &urlKey) as! NSURL
        } as @convention(block) (AnyObject) -> NSURL)
        objc_registerClassPair(sub)
        return sub
    }()

    static func makeSession(id: String, role: UISceneSession.Role, scene: UIScene?) -> UISceneSession {
        let raw = allocate(sessionClass)
        objc_setAssociatedObject(raw, &idKey, id as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        objc_setAssociatedObject(raw, &roleKey, role, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        if let scene {
            objc_setAssociatedObject(raw, &sceneKey, scene, .OBJC_ASSOCIATION_ASSIGN)
        }
        return raw as! UISceneSession
    }

    static func makeWindowScene(id: String) -> (UIWindowScene, UISceneSession) {
        let rawScene = allocate(windowSceneClass) as! UIWindowScene
        let session = makeSession(id: id, role: .windowApplication, scene: rawScene)
        objc_setAssociatedObject(rawScene, &sessionKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        objc_setAssociatedObject(rawScene, &conditionsKey, UISceneActivationConditions(), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return (rawScene, session)
    }

    static func makeCarPlayScene(id: String) -> (CPTemplateApplicationScene, UISceneSession) {
        let rawScene = allocate(carPlaySceneClass) as! CPTemplateApplicationScene
        let role = UISceneSession.Role(rawValue: "CPTemplateApplicationSceneSessionRoleApplication")
        let session = makeSession(id: id, role: role, scene: rawScene)
        objc_setAssociatedObject(rawScene, &sessionKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return (rawScene, session)
    }

    static func makeConnectionOptions(
        shortcutItem: UIApplicationShortcutItem? = nil,
        userActivities: Set<NSUserActivity> = [],
        urlContexts: Set<UIOpenURLContext> = []
    ) -> UIScene.ConnectionOptions {
        let raw = allocate(connectionOptionsClass)
        objc_setAssociatedObject(raw, &shortcutKey, shortcutItem, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        objc_setAssociatedObject(raw, &activitiesKey, userActivities as NSSet, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        objc_setAssociatedObject(raw, &urlContextsKey, urlContexts as NSSet, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return raw as! UIScene.ConnectionOptions
    }

    static func makeOpenURLContext(url: URL) -> UIOpenURLContext {
        let raw = allocate(urlContextClass)
        objc_setAssociatedObject(raw, &urlKey, url as NSURL, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return raw as! UIOpenURLContext
    }

    private static func allocate(_ cls: AnyClass) -> AnyObject {
        let instance = (cls as AnyObject).perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
        keepAlive.append(instance)
        return instance
    }

    private static func addPointerIdentity(to sub: AnyClass, base: AnyClass) {
        replace(on: sub, base: base, "hash", { obj in
            UInt(bitPattern: ObjectIdentifier(obj))
        } as @convention(block) (AnyObject) -> UInt)
        replace(on: sub, base: base, "isEqual:", { lhs, rhs in
            guard let rhs else { return false }
            return lhs === rhs
        } as @convention(block) (AnyObject, AnyObject?) -> Bool)
    }

    private static func replace(on sub: AnyClass, base: AnyClass, _ name: String, _ block: Any) {
        let selector = NSSelectorFromString(name)
        let types = method_getTypeEncoding(class_getInstanceMethod(base, selector)!)
        class_addMethod(sub, selector, imp_implementationWithBlock(block), types)
    }
}
