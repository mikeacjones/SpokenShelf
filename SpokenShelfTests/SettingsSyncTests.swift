import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Two devices on one iCloud account: two defaults suites, two cloud
/// stores made from one in-memory account.
@MainActor
final class SettingsSyncTests: XCTestCase {
    private var account: InMemoryCloudStore.Account!
    private var suites: [String] = []
    private var clock = Date(timeIntervalSince1970: 3_000_000)

    override func setUp() async throws {
        account = InMemoryCloudStore.Account()
    }

    override func tearDown() async throws {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites = []
    }

    private func device(keys: [String] = SettingsStore.syncedKeys + [SpeedStore.speedKey, SpeedStore.boostKey],
                        prefixes: [String] = ["library.options."]) -> (UserDefaults, SettingsSync) {
        let suite = "settings-sync-test-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let sync = SettingsSync(defaults: defaults, cloud: account.device(), keys: keys, prefixes: prefixes, perEntry: [SpeedStore.speedKey], perEntryLists: [SpeedStore.boostKey], now: { [unowned self] in
            self.clock = self.clock.addingTimeInterval(1)
            return self.clock
        })
        return (defaults, sync)
    }

    /// UserDefaults posts its change notification on the main queue.
    private func settle() async {
        for _ in 0..<3 { await Task.yield(); try? await Task.sleep(for: .milliseconds(15)) }
    }

    func test_aChangeOnOneDeviceReachesTheOther() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        var pulledOnPad: [String] = []
        padSync.onPulled = { pulledOnPad += $0 }
        phoneSync.start()
        padSync.start()

        phone.set(45, forKey: SettingsStore.Key.skipForward)
        await settle()
        XCTAssertEqual(pad.integer(forKey: SettingsStore.Key.skipForward), 45)
        XCTAssertEqual(pulledOnPad, [SettingsStore.Key.skipForward], "the app is told which settings to re-read")

        pad.set("gruvbox-dark", forKey: SettingsStore.Key.darkTheme)
        await settle()
        XCTAssertEqual(phone.string(forKey: SettingsStore.Key.darkTheme), "gruvbox-dark", "and the other way")
    }

    func test_aNewDevicePicksUpWhatIsInTheCloud() async {
        let (phone, phoneSync) = device()
        phone.set(10, forKey: SettingsStore.Key.skipBack)
        phone.set(["book": 1.5], forKey: SpeedStore.speedKey)
        phoneSync.start()

        let (pad, padSync) = device()
        pad.set(60, forKey: SettingsStore.Key.skipBack)   // its own untouched default, as far as the cloud knows
        padSync.start()
        XCTAssertEqual(pad.integer(forKey: SettingsStore.Key.skipBack), 10, "what is already in the cloud wins on a device that has never synced")
        XCTAssertEqual(pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], ["book": 1.5], "each book's speed comes too")
        await settle()
        XCTAssertEqual(phone.integer(forKey: SettingsStore.Key.skipBack), 10, "and the first device is not changed by the newcomer")
    }

    func test_theFirstDeviceUploadsItsSettings() {
        let (phone, phoneSync) = device()
        phone.set(false, forKey: SettingsStore.Key.smartRewind)
        phoneSync.start()
        let (pad, padSync) = device()
        padSync.start()
        XCTAssertEqual(pad.object(forKey: SettingsStore.Key.smartRewind) as? Bool, false)
    }

    func test_settingsThatBelongToADeviceNeverLeaveIt() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        phone.set(true, forKey: SettingsStore.Key.downloadCellular)
        phone.set("secret", forKey: "server.password")
        phone.set("abc", forKey: "player.lastItemID")
        phone.set(Data([1]), forKey: "library.options.lib-1")
        await settle()
        XCTAssertNil(pad.object(forKey: SettingsStore.Key.downloadCellular), "download over cellular is this device's business")
        XCTAssertNil(pad.object(forKey: "server.password"))
        XCTAssertNil(pad.object(forKey: "player.lastItemID"))
        XCTAssertEqual(pad.data(forKey: "library.options.lib-1"), Data([1]), "a library's sort and filter do travel")
    }

    func test_theLaterOfTwoOfflineChangesWins() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        account.isReachable = false
        phone.set(5, forKey: SettingsStore.Key.skipBack)
        await settle()
        pad.set(90, forKey: SettingsStore.Key.skipBack)     // changed later
        await settle()
        account.deliver()
        await settle()
        XCTAssertEqual(phone.integer(forKey: SettingsStore.Key.skipBack), 90)
        XCTAssertEqual(pad.integer(forKey: SettingsStore.Key.skipBack), 90)
    }

    func test_turnedOffNothingMovesEitherWayAndBothCopiesStay() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        phone.set(20, forKey: SettingsStore.Key.sleepMinutes)
        await settle()
        padSync.isEnabled = false
        phone.set(40, forKey: SettingsStore.Key.sleepMinutes)
        pad.set(60, forKey: SettingsStore.Key.sleepMinutes)
        await settle()
        XCTAssertEqual(pad.integer(forKey: SettingsStore.Key.sleepMinutes), 60)
        XCTAssertEqual(phone.integer(forKey: SettingsStore.Key.sleepMinutes), 40)
        XCTAssertNil(pad.object(forKey: SettingsSync.enabledKey).flatMap { _ in phone.object(forKey: SettingsSync.enabledKey) }, "the switch itself stays on its device")
    }

    func test_aChangeMadeWhileSyncWasOffWinsWhenItComesBackOn() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        phone.set(20, forKey: SettingsStore.Key.sleepMinutes)
        await settle()
        padSync.isEnabled = false
        phone.set(40, forKey: SettingsStore.Key.sleepMinutes)
        await settle()
        pad.set(60, forKey: SettingsStore.Key.sleepMinutes)     // later, and deliberate
        pad.set(45, forKey: SettingsStore.Key.skipForward)
        await settle()
        phone.set(10, forKey: SettingsStore.Key.skipBack)       // not touched on the pad
        await settle()
        padSync.isEnabled = true
        await settle()
        XCTAssertEqual(pad.integer(forKey: SettingsStore.Key.sleepMinutes), 60, "what was changed here while off is kept")
        XCTAssertEqual(phone.integer(forKey: SettingsStore.Key.sleepMinutes), 60, "and sent")
        XCTAssertEqual(phone.integer(forKey: SettingsStore.Key.skipForward), 45)
        XCTAssertEqual(pad.integer(forKey: SettingsStore.Key.skipBack), 10, "what was not touched here takes the cloud's value")
    }

    func test_twoDevicesEachSettingADifferentBooksSpeedBothKeepBoth() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phone.set(["shared": 1.0], forKey: SpeedStore.speedKey)
        phoneSync.start()
        padSync.start()
        account.isReachable = false
        phone.set(["shared": 1.0, "book1": 1.5], forKey: SpeedStore.speedKey)
        await settle()
        pad.set(["shared": 1.25, "book2": 2.0], forKey: SpeedStore.speedKey)      // later
        await settle()
        account.deliver()
        await settle()
        let onPhone = phone.dictionary(forKey: SpeedStore.speedKey) as? [String: Double] ?? [:]
        let onPad = pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double] ?? [:]
        XCTAssertEqual(onPhone["book1"], 1.5, "neither device's book is lost")
        XCTAssertEqual(onPhone["book2"], 2.0)
        XCTAssertEqual(onPhone, onPad, "and the two devices end up the same")
        XCTAssertEqual(onPhone["shared"], 1.25, "only the pad changed that book, so its speed is the pad's")
    }

    /// Voice boost is a list of books under one key. Each device turning
    /// it on for a different book while apart used to leave only one.
    func test_twoDevicesEachBoostingADifferentBookBothKeepBoth() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phone.set(["shared", "old"], forKey: SpeedStore.boostKey)
        phoneSync.start()
        padSync.start()
        await settle()
        XCTAssertEqual(Set(pad.stringArray(forKey: SpeedStore.boostKey) ?? []), ["shared", "old"])

        account.isReachable = false
        phone.set(["old", "shared", "book1"], forKey: SpeedStore.boostKey)     // added one, in another order
        await settle()
        pad.set(["shared", "book2"], forKey: SpeedStore.boostKey)              // added one and turned "old" off
        await settle()
        account.deliver()
        await settle()
        let onPhone = Set(phone.stringArray(forKey: SpeedStore.boostKey) ?? [])
        let onPad = Set(pad.stringArray(forKey: SpeedStore.boostKey) ?? [])
        XCTAssertEqual(onPhone, ["shared", "book1", "book2"], "both additions, and the one turned off stays off")
        XCTAssertEqual(onPad, onPhone)
    }

    /// A device that has never had a speed must still time its first one.
    func test_theFirstSpeedSetOnAFreshDeviceIsTimedSoTheLaterChangeWins() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        account.isReachable = false
        pad.set(["x": 2.0], forKey: SpeedStore.speedKey)
        await settle()
        phone.set(["x": 1.5], forKey: SpeedStore.speedKey)      // later
        await settle()
        account.deliver()
        await settle()
        XCTAssertEqual(phone.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], ["x": 1.5])
        XCTAssertEqual(pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], ["x": 1.5])
    }

    /// A device whose clock runs behind can still change a speed: its
    /// change is later than what it changes, whatever its clock says.
    func test_aChangeOnADeviceWhoseClockIsBehindIsNotUndone() async {
        let (phone, phoneSync) = device()
        let suite = "settings-sync-test-\(UUID().uuidString)"
        suites.append(suite)
        let pad = UserDefaults(suiteName: suite)!
        let padSync = SettingsSync(defaults: pad, cloud: account.device(), keys: [], perEntry: [SpeedStore.speedKey],
                                   now: { [unowned self] in self.clock.addingTimeInterval(-3600) })
        phoneSync.start()
        padSync.start()
        phone.set(["x": 2.0], forKey: SpeedStore.speedKey)
        await settle()
        XCTAssertEqual(pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], ["x": 2.0])
        pad.set(["x": 1.25], forKey: SpeedStore.speedKey)
        await settle()
        XCTAssertEqual(pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], ["x": 1.25], "its own change stands")
        XCTAssertEqual(phone.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], ["x": 1.25], "and reaches the other device")
    }

    func test_anEntryInTheCloudThatIsNotASpeedIsLeftOutAndTheRestKept() async {
        let (phone, phoneSync) = device()
        phone.set(["keep": 1.5], forKey: SpeedStore.speedKey)
        phoneSync.start()
        await settle()
        let intruder = account.device()
        var entries = intruder.object(forKey: SpeedStore.speedKey) as? [String: [String: Any]] ?? [:]
        entries["bad"] = ["t": clock.timeIntervalSince1970 + 1000, "v": "fast"]
        entries["worse"] = ["v": 2.0]
        intruder.set(entries, forKey: SpeedStore.speedKey)
        intruder.synchronize()
        await settle()
        XCTAssertEqual(phone.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], ["keep": 1.5], "still a dictionary of speeds")
    }

    func test_manyBooksWithSpeedsStillSyncTheNewestOfThem() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        var speeds: [String: Double] = [:]
        for index in 0..<3000 { speeds["book-\(index)"] = 1.5 }
        phone.set(speeds, forKey: SpeedStore.speedKey)
        await settle()
        // The app writes back what it holds, which is now the newest of them.
        let held = phone.dictionary(forKey: SpeedStore.speedKey) as? [String: Double] ?? [:]
        XCTAssertEqual(held.count, SettingsSync.mostEntries)
        phone.set(held.merging(["newest": 2.0]) { _, new in new }, forKey: SpeedStore.speedKey)
        await settle()
        let onPad = pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double] ?? [:]
        XCTAssertEqual(onPad["newest"], 2.0, "the latest change arrives, however many books have speeds")
        XCTAssertEqual(onPad.count, SettingsSync.mostEntries)
    }

    /// With more entries than are kept, a speed set on a device whose
    /// clock is behind must not be the first one dropped.
    func test_aNewSpeedOnADeviceWithASlowClockSurvivesTheCap() async {
        let (phone, phoneSync) = device()
        let suite = "settings-sync-test-\(UUID().uuidString)"
        suites.append(suite)
        let pad = UserDefaults(suiteName: suite)!
        let padSync = SettingsSync(defaults: pad, cloud: account.device(), keys: [], perEntry: [SpeedStore.speedKey],
                                   now: { [unowned self] in self.clock.addingTimeInterval(-3600) })
        phoneSync.start()
        padSync.start()
        var speeds: [String: Double] = [:]
        for index in 0..<SettingsSync.mostEntries { speeds["book-\(index)"] = 1.5 }
        phone.set(speeds, forKey: SpeedStore.speedKey)
        await settle()
        var onPad = pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double] ?? [:]
        XCTAssertEqual(onPad.count, SettingsSync.mostEntries)
        onPad["just-set"] = 2.0
        pad.set(onPad, forKey: SpeedStore.speedKey)
        await settle()
        XCTAssertEqual((pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double])?["just-set"], 2.0)
        XCTAssertEqual((phone.dictionary(forKey: SpeedStore.speedKey) as? [String: Double])?["just-set"], 2.0)
    }

    func test_aSpeedRemovedOnOneDeviceStaysRemovedWhenTheOtherAddsAnother() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phone.set(["a": 1.5, "b": 2.0], forKey: SpeedStore.speedKey)
        phoneSync.start()
        padSync.start()
        await settle()
        account.isReachable = false
        phone.set(["b": 2.0], forKey: SpeedStore.speedKey)                      // "a" back to the default
        await settle()
        pad.set(["a": 1.5, "b": 2.0, "c": 1.25], forKey: SpeedStore.speedKey)
        await settle()
        account.deliver()
        await settle()
        let onPhone = phone.dictionary(forKey: SpeedStore.speedKey) as? [String: Double] ?? [:]
        XCTAssertEqual(onPhone, ["b": 2.0, "c": 1.25])
        XCTAssertEqual(pad.dictionary(forKey: SpeedStore.speedKey) as? [String: Double], onPhone)
    }

    func test_downloadSettingsNeverLeaveTheDevice() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        for key in [SettingsStore.Key.autoDownload, SettingsStore.Key.nextInSeriesDownload, SettingsStore.Key.removeFinished, SettingsStore.Key.downloadCellular] {
            XCTAssertFalse(SettingsStore.syncedKeys.contains(key), "\(key) is about this device's storage and data")
            phone.set("changed", forKey: key)
        }
        await settle()
        XCTAssertNil(pad.object(forKey: SettingsStore.Key.autoDownload))
        XCTAssertNil(pad.object(forKey: SettingsStore.Key.removeFinished))
    }

    /// Options saved again unchanged, as at every launch, are not sent
    /// again: they are written as the same bytes.
    func test_libraryOptionsSavedAgainUnchangedAreNotSentAgain() async {
        let (phone, phoneSync) = device()
        let (_, padSync) = device()
        var pulled = 0
        padSync.onPulled = { pulled += $0.count }
        phoneSync.start()
        padSync.start()
        var options = LibraryOptions()
        options.sort = .duration
        options.filter = .finished
        options.genres = ["Mystery", "Romance"]
        options.tags = ["Kids", "Road Trip"]
        options.save(libraryID: "lib-1", defaults: phone)
        await settle()
        XCTAssertEqual(pulled, 1)
        for _ in 0..<10 {
            LibraryOptions.load(libraryID: "lib-1", defaults: phone).save(libraryID: "lib-1", defaults: phone)
            await settle()
        }
        XCTAssertEqual(pulled, 1, "nothing new was sent")
    }

    func test_aValueTooLargeForTheStoreIsNotSent() async {
        let (phone, phoneSync) = device()
        let (pad, padSync) = device()
        phoneSync.start()
        padSync.start()
        // A setting synced as one value (speeds are synced entry by entry
        // and keep to a size of their own).
        let key = "library.options.huge"
        let huge = Dictionary(uniqueKeysWithValues: (0..<20_000).map { ("book-\($0)-with-a-long-identifier", 1.25) })
        phone.set(huge, forKey: key)
        await settle()
        XCTAssertNil(pad.object(forKey: key))
    }

    /// Settings arriving from another device are applied to the running
    /// app: the store re-reads every property, and says so once.
    func test_settingsStoreReloadsEveryPropertyAndAppliesOnce() throws {
        let suite = "settings-sync-test-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let store = SettingsStore(defaults: defaults)
        var applied = 0
        store.onChange = { applied += 1 }

        defaults.set(45, forKey: SettingsStore.Key.skipForward)
        defaults.set(false, forKey: SettingsStore.Key.smartRewind)
        defaults.set(1.75, forKey: SettingsStore.Key.defaultSpeed)
        defaults.set(ScrubberScope.book.rawValue, forKey: SettingsStore.Key.scrubberScope)
        defaults.set(300, forKey: SettingsStore.Key.sleepRewind)
        defaults.set(true, forKey: SettingsStore.Key.sleepChime)
        store.reload()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(store.skipForwardInterval, 45)
        XCTAssertFalse(store.smartRewind)
        XCTAssertEqual(store.defaultSpeed, 1.75)
        XCTAssertEqual(store.scrubberScope, .book)
        XCTAssertEqual(store.sleepRewind, 300)
        XCTAssertTrue(store.sleepChime)

        // Nothing was written back, and a store read afresh agrees on
        // every property: reload has not forgotten one.
        let fresh = SettingsStore(defaults: defaults)
        let mine = Mirror(reflecting: store).children.compactMap { child in child.label.map { ($0, "\(child.value)") } }
        let theirs = Dictionary(uniqueKeysWithValues: Mirror(reflecting: fresh).children.compactMap { child in child.label.map { ($0, "\(child.value)") } })
        for (label, value) in mine where !label.contains("onChange") && !label.contains("defaults") && !label.contains("Registrar") && !label.contains("isReloading") {
            XCTAssertEqual(value, theirs[label], "reload missed \(label)")
        }
    }
}

