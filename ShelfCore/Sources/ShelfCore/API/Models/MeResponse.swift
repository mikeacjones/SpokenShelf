import Foundation

/// `/api/me` response — mirrors LoginUser but includes progress.
public struct MeResponse: Decodable, Sendable {
    public let id: String
    public let username: String
    public let mediaProgress: [MediaProgress]?
    public var bookmarks: [Bookmark]? = nil
    /// Series the user removed from Continue Series. The server takes a
    /// series off this list when the user makes progress in it again.
    public var seriesHideFromContinueListening: [String]? = nil
    public var permissions: Permissions? = nil

    public struct Permissions: Decodable, Sendable {
        /// May edit the library's shared things, collections among them.
        public var update: Bool?
        /// May add files to the server, covers among them.
        public var upload: Bool?
        /// False for an account limited to some tags, allowed or blocked.
        public var accessAllTags: Bool?

        /// May change a book's tags: `update`, and not limited by tag. A
        /// limited account that took off the tag that lets it see a book
        /// would lose the book, and be refused putting the tag back.
        public var mayEditTags: Bool { update == true && accessAllTags != false }
    }

    public var progressByItem: [String: MediaProgress] {
        Dictionary((mediaProgress ?? []).map { ($0.libraryItemId, $0) }, uniquingKeysWith: { a, _ in a })
    }
}
