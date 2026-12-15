import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class AccountEnvironmentTests: XCTestCase {
    private var made: [AccountEnvironment] = []

    override func tearDown() async throws {
        for environment in made { environment.eraseEverything() }
        made = []
    }

    private func account() -> AccountEnvironment {
        let environment = AccountEnvironment.live(id: "test-" + UUID().uuidString.lowercased())
        made.append(environment)
        return environment
    }

    /// Every part of the app that signs in as an account gets the same
    /// store, so there is one renewal, one state and one sign-out.
    func test_anAccountHasOneSignInStoreHoweverOftenItIsAskedFor() {
        let id = "test-" + UUID().uuidString.lowercased()
        let first = AccountEnvironment.live(id: id)
        made.append(first)
        let again = AccountEnvironment.live(id: id)
        XCTAssertTrue(first.auth() === again.auth(), "the same account, the same store")
        XCTAssertFalse(first.auth() === account().auth(), "another account, another store")

        // Removed, and an account of that id made again: a new store.
        let before = first.auth()
        first.eraseEverything()
        XCTAssertFalse(before === AccountEnvironment.live(id: id).auth())

        // The demo starts afresh each time and shares nothing.
        XCTAssertFalse(AccountEnvironment.demo.auth() === AccountEnvironment.demo.auth())
    }

    func test_theFirstAccountIsAnAccountLikeAnyOther() {
        let first = AccountEnvironment.live()
        XCTAssertEqual(first.id, AccountEnvironment.primaryID)
        XCTAssertEqual(first.keychain.service, "tv.cruzjones.spokenshelf.account.primary")
        XCTAssertTrue(first.databaseURL.path.hasSuffix("Accounts/primary/library.sqlite"))
        XCTAssertFalse(first.defaults === UserDefaults.standard, "what it remembers is its own, apart from the settings")
        XCTAssertTrue(first.settingsDefaults === UserDefaults.standard)
    }

    func test_anotherAccountSharesNothingWithThePrimaryOrWithAThird() {
        let primary = AccountEnvironment.live()
        let a = account(), b = account()
        for other in [a, b] {
            XCTAssertNotEqual(other.keychain.service, primary.keychain.service)
            XCTAssertNotEqual(other.databaseURL, primary.databaseURL)
            XCTAssertNotEqual(other.progressDirectory, primary.progressDirectory)
            XCTAssertNotEqual(other.downloadsDirectory, primary.downloadsDirectory)
            XCTAssertNotEqual(other.downloadSessionIdentifier, primary.downloadSessionIdentifier)
            XCTAssertFalse(other.defaults === primary.defaults)
            XCTAssertTrue(other.settingsDefaults === UserDefaults.standard, "settings are the listener's, not the account's")
        }
        XCTAssertNotEqual(a.keychain.service, b.keychain.service)
        XCTAssertNotEqual(a.databaseURL, b.databaseURL)
        XCTAssertNotEqual(a.downloadsDirectory, b.downloadsDirectory)
    }

    func test_twoAccountsKeepTheirSecretsAndLibrariesApart() throws {
        let a = account(), b = account()
        try a.keychain.set("token-a", for: Keychain.Key.accessToken)
        try b.keychain.set("token-b", for: Keychain.Key.accessToken)
        XCTAssertEqual(a.keychain.get(Keychain.Key.accessToken), "token-a")
        XCTAssertEqual(b.keychain.get(Keychain.Key.accessToken), "token-b")

        // The same book id on both, as two users of one server have.
        let modelA = AppModel(environment: a), modelB = AppModel(environment: b)
        Task { _ = await modelA.bookmarks.add(itemID: "same-book", time: 10, title: "from a") }
        let added = expectation(description: "bookmark stored")
        Task {
            _ = await modelA.bookmarks.add(itemID: "same-book", time: 20, title: "also a")
            added.fulfill()
        }
        wait(for: [added], timeout: 5)
        XCTAssertEqual(modelA.bookmarks.bookmarks(for: "same-book").count, 2)
        XCTAssertTrue(modelB.bookmarks.bookmarks(for: "same-book").isEmpty, "the other account sees none of it")
        modelA.defaults.set("lib-a", forKey: "library.selectedID")
        XCTAssertNil(modelB.defaults.string(forKey: "library.selectedID"))
        modelA.player.teardown()
        modelB.player.teardown()
    }

    func test_erasingAnAccountLeavesNothingOfItAndNothingElseIsTouched() throws {
        let doomed = account(), kept = account()
        for environment in [doomed, kept] {
            try environment.keychain.set("secret", for: Keychain.Key.password)
            try environment.keychain.set("https://example.com", for: Keychain.Key.serverURL)
            _ = try LibraryDatabase(url: environment.databaseURL)
            try FileManager.default.createDirectory(at: environment.downloadsDirectory, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: environment.downloadsDirectory.appendingPathComponent("book.m4b"))
            try FileManager.default.createDirectory(at: environment.progressDirectory, withIntermediateDirectories: true)
            environment.defaults.set("lib", forKey: "library.selectedID")
        }
        UserDefaults.standard.set(77, forKey: "account-test.untouched")
        defer { UserDefaults.standard.removeObject(forKey: "account-test.untouched") }

        doomed.eraseEverything()
        XCTAssertNil(doomed.keychain.get(Keychain.Key.password))
        XCTAssertNil(doomed.keychain.get(Keychain.Key.serverURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.databaseURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.downloadsDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.progressDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.databaseURL.deletingLastPathComponent().path), "its folder is gone")
        XCTAssertNil(AccountEnvironment.live(id: doomed.id).defaults.string(forKey: "library.selectedID"))

        XCTAssertEqual(kept.keychain.get(Keychain.Key.password), "secret")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.downloadsDirectory.appendingPathComponent("book.m4b").path))
        XCTAssertEqual(kept.defaults.string(forKey: "library.selectedID"), "lib")
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "account-test.untouched"), 77)
    }

    func test_theDemoIsAnAccountOfItsOwn() {
        let demo = AccountEnvironment.demo
        XCTAssertTrue(demo.isDemo)
        XCTAssertNotEqual(demo.keychain.service, Keychain().service)
        XCTAssertNotEqual(demo.databaseURL, LibraryDatabase.defaultURL())
        XCTAssertFalse(demo.settingsDefaults === UserDefaults.standard, "the demo never changes a real listener's settings")
        XCTAssertNotNil(demo.localMedia)
    }
}

