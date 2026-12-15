import Foundation
import Observation
import ShelfCore
import ShelfPhoneCore

/// Every user setting, with the defaults from the redesign. Values live in
/// UserDefaults under `settings.v2.*`; secrets (custom headers) live in the
/// Keychain, see `ServerConfigStore`.
@Observable
@MainActor
final class SettingsStore {
    typealias ScrubberScope = ShelfCore.ScrubberScope

    typealias LockScreenButtons = ShelfCore.LockScreenButtons

    typealias NextInSeriesDownload = ShelfPhoneCore.NextInSeriesDownload

    typealias HeadphonePresses = ShelfCore.HeadphonePresses

    static let skipIntervalOptions: [Int] = [5, 10, 15, 30, 45, 60, 90]
    static let speedRange = PlaybackSpeed.range
    static let speedStep = PlaybackSpeed.step

    enum Key {
        static let skipBack = "settings.v2.skipBack"
        static let skipForward = "settings.v2.skipForward"
        static let smartRewind = "settings.v2.smartRewind"
        static let rememberSpeedPerBook = "settings.v2.rememberSpeedPerBook"
        static let defaultSpeed = "settings.v2.defaultSpeed"
        static let scrubberScope = "settings.v2.scrubberScope"
        static let speedAdjustedTime = "settings.v2.speedAdjustedTime"
        static let continueSeries = "settings.v2.continueSeries"
        static let resumeOnCarPlay = "settings.v2.resumeOnCarPlay"
        static let lockScreenScrubbing = "settings.v2.lockScreenScrubbing"
        static let lockScreenButtons = "settings.v2.lockScreenButtons"
        static let headphonePresses = "settings.v2.headphonePresses"
        static let limitLockScreenControls = "settings.v2.limitLockScreenControls"
        static let autoDownload = "settings.v2.autoDownload"
        static let nextInSeriesDownload = "settings.v2.nextInSeriesDownload"
        static let downloadCellular = "settings.v2.downloadCellular"
        static let removeFinished = "settings.v2.removeFinished"
        static let sleepMinutes = "settings.v2.sleepMinutes"
        static let sleepFade = "settings.v2.sleepFade"
        static let sleepChime = "settings.v2.sleepChime"
        static let sleepRewind = "settings.v2.sleepRewind"
        static let shakeToExtend = "settings.v2.shakeToExtend"
        static let autoSleep = "settings.v2.autoSleep"
        static let autoSleepStart = "settings.v2.autoSleepStart"
        static let autoSleepEnd = "settings.v2.autoSleepEnd"
        static let appearance = "settings.v2.appearance"
        static let lightTheme = "settings.v2.lightTheme"
        static let darkTheme = "settings.v2.darkTheme"
        static let fontChoice = "settings.v2.fontChoice"
        static let homeLayout = "settings.v2.homeLayout"
        static let homeShowsFinished = "settings.v2.homeShowsFinished"
        static let homeShowsList = "settings.v2.homeShowsList"
    }

    @ObservationIgnored private let defaults: UserDefaults
    /// Called after any change, so the player and lock screen apply it
    /// immediately.
    @ObservationIgnored var onChange: (() -> Void)?

    // Appearance
    var appearance: AppearanceMode = .system { didSet { store(appearance.rawValue, Key.appearance) } }
    /// Theme ids; `Theme.systemID` is the system look. One is kept for
    /// each appearance, so following the system switches between them.
    var lightThemeID: String = Theme.systemID { didSet { store(lightThemeID, Key.lightTheme) } }
    var darkThemeID: String = Theme.systemID { didSet { store(darkThemeID, Key.darkTheme) } }
    @ObservationIgnored private var fontRequestTask: Task<Void, Never>?
    var fontChoice: FontChoice = .standard {
        didSet {
            if !isReloading { applyFontChoice(fontChoice) }
            store(fontChoice.rawValue, Key.fontChoice)
        }
    }

    /// Which Home sections show and in what order.
    var homeLayout: HomeLayout = .standard {
        didSet { if let data = try? JSONEncoder().encode(homeLayout) { store(data, Key.homeLayout) } }
    }

