import CarPlay
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// What CarPlay shows and does, through the scene delegate's own connect,
/// on the demo library with one book downloaded.
@MainActor
final class CarPlaySceneTests: XCTestCase {
    private let reach = DemoReach()
    private var model: AppModel!
    private var downloaded: ShelfCore.LibraryItem!
    private var delegate: CarPlaySceneDelegate!

    override func setUp() async throws {
        let demo = AccountEnvironment.demo
        model = AppModel(environment: AccountEnvironment(
            id: demo.id, kind: demo.kind, keychain: demo.keychain, defaults: demo.defaults, settingsDefaults: demo.settingsDefaults,
            databaseURL: demo.databaseURL, progressDirectory: demo.progressDirectory, downloadsDirectory: demo.downloadsDirectory,
            downloadSessionIdentifier: demo.downloadSessionIdentifier, clientFactory: reach.clientFactory, localMedia: demo.localMedia,
            coverSession: demo.coverSession))
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        downloaded = try XCTUnwrap(model.cache.books.first { model.cache.progress(for: $0.id) == nil })
        model.download(downloaded)
        await eventually("the book downloads") { model.downloads.isComplete(downloaded.id) }
        delegate = CarPlaySceneDelegate()
        delegate.templateApplicationScene(CarPlayStandIn.scene, didConnect: CarPlayStandIn.controller)
    }

    override func tearDown() async throws {
        delegate?.templateApplicationScene(CarPlayStandIn.scene, didDisconnectInterfaceController: CarPlayStandIn.controller)
        CarPlayStandIn.stack = []
        model.removeDownload(downloaded)
        model.player.teardown()
        model = nil
        DemoServer.reset()
    }

    /// The scene refreshes half a second after a change.
    private func eventually(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what)
    }

    private func goOffline() async {
        reach.isOffline = true
        await model.syncNow()
        XCTAssertTrue(model.cache.isOffline)
    }

    private var tabs: [CPListTemplate] {
        (CarPlayStandIn.stack.first as? CPTabBarTemplate)?.templates.compactMap { $0 as? CPListTemplate } ?? []
    }

    private func rows(_ template: CPTemplate?) -> [CPListItem] {
        (template as? CPListTemplate)?.sections.flatMap(\.items).compactMap { $0 as? CPListItem } ?? []
    }

    private func tap(_ row: CPListItem?) {
        guard let row else { return XCTFail("no row to tap") }
        row.handler?(row) {}
    }

    /// Opens Library > `drillDown` > its first entry, and returns that
    /// entry's books.
    private func openFirst(_ drillDown: String) -> [CPListItem] {
        tap(rows(tabs.last).first { $0.text == drillDown })
        tap(rows(CarPlayStandIn.stack.last).first)
        return rows(CarPlayStandIn.stack.last)
    }

    func test_offlineTheTabsShowTheCachedLibraryAndOnlyDownloadsPlay() async {
        await goOffline()
        await eventually("the lists follow") { rows(tabs.first).first?.isEnabled == false }
        XCTAssertEqual(tabs.map(\.title), ["Continue", "Downloaded", "Library"])

        let inProgress = model.homeSections().continueListening.map(\.title)
        let continuing = rows(tabs[0])
        XCTAssertFalse(continuing.isEmpty, "the demo has books in progress")
        XCTAssertEqual(continuing.compactMap(\.text), Array(inProgress.prefix(continuing.count)))
        XCTAssertTrue(continuing.allSatisfy { !$0.isEnabled && $0.detailText == "Not downloaded" })

        let downloads = rows(tabs[1])
        XCTAssertEqual(downloads.compactMap(\.text), [downloaded.title])
        XCTAssertEqual(downloads.map(\.isEnabled), [true])

        XCTAssertEqual(rows(tabs[2]).compactMap(\.text), ["Series", "Authors", "Lists"])
    }

    /// Skip forward and back are drawn by CarPlay from the remote
    /// commands (`RemoteControlTests`); the template adds the rest.
    func test_nowPlayingHasSpeedBookmarkAndChapters() {
        let template = CPNowPlayingTemplate.shared
        XCTAssertTrue(template.nowPlayingButtons.contains { $0 is CPNowPlayingPlaybackRateButton })
        XCTAssertTrue(template.nowPlayingButtons.contains { $0 is CPNowPlayingImageButton }, "bookmark")
        XCTAssertTrue(template.isUpNextButtonEnabled)
        XCTAssertEqual(template.upNextTitle, "Chapters")
    }

    func test_signingOutEmptiesTheTabsAndPlaysNothing() async throws {
        let books = openFirst("Authors")
        XCTAssertFalse(books.isEmpty)
        model.signOut()
        await eventually("pushed lists are gone") { CarPlayStandIn.stack.count == 1 }
        XCTAssertEqual(tabs.map { rows($0).count }, [0, 0, 3], "Continue and Downloaded are empty")
        tap(books.first)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(model.player.loadedItem)
    }

    /// As `SpokenShelfApp.rebuild` changes account: the old model is told,
    /// then a new one is made.
    func test_anAccountSwitchStartsOverFromTheNewAccount() async throws {
        let id = "carplay-\(UUID().uuidString.prefix(8))"
        let other = AccountEnvironment.live(id: id), demo = AccountEnvironment.demo
        let environment = AccountEnvironment(
            id: id, kind: .live, keychain: other.keychain, defaults: other.defaults, settingsDefaults: other.defaults,
            databaseURL: other.databaseURL, progressDirectory: other.progressDirectory, downloadsDirectory: other.downloadsDirectory,
            downloadSessionIdentifier: other.downloadSessionIdentifier, clientFactory: demo.clientFactory, localMedia: demo.localMedia,
            coverSession: demo.coverSession)
        defer { environment.eraseEverything() }
        XCTAssertFalse(openFirst("Series").isEmpty)

        model.prepareToBeReplaced()
        let next = AppModel(environment: environment)
        defer { next.player.teardown() }
        next.launch()
        await next.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await next.syncNow()
        await eventually("pushed lists are gone") { CarPlayStandIn.stack.count == 1 }
        await eventually("nothing is downloaded in the new account") { rows(tabs.dropFirst().first).isEmpty }
    }

    func test_aListOpenedOnlineTurnsDisabledOfflineAndOpensNoNowPlaying() async throws {
        let row = try XCTUnwrap(openFirst("Series").first { $0.text != downloaded.title })
        XCTAssertTrue(row.isEnabled)
        await goOffline()
        await eventually("the open list follows") { !row.isEnabled }
        XCTAssertEqual(row.detailText, "Not downloaded")

        let depth = CarPlayStandIn.stack.count
        tap(row)
        tap(rows(tabs.first).first)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(CarPlayStandIn.stack.count, depth, "no Now Playing")
    }

    func test_limitedControlsLeaveNowPlayingWithPlayAndPauseOnly() async {
        let template = CPNowPlayingTemplate.shared
        defer { model.settings.limitLockScreenControls = false }
        model.settings.limitLockScreenControls = true
        await eventually("Lock Screen Controls off") { template.nowPlayingButtons.isEmpty && !template.isUpNextButtonEnabled }
        model.settings.limitLockScreenControls = false
        await eventually("back on") { template.nowPlayingButtons.count == 2 && template.isUpNextButtonEnabled }
        model.isPlayerLocked = true
        await eventually("Player Lock") { template.nowPlayingButtons.isEmpty && !template.isUpNextButtonEnabled }
    }

    func test_anEmptyLibrarySaysSoInSeriesAndAuthors() {
        model.cache.eraseAll()
        var shown: [[String]] = []
        for drillDown in ["Series", "Authors"] {
            tap(rows(tabs.last).first { $0.text == drillDown })
            shown.append((CarPlayStandIn.stack.last as? CPListTemplate)?.emptyViewTitleVariants ?? [])
        }
        XCTAssertEqual(shown, [["No series"], ["No authors"]])
    }
}

