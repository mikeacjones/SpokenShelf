import Foundation
import Observation

/// What the sleep timer needs from the player. `PlayerEngine` conforms;
/// tests use a fake.
@MainActor
public protocol SleepTimerHost: AnyObject {
    var currentTime: Double { get }
    var duration: Double { get }
    var isPlaying: Bool { get }
    var playbackRate: Float { get }
    /// Where the chapter `count` chapters after the current one ends, in
    /// book time: 0 is the current chapter. Past the last chapter it is the
    /// last chapter's end; nil when the book has no chapters.
    func chapterEnd(after count: Int) -> Double?
    func sleepTimerPause()
    func sleepTimerResume()
    func setFadeVolume(_ volume: Float)
    func seek(to seconds: Double, cause: SeekCause)
    /// Plays the short chime that marks the timer stopping playback.
    func playSleepChime()
}

/// Detects a deliberate shake. Behind a protocol so tests can fake it.
@MainActor
public protocol ShakeDetecting: AnyObject {
    var onShake: (() -> Void)? { get set }
    func start()
    func stop()
}

extension SleepTimerHost {
    public var currentChapterEnd: Double? { chapterEnd(after: 0) }
}

/// The sleep timer: a clock-based deadline (right after the app was
/// suspended), the end of this or a later chapter, or end of book; a fade over the last 30
/// seconds; shake to extend; and an optional nightly automatic start.
@Observable
@MainActor
public final class SleepTimer {
    public enum Mode: Equatable {
        case off
        case duration(deadline: Date, minutes: Int)
        /// Stops at the end of a chapter: this one when `left` is 1, the
        /// next when it is 2, and so on.
        case chapters(left: Int)
        case endOfBook
    }

    /// Nightly automatic sleep timer schedule: arms a duration timer when
    /// playback starts or resumes inside the window, unless a timer is
    /// already active.
    public struct AutoStart: Equatable, Sendable {
        public var enabled: Bool
        public var startMinute: Int
        public var endMinute: Int
        public var minutes: Int

        public init(enabled: Bool = false, startMinute: Int = 22 * 60, endMinute: Int = 6 * 60, minutes: Int = 30) {
            self.enabled = enabled
            self.startMinute = startMinute
            self.endMinute = endMinute
            self.minutes = minutes
        }
    }

    public static let chapterCountRange = 1...9

    public static let fadeDuration: Double = 30
    public static let shakeWindowBeforeEnd: TimeInterval = 60
    public static let shakeWindowAfterStop: TimeInterval = 120

    public private(set) var mode: Mode = .off
    /// When the timer last stopped playback; opens the after-stop shake
    /// window and tells Up Next not to continue.
    public private(set) var stoppedAt: Date?
    /// Bumped whenever the whole-second countdown changes while a timer runs,
    /// so the remaining-time label refreshes at most once per second.
    public private(set) var tickCount = 0
    @ObservationIgnored private var lastTickSecond: Int?

    @ObservationIgnored public weak var host: SleepTimerHost?
    @ObservationIgnored private let shake: ShakeDetecting?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var fadeStartPosition: Double?
    /// The end of the chapter playback was last seen in, while counting
    /// chapters. A different end at the next tick means playback crossed
    /// into another chapter; a seek clears it, so a jump is never counted.
    @ObservationIgnored private var trackedChapterEnd: Double?
    /// Where playback was at the last check, to tell running into the
    /// next chapter from landing in it by a jump.
    @ObservationIgnored private var trackedPosition: Double?
    /// The furthest playback can run between two checks and still count
    /// as having played through a chapter's end.
    static let longestStepBetweenChecks: Double = 15
    @ObservationIgnored private var lastMinutes = 30
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored public var fadeEnabled = true
    @ObservationIgnored public var shakeEnabled = true {
        // Turned on in the two minutes after a stop, nothing ticks to
        // notice it.
        didSet { if shakeEnabled != oldValue { listenForShakeOnlyWhileItCounts() } }
    }
    @ObservationIgnored public var onExtended: (() -> Void)?
    /// A chime as playback stops, so the silence is not taken for a fault.
    @ObservationIgnored public var chimeEnabled = false
    /// How much further back than the stopping point to go when the timer
    /// stops playback, for the listener who fell asleep before it ended.
    /// Zero goes back only to where the fade began.
    @ObservationIgnored public var rewindAfterSleep: TimeInterval = 0
    @ObservationIgnored public var autoStart = AutoStart()
    /// Where playback stopped before `rewindAfterSleep` was applied. A
    /// listener who resumes inside the after-stop window was awake, and
    /// goes back here.
    @ObservationIgnored private var positionBeforeRewind: Double?

