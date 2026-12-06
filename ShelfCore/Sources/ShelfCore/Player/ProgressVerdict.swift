import Foundation

/// Whose place in a book stands where the server's copy meets this
/// device's record. The library, the upload and the player all ask
/// here, so that no two of them can answer differently.
///
/// A place this device has sent loses to a copy the server gave after
/// it was sent, whatever the two clocks say: the server has weighed it
/// already. Otherwise the later stamp stands, except that a place not
/// yet sent stands until it is being sent. Either way the server's copy
/// loses when it is this device's own earlier word arriving late. A
/// copy with no stamp is the oldest; on equal stamps this device's
/// place stands.
public enum ProgressVerdict: Equatable, Sendable {
    /// `send`: the server does not have this device's place.
    case ours(send: Bool)
    case theirs

    /// - Parameters:
    ///   - isLateWord: `PlaybackProgressStore.isLateWord(theirs)`.
    ///   - sending: asked as `ours` goes to the server.
    ///   - readAfterSending: `theirs` was read after everything this
    ///     device had sent reached the server; a copy read before (the
    ///     library's, a pushed one) may not have heard of `ours` yet.
    public init(ours: PlaybackProgressRecord?, theirs: MediaProgress?, isLateWord: Bool = false, sending: Bool = false,
                readAfterSending: Bool = false) {
        let unsent = ours?.pendingSync == true
        let later = ours.map { readAfterSending || (theirs?.lastUpdate ?? .min) > $0.updatedAt } ?? true
        if theirs != nil, !isLateWord, later, !unsent || sending {
            self = .theirs
        } else {
            self = .ours(send: unsent || isLateWord)
        }
    }
}