    /// Off by default: Home is for what to listen to next, so Recently
    /// Added and Downloaded leave out books already finished.
    var homeShowsFinished = false { didSet { store(homeShowsFinished, Key.homeShowsFinished) } }
    /// Home's shelves as rows, one book to a line, instead of covers
    /// side by side.
    var homeShowsList = false { didSet { store(homeShowsList, Key.homeShowsList) } }

    /// The theme to draw with in the given appearance; `nil` is the
    /// system look.
    func theme(dark: Bool) -> Theme? {
        Theme.named(dark ? darkThemeID : lightThemeID, dark: dark)
    }

    // Playback
    var skipBackInterval = 15 { didSet { store(skipBackInterval, Key.skipBack) } }
    var skipForwardInterval = 30 { didSet { store(skipForwardInterval, Key.skipForward) } }
    var smartRewind = true { didSet { store(smartRewind, Key.smartRewind) } }
    var rememberSpeedPerBook = true { didSet { store(rememberSpeedPerBook, Key.rememberSpeedPerBook) } }
    var defaultSpeed = 1.0 { didSet { store(defaultSpeed, Key.defaultSpeed) } }
    var scrubberScope: ScrubberScope = .chapter { didSet { store(scrubberScope.rawValue, Key.scrubberScope) } }
    /// Show time left and lengths as they will take at the playback speed.
    var speedAdjustedTime = false { didSet { store(speedAdjustedTime, Key.speedAdjustedTime) } }
    var continueToNextInSeries = true { didSet { store(continueToNextInSeries, Key.continueSeries) } }
    /// Resume the last book when CarPlay connects.
    var resumeOnCarPlay = false { didSet { store(resumeOnCarPlay, Key.resumeOnCarPlay) } }

    // Lock screen and remotes
    var lockScreenScrubbing = false { didSet { store(lockScreenScrubbing, Key.lockScreenScrubbing) } }
    var lockScreenButtons: LockScreenButtons = .skip { didSet { store(lockScreenButtons.rawValue, Key.lockScreenButtons) } }
    var headphonePresses: HeadphonePresses = .skip { didSet { store(headphonePresses.rawValue, Key.headphonePresses) } }
    /// The master switch: lock screen, Control Center, CarPlay and remotes
    /// offer play/pause only.
    var limitLockScreenControls = false { didSet { store(limitLockScreenControls, Key.limitLockScreenControls) } }

    // Downloads
    var autoDownload = true { didSet { store(autoDownload, Key.autoDownload) } }
    var nextInSeriesDownload: NextInSeriesDownload = .off { didSet { store(nextInSeriesDownload.rawValue, Key.nextInSeriesDownload) } }
    var downloadOverCellular = false { didSet { store(downloadOverCellular, Key.downloadCellular) } }
    var removeFinished: RemoveFinished = .afterOneDay { didSet { store(removeFinished.rawValue, Key.removeFinished) } }

    // Sleep timer
    var sleepTimerMinutes = 30 { didSet { store(sleepTimerMinutes, Key.sleepMinutes) } }
    var sleepTimerFade = true { didSet { store(sleepTimerFade, Key.sleepFade) } }
    var shakeToExtend = true { didSet { store(shakeToExtend, Key.shakeToExtend) } }
    var sleepChime = false { didSet { store(sleepChime, Key.sleepChime) } }
    /// Seconds to go back, beyond where the fade began, when the timer
    /// stops playback. Zero is "Fade Only".
    var sleepRewind = 0 { didSet { store(sleepRewind, Key.sleepRewind) } }
    static let sleepRewindOptions: [Int] = [0, 60, 120, 300, 600]
    var autoSleepTimer = false { didSet { store(autoSleepTimer, Key.autoSleep) } }
    /// Minutes after midnight.
    var autoSleepStart = 22 * 60 { didSet { store(autoSleepStart, Key.autoSleepStart) } }
    var autoSleepEnd = 6 * 60 { didSet { store(autoSleepEnd, Key.autoSleepEnd) } }

    @MainActor
    private struct Setting {
        let key: String
        let synced: Bool
        let load: @MainActor (SettingsStore, UserDefaults) -> Void

