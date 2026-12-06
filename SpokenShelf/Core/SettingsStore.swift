import Foundation
import Observation
import ShelfCore

/// Every user setting, with the defaults from the redesign. Values live in
/// UserDefaults under `settings.v2.*`; secrets (custom headers) live in the
/// Keychain, see `ServerConfigStore`.
@Observable
@MainActor
final class SettingsStore {
    typealias ScrubberScope = ShelfCore.ScrubberScope

    typealias LockScreenButtons = ShelfCore.LockScreenButtons

    typealias NextInSeriesDownload = ShelfCore.NextInSeriesDownload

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
    var appearance: AppearanceMode { didSet { store(appearance.rawValue, Key.appearance) } }
    /// Theme ids; `Theme.systemID` is the system look. One is kept for
    /// each appearance, so following the system switches between them.
    var lightThemeID: String { didSet { store(lightThemeID, Key.lightTheme) } }
    var darkThemeID: String { didSet { store(darkThemeID, Key.darkTheme) } }
    var fontChoice: FontChoice {
        didSet {
            AppFontState.shared.face = fontChoice.faceNames.first
            store(fontChoice.rawValue, Key.fontChoice)
        }
    }

    /// Which Home sections show and in what order.
    var homeLayout: HomeLayout {
        didSet { if let data = try? JSONEncoder().encode(homeLayout) { store(data, Key.homeLayout) } }
    }

    /// Off by default: Home is for what to listen to next, so Recently
    /// Added and Downloaded leave out books already finished.
    var homeShowsFinished: Bool { didSet { store(homeShowsFinished, Key.homeShowsFinished) } }
    /// Home's shelves as rows, one book to a line, instead of covers
    /// side by side.
    var homeShowsList: Bool { didSet { store(homeShowsList, Key.homeShowsList) } }

    /// The theme to draw with in the given appearance; `nil` is the
    /// system look.
    func theme(dark: Bool) -> Theme? {
        Theme.named(dark ? darkThemeID : lightThemeID, dark: dark)
    }

    // Playback
    var skipBackInterval: Int { didSet { store(skipBackInterval, Key.skipBack) } }
    var skipForwardInterval: Int { didSet { store(skipForwardInterval, Key.skipForward) } }
    var smartRewind: Bool { didSet { store(smartRewind, Key.smartRewind) } }
    var rememberSpeedPerBook: Bool { didSet { store(rememberSpeedPerBook, Key.rememberSpeedPerBook) } }
    var defaultSpeed: Double { didSet { store(defaultSpeed, Key.defaultSpeed) } }
    var scrubberScope: ScrubberScope { didSet { store(scrubberScope.rawValue, Key.scrubberScope) } }
    /// Show time left and lengths as they will take at the playback speed.
    var speedAdjustedTime: Bool { didSet { store(speedAdjustedTime, Key.speedAdjustedTime) } }
    var continueToNextInSeries: Bool { didSet { store(continueToNextInSeries, Key.continueSeries) } }
    /// Resume the last book when CarPlay connects.
    var resumeOnCarPlay: Bool { didSet { store(resumeOnCarPlay, Key.resumeOnCarPlay) } }

    // Lock screen and remotes
    var lockScreenScrubbing: Bool { didSet { store(lockScreenScrubbing, Key.lockScreenScrubbing) } }
    var lockScreenButtons: LockScreenButtons { didSet { store(lockScreenButtons.rawValue, Key.lockScreenButtons) } }
    var headphonePresses: HeadphonePresses { didSet { store(headphonePresses.rawValue, Key.headphonePresses) } }
    /// The master switch: lock screen, Control Center, CarPlay and remotes
    /// offer play/pause only.
    var limitLockScreenControls: Bool { didSet { store(limitLockScreenControls, Key.limitLockScreenControls) } }

    // Downloads
    var autoDownload: Bool { didSet { store(autoDownload, Key.autoDownload) } }
    var nextInSeriesDownload: NextInSeriesDownload { didSet { store(nextInSeriesDownload.rawValue, Key.nextInSeriesDownload) } }
    var downloadOverCellular: Bool { didSet { store(downloadOverCellular, Key.downloadCellular) } }
    var removeFinished: RemoveFinished { didSet { store(removeFinished.rawValue, Key.removeFinished) } }

