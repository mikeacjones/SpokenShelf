import XCTest
@testable import SpokenShelf
@testable import ShelfCore

final class PlaybackSessionDecodingTests: XCTestCase {
    func test_decodes_real_session_payload() throws {
        let json = """
        {
          "id": "sess1",
          "userId": "u1",
          "libraryId": "lib1",
          "libraryItemId": "i1",
          "bookId": "b1",
          "mediaType": "book",
          "displayTitle": "What If?",
          "displayAuthor": "Randall Munroe",
          "coverPath": "/metadata/items/i1/cover.jpg",
          "duration": 23813.69,
          "playMethod": 0,
          "chapters": [{"id": 0, "start": 0, "end": 120, "title": "Intro"}],
          "currentTime": 42.5,
          "startTime": 0,
          "startedAt": 1,
          "audioTracks": [{
            "index": 1,
            "ino": "12345",
            "duration": 23813.69,
            "contentUrl": "/api/items/i1/file/12345",
            "mimeType": "audio/mp4",
            "title": null,
            "startOffset": 0
          }]
        }
        """.data(using: .utf8)!
        let sess = try JSONDecoder().decode(PlaybackSession.self, from: json)
        XCTAssertEqual(sess.id, "sess1")
        XCTAssertEqual(sess.audioTracks.first?.contentUrl, "/api/items/i1/file/12345")
        XCTAssertEqual(sess.duration, 23813.69, accuracy: 0.001)
        XCTAssertEqual(sess.chapters?.count, 1)
        XCTAssertEqual(sess.currentTime, 42.5)
    }

    func test_session_missing_optional_fields_decodes() throws {
        let json = """
        {
          "id": "sess1",
          "libraryItemId": "i1",
          "displayTitle": "Title",
          "duration": 100,
          "playMethod": 0,
          "audioTracks": []
        }
        """.data(using: .utf8)!
        let sess = try JSONDecoder().decode(PlaybackSession.self, from: json)
        XCTAssertEqual(sess.audioTracks.count, 0)
        XCTAssertNil(sess.chapters)
    }
}

final class BookChapterTests: XCTestCase {
    func test_duration_computed() {
        let chapter = BookChapter(id: 0, start: 10, end: 70, title: "Intro")
        XCTAssertEqual(chapter.duration, 60)
    }
}

final class StartSessionRequestTests: XCTestCase {
    func test_encodes_expected_fields() throws {
        let req = StartSessionRequest.ios(deviceId: "dev-123")
        let data = try JSONEncoder().encode(req)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let device = obj?["deviceInfo"] as? [String: Any]
        XCTAssertEqual(device?["deviceId"] as? String, "dev-123")
        XCTAssertEqual(device?["clientName"] as? String, "SpokenShelf")
        XCTAssertEqual(device?["manufacturer"] as? String, "Apple")
        XCTAssertEqual(obj?["mediaPlayer"] as? String, "avfoundation")
        let mimes = obj?["supportedMimeTypes"] as? [String] ?? []
        XCTAssertTrue(mimes.contains("audio/mp4"))
    }
}

@MainActor
final class PlayerEngineSyncMathTests: XCTestCase {
    func test_rate_cycle_wraps() {
        let engine = PlayerEngine(
            service: { LibraryService(client: APIClient.default(config: ServerConfig(url: "x", username: "y"), token: nil)) },
            tokenProvider: { nil },
            deviceID: "test"
        )
        let initial = engine.rate
        var observed: [Float] = [initial]
        for _ in 0..<5 {
            engine.cycleRate()
            observed.append(engine.rate)
        }
        XCTAssertEqual(observed.sorted().first!, 0.75, accuracy: 0.001)
        XCTAssertEqual(Set(observed).sorted().count, PlayerEngine.rateOptions.count)
    }

    func test_seek_clamps_to_range() {
        let engine = PlayerEngine(
            service: { LibraryService(client: APIClient.default(config: ServerConfig(url: "x", username: "y"), token: nil)) },
            tokenProvider: { nil },
            deviceID: "test"
        )
        engine.seek(to: -10)
        XCTAssertEqual(engine.currentTime, 0)
    }

    func test_current_chapter_identifies_position() {
        let chapters = [
            BookChapter(id: 0, start: 0, end: 100, title: "A"),
            BookChapter(id: 1, start: 100, end: 200, title: "B"),
            BookChapter(id: 2, start: 200, end: 300, title: "C"),
        ]
        XCTAssertEqual(PlayerEngine.chapter(at: 0, in: chapters), chapters[0])
        XCTAssertEqual(PlayerEngine.chapter(at: 150, in: chapters), chapters[1])
        XCTAssertEqual(PlayerEngine.chapter(at: 300, in: chapters), chapters[2])
        XCTAssertNil(PlayerEngine.chapter(at: 10, in: []))
    }
}
