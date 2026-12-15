import XCTest
@testable import SpokenShelf

/// The covers kept on disk stay within bounds, the least recently used
/// going first.
final class CoverDiskTrimTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("covers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func cover(_ name: String, bytes: Int, usedDaysAgo days: Double) throws -> URL {
        let url = directory.appendingPathComponent(name).appendingPathExtension("img")
        try Data(count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)], ofItemAtPath: url.path)
        return url
    }

    private var names: Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).map { ($0 as NSString).deletingPathExtension })
    }

    func test_withinTheLimitNothingIsRemoved() throws {
        try cover("a", bytes: 400, usedDaysAgo: 30)
        try cover("b", bytes: 400, usedDaysAgo: 1)
        XCTAssertEqual(CoverImageCache.trim(directory, limit: 1000, target: 500), 0)
        XCTAssertEqual(names, ["a", "b"])
    }

    func test_overTheLimitTheCoversUsedLongestAgoGoUntilTheTargetIsMet() throws {
        try cover("old", bytes: 400, usedDaysAgo: 30)
        try cover("older", bytes: 400, usedDaysAgo: 60)
        try cover("recent", bytes: 400, usedDaysAgo: 2)
        try cover("today", bytes: 400, usedDaysAgo: 0)
        XCTAssertEqual(CoverImageCache.trim(directory, limit: 1500, target: 900), 800)
        XCTAssertEqual(names, ["recent", "today"])
    }

    func test_aCoverLookedAtIsKeptOverOneThatWasNot() throws {
        let seen = try cover("seen", bytes: 400, usedDaysAgo: 90)
        try cover("unseen", bytes: 400, usedDaysAgo: 30)
        try cover("new", bytes: 400, usedDaysAgo: 0)
        CoverImageCache.noteUse(of: seen)
        XCTAssertEqual(CoverImageCache.trim(directory, limit: 1000, target: 800), 400)
        XCTAssertEqual(names, ["seen", "new"])
    }

    /// A downloaded book's cover could not be fetched again offline.
    func test_aCoverToBeKeptStaysHoweverOldItIs() throws {
        try cover("downloaded", bytes: 400, usedDaysAgo: 365)
        try cover("old", bytes: 400, usedDaysAgo: 30)
        try cover("recent", bytes: 400, usedDaysAgo: 1)
        XCTAssertEqual(CoverImageCache.trim(directory, limit: 1000, target: 800, keeping: ["downloaded.img"]), 400)
        XCTAssertEqual(names, ["downloaded", "recent"])
        // With nothing else left to take, it still stays.
        XCTAssertEqual(CoverImageCache.trim(directory, limit: 500, target: 100, keeping: ["downloaded.img"]), 400)
        XCTAssertEqual(names, ["downloaded"])
    }

    func test_useIsNotedAtMostOnceADay() throws {
        let cover = try cover("a", bytes: 10, usedDaysAgo: 0.5)
        let before = try cover.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        CoverImageCache.noteUse(of: cover)
        let after = try URL(fileURLWithPath: cover.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        XCTAssertEqual(before, after)
    }

    func test_anEmptyOrMissingFolderIsNoTrouble() {
        XCTAssertEqual(CoverImageCache.trim(directory), 0)
        XCTAssertEqual(CoverImageCache.trim(directory.appendingPathComponent("none")), 0)
    }

    @MainActor
    func test_smallThumbnailDoesNotPoisonLargerRequest() async throws {
        let host = "covers-bucket-\(UUID().uuidString.lowercased()).test"
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1200), format: {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            return f
        }()).jpegData(withCompressionQuality: 0.5) { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 1200))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineURLProtocol.self]
        CoverImageCache.shared.session = URLSession(configuration: config)
        defer {
            OfflineURLProtocol.reset()
            CoverImageCache.shared.session = .shared
            CoverImageCache.shared.removeAll()
        }
        OfflineURLProtocol.handler = { _ in (200, jpeg) }

        let rawURL = URL(string: "https://\(host)/api/items/b1/cover")!
        let loadedThumb = await CoverImageCache.shared.load(rawURL, maxPixel: 120)
        let thumb = try XCTUnwrap(loadedThumb)
        XCTAssertLessThanOrEqual(max(thumb.size.width, thumb.size.height) * thumb.scale, 120)

        let full = try XCTUnwrap(CoverImageCache.shared.cached(rawURL, maxPixel: 1200))
        XCTAssertGreaterThan(max(full.size.width, full.size.height) * full.scale, 600)
    }

    @MainActor
    func test_largerSiblingOnDiskReusedWithoutNetwork() async throws {
        let host = "covers-sibling-\(UUID().uuidString.lowercased()).test"
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600), format: {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            return f
        }()).jpegData(withCompressionQuality: 0.5) { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineURLProtocol.self]
        CoverImageCache.shared.session = URLSession(configuration: config)
        defer {
            OfflineURLProtocol.reset()
            CoverImageCache.shared.session = .shared
            CoverImageCache.shared.removeAll()
        }
        OfflineURLProtocol.handler = { _ in (200, jpeg) }

        let base = URL(string: "https://\(host)/api/items/b2/cover")!
        let url600 = try XCTUnwrap(CoverURL.url(base: base, width: 200, scale: 3))
        let url240 = try XCTUnwrap(CoverURL.url(base: base, width: 56, scale: 3))
        _ = await CoverImageCache.shared.load(url600, maxPixel: 600)
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.filter { $0.url?.host == host }.count, 1)

        // Memory hit from larger sibling avoids network.
        let smallerFromMemory = await CoverImageCache.shared.load(url240, maxPixel: 168)
        XCTAssertNotNil(smallerFromMemory)
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.filter { $0.url?.host == host }.count, 1)

        // Even after memory cache miss, disk sibling avoids network.
        OfflineURLProtocol.handler = { _ in (500, Data()) }
        XCTAssertNotNil(CoverImageCache.shared.cached(url240, maxPixel: 168))
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.filter { $0.url?.host == host }.count, 1)
    }
}
