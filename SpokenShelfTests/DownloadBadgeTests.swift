import SwiftUI
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The mark a book carries for its download: said in words for
/// VoiceOver, and drawn (a picture is written for a person to look at).
@MainActor
final class DownloadBadgeTests: XCTestCase {
    private func record(_ id: String, _ status: DownloadRecord.Status, done: Int64 = 0) -> DownloadRecord {
        DownloadRecord(id: id, title: id, author: "", duration: 60, fileName: "a.m4a", remoteURL: "https://x/a", totalBytes: 100,
                       downloadedBytes: done, status: status, lastError: nil, startedAt: Date(), completedAt: nil)
    }

    func test_theBadgeInWords() {
        XCTAssertNil(DownloadBadge.spoken(nil))
        XCTAssertEqual(DownloadBadge.spoken(record("a", .downloading, done: 40)), "downloading, 40 percent")
        XCTAssertEqual(DownloadBadge.spoken(record("a", .queued)), "downloading, 0 percent")
        XCTAssertEqual(DownloadBadge.spoken(record("a", .completed, done: 100)), "downloaded")
        XCTAssertEqual(DownloadBadge.spoken(record("a", .paused, done: 40)), "download paused")
        XCTAssertEqual(DownloadBadge.spoken(record("a", .failed)), "download failed")
    }

    func test_theWatchMarkInWordsFollowsTheDownload() throws {
        let book = try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: Data(#"{"id":"b","libraryId":"l","mediaType":"book","addedAt":0,"media":{"id":"m","metadata":{"title":"Dune"}}}"#.utf8))
        func label(_ watch: WatchStorageOnPhone.BookState) -> String {
            BookAccessibility.label(book, progress: nil, downloaded: true, download: nil, watch: watch, time: .bookTime)
        }
        XCTAssertEqual(label(.notOnWatch), "Dune, downloaded")
        XCTAssertEqual(label(.onWatch), "Dune, downloaded, on Apple Watch")
        XCTAssertEqual(label(.waiting), "Dune, downloaded, waiting for Apple Watch")
        XCTAssertEqual(label(.downloading), "Dune, downloaded, waiting for Apple Watch")
        XCTAssertEqual(label(.refused("Full")), "Dune, downloaded, couldn't download to Apple Watch")
    }

    /// The paused mark on a cover was a see-through grey disc: on a grey
    /// cover with no art it all but vanished, and the cover showed
    /// through it. Drawn over black and over white, its middle, between
    /// the bars, is the same.
    func test_thePausedBadgeOnACoverHidesWhatIsUnderIt() throws {
        let store = DownloadStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("badge-\(UUID().uuidString)"))
        store.upsert(record("paused", .paused, done: 40), persist: false)
        func middle(over cover: Color) throws -> [UInt8] {
            let renderer = ImageRenderer(content: DownloadBadge(itemID: "paused", onCover: true).frame(width: 40, height: 40)
                .background(cover).environment(store))
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.cgImage)
            var pixel = [UInt8](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes { bytes in
                let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                context?.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
            }
            return Array(pixel.prefix(3))
        }
        let overBlack = try middle(over: .black), overWhite = try middle(over: .white)
        for (black, white) in zip(overBlack, overWhite) {
            XCTAssertLessThan(abs(Int(black) - Int(white)), 8, "the cover shows through: \(overBlack) over black, \(overWhite) over white")
        }
    }

    func test_theBadgeDrawsForEveryState() throws {
        let store = DownloadStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("badge-\(UUID().uuidString)"))
        store.upsert(record("queued", .queued), persist: false)
        store.upsert(record("part", .downloading, done: 40), persist: false)
        store.upsert(record("most", .downloading, done: 85), persist: false)
        store.upsert(record("done", .completed, done: 100), persist: false)
        store.upsert(record("paused", .paused, done: 40), persist: false)
        store.upsert(record("failed", .failed), persist: false)
        let view = HStack(spacing: 12) {
            ForEach(["none", "queued", "part", "most", "done", "paused", "failed"], id: \.self) { id in
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.55, green: 0.35, blue: 0.5)).frame(width: 90, height: 90)
                    DownloadBadge(itemID: id, onCover: true).padding(6)
                }
            }
        }
        .padding(12)
        .background(Color.white)
        .environment(store)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertGreaterThan(image.size.width, 600)
    }
}
