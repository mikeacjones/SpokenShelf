import Foundation

public struct LibrariesResponse: Decodable, Sendable {
    public let libraries: [Library]
}

public struct Library: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let mediaType: String
    public let displayOrder: Int?

    public var isPodcast: Bool { mediaType == "podcast" }
}
