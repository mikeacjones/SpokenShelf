import Foundation
import ShelfCore
import ShelfPhoneCore

/// How the app runs against the built-in demo library. Entered only by the
/// `-demo` launch argument or the "Try the demo library" link on the
/// sign-in screen; nothing else in a release build reaches it.
///
/// Demo mode keeps everything apart from a real account: its own Keychain
/// service, defaults suite, database, progress and downloads folders. It
/// starts from the fixtures on every launch, so screenshots and tests are
/// repeatable.
extension DemoMode {
    private static let activeKey = "demo.active"

    /// Demo mode is on for this launch.
    static var isActive: Bool {
        isRequested || UserDefaults.standard.bool(forKey: activeKey)
    }

    #if DEBUG
    /// `-demo-offline`: every request fails as if there were no network
    /// (covers excepted, as if cached), for testing the offline state.
    static var simulatesOffline: Bool { ProcessInfo.processInfo.arguments.contains("-demo-offline") }

    /// `-demo-keep`: keep the demo's local state from the previous launch
    /// instead of starting from the fixtures.
    static var keepsState: Bool { ProcessInfo.processInfo.arguments.contains("-demo-keep") }
    #endif

    /// Entered from the sign-in screen; persists until sign-out.
    static func setActive(_ active: Bool) {
        UserDefaults.standard.set(active, forKey: activeKey)
    }

    nonisolated(unsafe) static let defaults: UserDefaults = UserDefaults(suiteName: "tv.cruzjones.spokenshelf.demo") ?? .standard

    static var rootDirectory: URL {
        let fm = FileManager.default
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        return support.appendingPathComponent("Demo", isDirectory: true)
    }

    static var progressDirectory: URL { rootDirectory.appendingPathComponent("PlaybackProgress", isDirectory: true) }
    static var downloadsDirectory: URL { rootDirectory.appendingPathComponent("Downloads", isDirectory: true) }

    /// A URLSession whose requests the demo server answers in process.
    static let urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        DemoServer.register(in: config)
        return URLSession(configuration: config)
    }()

    static let clientFactory: @Sendable (ServerConfig, String?) -> APIClient = { config, token in
        APIClient(
            baseURL: config.baseURL ?? DemoMode.baseURL,
            token: token,
            session: DemoMode.urlSession,
            decoder: JSONDecoder(),
            encoder: JSONEncoder()
        )
    }

    /// Clears the demo's local state so each launch starts from the
    /// fixtures.
    @MainActor
    static func resetLocalState(keychain: Keychain) {
        try? FileManager.default.removeItem(at: rootDirectory)
        try? FileManager.default.removeItem(at: LibraryDatabase.defaultURL(demo: true))
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: LibraryDatabase.defaultURL(demo: true).path + suffix)
        }
        defaults.dictionaryRepresentation().keys.forEach { defaults.removeObject(forKey: $0) }
        for key in [Keychain.Key.token, Keychain.Key.accessToken, Keychain.Key.refreshToken, Keychain.Key.serverURL,
                    Keychain.Key.username, Keychain.Key.password, Keychain.Key.localURL, Keychain.Key.customHeaders] {
            keychain.delete(key)
        }
        DemoServer.reset()
    }
}
