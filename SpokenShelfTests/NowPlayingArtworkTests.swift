import UIKit
import XCTest
@testable import SpokenShelf

/// The cover the lock screen shows. It went missing when the one fetch
/// made for it failed, and stayed missing until the book changed.
@MainActor
final class NowPlayingArtworkTests: XCTestCase {
    private var fetched: [URL] = []
    private var failuresLeft = 0
    private var inCache: [URL: UIImage] = [:]
    private var loads = 0
    private let picture = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
    private let home = URL(string: "http://192.168.1.10:13378/api/items/b1/cover")!
    private let away = URL(string: "https://books.example.com/api/items/b1/cover")!

    private func makeLoader() -> NowPlayingArtworkLoader {
        let loader = NowPlayingArtworkLoader(
            cached: { [unowned self] in self.inCache[$0] },
            fetch: { [unowned self] url in
                self.fetched.append(url)
                if self.failuresLeft > 0 { self.failuresLeft -= 1; return nil }
                return self.picture
            }
        )
        loader.retryDelays = [.milliseconds(20), .milliseconds(20), .milliseconds(20)]
        return loader
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    func test_aFetchThatFailsIsTriedAgainUntilTheCoverArrives() async {
        let loader = makeLoader()
        failuresLeft = 2
        loader.load(bookID: "b1", url: home) { self.loads += 1 }
        await eventually("the cover arrives on the third try") { loader.image != nil }
        XCTAssertEqual(fetched.count, 3)
        XCTAssertEqual(loads, 1, "and the surfaces are told once")
    }

    func test_afterGivingUpTheNextRefreshStartsAgain() async {
        let loader = makeLoader()
        failuresLeft = 4          // one try and three retries all fail
        loader.load(bookID: "b1", url: home) { self.loads += 1 }
        await eventually("it gives up for now") { self.fetched.count == 4 }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(loader.image)
        loader.load(bookID: "b1", url: home) { self.loads += 1 }     // the next refresh
        await eventually("and the next refresh gets it") { loader.image != nil }
    }

    func test_theCoverInHandIsKeptWhenTheServersAddressChanges() async {
        let loader = makeLoader()
        loader.load(bookID: "b1", url: home) { self.loads += 1 }
        await eventually("loaded at home") { loader.image != nil }
        failuresLeft = 99         // away from home, the server cannot be reached
        loader.load(bookID: "b1", url: away) { self.loads += 1 }
        XCTAssertNotNil(loader.image, "the same book's cover is not thrown away for a new address")
        XCTAssertEqual(fetched, [home], "nor fetched again")
    }

    func test_anotherBookGetsItsOwnCover() async {
        let loader = makeLoader()
        loader.load(bookID: "b1", url: home) { self.loads += 1 }
        await eventually("loaded") { loader.image != nil }
        let other = URL(string: "http://192.168.1.10:13378/api/items/b2/cover")!
        inCache[other] = picture
        loader.load(bookID: "b2", url: other) { self.loads += 1 }
        XCTAssertNotNil(loader.image, "from the cache, at once")
        loader.load(bookID: nil, url: nil) { self.loads += 1 }
        XCTAssertNil(loader.image, "and no book has no cover")
    }

    /// Tries that are pending when the server's address changes go on at
    /// the new address, not at the one the first try was made with.
    func test_retriesFollowAChangeOfAddress() async {
        let loader = makeLoader()
        failuresLeft = 1
        loader.load(bookID: "b1", url: home) { self.loads += 1 }
        loader.load(bookID: "b1", url: away) { self.loads += 1 }     // the network changed before the retry
        await eventually("loaded") { loader.image != nil }
        XCTAssertEqual(fetched.last, away, "the retry went to the new address")
    }

    /// A to B and back to A quickly: the run of tries cancelled for A
    /// must not, when it wakes, undo the run now going for A.
    func test_goingToAnotherBookAndBackDoesNotLeaveTwoRunsOfTries() async {
        let loader = makeLoader()
        failuresLeft = 3
        let other = URL(string: "http://192.168.1.10:13378/api/items/b2/cover")!
        loader.load(bookID: "b1", url: home) { self.loads += 1 }
        loader.load(bookID: "b2", url: other) { self.loads += 1 }
        loader.load(bookID: "b1", url: home) { self.loads += 1 }
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(15))
            loader.load(bookID: "b1", url: home) { self.loads += 1 }
        }
        await eventually("loaded") { loader.image != nil }
        XCTAssertEqual(loads, 1, "one cover arrived, once")
        XCTAssertLessThanOrEqual(fetched.count, 6, "no second run of tries was started (fetched \(fetched.count))")
    }

    func test_refreshesWhileAFetchIsUnderWayDoNotStartMore() async {
        let loader = makeLoader()
        failuresLeft = 1
        for _ in 0..<10 { loader.load(bookID: "b1", url: home) { self.loads += 1 } }
        await eventually("loaded") { loader.image != nil }
        XCTAssertEqual(fetched.count, 2, "one fetch and its one retry, however often the surfaces refresh")
    }

    func test_anUpdatedCoverVersionForTheSameBookReplacesTheStaleImage() async {
        let oldPic = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        let newPic = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }
        let loader = NowPlayingArtworkLoader(
            cached: { [unowned self] in self.inCache[$0] },
            fetch: { [unowned self] url in
                self.fetched.append(url)
                return url.query?.contains("ts=v2") == true ? newPic : oldPic
            }
        )
        let homeV1 = URL(string: "http://192.168.1.10:13378/api/items/b1/cover?ts=v1")!
        let awayV1 = URL(string: "https://books.example.com/api/items/b1/cover?ts=v1")!
        let awayV2 = URL(string: "https://books.example.com/api/items/b1/cover?ts=v2")!

        loader.load(bookID: "b1", url: homeV1) { self.loads += 1 }
        await eventually("v1 loaded") { loader.image === oldPic }

        // Address change with the same version keeps the cover without refetching.
        loader.load(bookID: "b1", url: awayV1) { self.loads += 1 }
        XCTAssertTrue(loader.image === oldPic)
        XCTAssertEqual(fetched, [homeV1])

        // Updated cover version invalidates stale artwork and fetches the new cover.
        loader.load(bookID: "b1", url: awayV2) { self.loads += 1 }
        await eventually("v2 loaded") { loader.image === newPic }
        XCTAssertEqual(fetched, [homeV1, awayV2])
        XCTAssertEqual(loads, 2)
    }

    func test_removingACoverClearsTheArtworkInHandAndAddingOneLaterLoadsIt() async {
        let loader = makeLoader()
        let v1 = URL(string: "https://books.example.com/api/items/b1/cover?ts=v1")!
        let v2 = URL(string: "https://books.example.com/api/items/b1/cover?ts=v2")!

        loader.load(bookID: "b1", url: v1) { self.loads += 1 }
        await eventually("loaded") { loader.image != nil }

        loader.load(bookID: "b1", url: nil) { self.loads += 1 }
        XCTAssertNil(loader.image, "removing a book's cover clears stale Now Playing artwork")

        loader.load(bookID: "b1", url: v2) { self.loads += 1 }
        await eventually("new cover loaded") { loader.image != nil }
        XCTAssertEqual(fetched, [v1, v2])
    }
}
