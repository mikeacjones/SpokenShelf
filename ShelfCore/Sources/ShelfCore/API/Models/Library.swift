import Foundation

public struct LibrariesResponse: Decodable, Sendable {
    public let libraries: [Library]
}

public struct Library: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let mediaType: String
    public let displayOrder: Int?

    package init(id: String, name: String, mediaType: String, displayOrder: Int? = nil) {
        self.id = id
        self.name = name
        self.mediaType = mediaType
        self.displayOrder = displayOrder
    }

    public var isPodcast: Bool { mediaType == "podcast" }
}