    /// - Parameter shake: Nil where no shake is listened for (iPad and Apple Watch).
    public init(shake: ShakeDetecting? = nil, now: @escaping () -> Date = Date.init, calendar: Calendar = .current) {
        self.shake = shake
        self.now = now
        self.calendar = calendar
        shake?.onShake = { [weak self] in self?.handleShake() }
    }

    public var supportsShake: Bool { shake != nil }

    public var isActive: Bool { mode != .off }

    /// Seconds of audio left before the timer stops playback, in wall
    /// time (book time divided by the playback rate for chapter and book
    /// modes).
    public var remaining: TimeInterval? {
        guard let host else { return nil }
        let rate = Double(max(host.playbackRate, 0.1))
        switch mode {
        case .off: return nil
        case .duration(let deadline, _): return max(deadline.timeIntervalSince(now()), 0)
        case .chapters(let left): return host.chapterEnd(after: left - 1).map { max(($0 - host.currentTime) / rate, 0) }
        case .endOfBook: return max((host.duration - host.currentTime) / rate, 0)
        }
    }

    /// Whether a timer stopped playback recently enough that Up Next must
    /// not start the next book.
    public func endedPlaybackRecently(within seconds: TimeInterval = 5) -> Bool {
        guard let stoppedAt else { return false }
        return now().timeIntervalSince(stoppedAt) < seconds
    }

    // MARK: Control

    public func start(minutes: Int) {
        guard minutes > 0 else { return cancel() }
        lastMinutes = minutes
        begin(.duration(deadline: now().addingTimeInterval(Double(minutes) * 60), minutes: minutes))
    }

    public func startEndOfChapter() { start(chapters: 1) }

    /// Stops at the end of the chapter `chapters` from now, counting this
    /// one: 1 is the end of the current chapter.
    public func start(chapters: Int) {
        if let host, host.currentChapterEnd == nil { return }
        let range = Self.chapterCountRange
        var count = min(max(chapters, range.lowerBound), range.upperBound)
        // No more than the book has left: asking for five in the last
        // chapter is the end of this chapter, and is shown as that.
        if let host {
            count = min(count, availableChapters(on: host, upTo: count))
        }
        begin(.chapters(left: count))
        trackedChapterEnd = host?.chapterEnd(after: 0)
        trackedPosition = host?.currentTime
    }

    private func availableChapters(on host: SleepTimerHost, upTo limit: Int) -> Int {
        var available = 1
        while available < limit,
              let next = host.chapterEnd(after: available),
              let before = host.chapterEnd(after: available - 1),
              next > before {
            available += 1
        }
        return available
    }

    /// The player finished loading a book. Reconciles an active chapter
    /// timer against the loaded book's chapters, clearing it when the book
    /// has none instead of leaving it permanently armed without firing.
    public func playerDidLoadBook() {
        guard case .chapters(let left) = mode, let host else { return }
        guard host.currentChapterEnd != nil else {
            cancel()
            return
        }
        let clamped = min(left, availableChapters(on: host, upTo: left))
        if clamped != left { mode = .chapters(left: clamped) }
        trackedChapterEnd = host.chapterEnd(after: 0)
        trackedPosition = host.currentTime
    }

    /// How many chapter ends are left before the timer stops playback, or
    /// nil in any other mode.
    public var chaptersLeft: Int? {
        if case .chapters(let left) = mode { return left }
        return nil
    }

