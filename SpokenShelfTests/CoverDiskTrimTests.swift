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
}
