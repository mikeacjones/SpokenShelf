import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

final class ModelDecodingTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, from json: String, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let data = try XCTUnwrap(json.data(using: .utf8), file: file, line: line)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func test_libraries_response_decodes() throws {
        let json = """
        {
          "libraries": [{
            "id": "lib1", "name": "Audiobooks", "mediaType": "book",
            "icon": "spokenshelf", "displayOrder": 1,
            "settings": {"coverAspectRatio": 1, "audiobooksOnly": true, "hideSingleBookSeries": false},
            "createdAt": 1711322981657
          }]
        }
        """
        let resp = try decode(LibrariesResponse.self, from: json)
        XCTAssertEqual(resp.libraries.count, 1)
        XCTAssertEqual(resp.libraries[0].name, "Audiobooks")
        XCTAssertEqual(resp.libraries[0].mediaType, "book")
        XCTAssertFalse(resp.libraries[0].isPodcast)
    }

    func test_library_item_decodes_real_shape() throws {
        let json = """
        {
          "id": "abc",
          "libraryId": "lib1",
          "mediaType": "book",
          "addedAt": 1711324512862,
          "updatedAt": 1711394878150,
          "media": {
            "id": "m1",
            "metadata": {
              "title": "What If?",
              "subtitle": "Serious Scientific Answers",
              "authorName": "Randall Munroe",
              "narratorName": "Wil Wheaton",
              "seriesName": "",
              "genres": ["Science"],
              "publishedYear": "2014",
              "publishedDate": null,
              "description": "From the creator of xkcd...",
              "isbn": null,
              "asin": "B00LV6V4UW",
              "language": "English",
              "explicit": false,
              "abridged": false
            },
            "coverPath": "/metadata/items/abc/cover.jpg",
            "tags": ["Science"],
            "numTracks": 1, "numAudioFiles": 1, "numChapters": 0,
            "duration": 23813.68, "size": 335719847
          },
          "numFiles": 1,
          "size": 335719847
        }
        """
        let item = try decode(LibraryItem.self, from: json)
        XCTAssertEqual(item.id, "abc")
        XCTAssertEqual(item.title, "What If?")
        XCTAssertEqual(item.authorName, "Randall Munroe")
        XCTAssertEqual(item.narratorName, "Wil Wheaton")
        XCTAssertNil(item.seriesName, "Empty seriesName should be nil")
        XCTAssertEqual(item.duration, 23813.68, accuracy: 0.01)
        XCTAssertTrue(item.coverAvailable)
        XCTAssertEqual(item.shownTags, ["Science"])
        XCTAssertTrue(item.isPlayableAudiobook)
        XCTAssertFalse(item.isUnavailable)
    }

    func test_libraryItemDecodesMissingAndInvalidFlags() throws {
        func decodeItem(flags: String, duration: Double = 3600, numTracks: Int = 1, numAudioFiles: Int = 1) throws -> ShelfCore.LibraryItem {
            try decode(ShelfCore.LibraryItem.self, from: """
            {
              "id": "book-1",
              "libraryId": "lib1",
              "mediaType": "book",
              "addedAt": 1711324512862,
              \(flags)
              "media": {
                "id": "m1",
                "metadata": { "title": "Lost Book", "authorName": "Author" },
                "numTracks": \(numTracks), "numAudioFiles": \(numAudioFiles), "duration": \(duration)
              }
            }
            """)
        }

        let missing = try decodeItem(flags: #""isMissing": true, "isInvalid": false,"#)
        XCTAssertEqual(missing.isMissing, true)
        XCTAssertEqual(missing.isInvalid, false)
        XCTAssertTrue(missing.isUnavailable)
        XCTAssertFalse(missing.isPlayableAudiobook, "missing items are not playable audiobooks for series counts/next-book")
        XCTAssertTrue(missing.isLibraryBook, "missing audiobooks stay in the library cache so the UI can flag them")

        let invalid = try decodeItem(flags: #""isMissing": false, "isInvalid": true,"#)
        XCTAssertEqual(invalid.isMissing, false)
        XCTAssertEqual(invalid.isInvalid, true)
        XCTAssertTrue(invalid.isUnavailable)
        XCTAssertFalse(invalid.isPlayableAudiobook)
        XCTAssertTrue(invalid.isLibraryBook)

        let zeroDurationInvalid = try decodeItem(flags: #""isMissing": false, "isInvalid": true,"#, duration: 0, numTracks: 0, numAudioFiles: 0)
        XCTAssertTrue(zeroDurationInvalid.isUnavailable)
        XCTAssertFalse(zeroDurationInvalid.isPlayableAudiobook)
        XCTAssertTrue(zeroDurationInvalid.isLibraryBook, "zero-duration invalid books stay in the library cache so the UI can flag them")

        let validEbook = try decodeItem(flags: #""isMissing": false, "isInvalid": false,"#, duration: 0, numTracks: 0, numAudioFiles: 0)
        XCTAssertFalse(validEbook.isUnavailable)
        XCTAssertFalse(validEbook.isPlayableAudiobook)
        XCTAssertFalse(validEbook.isLibraryBook, "valid ebook-only items remain excluded")

        let normal = try decodeItem(flags: #""isMissing": false, "isInvalid": false,"#)
        XCTAssertEqual(normal.isMissing, false)
        XCTAssertEqual(normal.isInvalid, false)
        XCTAssertFalse(normal.isUnavailable)
        XCTAssertTrue(normal.isPlayableAudiobook)
        XCTAssertTrue(normal.isLibraryBook)

        let omitted = try decodeItem(flags: "")
        XCTAssertNil(omitted.isMissing)
        XCTAssertNil(omitted.isInvalid)
        XCTAssertFalse(omitted.isUnavailable)
    }

    func test_libraryItemPlayableAudiobookExcludesEbooksAndZeroDuration() throws {
        func item(mediaType: String = "book", duration: Double? = 3600, numAudioFiles: Int? = 1, numTracks: Int? = 1) -> ShelfCore.LibraryItem {
            ShelfCore.LibraryItem(
                id: "id", libraryId: "lib", mediaType: mediaType, addedAt: 1, updatedAt: nil,
                media: Media(
                    id: "m",
                    metadata: MediaMetadata(
                        title: "Title", subtitle: nil, authorName: "Author", narratorName: nil, seriesName: nil,
                        genres: nil, publishedYear: nil, description: nil, isbn: nil, asin: nil, language: nil,
                        explicit: nil, abridged: nil
                    ),
                    coverPath: nil, tags: nil, numTracks: numTracks, numAudioFiles: numAudioFiles,
                    numChapters: nil, duration: duration, size: nil
                ),
                numFiles: nil, size: nil
            )
        }

        XCTAssertTrue(item(duration: 3600, numAudioFiles: 1, numTracks: 1).isPlayableAudiobook, "single-file audiobook")
        XCTAssertTrue(item(duration: 14_400, numAudioFiles: 12, numTracks: 12).isPlayableAudiobook, "multi-file audiobook")
        XCTAssertTrue(item(duration: 3600, numAudioFiles: nil, numTracks: nil).isPlayableAudiobook, "expanded/minimal payload with positive duration")
        XCTAssertFalse(item(duration: 0, numAudioFiles: 0, numTracks: 0).isPlayableAudiobook, "ebook-only item")
        XCTAssertFalse(item(duration: nil, numAudioFiles: nil, numTracks: nil).isPlayableAudiobook, "missing duration")
        XCTAssertFalse(item(duration: 3600, numAudioFiles: 0, numTracks: 1).isPlayableAudiobook, "zero audio files")
        XCTAssertFalse(item(duration: 3600, numAudioFiles: 1, numTracks: 0).isPlayableAudiobook, "zero tracks")
        XCTAssertFalse(item(mediaType: "podcast", duration: 3600, numAudioFiles: 1, numTracks: 1).isPlayableAudiobook, "podcast item")
    }

    /// Tags may be edited with `update`, unless the account is limited
    /// to some tags.
    func test_permissionToEditTags() throws {
        func mayEdit(_ permissions: String) throws -> Bool {
            try decode(MeResponse.self, from: #"{"id":"u","username":"u","permissions":\#(permissions)}"#).permissions?.mayEditTags ?? false
        }
        XCTAssertTrue(try mayEdit(#"{"update":true,"accessAllTags":true}"#))
        XCTAssertFalse(try mayEdit(#"{"update":true,"accessAllTags":false}"#))
        XCTAssertFalse(try mayEdit(#"{"update":false,"accessAllTags":true}"#))
        XCTAssertTrue(try mayEdit(#"{"update":true}"#), "a server that does not say is not limiting")
    }

    func test_paged_response_decodes() throws {
        let json = """
        {"results": [], "total": 195, "limit": 2, "page": 0}
        """
        let resp = try decode(PagedLibraryItemsResponse.self, from: json)
        XCTAssertEqual(resp.total, 195)
        XCTAssertEqual(resp.page, 0)
    }

    func test_media_progress_decodes() throws {
        let json = """
        {
          "id": "p1",
          "libraryItemId": "abc",
          "episodeId": null,
          "duration": 68946.53,
          "progress": 0.5,
          "currentTime": 34473.26,
          "isFinished": false,
          "hideFromContinueListening": false,
          "lastUpdate": 1713189242894,
          "startedAt": 1713189242894,
          "finishedAt": null
        }
        """
        let progress = try decode(MediaProgress.self, from: json)
        XCTAssertEqual(progress.libraryItemId, "abc")
        XCTAssertEqual(progress.progress, 0.5, accuracy: 0.001)
        XCTAssertFalse(progress.isFinished)
    }

    func test_me_response_builds_progress_map() throws {
        let json = """
        {
          "id": "u1", "username": "mjones", "type": "root",
          "mediaProgress": [
            {"id": "p1", "libraryItemId": "abc", "episodeId": null,
             "duration": 100, "progress": 0.5, "currentTime": 50,
             "isFinished": false, "lastUpdate": 1},
            {"id": "p2", "libraryItemId": "def", "episodeId": null,
             "duration": 200, "progress": 1.0, "currentTime": 200,
             "isFinished": true, "lastUpdate": 2}
          ]
        }
        """
        let me = try decode(MeResponse.self, from: json)
        XCTAssertEqual(me.progressByItem.count, 2)
        XCTAssertEqual(me.progressByItem["abc"]?.progress, 0.5)
        XCTAssertEqual(me.progressByItem["def"]?.isFinished, true)
    }

    func test_collections_response_decodes_paginated_envelope() throws {
        let json = """
        {"results": [{
          "id": "c1", "libraryId": "lib1", "name": "Sci-Fi Epics",
          "description": null, "books": [], "lastUpdate": 1, "createdAt": 0
        }], "total": 1, "limit": 100, "page": 0}
        """
        let resp = try decode(CollectionsResponse.self, from: json)
        XCTAssertEqual(resp.results.first?.name, "Sci-Fi Epics")
        XCTAssertEqual(resp.results.first?.books?.count, 0)
        XCTAssertEqual(resp.total, 1)
        XCTAssertEqual(resp.limit, 100)
        XCTAssertEqual(resp.page, 0)
    }

    func test_collections_decode_minimal_and_malformed_books_preserving_order() throws {
        let json = """
        {"results": [{
          "id": "c1", "name": "Reading Order",
          "books": [
            {"id": "b3"},
            {"id": "b1", "media": "unexpected-shape"},
            null,
            {"title": "missing-id"},
            {"id": "b2", "libraryId": "lib1", "mediaType": "book"}
          ],
          "createdAt": 42
        }, {
          "id": "c2", "name": "Second",
          "books": [{"id": "b9"}]
        }], "total": 2, "limit": 100, "page": 0}
        """
        let resp = try decode(CollectionsResponse.self, from: json)
        XCTAssertEqual(resp.results.map(\.id), ["c1", "c2"])
        XCTAssertEqual(resp.results[0].books?.map(\.id), ["b3", "b1", "b2"])
        XCTAssertEqual(resp.results[1].books?.map(\.id), ["b9"])
    }
}

final class CoverURLTests: XCTestCase {
    private func service(_ url: String, token: String?) -> LibraryService {
        LibraryService(client: APIClient.default(config: ServerConfig(url: url, username: "u"), token: token))
    }

    private func item(id: String = "abc", coverPath: String?, updatedAt: Int64? = 1_700_000_000_000) -> ShelfCore.LibraryItem {
        ShelfCore.LibraryItem(
            id: id,
            libraryId: "lib",
            mediaType: "book",
            addedAt: 1_690_000_000_000,
            updatedAt: updatedAt,
            media: Media(
                id: "m-\(id)",
                metadata: MediaMetadata(
                    title: "Book", subtitle: nil, authorName: "Author", narratorName: nil,
                    seriesName: nil, genres: nil, publishedYear: nil, description: nil,
                    isbn: nil, asin: nil, language: nil, explicit: nil, abridged: nil
                ),
                coverPath: coverPath,
                tags: nil, numTracks: 1, numAudioFiles: 1, numChapters: 1, duration: 100, size: nil
            ),
            numFiles: nil,
            size: nil
        )
    }

    func test_cover_url_never_carries_the_token() {
        let url = service("audiobooks.example.com", token: "tok").coverURL(itemId: "abc")
        XCTAssertEqual(url?.absoluteString, "https://audiobooks.example.com/api/items/abc/cover")
    }

    func test_cover_url_keeps_a_server_subpath() {
        let url = service("https://example.com/audiobookshelf", token: nil).coverURL(itemId: "abc")
        XCTAssertEqual(url?.absoluteString, "https://example.com/audiobookshelf/api/items/abc/cover")
    }

    func test_cover_url_for_item_is_nil_when_server_reports_no_cover() {
        let svc = service("https://example.com", token: "tok")
        XCTAssertNil(svc.coverURL(for: item(coverPath: nil)))
        XCTAssertNil(svc.coverURL(for: item(coverPath: "")))
        XCTAssertNil(LibraryService.coverURL(for: item(coverPath: nil), base: URL(string: "https://example.com")))
    }

    func test_cover_url_for_item_includes_stable_freshness_token_and_changes_on_metadata_updates() throws {
        let svc = service("https://example.com/audiobookshelf/", token: "secret-tok")
        let original = item(coverPath: "/metadata/items/abc/cover.jpg", updatedAt: 1_700_000_000_000)
        let same = item(coverPath: "/metadata/items/abc/cover.jpg", updatedAt: 1_700_000_000_000)
        let touched = item(coverPath: "/metadata/items/abc/cover.jpg", updatedAt: 1_700_000_050_000)
        let replacedPath = item(coverPath: "/metadata/items/abc/cover.png", updatedAt: 1_700_000_000_000)
        let noTimestampV1 = item(coverPath: "/metadata/items/abc/cover.jpg", updatedAt: nil)
        let noTimestampV2 = item(coverPath: "/metadata/items/abc/cover.png", updatedAt: nil)

        let url1 = try XCTUnwrap(svc.coverURL(for: original))
        let urlSame = try XCTUnwrap(svc.coverURL(for: same))
        let urlTouched = try XCTUnwrap(svc.coverURL(for: touched))
        let urlReplacedPath = try XCTUnwrap(svc.coverURL(for: replacedPath))
        let urlNoTs1 = try XCTUnwrap(svc.coverURL(for: noTimestampV1))
        let urlNoTs2 = try XCTUnwrap(svc.coverURL(for: noTimestampV2))

        XCTAssertEqual(url1.path, "/audiobookshelf/api/items/abc/cover")
        XCTAssertFalse(url1.absoluteString.contains("secret-tok"))
        XCTAssertNotNil(URLComponents(url: url1, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "ts" })?.value)
        XCTAssertEqual(url1, urlSame, "identical metadata keeps a stable cache key")
        XCTAssertNotEqual(url1, urlTouched, "an updatedAt change busts cached covers")
        XCTAssertNotEqual(url1, urlReplacedPath, "a coverPath change busts cached covers")
        XCTAssertNotEqual(urlNoTs1, urlNoTs2, "a coverPath change busts cached covers even when updatedAt is absent")
        XCTAssertEqual(
            url1,
            LibraryService.coverURL(for: original, base: URL(string: "https://example.com/audiobookshelf/")),
            "instance and static cover URL builders produce the same cache key"
        )
    }
}

final class TrackURLTests: XCTestCase {
    private let service = LibraryService(
        client: APIClient.default(config: ServerConfig(url: "audiobooks.example.com", username: "u"), token: "tok")
    )

    private func session(playMethod: Int, serverVersion: String?) throws -> PlaybackSession {
        let version = serverVersion.map { "\"\($0)\"" } ?? "null"
        let json = """
        {
          "id": "sess-1",
          "libraryItemId": "i1",
          "displayTitle": "Book",
          "duration": 100,
          "playMethod": \(playMethod),
          "serverVersion": \(version),
          "audioTracks": [
            {"index": 1, "duration": 60, "contentUrl": "/api/items/i1/file/11", "mimeType": "audio/mpeg", "startOffset": 0,
             "metadata": {"filename": "01.mp3", "ext": ".mp3"}},
            {"index": 2, "duration": 40, "contentUrl": "/api/items/i1/file/12", "mimeType": "audio/mpeg", "startOffset": 60}
          ]
        }
        """
        return try JSONDecoder().decode(PlaybackSession.self, from: Data(json.utf8))
    }

    func test_direct_play_on_current_server_uses_token_free_session_url() throws {
        let sess = try session(playMethod: 0, serverVersion: "2.38.0")
        let url = service.publicTrackURL(for: sess.audioTracks[1], in: sess)
        XCTAssertEqual(url?.absoluteString, "https://audiobooks.example.com/public/session/sess-1/track/2")
    }

    func test_old_server_or_transcode_falls_back_to_authenticated_content_url() throws {
        let old = try session(playMethod: 0, serverVersion: "2.21.0")
        XCTAssertNil(service.publicTrackURL(for: old.audioTracks[0], in: old))
        let unknown = try session(playMethod: 0, serverVersion: nil)
        XCTAssertNil(service.publicTrackURL(for: unknown.audioTracks[0], in: unknown))
        let transcode = try session(playMethod: 2, serverVersion: "2.38.0")
        XCTAssertNil(service.publicTrackURL(for: transcode.audioTracks[0], in: transcode))
        XCTAssertEqual(
            service.contentURL(for: old.audioTracks[0])?.absoluteString,
            "https://audiobooks.example.com/api/items/i1/file/11"
        )
    }

    func test_track_file_extension_prefers_metadata_then_mime_type() throws {
        let sess = try session(playMethod: 0, serverVersion: "2.38.0")
        XCTAssertEqual(sess.audioTracks[0].fileExtension, "mp3")
        XCTAssertEqual(sess.audioTracks[1].fileExtension, "mp3")
    }

    func test_server_version_comparison() {
        XCTAssertTrue(ServerVersion.isAtLeast("2.22.0", major: 2, minor: 22))
        XCTAssertTrue(ServerVersion.isAtLeast("3.0.0-beta", major: 2, minor: 22))
        XCTAssertFalse(ServerVersion.isAtLeast("2.9.5", major: 2, minor: 22))
        XCTAssertFalse(ServerVersion.isAtLeast(nil, major: 2, minor: 22))
    }
}