    // Sleep timer
    var sleepTimerMinutes: Int { didSet { store(sleepTimerMinutes, Key.sleepMinutes) } }
    var sleepTimerFade: Bool { didSet { store(sleepTimerFade, Key.sleepFade) } }
    var shakeToExtend: Bool { didSet { store(shakeToExtend, Key.shakeToExtend) } }
    var sleepChime: Bool { didSet { store(sleepChime, Key.sleepChime) } }
    /// Seconds to go back, beyond where the fade began, when the timer
    /// stops playback. Zero is "Fade Only".
    var sleepRewind: Int { didSet { store(sleepRewind, Key.sleepRewind) } }
    static let sleepRewindOptions: [Int] = [0, 60, 120, 300, 600]
    var autoSleepTimer: Bool { didSet { store(autoSleepTimer, Key.autoSleep) } }
    /// Minutes after midnight.
    var autoSleepStart: Int { didSet { store(autoSleepStart, Key.autoSleepStart) } }
    var autoSleepEnd: Int { didSet { store(autoSleepEnd, Key.autoSleepEnd) } }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        func int(_ key: String, _ fallback: Int) -> Int { defaults.object(forKey: key) as? Int ?? fallback }
        func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
        func double(_ key: String, _ fallback: Double) -> Double { defaults.object(forKey: key) as? Double ?? fallback }
        func string(_ key: String) -> String? { defaults.string(forKey: key) }