    /// The player moved the position by a seek: the chapter it lands in is
    /// not one that was listened through, so it is not counted off.
    /// It also means the listener has chosen a position since the timer
    /// stopped playback, which the timer must not then undo.
    public func playerDidSeek() {
        trackedChapterEnd = nil
        trackedPosition = nil
        // A fade that had begun was for the place just left: where it
        // began is not where to return to from here.
        if fadeStartPosition != nil {
            fadeStartPosition = nil
            restoreVolume()
        }
        lastTickSecond = nil
        positionBeforeRewind = nil
    }
    public func startEndOfBook() { begin(.endOfBook) }

    public func cancel() {
        restoreVolume()
        mode = .off
        fadeStartPosition = nil
        trackedChapterEnd = nil
        lastTickSecond = nil
        ticker?.cancel()
        ticker = nil
        listenForShakeOnlyWhileItCounts()
    }

    private func begin(_ newMode: Mode) {
        // Setting a new timer just after one stopped playback is being
        // awake, the same as pressing play.
        undoRewindIfAwake()
        restoreVolume()
        fadeStartPosition = nil
        trackedChapterEnd = nil
        lastTickSecond = nil
        stoppedAt = nil
        mode = newMode
        startTicker()
        listenForShakeOnlyWhileItCounts()
    }

    /// Arms the automatic timer when playback starts or resumes inside
    /// the configured nightly window, unless a timer is already set.
    private func armIfInWindow() {
        guard autoStart.enabled, mode == .off,
              Self.isInWindow(now(), start: autoStart.startMinute, end: autoStart.endMinute, calendar: calendar)
        else { return }
        start(minutes: autoStart.minutes)
    }

    /// True when `date` falls between two times of day; the window may
    /// cross midnight (22:00 to 06:00).
    public static func isInWindow(_ date: Date, start: Int, end: Int, calendar: Calendar = .current) -> Bool {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        if start == end { return false }
        return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
    }

    // MARK: Ticking

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                let interval: Duration = if let self, let rem = self.remaining, rem > Self.fadeDuration + 1 {
                    .seconds(1)
                } else {
                    .milliseconds(250)
                }
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    /// Checks the deadline. Called by the ticker, by the player's time
    /// observer, and when the app becomes active, so it is right after a
    /// suspension.
    public func tick() {
        guard let host else { return }
        listenForShakeOnlyWhileItCounts()
        if countOffChapter(host) { return }
        guard let remaining else { return }
        let wholeSecond = Int(remaining.rounded(.down))
        if wholeSecond != lastTickSecond {
            lastTickSecond = wholeSecond
            tickCount &+= 1
        }
        guard host.isPlaying else { return }
        if fadeEnabled, remaining <= Self.fadeDuration {
            if fadeStartPosition == nil { fadeStartPosition = host.currentTime }
            host.setFadeVolume(Float(max(remaining / Self.fadeDuration, 0)))
        }
        if remaining <= 0.05 { fire() }
    }

    /// While counting chapters: notices that playback has run into the
    /// next chapter and counts one off. True when that ended the timer,
    /// which happens if the last chapter's end slipped past between ticks
    /// (at high speed a tick can straddle it).
    private func countOffChapter(_ host: SleepTimerHost) -> Bool {
        guard case .chapters(let left) = mode else { return false }
        let end = host.chapterEnd(after: 0)
        let position = host.currentTime
        let before = trackedPosition
        defer { trackedChapterEnd = end; trackedPosition = position }
        guard host.isPlaying, let tracked = trackedChapterEnd, let end, end > tracked, position >= tracked else { return false }
        // Played through, not jumped over: the last check was just short
        // of the chapter's end.
        guard let before, before < tracked, position - before <= Self.longestStepBetweenChecks else { return false }
        if left <= 1 {
            fire(at: tracked)
            return true
        }
        mode = .chapters(left: left - 1)
        return false
    }