/// A cloud for tests: every store made from one `Account` sees the
/// others' writes, as devices on one iCloud account do. Like the real
/// store, writes travel in batches: nothing leaves a device until it
/// synchronizes, and another device hears of a batch once, afterwards.
@MainActor
final class InMemoryCloudStore: CloudKeyValueStore {
    @MainActor
    final class Account {
        fileprivate var values: [String: Any] = [:]
        fileprivate var devices: [InMemoryCloudStore] = []
        /// False while "the network is down": batches wait for `deliver()`.
        var isReachable = true
        fileprivate var undelivered: [(InMemoryCloudStore, [(String, Any?)])] = []

        func device() -> InMemoryCloudStore {
            let device = InMemoryCloudStore(account: self)
            devices.append(device)
            return device
        }

        func deliver() {
            isReachable = true
            let waiting = undelivered
            undelivered = []
            for (device, batch) in waiting { apply(batch, from: device) }
        }

        fileprivate func apply(_ batch: [(String, Any?)], from device: InMemoryCloudStore) {
            guard !batch.isEmpty else { return }
            for (key, value) in batch { values[key] = value }
            for other in devices where other !== device {
                for (key, value) in batch { other.local[key] = value }
                other.onExternalChange?()
            }
        }
    }

    private let account: Account
    fileprivate var local: [String: Any] = [:]
    private var unsent: [(String, Any?)] = []
    var onExternalChange: (() -> Void)?

    fileprivate init(account: Account) {
        self.account = account
        local = account.values
    }

    func object(forKey key: String) -> Any? { local[key] }
    func set(_ value: Any?, forKey key: String) {
        local[key] = value
        unsent.append((key, value))
    }
    var keys: [String] { Array(local.keys) }
    func synchronize() {
        let batch = unsent
        unsent = []
        if account.isReachable { account.apply(batch, from: self) } else if !batch.isEmpty { account.undelivered.append((self, batch)) }
    }
}
