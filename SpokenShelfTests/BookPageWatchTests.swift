import SwiftUI
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The real book page in a window, with a watch at the other end of an
/// in-memory link that counts how often the phone asks it for a report.
/// A signed-in account over the in-process demo server, so the page shows
/// the Apple Watch button without `-pretendWatch`.
@MainActor
final class BookPageWatchTests: XCTestCase {
    private struct Host: View {
        @Bindable var model: AppModel

        var body: some View {
            NavigationStack(path: $model.homePath) {
                Text("root").navigationDestination(for: String.self) { BookDetailView(itemID: $0) }
            }
            // As the app's shell presents them, over every page.
            // A window of its own is outside the app's scene, whose
            // phase SwiftUI would otherwise pass down.
            .environment(\.scenePhase, .active)
            .fullScreenCover(isPresented: $model.isPlayerPresented) { Text("player") }
            .sheet(item: $model.addingToList) { _ in Text("sheet") }
            .environment(model)
            .environment(model.auth)
            .environment(model.settings)
            .environment(model.cache)
            .environment(model.player)
            .environment(model.downloads)
            .environment(model.history)
            .environment(model.queue)
            .environment(model.bookmarks)
            .environment(model.bookLists)
            .environment(model.sleepTimer)
        }
    }

    private var model: AppModel!
    private var bridge: WatchBridge!
    private var watch: WatchSideLink!
    private var window: UIWindow!
    private var asked = 0
    /// What the watch answers with.
    private var report = WatchStorageReport(books: [], policy: WatchStoragePolicy())

    override func setUp() async throws {
        let id = "book-page-watch-\(UUID().uuidString.prefix(8))"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let demo = AccountEnvironment.demo
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let environment = AccountEnvironment(id: id, kind: .live, keychain: Keychain(service: "tv.cruzjones.spokenshelf.tests.\(id)"),
                                             defaults: defaults, settingsDefaults: defaults,
                                             databaseURL: root.appendingPathComponent("library.sqlite"),
                                             progressDirectory: root.appendingPathComponent("progress", isDirectory: true),
                                             downloadsDirectory: root.appendingPathComponent("downloads", isDirectory: true),
                                             downloadSessionIdentifier: "tests.\(id)", clientFactory: demo.clientFactory,
                                             localMedia: demo.localMedia, coverSession: demo.coverSession)
        model = AppModel(environment: environment)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        model.settings.autoDownload = false
        let (phoneWire, watchWire) = InMemoryWatchLinkTransport.pair()
        bridge = WatchBridge(model: model, link: PhoneSideLink(transport: phoneWire))
        watch = WatchSideLink(transport: watchWire)
        watch.onStorageRequest = { [unowned self] in
            asked += 1
            watch.send(storage: report)
        }
        bridge.start()
        watch.start()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(model: model))
        window.makeKeyAndVisible()
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        model?.player.teardown()
        model = nil
    }

    /// How often the phone asks in `seconds`, after a second for a change
    /// to take effect.
    private func asks(in seconds: Double) async throws -> Int {
        try await Task.sleep(for: .seconds(1))
        let before = asked
        try await Task.sleep(for: .seconds(seconds))
        return asked - before
    }

    func test_aPageAsksTheWatchOnlyWhileNothingCoversIt() async throws {
        let books = model.cache.books
        try XCTSkipIf(books.count < 2, "the demo library has too few books")
        // Downloading on the watch, as a 1.1.2 watch says it: with no
        // figure, so the page keeps asking while it is in front.
        report = WatchStorageReport(books: [.init(id: books[0].id, title: "T", bytes: 100, isComplete: false)], policy: WatchStoragePolicy())
        watch.send(storage: report)
        try await Task.sleep(for: .seconds(1))
        model.homePath.append(books[0].id)
        let inFront = try await asks(in: 5)
        XCTAssertGreaterThan(inFront, 0, "in front, it asks")

        model.homePath.append(books[1].id)
        let underAPage = try await asks(in: 5)
        XCTAssertEqual(underAPage, 0, "not under another page")
        model.homePath.removeLast()

        model.addingToList = books[0]
        let underASheet = try await asks(in: 5)
        XCTAssertEqual(underASheet, 0, "not under a sheet")
        model.addingToList = nil

        model.isPlayerPresented = true
        let underThePlayer = try await asks(in: 5)
        XCTAssertEqual(underThePlayer, 0, "not under the player")
    }
}