        appearance = string(Key.appearance).flatMap(AppearanceMode.init(rawValue:)) ?? .system
        lightThemeID = string(Key.lightTheme) ?? Theme.systemID
        darkThemeID = string(Key.darkTheme) ?? Theme.systemID
        let storedFont = string(Key.fontChoice).flatMap(FontChoice.init(rawValue:)) ?? .standard
        fontChoice = storedFont
        // didSet does not run in init.
        AppFontState.shared.face = storedFont.faceNames.first
        homeLayout = defaults.data(forKey: Key.homeLayout).flatMap { try? JSONDecoder().decode(HomeLayout.self, from: $0) } ?? .standard
        homeShowsFinished = bool(Key.homeShowsFinished, false)
        homeShowsList = bool(Key.homeShowsList, false)
        skipBackInterval = int(Key.skipBack, 15)
        skipForwardInterval = int(Key.skipForward, 30)
        smartRewind = bool(Key.smartRewind, true)
        rememberSpeedPerBook = bool(Key.rememberSpeedPerBook, true)
        defaultSpeed = PlaybackSpeed.clamp(double(Key.defaultSpeed, 1.0))
        scrubberScope = string(Key.scrubberScope).flatMap(ScrubberScope.init(rawValue:)) ?? .chapter
        speedAdjustedTime = bool(Key.speedAdjustedTime, false)
        continueToNextInSeries = bool(Key.continueSeries, true)
        resumeOnCarPlay = bool(Key.resumeOnCarPlay, false)
        lockScreenScrubbing = bool(Key.lockScreenScrubbing, false)
        lockScreenButtons = string(Key.lockScreenButtons).flatMap(LockScreenButtons.init(rawValue:)) ?? .skip
        headphonePresses = string(Key.headphonePresses).flatMap(HeadphonePresses.init(rawValue:)) ?? .skip
        limitLockScreenControls = bool(Key.limitLockScreenControls, false)
        autoDownload = bool(Key.autoDownload, true)
        nextInSeriesDownload = string(Key.nextInSeriesDownload).flatMap(NextInSeriesDownload.init(rawValue:)) ?? .off
        downloadOverCellular = bool(Key.downloadCellular, false)
        removeFinished = string(Key.removeFinished).flatMap(RemoveFinished.init(rawValue:)) ?? .afterOneDay
        sleepTimerMinutes = int(Key.sleepMinutes, 30)
        sleepTimerFade = bool(Key.sleepFade, true)
        sleepChime = bool(Key.sleepChime, false)
        sleepRewind = Self.sleepRewindOptions.contains(int(Key.sleepRewind, 0)) ? int(Key.sleepRewind, 0) : 0
        shakeToExtend = bool(Key.shakeToExtend, true)
        autoSleepTimer = bool(Key.autoSleep, false)
        autoSleepStart = int(Key.autoSleepStart, 22 * 60)
        autoSleepEnd = int(Key.autoSleepEnd, 6 * 60)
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
        let fresh = SettingsStore(defaults: defaults)
        isReloading = true
        if appearance != fresh.appearance { appearance = fresh.appearance }
        if lightThemeID != fresh.lightThemeID { lightThemeID = fresh.lightThemeID }
        if darkThemeID != fresh.darkThemeID { darkThemeID = fresh.darkThemeID }
        if fontChoice != fresh.fontChoice { fontChoice = fresh.fontChoice }
        if homeLayout != fresh.homeLayout { homeLayout = fresh.homeLayout }
        if homeShowsFinished != fresh.homeShowsFinished { homeShowsFinished = fresh.homeShowsFinished }
        if homeShowsList != fresh.homeShowsList { homeShowsList = fresh.homeShowsList }
        if skipBackInterval != fresh.skipBackInterval { skipBackInterval = fresh.skipBackInterval }
        if skipForwardInterval != fresh.skipForwardInterval { skipForwardInterval = fresh.skipForwardInterval }
        if smartRewind != fresh.smartRewind { smartRewind = fresh.smartRewind }
        if rememberSpeedPerBook != fresh.rememberSpeedPerBook { rememberSpeedPerBook = fresh.rememberSpeedPerBook }
        if defaultSpeed != fresh.defaultSpeed { defaultSpeed = fresh.defaultSpeed }
        if scrubberScope != fresh.scrubberScope { scrubberScope = fresh.scrubberScope }
        if speedAdjustedTime != fresh.speedAdjustedTime { speedAdjustedTime = fresh.speedAdjustedTime }
        if continueToNextInSeries != fresh.continueToNextInSeries { continueToNextInSeries = fresh.continueToNextInSeries }
        if resumeOnCarPlay != fresh.resumeOnCarPlay { resumeOnCarPlay = fresh.resumeOnCarPlay }
        if lockScreenScrubbing != fresh.lockScreenScrubbing { lockScreenScrubbing = fresh.lockScreenScrubbing }
        if lockScreenButtons != fresh.lockScreenButtons { lockScreenButtons = fresh.lockScreenButtons }
        if headphonePresses != fresh.headphonePresses { headphonePresses = fresh.headphonePresses }
        if limitLockScreenControls != fresh.limitLockScreenControls { limitLockScreenControls = fresh.limitLockScreenControls }
        if autoDownload != fresh.autoDownload { autoDownload = fresh.autoDownload }
        if nextInSeriesDownload != fresh.nextInSeriesDownload { nextInSeriesDownload = fresh.nextInSeriesDownload }
        if downloadOverCellular != fresh.downloadOverCellular { downloadOverCellular = fresh.downloadOverCellular }
        if removeFinished != fresh.removeFinished { removeFinished = fresh.removeFinished }
        if sleepTimerMinutes != fresh.sleepTimerMinutes { sleepTimerMinutes = fresh.sleepTimerMinutes }
        if sleepTimerFade != fresh.sleepTimerFade { sleepTimerFade = fresh.sleepTimerFade }
        if shakeToExtend != fresh.shakeToExtend { shakeToExtend = fresh.shakeToExtend }
        if sleepChime != fresh.sleepChime { sleepChime = fresh.sleepChime }
        if sleepRewind != fresh.sleepRewind { sleepRewind = fresh.sleepRewind }
        if autoSleepTimer != fresh.autoSleepTimer { autoSleepTimer = fresh.autoSleepTimer }
        if autoSleepStart != fresh.autoSleepStart { autoSleepStart = fresh.autoSleepStart }
        if autoSleepEnd != fresh.autoSleepEnd { autoSleepEnd = fresh.autoSleepEnd }
        isReloading = false
        onChange?()
    }

    /// The settings that follow the listener to their other devices. Not
    /// the download settings: what to download, over which connection and
    /// when to remove it are about this device's storage and data plan.
    static let syncedKeys: [String] = [
        Key.skipBack, Key.skipForward, Key.smartRewind, Key.rememberSpeedPerBook, Key.defaultSpeed, Key.scrubberScope,
        Key.speedAdjustedTime, Key.continueSeries, Key.resumeOnCarPlay, Key.lockScreenScrubbing, Key.lockScreenButtons,
        Key.headphonePresses, Key.limitLockScreenControls,
        Key.sleepMinutes, Key.sleepFade, Key.sleepChime, Key.sleepRewind, Key.shakeToExtend, Key.autoSleep,
        Key.autoSleepStart, Key.autoSleepEnd, Key.appearance, Key.lightTheme, Key.darkTheme, Key.fontChoice,
        Key.homeLayout, Key.homeShowsFinished, Key.homeShowsList,
    ]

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
