import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class SettingsTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "settings-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func test_nextInSeriesDownloadIsDueAtItsPoint() {
        typealias When = SettingsStore.NextInSeriesDownload
        XCTAssertFalse(When.off.isDue(progress: 1))
        XCTAssertTrue(When.atStart.isDue(progress: 0), "as soon as the book is playing")
        XCTAssertFalse(When.atHalf.isDue(progress: 0.49))
        XCTAssertTrue(When.atHalf.isDue(progress: 0.5))
        XCTAssertFalse(When.atEighty.isDue(progress: 0.79))
        XCTAssertTrue(When.atEighty.isDue(progress: 0.8))
        XCTAssertFalse(When.atStart.isDue(progress: .nan), "a book with no known length")
    }

    func test_everySettingHasTheDesignDefault() {
        let s = SettingsStore(defaults: defaults)
        XCTAssertEqual(s.skipBackInterval, 15)
        XCTAssertEqual(s.skipForwardInterval, 30)
        XCTAssertTrue(s.smartRewind)
        XCTAssertTrue(s.rememberSpeedPerBook)
        XCTAssertEqual(s.defaultSpeed, 1.0)
        XCTAssertEqual(s.scrubberScope, .chapter)
        XCTAssertTrue(s.continueToNextInSeries)
        XCTAssertFalse(s.lockScreenScrubbing)
        XCTAssertEqual(s.lockScreenButtons, .skip)
        XCTAssertEqual(s.headphonePresses, .skip)
        XCTAssertFalse(s.limitLockScreenControls)
        XCTAssertTrue(s.autoDownload)
        XCTAssertEqual(s.nextInSeriesDownload, .off)
        XCTAssertFalse(s.downloadOverCellular)
        XCTAssertEqual(s.removeFinished, .afterOneDay)
        XCTAssertEqual(s.sleepTimerMinutes, 30)
        XCTAssertTrue(s.sleepTimerFade)
        XCTAssertTrue(s.shakeToExtend)
        XCTAssertFalse(s.autoSleepTimer)
        XCTAssertEqual(s.autoSleepStart, 22 * 60)
        XCTAssertEqual(s.autoSleepEnd, 6 * 60)
    }

    func test_changesPersistAndNotify() {
        let s = SettingsStore(defaults: defaults)
        var notified = 0
        s.onChange = { notified += 1 }
        s.skipBackInterval = 10
        s.lockScreenButtons = .chapters
        s.removeFinished = .never
        XCTAssertEqual(notified, 3)
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.skipBackInterval, 10)
        XCTAssertEqual(reloaded.lockScreenButtons, .chapters)
        XCTAssertEqual(reloaded.removeFinished, .never)
    }

    func test_speedIsClampedToTheRangeAndStep() {
        XCTAssertEqual(PlaybackSpeed.clamp(5), 3.0)
        XCTAssertEqual(PlaybackSpeed.clamp(0.1), 0.5)
        XCTAssertEqual(PlaybackSpeed.clamp(1.27), 1.25, accuracy: 0.0001)
        XCTAssertEqual(PlaybackSpeed.clamp(.nan), 1)
    }
}

@MainActor
final class DiagnosticsExportTests: XCTestCase {
    func test_exportContainsNoSecrets() throws {
        let model = AppModel(isDemo: true)
        let secrets = ["sekrit-token-value-123", "hunter2-password", "Bearer abc.def.ghi", "header-secret-XYZ",
                       "private.example.org", "mjones-the-user", "192.168.77.12"]
        try Keychain(service: "tv.cruzjones.spokenshelf.demo").set(secrets[0], for: Keychain.Key.accessToken)
        try model.auth.serverStore.save(url: "https://private.example.org", username: secrets[5], password: secrets[1])
        model.auth.serverStore.setCustomHeaders(["X-Proxy-Key": secrets[3]])
        model.auth.serverStore.setLocalURL("http://192.168.77.12:13378")
        DiagnosticsLog.shared.record("Sync failed for https://private.example.org/api/me with Bearer abc.def.ghi as mjones-the-user")
        DiagnosticsLog.shared.record("token sekrit-token-value-123 and header-secret-XYZ hunter2-password")

        let text = DiagnosticsExport.text(model: model)
        for secret in secrets {
            XCTAssertFalse(text.contains(secret), "diagnostics leaked \(secret)")
        }
        XCTAssertTrue(text.contains("skipForward="), "settings are included")
        model.auth.serverStore.setCustomHeaders([:])
        model.auth.serverStore.setLocalURL("")
    }