    /// The player reached a file boundary: stop there if it is where the
    /// timer ends (end of chapter that is also the end of a file).
    public func shouldStop(atBookTime time: Double) -> Bool {
        guard let host else { return false }
        switch mode {
        case .chapters(let left):
            // An earlier chapter ending on a file boundary is counted off
            // by the next tick, once playback is in the next file.
            guard left <= 1, let end = host.currentChapterEnd else { return false }
            return abs(end - time) < 1
        case .endOfBook:
            return time >= host.duration - 1
        default:
            return false
        }
    }

    public func fire() { fire(at: nil) }

    /// Stops playback. `boundary` is where it should have stopped when
    /// that point has already been passed.
    private func fire(at boundary: Double?) {
        guard let host else { return }
        // Resume at the last point clearly heard: where the fade began,
        // or the boundary that was overrun.
        let stopPoint = min(fadeStartPosition ?? boundary ?? host.currentTime, host.currentTime)
        host.sleepTimerPause()
        restoreVolume()
        if chimeEnabled { host.playSleepChime() }
        if rewindAfterSleep > 0 {
            // A jump the listener can see in Position History and undo.
            // Remembered after the seek: any other seek forgets it.
            host.seek(to: max(stopPoint - rewindAfterSleep, 0), cause: .sleepTimer)
            positionBeforeRewind = stopPoint
        } else if stopPoint < host.currentTime {
            positionBeforeRewind = nil
            host.seek(to: stopPoint, cause: .reload)
        }
        mode = .off
        fadeStartPosition = nil
        trackedChapterEnd = nil
        lastTickSecond = nil
        stoppedAt = now()
        ticker?.cancel()
        ticker = nil
        listenForShakeOnlyWhileItCounts()
        scheduleShakeWindowClose()
    }

    private func restoreVolume() {
        host?.setFadeVolume(1)
    }

    // MARK: Shake

    @ObservationIgnored private var isListeningForShake = false

    /// A shake counts in the last minute before the timer stops and for
    /// two minutes after. The accelerometer, thirty readings a second,
    /// used to run for the whole of the timer: half an hour of it for
    /// the three minutes in which it could matter.
    private func listenForShakeOnlyWhileItCounts() {
        let counts = supportsShake && shakeEnabled && (inBeforeEndWindow || inAfterStopWindow)
        guard counts != isListeningForShake else { return }
        isListeningForShake = counts
        if counts { shake?.start() } else { shake?.stop() }
    }

    private var inAfterStopWindow: Bool {
        guard let stoppedAt else { return false }
        return now().timeIntervalSince(stoppedAt) <= Self.shakeWindowAfterStop
    }

    private var inBeforeEndWindow: Bool {
        guard let remaining else { return false }
        return remaining <= Self.shakeWindowBeforeEnd
    }

    /// Adds the default duration again, within the last minute or the two
    /// minutes after the timer stopped playback.
    public func handleShake() {
        guard supportsShake, shakeEnabled, inBeforeEndWindow || inAfterStopWindow else { return }
        let resume = mode == .off
        start(minutes: lastMinutes)
        if resume { host?.sleepTimerResume() }
        onExtended?()
    }

    /// The player is about to resume. True when the timer has already put
    /// the position where the resume should start (so the player's own
    /// rewind after a pause is not added on top): back at the stopping
    /// point if the listener was plainly awake, or left at the rewound
    /// position if they come back later. Also arms the automatic sleep
    /// timer when resuming inside its configured window.
    public func playerWillResume() -> Bool {
        let placed: Bool
        if positionBeforeRewind != nil {
            undoRewindIfAwake()
            positionBeforeRewind = nil
            placed = true
        } else {
            placed = false
        }
        armIfInWindow()
        return placed
    }

    private func undoRewindIfAwake() {
        guard let position = positionBeforeRewind, inAfterStopWindow else { return }
        positionBeforeRewind = nil
        host?.seek(to: position, cause: .reload)
    }

    private func scheduleShakeWindowClose() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.shakeWindowAfterStop + 1))
            guard let self, self.mode == .off else { return }
            self.listenForShakeOnlyWhileItCounts()
        }
    }

    public func setDefaultMinutes(_ minutes: Int) {
        if minutes > 0 { lastMinutes = minutes }
    }
}
