import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

final class APIClientTests: XCTestCase {
    func test_url_composition_with_absolute_path() throws {
        let client = APIClient.default(config: ServerConfig(url: "https://audiobooks.example.com", username: "u"), token: nil)
        let url = try client.url("/api/me")
        XCTAssertEqual(url.absoluteString, "https://audiobooks.example.com/api/me")
    }

    func test_url_adds_query() throws {
        let client = APIClient.default(config: ServerConfig(url: "audiobooks.example.com", username: "u"), token: nil)
        let url = try client.url("/api/libraries/123/items", query: [URLQueryItem(name: "limit", value: "10")])
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "audiobooks.example.com")
        XCTAssertEqual(url.path, "/api/libraries/123/items")
        XCTAssertEqual(url.query, "limit=10")
    }

    func test_server_config_baseURL_adds_https_when_missing() {
        XCTAssertEqual(ServerConfig(url: "audiobooks.example.com", username: "u").baseURL?.absoluteString, "https://audiobooks.example.com")
        XCTAssertEqual(ServerConfig(url: "http://10.0.0.1:13378", username: "u").baseURL?.absoluteString, "http://10.0.0.1:13378")
    }

    func test_server_config_baseURL_nil_when_empty() {
        XCTAssertNil(ServerConfig(url: "  ", username: "u").baseURL)
    }

    func test_subdirectory_trailing_slashes_are_normalized_to_single_slash_api_paths() throws {
        XCTAssertEqual(
            ServerConfig.normalize("https://example.com/audiobookshelf/")?.absoluteString,
            "https://example.com/audiobookshelf"
        )
        XCTAssertEqual(
            ServerConfig.normalize("https://example.com/audiobookshelf///")?.absoluteString,
            "https://example.com/audiobookshelf"
        )
        XCTAssertEqual(
            ServerConfig.normalize("https://example.com/")?.absoluteString,
            "https://example.com"
        )

        let fromConfig = APIClient.default(
            config: ServerConfig(url: "https://example.com/audiobookshelf/", username: "u"),
            token: nil
        )
        XCTAssertEqual(try fromConfig.url("/api/me").absoluteString, "https://example.com/audiobookshelf/api/me")
        XCTAssertEqual(try fromConfig.url("api/libraries").absoluteString, "https://example.com/audiobookshelf/api/libraries")

        // Even when constructed directly with a raw trailing-slash URL.
        let direct = APIClient(
            baseURL: URL(string: "https://example.com/audiobookshelf/")!,
            token: nil,
            session: .shared,
            decoder: JSONDecoder(),
            encoder: JSONEncoder()
        )
        XCTAssertEqual(try direct.url("/api/me").absoluteString, "https://example.com/audiobookshelf/api/me")
        XCTAssertEqual(try direct.url("/api/items/1/cover").absoluteString, "https://example.com/audiobookshelf/api/items/1/cover")
    }
}

final class LoginDecodingTests: XCTestCase {
    func test_login_response_decodes_real_server_shape() throws {
        let json = """
        {
          "user": {
            "id": "abc",
            "username": "mjones",
            "email": null,
            "type": "root",
            "token": "jwt.token.here",
            "mediaProgress": []
          }
        }
        """.data(using: .utf8)!
        let resp = try JSONDecoder().decode(LoginResponse.self, from: json)
        XCTAssertEqual(resp.user.id, "abc")
        XCTAssertEqual(resp.user.token, "jwt.token.here")
        XCTAssertEqual(resp.user.type, "root")
        XCTAssertEqual(resp.user.bearerToken, "jwt.token.here")
    }

    func test_login_response_prefers_access_token_over_legacy_token() throws {
        let json = """
        {"user": {"id": "abc", "username": "mjones", "token": "legacy", "accessToken": "access", "refreshToken": "refresh"}}
        """.data(using: .utf8)!
        let user = try JSONDecoder().decode(LoginResponse.self, from: json).user
        XCTAssertEqual(user.bearerToken, "access")
        XCTAssertEqual(user.refreshToken, "refresh")
    }

    func test_login_response_decodes_once_the_legacy_token_is_gone() throws {
        let json = """
        {"user": {"id": "abc", "username": "mjones", "accessToken": "access", "refreshToken": null}}
        """.data(using: .utf8)!
        let user = try JSONDecoder().decode(LoginResponse.self, from: json).user
        XCTAssertEqual(user.bearerToken, "access")
        XCTAssertNil(user.refreshToken)
    }
}

final class KeychainTests: XCTestCase {
    // Uses a unique service to avoid polluting real keychain entries.
    private var keychain: Keychain { Keychain(service: "tv.cruzjones.spokenshelf.tests.\(UUID().uuidString)") }

    func test_set_get_delete_roundtrip() throws {
        let kc = keychain
        try kc.set("hunter2", for: "password")
        XCTAssertEqual(kc.get("password"), "hunter2")
        try kc.set("updated", for: "password")
        XCTAssertEqual(kc.get("password"), "updated")
        kc.delete("password")
        XCTAssertNil(kc.get("password"))
    }

    func test_anAddressSchemeIsTakenInAnyCase() {
        XCTAssertEqual(ServerConfig.normalize("HTTP://127.0.0.1:13401")?.absoluteString, "http://127.0.0.1:13401")
        XCTAssertEqual(ServerConfig.normalize("Https://Books.Example.com")?.scheme, "https")
        XCTAssertEqual(ServerConfig.normalize("books.example.com")?.absoluteString, "https://books.example.com")
    }
}
