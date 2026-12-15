import Foundation
import ShelfCore

/// `GET /api/libraries/:id/filterdata`: the names behind a library's
/// filters. Lighter than `/series` and `/authors`, which embed books.
public struct LibraryFilterData: Decodable, Sendable {
    public struct Named: Decodable, Hashable, Sendable {
        public let id: String
        public let name: String
    }

    public let authors: [Named]?
    public let series: [Named]?
}

/// `GET /api/libraries/:id/search`. Only the parts the app shows are
/// decoded; unknown keys are ignored.
public struct LibrarySearchResponse: Decodable, Sendable {
    public struct BookHit: Decodable, Sendable {
        public let libraryItem: LibraryItem
    }

    public let book: [BookHit]?
}