        init<Value: Equatable>(
            _ path: ReferenceWritableKeyPath<SettingsStore, Value>,
            _ key: String,
            fallback: Value,
            synced: Bool = true,
            read: @escaping @MainActor (UserDefaults, String) -> Value?
        ) {
            self.key = key
            self.synced = synced
            self.load = { store, defaults in
                let value = read(defaults, key) ?? fallback
                if store[keyPath: path] != value { store[keyPath: path] = value }
            }
        }

        init(_ path: ReferenceWritableKeyPath<SettingsStore, Bool>, _ key: String, _ fallback: Bool, synced: Bool = true) {
            self.init(path, key, fallback: fallback, synced: synced) { $0.object(forKey: $1) as? Bool }
        }

        init(_ path: ReferenceWritableKeyPath<SettingsStore, Int>, _ key: String, _ fallback: Int, synced: Bool = true) {
            self.init(path, key, fallback: fallback, synced: synced) { $0.object(forKey: $1) as? Int }
        }

        init(_ path: ReferenceWritableKeyPath<SettingsStore, String>, _ key: String, _ fallback: String, synced: Bool = true) {
            self.init(path, key, fallback: fallback, synced: synced) { $0.string(forKey: $1) }
        }

        init<Value: RawRepresentable>(
            _ path: ReferenceWritableKeyPath<SettingsStore, Value>,
            _ key: String,
            _ fallback: Value,
            synced: Bool = true
        ) where Value.RawValue == String, Value: Equatable, Value: Sendable {
            self.init(path, key, fallback: fallback, synced: synced) { defaults, key in
                guard let raw = defaults.string(forKey: key) else { return nil }
                return Value(rawValue: raw)
            }
        }
    }