@MainActor
final class AccountsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "accounts-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func test_aFreshInstallHasThePrimaryAccountAndItIsActive() {
        let accounts = Accounts(defaults: defaults)
        XCTAssertEqual(accounts.saved.map(\.id), [AccountEnvironment.primaryID])
        XCTAssertEqual(accounts.activeID, AccountEnvironment.primaryID)
        XCTAssertTrue(accounts.others.isEmpty)
    }

    func test_addedAccountsAndTheActiveOneSurviveARelaunch() {
        let accounts = Accounts(defaults: defaults)
        accounts.setLabel("root · books.example.com", for: AccountEnvironment.primaryID)
        let second = accounts.add()
        accounts.setLabel("reader · books.example.com", for: second.id)
        accounts.activate(second.id)

        let relaunched = Accounts(defaults: defaults)
        XCTAssertEqual(relaunched.saved.map(\.id), [AccountEnvironment.primaryID, second.id])
        XCTAssertEqual(relaunched.activeID, second.id)
        XCTAssertEqual(relaunched.saved.last?.label, "reader · books.example.com")
        XCTAssertEqual(relaunched.others.map(\.id), [AccountEnvironment.primaryID])
        XCTAssertNotEqual(relaunched.activeEnvironment.databaseURL, AccountEnvironment.live().databaseURL)
        relaunched.remove(second.id)
    }

    func test_removingAnAccountErasesItAndMovesToAnother() throws {
        let accounts = Accounts(defaults: defaults)
        let second = accounts.add()
        let environment = AccountEnvironment.live(id: second.id)
        try environment.keychain.set("secret", for: Keychain.Key.password)
        _ = try LibraryDatabase(url: environment.databaseURL)
        accounts.activate(second.id)

        accounts.remove(second.id)
        XCTAssertEqual(accounts.saved.map(\.id), [AccountEnvironment.primaryID])
        XCTAssertEqual(accounts.activeID, AccountEnvironment.primaryID, "the one on screen was removed: another takes its place")
        XCTAssertNil(environment.keychain.get(Keychain.Key.password))
        XCTAssertFalse(FileManager.default.fileExists(atPath: environment.databaseURL.path))
        accounts.activate("no-such-account")
        XCTAssertEqual(accounts.activeID, AccountEnvironment.primaryID, "an unknown account cannot be activated")
    }

    func test_anAccountsNameFollowsItsSignIn() async throws {
        let model = AppModel(isDemo: true)
        XCTAssertNil(model.accountLabel, "signed out: nothing to call it")
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        XCTAssertEqual(model.accountLabel, "demo · \(DemoMode.host)")
        model.prepareToBeReplaced()
        XCTAssertFalse(model.liveUpdates.isRunning)
    }
}

