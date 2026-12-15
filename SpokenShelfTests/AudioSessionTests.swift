import AVFoundation
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Stands in for the system's audio session and notes each call, and
/// whether it came on the main thread.
private final class RecordingAudioSession: AudioSessionControl, @unchecked Sendable {
    enum Request: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode)
        case active(Bool, AVAudioSession.SetActiveOptions)
    }

    struct Call: Equatable {
        let request: Request
        let onMainThread: Bool
    }

    private let lock = NSLock()
    private var recorded: [Call] = []

    var calls: [Call] { lock.withLock { recorded } }

    func reset() { lock.withLock { recorded.removeAll() } }

    private func note(_ request: Request) {
        let call = Call(request: request, onMainThread: Thread.isMainThread)
        lock.withLock { recorded.append(call) }
    }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     policy: AVAudioSession.RouteSharingPolicy, options: AVAudioSession.CategoryOptions) throws {
        note(.category(category, mode))
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        note(.active(active, options))
    }
}

/// Setting up and making the audio session active can take seconds, so
/// none of it may hold the main thread; and it must still happen in the
/// order the player asked for it.
@MainActor
final class AudioSessionTests: XCTestCase {
    private var system: RecordingAudioSession!
    private var original: (any AudioSessionControl)!
    private var tempDir: URL!
    private var engine: PlayerEngine?

    override func setUp() async throws {
        system = RecordingAudioSession()
        original = AudioSession.control
        AudioSession.control = system
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        if let engine {
            engine.teardown()
            await engine.waitForPendingServerCalls()
            self.engine = nil
        }
        await settle()
        AudioSession.control = original
        OfflineURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Waits for the calls already handed to the system to be made.
    private func settle() async {
        await withCheckedContinuation { done in AudioSession.queue.async { done.resume() } }
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    private func makeEngine() throws -> PlayerEngine {
        let created = try StubbedStream.engine(progress: tempDir)
        engine = created
        return created
    }

    func testPlaybackSetupHappensOffTheMainThread() async {
        AudioSession.configureForPlayback()
        await settle()

        XCTAssertEqual(system.calls, [
            .init(request: .category(.playback, .spokenAudio), onMainThread: false),
            .init(request: .active(true, []), onMainThread: false),
        ])
    }

    func testStoppingHappensOffTheMainThread() async {
        AudioSession.deactivate()
        await settle()

        XCTAssertEqual(system.calls, [
            .init(request: .active(false, [.notifyOthersOnDeactivation]), onMainThread: false),
        ])
    }

    /// A stop still waiting its turn when playback is asked for again is
    /// dropped: made late, it would cut off the audio that has started.
    func testPlayingAgainBeforeAStopIsMadeDropsTheStop() async {
        AudioSession.deactivate()
        AudioSession.configureForPlayback()
        await settle()

        XCTAssertEqual(system.calls, [
            .init(request: .category(.playback, .spokenAudio), onMainThread: false),
            .init(request: .active(true, []), onMainThread: false),
        ])
    }

    func testLoadingDoesNotActivateAndPausingDeactivatesUntilExplicitPlay() async throws {
        let engine = try makeEngine()
        await engine.load(item: StubbedStream.book())
        await settle()
        XCTAssertEqual(system.calls, [], "loading a book into .ready must not activate the audio session")

        engine.play()
        await settle()
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(system.calls.map(\.request), [
            .category(.playback, .spokenAudio),
            .active(true, []),
        ])

        system.reset()
        engine.pause()
        await settle()
        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(system.calls.map(\.request), [
            .active(false, [.notifyOthersOnDeactivation]),
        ])

        system.reset()
        engine.play()
        await settle()
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(system.calls.map(\.request), [
            .category(.playback, .spokenAudio),
            .active(true, []),
        ])
    }

    func testRouteLossWhilePlayingPausesAndDeactivatesAudioSession() async throws {
        let engine = try makeEngine()
        await engine.load(item: StubbedStream.book())
        engine.play()
        await settle()
        system.reset()

        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
        )
        await eventually("route loss pauses playback") { engine.state == .paused }
        await settle()

        XCTAssertEqual(system.calls.map(\.request), [
            .active(false, [.notifyOthersOnDeactivation]),
        ])
    }

    func testInterruptionWhilePlayingDeactivatesAndResumesOnShouldResume() async throws {
        let engine = try makeEngine()
        await engine.load(item: StubbedStream.book())
        engine.play()
        await settle()
        system.reset()

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await eventually("interruption pauses playback") { engine.state == .paused }
        await settle()
        XCTAssertEqual(system.calls.map(\.request), [
            .active(false, [.notifyOthersOnDeactivation]),
        ])

        system.reset()
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )
        await eventually("interruption end resumes playback") { engine.isPlaying }
        await settle()
        XCTAssertEqual(system.calls.map(\.request), [
            .category(.playback, .spokenAudio),
            .active(true, []),
        ])
    }

