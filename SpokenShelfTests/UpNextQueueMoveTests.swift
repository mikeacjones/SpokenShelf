import SwiftUI
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import ShelfCore

/// `UpNextQueue` reorders without SwiftUI, which ShelfCore does not import.
/// The list that drives it is a SwiftUI `List`, so its moves and deletes
/// must land exactly where SwiftUI's own collection helpers would put them.
@MainActor
final class UpNextQueueMoveTests: XCTestCase {
    private let books = ["a", "b", "c", "d", "e"]

    private func makeQueue() throws -> UpNextQueue {
        let queue = UpNextQueue(database: try LibraryDatabase.temporary())
        books.forEach(queue.append)
        return queue
    }

    /// Every non-empty set of rows of a five-book queue.
    private var selections: [IndexSet] {
        (1..<(1 << books.count)).map { mask in
            IndexSet(books.indices.filter { mask & (1 << $0) != 0 })
        }
    }

    func test_moveMatchesSwiftUIForEverySelectionAndDestination() throws {
        for selection in selections {
            for destination in 0...books.count {
                let queue = try makeQueue()
                queue.move(from: selection, to: destination)
                var expected = books
                expected.move(fromOffsets: selection, toOffset: destination)
                XCTAssertEqual(queue.itemIDs, expected, "moving \(Array(selection)) to \(destination)")
            }
        }
    }

    func test_removeAtOffsetsMatchesSwiftUIForEverySelection() throws {
        for selection in selections {
            let queue = try makeQueue()
            queue.remove(atOffsets: selection)
            var expected = books
            expected.remove(atOffsets: selection)
            XCTAssertEqual(queue.itemIDs, expected, "removing \(Array(selection))")
        }
    }
}
