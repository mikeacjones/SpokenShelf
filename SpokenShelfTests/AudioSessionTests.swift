import AVFoundation
import XCTest
@testable import ShelfCore

/// Stands in for the system's audio session and notes each call, and
/// whether it came on the main thread.
private final class RecordingAudioSession: AudioSessionControl, @unchecked Sendable {
    enum Request: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode)
        case active(Bool)
    }

    struct Call: Equatable {
        let request: Request
        let onMainThread: Bool
    }

    private let lock = NSLock()
    private var recorded: [Call] = []

    var calls: [Call] { lock.withLock { recorded } }

    private func note(_ request: Request) {
        let call = Call(request: request, onMainThread: Thread.isMainThread)
        lock.withLock { recorded.append(call) }
    }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     policy: AVAudioSession.RouteSharingPolicy, options: AVAudioSession.CategoryOptions) throws {
        note(.category(category, mode))
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        note(.active(active))
    }
}

/// Setting up and making the audio session active can take seconds, so
/// none of it may hold the main thread; and it must still happen in the
/// order the player asked for it.
@MainActor
final class AudioSessionTests: XCTestCase {
    private var system: RecordingAudioSession!
    private var original: (any AudioSessionControl)!

    override func setUp() async throws {
        system = RecordingAudioSession()
        original = AudioSession.control
        AudioSession.control = system
    }

    override func tearDown() async throws {
        AudioSession.control = original
    }

    /// Waits for the calls already handed to the system to be made.
    private func settle() async {
        await withCheckedContinuation { done in AudioSession.queue.async { done.resume() } }
    }

    func testPlaybackSetupHappensOffTheMainThread() async {
        AudioSession.configureForPlayback()
        await settle()

        XCTAssertEqual(system.calls, [
            .init(request: .category(.playback, .spokenAudio), onMainThread: false),
            .init(request: .active(true), onMainThread: false),
        ])
    }

    func testStoppingHappensOffTheMainThread() async {
        AudioSession.deactivate()
        await settle()

        XCTAssertEqual(system.calls, [.init(request: .active(false), onMainThread: false)])
    }

    /// A stop still waiting its turn when playback is asked for again is
    /// dropped: made late, it would cut off the audio that has started.
    func testPlayingAgainBeforeAStopIsMadeDropsTheStop() async {
        AudioSession.deactivate()
        AudioSession.configureForPlayback()
        await settle()

        XCTAssertEqual(system.calls, [
            .init(request: .category(.playback, .spokenAudio), onMainThread: false),
            .init(request: .active(true), onMainThread: false),
        ])
    }
}