/// A CPInterfaceController for tests. CarPlay makes the real one only for
/// a connected head unit and offers no initializer, so this is a subclass
/// made at run time whose template stack is kept here; the instance is
/// allocated and never initialized or released. The scene is the same:
/// the delegate never looks at it.
enum CarPlayStandIn {
    nonisolated(unsafe) static var stack: [CPTemplate] = []

    nonisolated(unsafe) static let controller: CPInterfaceController = {
        let base: AnyClass = CPInterfaceController.self
        let standIn: AnyClass = objc_allocateClassPair(base, "CarPlayStandInController", 0)!
        func replace(_ name: String, _ block: Any) {
            let selector = NSSelectorFromString(name)
            let types = method_getTypeEncoding(class_getInstanceMethod(base, selector)!)
            class_addMethod(standIn, selector, imp_implementationWithBlock(block), types)
        }
        typealias Done = @convention(block) (Bool, NSError?) -> Void
        typealias Put = @convention(block) (AnyObject, CPTemplate, Bool, Done?) -> Void
        typealias Pop = @convention(block) (AnyObject, Bool, Done?) -> Void
        replace("setRootTemplate:animated:completion:", { _, root, _, done in Self.stack = [root]; done?(true, nil) } as Put)
        replace("pushTemplate:animated:completion:", { _, top, _, done in Self.stack.append(top); done?(true, nil) } as Put)
        replace("popTemplateAnimated:completion:", { _, _, done in
            if Self.stack.count > 1 { Self.stack.removeLast() }
            done?(true, nil)
        } as Pop)
        replace("popToRootTemplateAnimated:completion:", { _, _, done in Self.stack = Array(Self.stack.prefix(1)); done?(true, nil) } as Pop)
        replace("rootTemplate", { _ in Self.stack.first } as @convention(block) (AnyObject) -> CPTemplate?)
        replace("topTemplate", { _ in Self.stack.last } as @convention(block) (AnyObject) -> CPTemplate?)
        replace("templates", { _ in Self.stack } as @convention(block) (AnyObject) -> [CPTemplate])
        objc_registerClassPair(standIn)
        return Self.allocated(standIn) as! CPInterfaceController
    }()

    nonisolated(unsafe) static let scene = Self.allocated(CPTemplateApplicationScene.self) as! CPTemplateApplicationScene

    private static func allocated(_ type: AnyClass) -> AnyObject {
        (type as AnyObject).perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
    }
}