    func testInterruptionWhilePausedNeverResumesOrActivatesAudioSession() async throws {
        let engine = try makeEngine()
        await engine.load(item: StubbedStream.book())
        engine.play()
        engine.pause()
        await settle()
        system.reset()

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )
        try await Task.sleep(for: .milliseconds(100))
        await settle()

        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(system.calls, [], "paused book must not resume or activate the audio session after interruption")
    }

    func testRouteLossDuringInterruptionPreventsResumeWhenInterruptionEnds() async throws {
        let engine = try makeEngine()
        await engine.load(item: StubbedStream.book())
        engine.play()
        await settle()

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await eventually("interruption pauses playback") { engine.state == .paused }
        await settle()
        system.reset()

        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
        )
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )
        try await Task.sleep(for: .milliseconds(100))
        await settle()

        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(system.calls, [], "must not resume through speaker after headphones went away during interruption")
    }

    func testPausedPlayerDoesNotReactivateOnSyncLiveUpdateRouteChangeOrMediaServicesReset() async throws {
        let didBecomeActive = Notification.Name("AudioSessionTests.didBecomeActive.\(UUID().uuidString)")
        let didEnterBackground = Notification.Name("AudioSessionTests.didEnterBackground.\(UUID().uuidString)")
        let lifecycle = AppLifecycle(didBecomeActive: didBecomeActive, didEnterBackground: didEnterBackground, willTerminate: nil)

        let clip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        let base = try makeEngine()
        base.teardown()
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "access-token-value")
        let engine = PlayerEngine(
            service: { LibraryService(client: client) },
            tokenProvider: { "access-token-value" },
            deviceID: "d",
            deviceModel: "iPhone",
            lifecycle: lifecycle
        )
        engine.progressStore = PlaybackProgressStore(directory: tempDir)
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { _ in clip }
        self.engine = engine

        await engine.load(item: StubbedStream.book())
        engine.play()
        await settle()
        engine.pause()
        await engine.waitForPendingServerCalls()
        await settle()
        system.reset()

        // Background sync updating progress while paused.
        let newer = MediaProgress(
            id: "p", libraryItemId: "book-1", episodeId: nil, duration: 224,
            progress: 0.5, currentTime: 112, isFinished: false,
            lastUpdate: PlaybackProgressStore.nowMillis() + 60_000
        )
        engine.adopt(serverProgress: newer)

        // Live metadata update while paused.
        let renamed = try JSONDecoder().decode(
            LibraryItem.self,
            from: Data(#"{"id": "book-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Renamed"}, "duration": 224}}"#.utf8)
        )
        engine.loadedBookChanged(renamed)

        // Route changes, foreground return, and media-services reset while paused.
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue]
        )
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
        )
        NotificationCenter.default.post(name: didBecomeActive, object: nil)
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

        try await Task.sleep(for: .milliseconds(150))
        await settle()

        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(system.calls, [], "paused player must not re-activate the audio session on background/system events")

        // Explicit play after media-services reset still re-activates and plays cleanly.
        engine.play()
        await settle()
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(system.calls.map(\.request), [
            .category(.playback, .spokenAudio),
            .active(true, []),
        ])
    }

    func testEndOfBookDeactivatesAudioSession() async throws {
        let shortClip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sleep-chime", withExtension: "m4a"))
        OfflineURLProtocol.handler = { request in
            let path = request.url?.pathComponents ?? []
            guard path.count > 3, path[2] == "items" else { return (200, Data("{}".utf8)) }
            if path.last == "play" {
                return (200, Data("""
                {"id": "s1", "libraryItemId": "\(path[3])", "displayTitle": "Short", "duration": 2.2, "playMethod": 0,
                 "serverVersion": "2.38.0", "currentTime": 0,
                 "audioTracks": [{"index": 1, "duration": 2.2, "contentUrl": "/api/items/\(path[3])/file/1", "startOffset": 0}]}
                """.utf8))
            }
            return (200, Data(#"{"id": "short-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Short"}, "duration": 2.2}}"#.utf8))
        }
        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        let engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone")
        engine.progressStore = PlaybackProgressStore(directory: tempDir)
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { _ in shortClip }
        self.engine = engine

        let item = try JSONDecoder().decode(
            LibraryItem.self,
            from: Data(#"{"id": "short-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Short"}, "duration": 2.2}}"#.utf8)
        )
        var finished = false
        engine.onBookFinished = { _ in finished = true }

        await engine.load(item: item)
        engine.seek(to: 1.8)
        engine.play()
        await settle()
        system.reset()

        await eventually("book plays to its end") { finished }
        await settle()

        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(system.calls.map(\.request), [
            .active(false, [.notifyOthersOnDeactivation]),
        ])
    }

    func testSleepTimerChimeKeepsSessionActiveUntilChimeFinishesThenDeactivates() async throws {
        let engine = try makeEngine()
        let chime = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sleep-chime", withExtension: "m4a"))
        engine.sleepChimeURL = chime
        let timer = SleepTimer()
        timer.chimeEnabled = true
        engine.sleepTimer = timer

        await engine.load(item: StubbedStream.book())
        engine.play()
        await settle()
        system.reset()

        timer.fire()
        await settle()
        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(system.calls, [], "audio session must stay active while sleep chime plays")

        await eventually("audio session deactivates after chime finishes") {
            self.system.calls.map(\.request) == [.active(false, [.notifyOthersOnDeactivation])]
        }
    }

    func testEndOfBookHoldsBackgroundTaskAndKeepsAudioSessionActiveWhenAutoAdvancing() async throws {
        let shortClip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sleep-chime", withExtension: "m4a"))
        let longClip = try XCTUnwrap(Bundle.main.url(forResource: "demo-audio-pride-and-prejudice", withExtension: "m4a"))
        OfflineURLProtocol.handler = { request in
            let path = request.url?.pathComponents ?? []
            guard path.count > 3, path[2] == "items" else { return (200, Data("{}".utf8)) }
            let id = path[3]
            let duration = id == "short-1" ? 2.2 : 224.0
            if path.last == "play" {
                return (200, Data("""
                {"id": "s-\(id)", "libraryItemId": "\(id)", "displayTitle": "\(id)", "duration": \(duration), "playMethod": 0,
                 "serverVersion": "2.38.0", "currentTime": 0,
                 "audioTracks": [{"index": 1, "duration": \(duration), "contentUrl": "/api/items/\(id)/file/1", "startOffset": 0}]}
                """.utf8))
            }
            return (200, Data(#"{"id": "\#(id)", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-\#(id)", "metadata": {"title": "\#(id)"}, "duration": \#(duration)}}"#.utf8))
        }

        var events: [String] = []
        var activeTasks = 0
        let lifecycle = AppLifecycle(
            didBecomeActive: Notification.Name("AudioSessionTests.active.\(UUID().uuidString)"),
            didEnterBackground: Notification.Name("AudioSessionTests.bg.\(UUID().uuidString)"),
            willTerminate: nil,
            beginBackgroundTask: { name in
                activeTasks += 1
                events.append("begin:\(name)")
                var ended = false
                return {
                    guard !ended else { return }
                    ended = true
                    activeTasks -= 1
                    events.append("end:\(name)")
                }
            }
        )

        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        let engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone", lifecycle: lifecycle)
        engine.progressStore = PlaybackProgressStore(directory: tempDir)
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { url in url.path.contains("/s-short-1/") ? shortClip : longClip }
        self.engine = engine

        let book1 = try JSONDecoder().decode(
            LibraryItem.self,
            from: Data(#"{"id": "short-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-1", "metadata": {"title": "Short"}, "duration": 2.2}}"#.utf8)
        )
        let book2 = try JSONDecoder().decode(
            LibraryItem.self,
            from: Data(#"{"id": "next-2", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-2", "metadata": {"title": "Next"}, "duration": 224}}"#.utf8)
        )

        var activeDuringLoad = false
        var activeAfterPlay = false
        engine.onBookFinished = { [weak engine] finished in
            guard let engine, finished.id == "short-1" else { return }
            activeDuringLoad = activeTasks == 1
            events.append("load-next")
            await engine.load(item: book2)
            engine.play()
            activeAfterPlay = activeTasks == 1
            events.append("started-next")
        }

        await engine.load(item: book1)
        engine.seek(to: 1.8)
        engine.play()
        await settle()
        system.reset()

        await eventually("next book auto-advances and ends background task") {
            engine.loadedItem?.id == "next-2" && engine.isPlaying && activeTasks == 0 && events.contains("end:EndOfBookTransition")
        }
        await settle()

        XCTAssertTrue(activeDuringLoad, "background task must already be active when loading the next book")
        XCTAssertTrue(activeAfterPlay, "background task must remain active until after next book begins playing")
        XCTAssertEqual(events, ["begin:EndOfBookTransition", "load-next", "started-next", "end:EndOfBookTransition"])
        XCTAssertFalse(
            system.calls.contains { if case .active(false, _) = $0.request { true } else { false } },
            "audio session must stay active while transitioning directly to the next book: \(system.calls)"
        )
    }

    func testEndOfBookDeactivatesAudioSessionAndEndsBackgroundTaskWhenAutoAdvanceFails() async throws {
        let shortClip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sleep-chime", withExtension: "m4a"))
        OfflineURLProtocol.handler = { request in
            let path = request.url?.pathComponents ?? []
            guard path.count > 3, path[2] == "items" else { return (200, Data("{}".utf8)) }
            let id = path[3]
            if id == "broken-2", path.last == "play" {
                return (500, Data("server error".utf8))
            }
            if path.last == "play" {
                return (200, Data("""
                {"id": "s1", "libraryItemId": "\(id)", "displayTitle": "Short", "duration": 2.2, "playMethod": 0,
                 "serverVersion": "2.38.0", "currentTime": 0,
                 "audioTracks": [{"index": 1, "duration": 2.2, "contentUrl": "/api/items/\(id)/file/1", "startOffset": 0}]}
                """.utf8))
            }
            return (200, Data(#"{"id": "\#(id)", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m", "metadata": {"title": "Short"}, "duration": 2.2}}"#.utf8))
        }

        var activeTasks = 0
        var endedTasks = 0
        let lifecycle = AppLifecycle(
            didBecomeActive: Notification.Name("AudioSessionTests.active.\(UUID().uuidString)"),
            didEnterBackground: Notification.Name("AudioSessionTests.bg.\(UUID().uuidString)"),
            willTerminate: nil,
            beginBackgroundTask: { _ in
                activeTasks += 1
                var ended = false
                return {
                    guard !ended else { return }
                    ended = true
                    activeTasks -= 1
                    endedTasks += 1
                }
            }
        )

        let client = offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t")
        let engine = PlayerEngine(service: { LibraryService(client: client) }, tokenProvider: { "t" }, deviceID: "d", deviceModel: "iPhone", lifecycle: lifecycle)
        engine.progressStore = PlaybackProgressStore(directory: tempDir)
        engine.pauseMarker = PauseMarker(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        engine.localURLResolver = { _ in shortClip }
        self.engine = engine

        let book1 = try JSONDecoder().decode(
            LibraryItem.self,
            from: Data(#"{"id": "short-1", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-1", "metadata": {"title": "Short"}, "duration": 2.2}}"#.utf8)
        )
        let broken = try JSONDecoder().decode(
            LibraryItem.self,
            from: Data(#"{"id": "broken-2", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": {"id": "m-2", "metadata": {"title": "Broken"}, "duration": 224}}"#.utf8)
        )

        engine.onBookFinished = { [weak engine] _ in
            await engine?.load(item: broken)
        }

        await engine.load(item: book1)
        engine.seek(to: 1.8)
        engine.play()
        await settle()
        system.reset()

        await eventually("failed auto-advance releases background task and deactivates session") {
            endedTasks == 1 && !engine.isPlaying && self.system.calls.contains {
                if case .active(false, [.notifyOthersOnDeactivation]) = $0.request { true } else { false }
            }
        }
        XCTAssertEqual(activeTasks, 0)
    }

    func testAppSynthesizedSleepChimeLoadsCleanlyWithoutBundledAudio() throws {
        XCTAssertNil(Bundle.main.url(forResource: "sleep-chime", withExtension: "m4a"), "sleep-chime.m4a stays out of the app bundle")
        try? FileManager.default.removeItem(at: SleepChime.fileURL)

        let model = AppModel(isDemo: true)
        defer { model.player.teardown() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: SleepChime.fileURL.path), "chime WAV is synthesized lazily, not at launch")

        let url = try XCTUnwrap(model.player.sleepChimeURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let player = try AVAudioPlayer(contentsOf: url)
        XCTAssertEqual(player.duration, 2.2, accuracy: 0.05)
        XCTAssertTrue(player.prepareToPlay())
    }
}
