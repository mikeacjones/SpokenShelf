import Foundation

/// Whether to start the last book when the car connects. A pure rule, so
/// every refusal is tested: audio that starts by itself must be asked for
/// and must never surprise.
public enum ResumeOnConnect {
    /// A pause the listener made this recently is respected: a connection
    /// that drops and returns does not restart what they stopped.
    public static let respectedPause: TimeInterval = 5 * 60

    public static func shouldPlay(
        enabled: Bool,
        hasUnfinishedBook: Bool,
        playableNow: Bool,
        alreadyPlaying: Bool,
        otherAudioPlaying: Bool,
        pausedByListenerAt: Date?,
        now: Date
    ) -> Bool {
        guard enabled, hasUnfinishedBook, playableNow, !alreadyPlaying else { return false }
        // Never over music, a call or directions from another app.
        guard !otherAudioPlaying else { return false }
        if let paused = pausedByListenerAt, now.timeIntervalSince(paused) < respectedPause { return false }
        return true
    }
}
