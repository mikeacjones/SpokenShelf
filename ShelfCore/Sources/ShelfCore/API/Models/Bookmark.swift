import Foundation

/// A bookmark as the server keys it: by book and whole-second time.
public struct Bookmark: Codable, Hashable, Identifiable, Sendable {
    public let libraryItemId: String
    public var title: String
    public let time: Double
    public let createdAt: Int64?

    public init(libraryItemId: String, title: String, time: Double, createdAt: Int64?) {
        self.libraryItemId = libraryItemId
        self.title = title
        self.time = time
        self.createdAt = createdAt
    }

    public var id: String { "\(libraryItemId)@\(Int(time))" }
}
