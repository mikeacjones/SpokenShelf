import Foundation
import ShelfCore
import ShelfPhoneCore

/// Where one account keeps what is its own, and how it reaches its server:
/// its secrets, its files, its saved choices, its network client. The app
/// model is built from one of these and asks nothing else where things
/// live, so an account is real, the built-in demo, or (in tests)
/// temporary by which of these it is given, and two accounts never share
/// a file or a secret.
struct AccountEnvironment: Sendable {
    enum Kind: Sendable, Equatable {
        case live
        /// The built-in demo library, answered in process.
        case demo
    }

    /// The id of the account an install starts with. An account like any
    /// other: it only needs a name before there is a list to give it one.
    static let primaryID = "primary"

    let id: String
    let kind: Kind
    /// The account's secrets: tokens, address, user name, custom headers.
    let keychain: Keychain
    /// What the app remembers for this account: the library on screen,
    /// the last book, each book's speed.
    nonisolated(unsafe) let defaults: UserDefaults
    /// The listener's settings. One set for every real account on the
    /// device; the demo has its own, reset each launch.
    nonisolated(unsafe) let settingsDefaults: UserDefaults
    let databaseURL: URL
    let progressDirectory: URL
    let downloadsDirectory: URL
    /// The background download session; one per account, so a transfer
    /// that finishes while the app is closed returns to its owner.
    let downloadSessionIdentifier: String
    let clientFactory: @Sendable (ServerConfig, String?) -> APIClient
    /// Where a media URL can be read locally without the network (the
    /// demo's bundled recordings).
    let localMedia: (@Sendable (URL) -> URL?)?
    /// The session covers load with, when not the shared one.
    let coverSession: URLSession?

    var isDemo: Bool { kind == .demo }

    /// A real account: a folder, a Keychain service and a defaults suite
    /// named for it.
    static func live(id: String = primaryID) -> AccountEnvironment {
        let root = accountsDirectory.appendingPathComponent(id, isDirectory: true)
        return AccountEnvironment(
            id: id, kind: .live, keychain: Keychain(service: "tv.cruzjones.spokenshelf.account.\(id)"),
            defaults: UserDefaults(suiteName: defaultsSuite(for: id)) ?? .standard, settingsDefaults: .standard,
            databaseURL: root.appendingPathComponent("library.sqlite"),
            progressDirectory: root.appendingPathComponent("PlaybackProgress", isDirectory: true),
            // Under Documents, where the Files app shows them (On My
            // iPhone > SpokenShelf > Downloads), one folder per account.
            downloadsDirectory: DownloadStore.defaultDirectory().appendingPathComponent(id, isDirectory: true),
            downloadSessionIdentifier: DownloadManager.sessionIdentifier + "." + id,
            clientFactory: APIClient.default, localMedia: nil, coverSession: nil
        )
    }

    /// The demo library: its own Keychain service, defaults and folders,
    /// and a client the in-process server answers.
    static var demo: AccountEnvironment {
        AccountEnvironment(
            id: "demo", kind: .demo, keychain: Keychain(service: "tv.cruzjones.spokenshelf.demo"),
            defaults: DemoMode.defaults, settingsDefaults: DemoMode.defaults,
            databaseURL: LibraryDatabase.defaultURL(demo: true), progressDirectory: DemoMode.progressDirectory,
            downloadsDirectory: DemoMode.downloadsDirectory, downloadSessionIdentifier: DownloadManager.sessionIdentifier + ".demo",
            clientFactory: DemoMode.clientFactory, localMedia: { @Sendable url in DemoServer.localFileURL(for: url) },
            coverSession: DemoMode.urlSession
        )
    }

    // MARK: The account's own pieces

    /// The account's sign-in: its secrets and the way to its server. The
    /// one place that pairs a Keychain with its address store and client.
    ///
    /// One store per account, however many parts of the app sign in as
    /// it: the model for the account on screen, the library across all
    /// accounts, the sender of an inactive account's listening. A store
    /// renews tokens through one task, and knows when it has signed out;
    /// two stores over one Keychain know neither of each other, and one
    /// could undo the other's sign-out or end its fresh sign-in.
    ///
    /// The demo gets a new store each time: nothing else signs in as it,
    /// and it starts afresh at every launch.
    @MainActor
    func auth() -> AuthStore {
        if !isDemo, let shared = Self.auths[id] { return shared }
        let auth = AuthStore(keychain: keychain, serverStore: ServerConfigStore(keychain: keychain), clientFactory: clientFactory)
        // A session the server ends does not lock the listener out of
        // what is already on the phone.
        auth.keepsAccountWhenSessionEnds = !isDemo
        if !isDemo { Self.auths[id] = auth }
        return auth
    }

    @MainActor private static var auths: [String: AuthStore] = [:]

    /// The account's library as last synced, over an open store.
    @MainActor
    func makeCache(database: LibraryDatabase, progress: PlaybackProgressStore? = nil) -> LibraryCache {
        LibraryCache(database: database, localProgress: progress ?? PlaybackProgressStore(directory: progressDirectory), defaults: defaults)
    }

    /// The account's store, if it has one yet. Nothing is created for an
    /// account that has never synced.
    func openExistingDatabase() -> LibraryDatabase? {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return nil }
        return try? LibraryDatabase(url: databaseURL)
    }

    /// The server address saved for the account, without signing in.
    @MainActor var serverBase: URL? { ServerConfigStore(keychain: keychain).config.baseURL }

    /// True when the account holds a sign-in.
    var hasSignIn: Bool { AuthStore.bearerToken(in: keychain) != nil }

    private static var accountsDirectory: URL {
        let fm = FileManager.default
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        return support.appendingPathComponent("Accounts", isDirectory: true)
    }

    private static func defaultsSuite(for id: String) -> String { "tv.cruzjones.spokenshelf.account.\(id)" }

    /// Removes everything the account has on this device: its secrets,
    /// its library, its downloads and its saved choices. For an account
    /// being removed for good.
    @MainActor
    func eraseEverything() {
        // Its store goes with it: an account added later is another one.
        Self.auths[id] = nil
        let fm = FileManager.default
        for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                    Keychain.Key.username, Keychain.Key.password, Keychain.Key.localURL, Keychain.Key.customHeaders] {
            keychain.delete(key)
        }
        for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: databaseURL.path + suffix) }
        try? fm.removeItem(at: progressDirectory)
        try? fm.removeItem(at: downloadsDirectory)
        // The demo resets itself each launch (DemoMode.resetLocalState).
        guard !isDemo else { return }
        defaults.removePersistentDomain(forName: Self.defaultsSuite(for: id))
        try? fm.removeItem(at: Self.accountsDirectory.appendingPathComponent(id, isDirectory: true))
    }
}
