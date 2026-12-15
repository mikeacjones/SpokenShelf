import Foundation
import ShelfCore
import ShelfPhoneCore

/// Sends the listening of accounts that are not on screen.
///
/// A book of another account plays by switching to that account, and
/// what is listened to is saved in that account's own stores. If the
/// server was out of reach then, and the listener has since gone back to
/// another account, that listening would wait until they next switched.
/// This sends it from wherever the app is, with the account's own
/// sign-in, and touches nothing of the account on screen.
///
/// Only listening: time listened and each book's position, which the
/// server takes any number of times with the same result. An account's
/// other waiting changes (bookmarks, lists) are sent in order by its own
/// outbox when it is next on screen; a second sender here could send one
/// twice if the listener switched to the account at the same moment.
@MainActor
enum InactiveAccountUpload {
    private static var isRunning = false
    private static var sending: [String: Task<Bool, Never>] = [:]
    /// Listening saved more recently than this is left for next time.
    /// Just after the listener leaves an account, its player may still
    /// be closing its session with the server, which carries the same
    /// listening; sent from here as well it would be counted twice.
    private static let settleTime: TimeInterval = 60

    /// The account on screen, whatever the saved list calls active (the
    /// demo is on screen without being it).
    private static var onScreen: String? { AppModel.current?.environment.id }

    /// Every saved account but the one on screen. Costs nothing for an
    /// account with nothing waiting: its stores are read, and its server
    /// is not asked.
    static func run(_ accounts: [Accounts.Saved]) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        for account in accounts where account.id != onScreen {
            await send(AccountEnvironment.live(id: account.id))
        }
    }

    /// One account. Returns true when its listening was sent for.
    /// - Parameter restored: the account's sign-in, if the caller has
    ///   already restored it, so the server is not asked twice.
    @discardableResult
    static func send(_ environment: AccountEnvironment, restored: AuthStore? = nil, device: AppDevice = .current) async -> Bool {
        let id = environment.id
        // One sender for an account at a time.
        guard id != onScreen, sending[id] == nil else { return false }
        let task = Task { await upload(environment, restored: restored, device: device) }
        sending[id] = task
        let sent = await task.value
        sending[id] = nil
        return sent
    }

    /// The account is coming on screen: whatever is being sent for it
    /// from here is called off, the request on its way included. That
    /// request carries a position read before the listener came back,
    /// and landing after the player's next one it would put the server
    /// back. Called as the account's model is made.
    static func stop(_ id: String) {
        sending[id]?.cancel()
    }

    private static func upload(_ environment: AccountEnvironment, restored: AuthStore?, device: AppDevice) async -> Bool {
        let id = environment.id
        guard environment.hasSignIn, let database = environment.openExistingDatabase() else { return false }
        let auth = restored ?? environment.auth()
        let progress = PlaybackProgressStore(directory: environment.progressDirectory)
        let journal = ProgressJournal(database: database)
        var upload = ListeningUpload(
            service: LibraryService(client: auth.client), progress: progress, journal: journal,
            history: PositionHistory(database: database), deviceID: DeviceID.current, deviceModel: device.name
        )
        // Stops the moment the account comes on screen, is signed out
        // or is removed: from then its stores are not this upload's.
        upload.mayContinue = {
            !Task.isCancelled && onScreen != id && environment.hasSignIn && FileManager.default.fileExists(atPath: environment.databaseURL.path)
        }
        guard upload.hasAnything else { return false }
        // Settled: nothing saved in the last minute. (Nor stamped later
        // than now, by a clock since set back: that would wait for the
        // clock to catch up, so it counts as old.)
        let now = PlaybackProgressStore.nowMillis()
        let stamps = journal.unsynced().map(\.wallTime) + progress.pendingRecords.map(\.updatedAt)
        guard !stamps.contains(where: { $0 <= now && $0 > now - Int64(settleTime * 1000) }) else { return false }
        if restored == nil { await auth.restore() }
        // Signed in, and by the server's word: an account opened
        // without its server (the stand-in user) cannot be sent to now,
        // and trying would only wait out another timeout.
        guard case .signedIn(let user) = auth.state, !user.isOfflinePlaceholder, !auth.sessionEnded, upload.mayContinue() else { return false }
        await upload.send()
        return true
    }
}