    @MainActor
    private static let all: [Setting] = [
        Setting(\.appearance, Key.appearance, .system),
        Setting(\.lightThemeID, Key.lightTheme, Theme.systemID),
        Setting(\.darkThemeID, Key.darkTheme, Theme.systemID),
        Setting(\.fontChoice, Key.fontChoice, .standard),
        Setting(\.homeLayout, Key.homeLayout, fallback: .standard) {
            $0.data(forKey: $1).flatMap { try? JSONDecoder().decode(HomeLayout.self, from: $0) }
        },
        Setting(\.homeShowsFinished, Key.homeShowsFinished, false),
        Setting(\.homeShowsList, Key.homeShowsList, false),
        Setting(\.skipBackInterval, Key.skipBack, 15),
        Setting(\.skipForwardInterval, Key.skipForward, 30),
        Setting(\.smartRewind, Key.smartRewind, true),
        Setting(\.rememberSpeedPerBook, Key.rememberSpeedPerBook, true),
        Setting(\.defaultSpeed, Key.defaultSpeed, fallback: 1.0) {
            PlaybackSpeed.clamp($0.object(forKey: $1) as? Double ?? 1.0)
        },
        Setting(\.scrubberScope, Key.scrubberScope, .chapter),
        Setting(\.speedAdjustedTime, Key.speedAdjustedTime, false),
        Setting(\.continueToNextInSeries, Key.continueSeries, true),
        Setting(\.resumeOnCarPlay, Key.resumeOnCarPlay, false),
        Setting(\.lockScreenScrubbing, Key.lockScreenScrubbing, false),
        Setting(\.lockScreenButtons, Key.lockScreenButtons, .skip),
        Setting(\.headphonePresses, Key.headphonePresses, .skip),
        Setting(\.limitLockScreenControls, Key.limitLockScreenControls, false),
        Setting(\.autoDownload, Key.autoDownload, true, synced: false),
        Setting(\.nextInSeriesDownload, Key.nextInSeriesDownload, .off, synced: false),
        Setting(\.downloadOverCellular, Key.downloadCellular, false, synced: false),
        Setting(\.removeFinished, Key.removeFinished, .afterOneDay, synced: false),
        Setting(\.sleepTimerMinutes, Key.sleepMinutes, 30),
        Setting(\.sleepTimerFade, Key.sleepFade, true),
        Setting(\.sleepChime, Key.sleepChime, false),
        Setting(\.sleepRewind, Key.sleepRewind, fallback: 0) {
            let value = $0.object(forKey: $1) as? Int ?? 0
            return SettingsStore.sleepRewindOptions.contains(value) ? value : 0
        },
        Setting(\.shakeToExtend, Key.shakeToExtend, true),
        Setting(\.autoSleepTimer, Key.autoSleep, false),
        Setting(\.autoSleepStart, Key.autoSleepStart, 22 * 60),
        Setting(\.autoSleepEnd, Key.autoSleepEnd, 6 * 60),
    ]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        loadFromDefaults()
        applyFontChoice(fontChoice)
    }

    private func applyFontChoice(_ choice: FontChoice) {
        fontRequestTask?.cancel()
        fontRequestTask = nil
        guard let face = choice.regularFaceName else {
            AppFontState.shared.face = nil
            return
        }
        if OnDemandFonts.shared.registerIfCached(choice) {
            AppFontState.shared.face = face
            return
        }
        AppFontState.shared.face = nil
        fontRequestTask = Task { [weak self] in
            let installed = await OnDemandFonts.shared.request(choice)
            guard let self, !Task.isCancelled, installed, self.fontChoice == choice else { return }
            AppFontState.shared.face = face
        }
    }

    private func loadFromDefaults() {
        isReloading = true
        for setting in Self.all { setting.load(self, defaults) }
        isReloading = false
    }

    private func store(_ value: Any, _ key: String) {
        // A value just read from the defaults is already there.
        guard !isReloading else { return }
        defaults.set(value, forKey: key)
        onChange?()
    }

    @ObservationIgnored private var isReloading = false

    /// Re-reads every setting from the defaults, after something other
    /// than this store changed them (settings arriving from another
    /// device), and applies the result once.
    func reload() {
        loadFromDefaults()
        applyFontChoice(fontChoice)
        onChange?()
    }

    /// The settings that follow the listener to their other devices. Not
    /// the download settings: what to download, over which connection and
    /// when to remove it are about this device's storage and data plan.
    static let syncedKeys: [String] = all.filter(\.synced).map(\.key)

    /// A text dump for the diagnostics export: setting names and values
    /// only, nothing identifying.
    var diagnosticsSummary: [String] {
        [
            "skipBack=\(skipBackInterval)", "skipForward=\(skipForwardInterval)", "smartRewind=\(smartRewind)",
            "rememberSpeedPerBook=\(rememberSpeedPerBook)", "defaultSpeed=\(defaultSpeed)",
            "scrubberScope=\(scrubberScope.rawValue)", "continueSeries=\(continueToNextInSeries)",
            "lockScreenScrubbing=\(lockScreenScrubbing)", "lockScreenButtons=\(lockScreenButtons.rawValue)",
            "headphonePresses=\(headphonePresses.rawValue)", "limitLockScreenControls=\(limitLockScreenControls)",
            "autoDownload=\(autoDownload)", "nextInSeriesDownload=\(nextInSeriesDownload.rawValue)",
            "downloadCellular=\(downloadOverCellular)", "removeFinished=\(removeFinished.rawValue)",
            "sleepMinutes=\(sleepTimerMinutes)", "sleepFade=\(sleepTimerFade)", "shakeToExtend=\(shakeToExtend)", "sleepChime=\(sleepChime)", "sleepRewind=\(sleepRewind)",
            "autoSleep=\(autoSleepTimer)",
            "appearance=\(appearance.rawValue)", "lightTheme=\(lightThemeID)", "darkTheme=\(darkThemeID)", "font=\(fontChoice.rawValue)", "homeShowsFinished=\(homeShowsFinished)",
            "home=\(homeLayout.shown(offline: false).map(\.rawValue).joined(separator: ","))",
        ]
    }
}

extension RemoveFinished: Identifiable {
    public var id: String { rawValue }
    var label: String {
        switch self {
        case .never: "Never"
        case .immediately: "Immediately"
        case .afterOneDay: "After 1 Day"
        case .afterSevenDays: "After 7 Days"
        }
    }
}
