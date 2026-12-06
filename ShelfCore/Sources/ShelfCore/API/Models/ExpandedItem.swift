import Foundation

/// Response from GET /api/items/:id?expanded=1 — includes chapters and audio files.
/// Shape is a superset of LibraryItem; we only decode the extra pieces we need
/// here and ignore the common metadata.
public struct ExpandedItemResponse: Decodable, Sendable {
    public let media: ExpandedMedia
}

public struct ExpandedMedia: Decodable, Sendable {
    public let chapters: [BookChapter]?
    public let duration: Double?
    /// One entry per audio file, in playback order.
    public let tracks: [AudioTrack]?
}
