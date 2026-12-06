import AVFoundation
import Synchronization

/// The calls `AudioSession` makes on the system's audio session.
protocol AudioSessionControl: AnyObject {
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     policy: AVAudioSession.RouteSharingPolicy, options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AVAudioSession: AudioSessionControl {}

/// Sets the system's audio session up for the player and makes it active
/// or inactive. Each of those calls can block for seconds, so they are
/// made one after another on a queue of their own, never on the main
/// thread; callers return at once, and the calls keep the order they
/// were asked for in. A stop still waiting when playback is asked for
/// again is dropped: by the time it was made the player could already
/// be playing, and it would cut that audio off.
public enum AudioSession {
    /// The system's audio session, or a stand-in under test.
    nonisolated(unsafe) static var control: any AudioSessionControl = AVAudioSession.sharedInstance()
    /// Where every call on the session is made, in the order asked.
    /// Internal so tests can wait for the calls already asked for.
    static let queue = DispatchQueue(label: "AudioSession", qos: .userInitiated)
    /// How many times playback has been asked for; a stop made after a
    /// later request than its own is dropped.
    private static let playbackRequests = Mutex(0)

    /// Makes `work` on the queue, against the session in place now.
    private static func perform(_ work: @escaping @Sendable (any AudioSessionControl) -> Void) {
        nonisolated(unsafe) let session = control
        queue.async { work(session) }
    }

    /// Sets the session up for spoken audio and, on iPhone, makes it
    /// active. On the watch the session is only configured here: making
    /// it active is `activate()`, which can take a moment and can fail.
    public static func configureForPlayback() {
        playbackRequests.withLock { $0 += 1 }
        perform(applyPlayback)
    }

    /// Spoken-audio playback, and on iPhone the session made active.
    private static func applyPlayback(_ session: any AudioSessionControl) {
        do {
            #if os(watchOS)
            // Long-form audio is what lets a watch app keep playing with
            // the screen off, through Bluetooth headphones.
            try session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio, options: [])
            #else
            try session.setCategory(.playback, mode: .spokenAudio, policy: .default, options: [])
            try session.setActive(true, options: [])
            #endif
        } catch {
            #if DEBUG
            print("[AudioSession] Failed to configure: \(error)")
            #endif
        }
    }

    /// Makes the session active before playback starts, and says whether
    /// it did. On the watch this is where the system looks for headphones
    /// and, finding none, asks the listener to pick a route; it answers
    /// false when they cancel. On iPhone it is `configureForPlayback`.
    public static func activate() async -> Bool {
        #if os(watchOS)
        playbackRequests.withLock { $0 += 1 }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            perform { session in
                applyPlayback(session)
                done.resume()
            }
        }
        return (try? await AVAudioSession.sharedInstance().activate(options: [])) ?? false
        #else
        configureForPlayback()
        return true
        #endif
    }

    /// Makes the session inactive, unless playback is asked for again
    /// before this is made.
    public static func deactivate() {
        let asked = playbackRequests.withLock { $0 }
        perform { session in
            guard playbackRequests.withLock({ $0 }) == asked else { return }
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    /// The names of the outputs audio is going to now ("AirPods Pro").
    public static var outputNames: [String] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName)
    }
}