    func test_redactRemovesURLsEmailsAndTokens() {
        let text = DiagnosticsLog.redact("see https://a.b/c?token=x, mail me@x.io, Bearer q.w.e, jwt eyJa.eyJb.sig")
        XCTAssertFalse(text.contains("a.b/c"))
        XCTAssertFalse(text.contains("me@x.io"))
        XCTAssertFalse(text.contains("q.w.e"))
        XCTAssertFalse(text.contains("eyJa"))
    }

    func test_headerReportsSystemNameVersionAndDeviceModel() {
        let model = AppModel(isDemo: true)
        addTeardownBlock { model.player.teardown() }

        let padLines = DiagnosticsExport.text(
            model: model,
            systemName: "iPadOS",
            systemVersion: "26.1",
            deviceModel: "iPad"
        ).components(separatedBy: "\n")
        XCTAssertEqual(padLines[2], "iPadOS: 26.1 (iPad)")

        let phoneLines = DiagnosticsExport.text(
            model: model,
            systemName: "iOS",
            systemVersion: "27.2",
            deviceModel: "iPhone"
        ).components(separatedBy: "\n")
        XCTAssertEqual(phoneLines[2], "iOS: 27.2 (iPhone)")

        let defaultLines = DiagnosticsExport.text(model: model).components(separatedBy: "\n")
        XCTAssertNotNil(defaultLines[2].range(of: #"^(iOS|iPadOS): .+ \((iPhone|iPad)\)$"#, options: .regularExpression))
    }
}

@MainActor
final class ListeningTimeTests: XCTestCase {
    func test_offIsBookTimeWhateverTheSpeed() {
        let time = ListeningTime(isOn: { false }, speed: { _ in 2 })
        XCTAssertEqual(time.duration(3600, itemID: "a"), 3600)
        XCTAssertNil(time.note(for: "a"))
        XCTAssertEqual(ListeningTime.bookTime.duration(90, itemID: nil), 90)
    }

    func test_onDividesADurationByThatBooksSpeed() {
        let speeds: [String: Float] = ["fast": 1.5, "normal": 1]
        let time = ListeningTime(isOn: { true }, speed: { speeds[$0 ?? ""] ?? 2 })
        XCTAssertEqual(time.duration(6 * 3600, itemID: "fast"), 4 * 3600, accuracy: 0.01, "six hours of audio take four at 1.5x")
        XCTAssertEqual(time.note(for: "fast"), "at 1.5×")
        XCTAssertEqual(time.duration(600, itemID: "normal"), 600)
        XCTAssertNil(time.note(for: "normal"), "nothing to mark at 1x")
        XCTAssertEqual(time.duration(600, itemID: "unknown"), 300, "another book takes the default")
    }

    func test_aBrokenSpeedNeverDividesByZero() {
        for bad: Float in [0, -1, .nan, .infinity] {
            let time = ListeningTime(isOn: { true }, speed: { _ in bad })
            XCTAssertEqual(time.duration(100, itemID: "a"), 100)
        }
    }

    /// The app's rule for which speed: the player's for the loaded book,
    /// the remembered one for another, else the default; and off until asked.
    func test_appUsesTheRememberedSpeedForOtherBooks() {
        let model = AppModel(isDemo: true)
        XCTAssertEqual(model.listeningTime.duration(600, itemID: "x"), 600, "off by default")
        model.settings.speedAdjustedTime = true
        model.settings.defaultSpeed = 2
        model.settings.rememberSpeedPerBook = true
        model.player.speeds?.setSpeed(1.5, for: "remembered")
        XCTAssertEqual(model.listeningTime.duration(600, itemID: "remembered"), 400, accuracy: 0.01)
        XCTAssertEqual(model.listeningTime.duration(600, itemID: "other"), 300, accuracy: 0.01)
        model.settings.rememberSpeedPerBook = false
        XCTAssertEqual(model.listeningTime.duration(600, itemID: "remembered"), 300, accuracy: 0.01)
        model.settings.speedAdjustedTime = false
        model.settings.defaultSpeed = 1
        model.settings.rememberSpeedPerBook = true
    }
}

/// Books are in the system's search only while the listener has asked.
@MainActor
final class SystemSearchTests: XCTestCase {
    actor RecordingIndex: BookIndexing {
        private(set) var calls: [String] = []
        private(set) var indexed: [IndexedBook] = []
        func update(indexing books: [IndexedBook], removing ids: [String]) async {
            calls.append("+\(books.count) -\(ids.count)")
            let removed = Set(ids)
            indexed.removeAll { removed.contains($0.id) }
            for book in books {
                if let existing = indexed.firstIndex(where: { $0.id == book.id }) {
                    indexed[existing] = book
                } else {
                    indexed.append(book)
                }
            }
        }
        func removeAll() async {
            calls.append("removeAll")
            indexed = []
        }
    }

    private func book(_ id: String, _ title: String) throws -> ShelfCore.LibraryItem {
        let object: [String: Any] = ["id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0,
                                     "media": ["id": "m", "metadata": ["title": title, "authorName": "An Author"]]]
        return try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func make() -> (SystemSearch, RecordingIndex, UserDefaults) {
        let suite = "system-search-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let index = RecordingIndex()
        return (SystemSearch(defaults: defaults, index: index), index, defaults)
    }

    func test_nothingIsIndexedUntilAskedFor() async throws {
        let (search, index, defaults) = make()
        XCTAssertFalse(search.isEnabled, "off on a fresh install")
        XCTAssertFalse(SystemSearch.isOn(defaults))
        search.update(books: [try book("a", "Emma")])
        await search.pending?.value
        let calls = await index.calls
        XCTAssertEqual(calls, [])
    }

    func test_turningItOnIndexesAndOffRemovesEverything() async throws {
        let (search, index, defaults) = make()
        let books = [try book("a", "Emma"), try book("b", "Persuasion")]
        search.setEnabled(true, books: books)
        await search.pending?.value
        var indexed = await index.indexed
        XCTAssertEqual(indexed.map(\.title), ["Emma", "Persuasion"])
        XCTAssertEqual(indexed.first?.author, "An Author")

        // The same library again is not indexed again; a changed one indexes only the delta.
        search.update(books: books)
        await search.pending?.value
        search.update(books: [books[0]])
        await search.pending?.value
        var calls = await index.calls
        XCTAssertEqual(calls, ["+2 -0", "+0 -1"])

        // A fresh instance (cold launch) persists digests and skips redundant re-indexing.
        let relaunched = SystemSearch(defaults: defaults, index: index)
        relaunched.update(books: [books[0]])
        await relaunched.pending?.value
        calls = await index.calls
        XCTAssertEqual(calls, ["+2 -0", "+0 -1"])

        relaunched.setEnabled(false, books: books)
        await relaunched.pending?.value
        indexed = await index.indexed
        calls = await index.calls
        XCTAssertTrue(indexed.isEmpty)
        XCTAssertEqual(calls.last, "removeAll")
        XCTAssertFalse(relaunched.isEnabled)
    }

    func test_signingOutRemovesTheLibraryFromTheIndex() async throws {
        let (search, index, _) = make()
        search.setEnabled(true, books: [try book("a", "Emma")])
        await search.pending?.value
        search.forget()
        await search.pending?.value
        let indexed = await index.indexed
        XCTAssertTrue(indexed.isEmpty)
        XCTAssertTrue(search.isEnabled, "the choice stays for the next sign-in")
    }
}

@MainActor
final class DeviceCopyAndHardwareTests: XCTestCase {
    func test_padDisablesShakeCarPlayAndPretendWatchWhileKeepingSyncedKeys() {
        let padEnv = AccountEnvironment.live(id: "test-pad-" + UUID().uuidString.lowercased())
        let phoneEnv = AccountEnvironment.live(id: "test-phone-" + UUID().uuidString.lowercased())
        addTeardownBlock {
            padEnv.eraseEverything()
            phoneEnv.eraseEverything()
        }

        let pad = AppDevice(idiom: .pad, arguments: ["-pretendWatch"])
        let phone = AppDevice(idiom: .phone, arguments: ["-pretendWatch"])
        let padModel = AppModel(environment: padEnv, device: pad)
        let phoneModel = AppModel(environment: phoneEnv, device: phone)
        addTeardownBlock {
            padModel.player.teardown()
            phoneModel.player.teardown()
        }

        XCTAssertFalse(padModel.sleepTimer.supportsShake)
        XCTAssertTrue(phoneModel.sleepTimer.supportsShake)
        XCTAssertFalse(pad.supportsCarPlay)
        XCTAssertTrue(phone.supportsCarPlay)
        XCTAssertFalse(pad.pretendsWatch)
        XCTAssertFalse(padModel.showsWatchBooks)
        XCTAssertTrue(phone.pretendsWatch)

        XCTAssertTrue(SettingsStore.syncedKeys.contains(SettingsStore.Key.shakeToExtend))
        XCTAssertTrue(SettingsStore.syncedKeys.contains(SettingsStore.Key.resumeOnCarPlay))

        XCTAssertEqual(
            SleepTimerSheet.footerText(supportsShake: padModel.sleepTimer.supportsShake, shakeToExtend: true),
            "Audio fades out over the last 30 seconds."
        )
        XCTAssertEqual(
            SleepTimerSheet.footerText(supportsShake: phoneModel.sleepTimer.supportsShake, shakeToExtend: true),
            "Audio fades out over the last 30 seconds. Shake your phone near the end to add more time."
        )
        XCTAssertEqual(
            SleepTimerSheet.footerText(supportsShake: phoneModel.sleepTimer.supportsShake, shakeToExtend: false),
            "Audio fades out over the last 30 seconds."
        )
    }

    func test_deviceAwareAndDeviceNeutralCopyAcrossPhoneAndPad() {
        let pad = AppDevice(idiom: .pad)
        let phone = AppDevice(idiom: .phone)

        XCTAssertEqual(StorageView.freeSpaceLabel(device: pad), "Free on iPad")
        XCTAssertEqual(StorageView.freeSpaceLabel(device: phone), "Free on iPhone")

        XCTAssertNil(SettingsView.nextInSeriesFooter(.off, device: pad))
        XCTAssertEqual(
            SettingsView.nextInSeriesFooter(.atStart, device: pad),
            "When you start a book in a series, the book after it downloads too."
        )
        XCTAssertEqual(
            SettingsView.nextInSeriesFooter(.atHalf, device: pad),
            "The next book in a series downloads once you are that far through the one you're listening to, so it is ready when you finish without filling your iPad early."
        )
        XCTAssertEqual(
            SettingsView.nextInSeriesFooter(.atEighty, device: phone),
            "The next book in a series downloads once you are that far through the one you're listening to, so it is ready when you finish without filling your iPhone early."
        )

        XCTAssertEqual(
            SettingsView.lockScreenFooter(limitControls: true, device: pad),
            "The lock screen, Control Center and headphones offer play and pause only."
        )
        XCTAssertEqual(
            SettingsView.lockScreenFooter(limitControls: true, device: phone),
            "The lock screen, Control Center, CarPlay and headphones offer play and pause only."
        )
        XCTAssertEqual(
            SettingsView.lockScreenFooter(limitControls: false, device: pad),
            "With scrubbing off, the lock screen's progress bar can't be dragged, so a stray touch can't move you hours."
        )

        XCTAssertEqual(
            AppearanceView.modeFooter(device: pad),
            "System follows your iPad's light and dark setting and switches between the two themes below."
        )
        XCTAssertEqual(
            AppearanceView.modeFooter(device: phone),
            "System follows your iPhone's light and dark setting and switches between the two themes below."
        )
        XCTAssertEqual(
            AppearanceView.fontFooter(device: pad),
            "Text size follows your iPad's Text Size setting."
        )
        XCTAssertEqual(
            AppearanceView.fontFooter(device: phone),
            "Text size follows your iPhone's Text Size setting."
        )

        XCTAssertEqual(
            SignInAgainNotice.subtitle,
            "The server signed this device out. Downloads still play; nothing syncs until you sign in."
        )
        XCTAssertEqual(
            Bundle.main.object(forInfoDictionaryKey: "NSMotionUsageDescription") as? String,
            "Shaking your device near the end of a sleep timer adds more time."
        )
        XCTAssertEqual(
            WatchStorageOnPhone.installSteps,
            "Open the Watch app on this iPhone, find SpokenShelf under Available Apps and tap Install. Then open SpokenShelf on the watch once."
        )
    }
}