/// One view over the libraries of several accounts.
@MainActor
final class UnifiedLibraryTests: XCTestCase {
    private var environments: [AccountEnvironment] = []

    override func tearDown() async throws {
        for environment in environments { environment.eraseEverything() }
        environments = []
    }

    private func book(_ id: String, _ title: String, author: String = "An Author", coverPath: String? = "/metadata/cover.jpg") throws -> ShelfCore.LibraryItem {
        var media: [String: Any] = ["id": "m-\(id)", "metadata": ["title": title, "authorName": author], "duration": 1000]
        if let coverPath { media["coverPath"] = coverPath }
        let object: [String: Any] = ["id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": media]
        return try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// An account with a synced library of these books.
    private func account(_ label: String, books: [ShelfCore.LibraryItem], progress: [MediaProgress] = []) throws -> Accounts.Saved {
        let environment = AccountEnvironment.live(id: "test-" + UUID().uuidString.lowercased())
        environments.append(environment)
        let database = try LibraryDatabase(url: environment.databaseURL)
        try database.replaceLibraries([Library(id: "lib", name: "Books", mediaType: "book", displayOrder: 1)])
        try database.upsertBooks(books)
        try database.upsertProgress(progress, replacingAll: true)
        try environment.keychain.set("https://\(label).example.com", for: Keychain.Key.serverURL)
        return Accounts.Saved(id: environment.id, label: label)
    }

    private func progress(_ id: String, at time: Double, updated: Int64, finished: Bool = false) -> MediaProgress {
        MediaProgress(id: "p-\(id)", libraryItemId: id, episodeId: nil, duration: 1000, progress: time / 1000, currentTime: time,
                      isFinished: finished, lastUpdate: updated)
    }

    func test_booksOfEveryAccountAreListedUnderTheirOwnAccount() throws {
        let home = try account("home", books: [book("a", "Pride and Prejudice"), book("shared", "Sherlock Holmes")])
        let friend = try account("friend", books: [book("b", "Emma"), book("shared", "Sherlock Holmes")])
        let library = UnifiedLibrary()
        library.load([home, friend])

        XCTAssertEqual(library.sources.map(\.label), ["home", "friend"])
        XCTAssertEqual(Set(library.sources[0].books.map(\.title)), ["Pride and Prejudice", "Sherlock Holmes"])
        XCTAssertEqual(Set(library.sources[1].books.map(\.title)), ["Emma", "Sherlock Holmes"])
        XCTAssertEqual(library.all.count, 4, "the same book id in two accounts is two entries")
        XCTAssertEqual(Set(library.all.map(\.id)).count, 4, "each with an identity of its own")
        let bCover = try XCTUnwrap(library.all.first { $0.book.id == "b" }?.coverURL)
        XCTAssertEqual(bCover.host, "friend.example.com", "a cover comes from the book's own server")
        XCTAssertEqual(bCover.path, "/api/items/b/cover")
    }

    func test_inProgressIsMergedAcrossAccountsByWhenItWasHeard() throws {
        let home = try account("home", books: [book("a", "Old Listening"), book("done", "Finished Book"), book("shared", "Shared")],
                               progress: [progress("a", at: 100, updated: 1_000), progress("done", at: 1000, updated: 9_000, finished: true),
                                          progress("shared", at: 10, updated: 2_000)])
        let friend = try account("friend", books: [book("b", "Newest Listening"), book("shared", "Shared")],
                                 progress: [progress("b", at: 300, updated: 5_000), progress("shared", at: 700, updated: 3_000)])
        let library = UnifiedLibrary()
        library.load([home, friend])
        XCTAssertEqual(library.inProgress.map { "\($0.accountLabel): \($0.book.title)" },
                       ["friend: Newest Listening", "friend: Shared", "home: Shared", "home: Old Listening"],
                       "newest first; the same book keeps each account's own progress; finished books are left out")
    }

    func test_searchLooksInEveryAccount() throws {
        let home = try account("home", books: [book("a", "Pride and Prejudice", author: "Jane Austen")])
        let friend = try account("friend", books: [book("b", "Emma", author: "Jane Austen"), book("c", "Dracula", author: "Bram Stoker")])
        let library = UnifiedLibrary()
        library.load([home, friend])
        XCTAssertEqual(Set(library.search("austen").map(\.book.title)), ["Pride and Prejudice", "Emma"])
        XCTAssertEqual(library.search("drac").map(\.accountLabel), ["friend"])
        XCTAssertTrue(library.search("nothing like this").isEmpty)
    }

    func test_anAccountWithNothingSyncedIsStillListed() throws {
        let home = try account("home", books: [book("a", "Pride and Prejudice")])
        let empty = Accounts.Saved(id: "test-" + UUID().uuidString.lowercased(), label: "")
        environments.append(.live(id: empty.id))
        let library = UnifiedLibrary()
        library.load([home, empty])
        XCTAssertEqual(library.sources.count, 2, "explained on screen, not hidden")
        XCTAssertTrue(library.sources[1].books.isEmpty)
        XCTAssertFalse(library.sources[1].isSignedIn)
    }

    // MARK: Empty and duplicate accounts

    func test_backingOutOfAddingAnAccountLeavesNoRowBehind() {
        let defaults = UserDefaults(suiteName: "accounts-tests-\(UUID().uuidString)")!
        let accounts = Accounts(defaults: defaults)
        accounts.setLabel("root · a", identity: "http://a\nroot", for: AccountEnvironment.primaryID)
        let added = accounts.add()
        accounts.activate(added.id)
        XCTAssertEqual(accounts.saved.count, 2)
        // Back to the first without signing in.
        accounts.activate(AccountEnvironment.primaryID)
        XCTAssertEqual(accounts.saved.map(\.id), [AccountEnvironment.primaryID], "the unused account is gone")
        // An unused one that is still listed is used again, not joined by another.
        let first = accounts.add()
        XCTAssertEqual(accounts.add().id, first.id)
        XCTAssertEqual(accounts.saved.count, 2)
    }

    func test_twoSavedAccountsWithTheSameServerAndUserAreRecognised() {
        let defaults = UserDefaults(suiteName: "accounts-tests-\(UUID().uuidString)")!
        let accounts = Accounts(defaults: defaults)
        accounts.setLabel("root · a", identity: "http://a\nroot", for: AccountEnvironment.primaryID)
        let added = accounts.add()
        XCTAssertEqual(accounts.twin(of: added.id, identity: "http://a\nroot")?.id, AccountEnvironment.primaryID)
        XCTAssertNil(accounts.twin(of: added.id, identity: "http://a\nreader"), "another user of the same server is another account")
        XCTAssertNil(accounts.twin(of: AccountEnvironment.primaryID, identity: "http://a\nroot"), "an account is not its own twin")
        // And the identity survives a relaunch.
        XCTAssertEqual(Accounts(defaults: defaults).saved.first?.identity, "http://a\nroot")
    }
}
