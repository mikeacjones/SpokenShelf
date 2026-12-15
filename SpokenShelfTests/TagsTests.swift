import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// The rules about tags and genres as values, through the Labels
/// module's interface.
final class TagsTests: XCTestCase {
    private func book(_ id: String, tags: [String]?, genres: [String]? = nil) -> ShelfCore.LibraryItem {
        var metadata: [String: Any] = ["title": "Book \(id)"]
        if let genres { metadata["genres"] = genres }
        var media: [String: Any] = ["id": "m\(id)", "metadata": metadata]
        if let tags { media["tags"] = tags }
        let json: [String: Any] = ["id": id, "libraryId": "l", "mediaType": "book", "addedAt": 1, "media": media]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func test_shownTagsKeepTheServersOrderWithoutBlanksOrRepeats() {
        let shown = book("1", tags: ["Sci-Fi", "", "Kids", "  ", "kids", " Kids ", "Kids"]).shownTags
        XCTAssertEqual(shown, ["Sci-Fi", "Kids", "kids", " Kids "])
        XCTAssertEqual(book("2", tags: nil).shownTags, [])
    }

    func test_shownGenresFollowTheTagsRule() {
        let shown = book("1", tags: nil, genres: ["Mystery", "", "mystery", "  ", " Mystery ", "Mystery"]).shownGenres
        XCTAssertEqual(shown, ["Mystery", "mystery", " Mystery "])
        XCTAssertEqual(book("2", tags: ["Kids"]).shownGenres, [], "not the tags")
    }

    func test_theIndexListsEachTagOnceInOrderAndMatchesExactly() {
        let index = LabelIndex(books: [book("1", tags: ["Road Trip", "kids", "Kids", ""]), book("2", tags: ["Kids", "  "]),
                                       book("3", tags: nil), book("4", tags: ["Book 10", "Book 9"])], \.shownTags)
        XCTAssertEqual(index.names, ["Book 9", "Book 10", "kids", "Kids", "Road Trip"])
        XCTAssertTrue(index.contains("Kids"))
        XCTAssertFalse(index.contains("KIDS"))
        XCTAssertFalse(index.contains(""))
        XCTAssertEqual(LabelIndex(books: [book("1", tags: ["Kids", "kids"])], \.shownTags), LabelIndex(books: [book("2", tags: ["kids", "Kids"])], \.shownTags))
    }

    func test_aTypedTagIsTrimmedAndTakesAKnownSpelling() {
        let index = LabelIndex(books: [book("1", tags: ["Kids", "kids", "Road Trip"])], \.shownTags)
        XCTAssertEqual(index.spelling(for: "  KIDS "), index.names.first { $0.lowercased() == "kids" }, "the first known spelling in list order")
        XCTAssertEqual(LabelIndex(books: [book("2", tags: ["Kids"])], \.shownTags).spelling(for: "kids"), "Kids")
        XCTAssertEqual(index.spelling(for: "road trip"), "Road Trip")
        XCTAssertEqual(index.spelling(for: " To Listen "), "To Listen", "a new tag as typed, trimmed")
        XCTAssertNil(index.spelling(for: "   "))
    }

    func test_aTypedTagTheLibraryHasExactlyIsThatTag() {
        let index = LabelIndex(books: [book("1", tags: ["kids", "Kids", " Kids "])], \.shownTags)
        XCTAssertEqual(index.spelling(for: "Kids"), "Kids")
        XCTAssertEqual(index.spelling(for: " Kids "), "Kids", "trimmed first")
    }

    /// Only a refusal is said to have changed nothing.
    func test_aFailedSaveSaysWhatIsKnown() {
        XCTAssertEqual(EditTagsSheet.message(for: APIError.http(status: 403, message: nil)),
                       "Your account isn't allowed to change this on the server.")
        XCTAssertEqual(EditTagsSheet.message(for: APIError.http(status: 400, message: nil)),
                       "The server didn't take the change. Nothing was changed.")
        let unconfirmed = "The server didn't confirm the change. It may have been saved; tap Done to try again."
        XCTAssertEqual(EditTagsSheet.message(for: APIError.transport(underlying: URLError(.timedOut))), unconfirmed)
        XCTAssertEqual(EditTagsSheet.message(for: APIError.http(status: 502, message: nil)), unconfirmed)
    }

    /// Saving puts the changes onto the tags the server has now, keeping
    /// what the sheet never saw.
    func test_anEditMergesOntoTheTagsAsTheyAreNow() {
        let edit = TagEdit(from: ["Kids", "Road Trip"], to: ["Road Trip", "Book Club", "Bedtime"])
        let fresh = ["Kids", "Added Elsewhere", "", "Kids", "Road Trip", "Road Trip", "Bedtime"]
        XCTAssertEqual(edit.merged(onto: fresh), ["Added Elsewhere", "", "Road Trip", "Road Trip", "Bedtime", "Book Club"])
        let reordered = TagEdit(from: ["Kids", "Road Trip"], to: ["Road Trip", "Kids"])
        XCTAssertTrue(reordered.isEmpty, "a tag taken off and put back is no change")
    }

    // MARK: Saving, on the stub server

    private func service(tags: [String], readStatus: Int = 200) -> LibraryService {
        OfflineURLProtocol.reset()
        OfflineURLProtocol.handler = { request in
            if request.httpMethod == "GET" {
                let media: [String: Any] = ["id": "m1", "metadata": ["title": "One"], "tags": tags]
                let item: [String: Any] = ["id": "b1", "libraryId": "l", "mediaType": "book", "addedAt": 1, "media": media]
                return (readStatus, try! JSONSerialization.data(withJSONObject: item))
            }
            return (200, Data(#"{"updated":true}"#.utf8))
        }
        return LibraryService(client: offlineClient(config: ServerConfig(url: "https://offline.example.com", username: "u"), token: "t"))
    }

    override func tearDown() {
        OfflineURLProtocol.reset()
        super.tearDown()
    }

    func test_savingReadsTheBookThenSendsTheMergedTagsOnce() async throws {
        let edit = TagEdit(from: ["Kids"], to: ["Kids", "Book Club"])
        let saved = try await service(tags: ["Kids", "Added Elsewhere"]).saveTags(itemID: "b1", edit)
        XCTAssertEqual(saved, ["Kids", "Added Elsewhere", "Book Club"], "the tags as the server now has them")
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.map { "\($0.httpMethod!) \($0.url!.path)" },
                       ["GET /api/items/b1", "PATCH /api/items/b1/media"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(OfflineURLProtocol.receivedBodies.last)) as? [String: Any])
        XCTAssertEqual(body.keys.sorted(), ["tags"], "nothing but the tags")
        XCTAssertEqual(body["tags"] as? [String], ["Kids", "Added Elsewhere", "Book Club"])
    }

    func test_nothingIsSentWhenTheBookCannotBeReadOrWouldNotChange() async throws {
        let edit = TagEdit(from: [], to: ["Book Club"])
        do {
            _ = try await service(tags: [], readStatus: 500).saveTags(itemID: "b1", edit)
            XCTFail("a failed read is a failed save")
        } catch {}
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.map(\.httpMethod), ["GET"])

        let saved = try await service(tags: ["Book Club"]).saveTags(itemID: "b1", edit)
        XCTAssertEqual(OfflineURLProtocol.receivedRequests.map(\.httpMethod), ["GET"], "already there")
        XCTAssertEqual(saved, ["Book Club"])
    }
}
