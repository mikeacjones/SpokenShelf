import CryptoKit
import Foundation
import XCTest
@testable import ShelfCore
@testable import ShelfPhoneCore
@testable import ShelfWatchCore
@testable import SpokenShelf

/// Minimal loopback HTTP/1.1 server using POSIX sockets so tests can drive
/// the real background `URLSessionDownloadTransport` (which ignores
/// `URLProtocol` and fails against `NWListener` in the iOS Simulator).
private final class DownloadLoopbackServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
    }

    struct RouteResponse: Sendable {
        let status: Int
        let statusText: String
        let contentType: String
        let body: Data
        /// Overrides `Content-Length` (e.g. to simulate a truncated response).
        var declaredLength: Int? = nil
        var etag: String? = "\"v1\""
        var extraHeaders: [String: String] = [:]
        /// When set, writes chunks of this size with `chunkDelay` between them
        /// so tests can pause a live transfer mid-flight.
        var chunkSize: Int = 65_536
        var chunkDelay: TimeInterval = 0
        var supportsRanges: Bool = true
    }

    private let listening: Int32
    let port: UInt16
    private let lock = NSLock()
    private var _requests: [Request] = []
    private var _handler: (@Sendable (Request, Int) -> RouteResponse)?
    private var _closed = false

    init(handler: @escaping @Sendable (Request, Int) -> RouteResponse) throws {
        self._handler = handler
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound, listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        self.listening = fd
        self.port = UInt16(bigEndian: address.sin_port)

        Thread.detachNewThread { [weak self] in
            while let self {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if self.lock.withLock({ self._closed }) { return }
                    continue
                }
                var noSigPipe: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { [weak self] in
                    self?.serve(client: client)
                }
            }
        }
    }

    deinit {
        stop()
    }

    func stop() {
        let shouldClose = lock.withLock {
            if _closed { return false }
            _closed = true
            return true
        }
        if shouldClose {
            shutdown(listening, SHUT_RDWR)
            close(listening)
        }
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    var requests: [Request] { lock.withLock { _requests } }

    private func serve(client: Int32) {
        defer { close(client) }
        guard let rawRequest = readHeaders(client: client),
              let parsed = parseRequest(rawRequest)
        else { return }

        let (attempt, handler) = lock.withLock { () -> (Int, (@Sendable (Request, Int) -> RouteResponse)?) in
            _requests.append(parsed)
            let count = _requests.filter { $0.path == parsed.path }.count
            return (count, _handler)
        }
        guard let handler else { return }
        let route = handler(parsed, attempt)

        let total = route.declaredLength ?? route.body.count
        var status = route.status
        var statusText = route.statusText
        var payload = route.body
        var headers: [(String, String)] = [
            ("Content-Type", route.contentType),
            ("Connection", "close"),
        ]
        if let etag = route.etag {
            headers.append(("ETag", etag))
        }
        if route.supportsRanges {
            headers.append(("Accept-Ranges", "bytes"))
        }
        for (k, v) in route.extraHeaders {
            headers.append((k, v))
        }

        if status == 200, route.supportsRanges,
           let rangeHeader = parsed.headers["range"],
           let start = parseByteRangeStart(rangeHeader),
           start >= 0, start < route.body.count
        {
            let ifRangeMatches = parsed.headers["if-range"].map { $0 == route.etag } ?? true
            if ifRangeMatches {
                status = 206
                statusText = "Partial Content"
                payload = route.body.subdata(in: start..<route.body.count)
                let end = route.body.count - 1
                headers.append(("Content-Range", "bytes \(start)-\(end)/\(total)"))
                headers.append(("Content-Length", "\(payload.count)"))
            } else {
                headers.append(("Content-Length", "\(total)"))
            }
        } else {
            headers.append(("Content-Length", "\(total)"))
        }

        var head = "HTTP/1.1 \(status) \(statusText)\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"
        guard writeAll(client: client, data: Data(head.utf8)) else { return }
        if parsed.method == "HEAD" { return }

        let step = max(route.chunkSize, 1)
        var offset = 0
        while offset < payload.count {
            let end = min(offset + step, payload.count)
            let slice = payload.subdata(in: offset..<end)
            guard writeAll(client: client, data: slice) else { return }
            offset = end
            if route.chunkDelay > 0, offset < payload.count {
                Thread.sleep(forTimeInterval: route.chunkDelay)
            }
        }
    }

    private func readHeaders(client: Int32) -> String? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.count < 65_536 {
            let n = recv(client, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(buf, count: n)
            if data.range(of: separator) != nil { break }
        }
        guard !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func parseRequest(_ raw: String) -> Request? {
        let lines = raw.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        return Request(method: String(parts[0]), path: String(parts[1]), headers: headers)
    }

    private func parseByteRangeStart(_ header: String) -> Int? {
        let trimmed = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst("bytes=".count)
        guard let dash = spec.firstIndex(of: "-") else { return nil }
        return Int(spec[..<dash])
    }

    private func writeAll(client: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < data.count {
                let n = send(client, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

/// End-to-end integration tests exercising the real `DownloadManager` and
/// real background `URLSessionDownloadTransport` over loopback HTTP.
@MainActor
final class DownloadTransportIntegrationTests: XCTestCase {
    private var tempDir: URL!
    private var store: DownloadStore!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = DownloadStore(directory: tempDir.appendingPathComponent("Downloads"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeItem(_ id: String, title: String = "Book") throws -> ShelfCore.LibraryItem {
        let object: [String: Any] = [
            "id": id,
            "libraryId": "lib",
            "mediaType": "book",
            "addedAt": 0,
            "media": ["id": "m-\(id)", "metadata": ["title": title], "duration": 600],
        ]
        return try JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func makePayload(size: Int, seed: UInt8) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { raw in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<size {
                bytes[i] = UInt8((i &* 31 &+ Int(seed)) & 0xFF)
            }
        }
        return data
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeManager(refreshToken: (@MainActor (String?) async -> String?)? = nil) -> DownloadManager {
        DownloadManager(
            store: store,
            identifier: "tv.cruzjones.spokenshelf.tests.real.\(UUID().uuidString)",
            refreshToken: refreshToken,
            retryDelay: { _ in 0 },
            relaunchGrace: 0
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// Reproduces the release bug: Audiobookshelf's cached `metadata.size`
    /// is larger than the actual file served on disk (e.g. after in-place
    /// re-tagging/metadata edits without a rescan: 139,954,855 served vs
    /// 140,093,394 expected). The HTTP response delivers every byte it
    /// promised (`Content-Length == received`), so the download must succeed
    /// instead of rejecting the file and retrying until failure.
    func test_staleMetadataSizeLargerThanServedFileCompletesOverRealTransport() async throws {
        let actualSize = 2_000_000
        let staleExpectedSize = Int64(actualSize + 138_539)
        let payload = makePayload(size: actualSize, seed: 1)
        let expectedHash = sha256(payload)

        let server = try DownloadLoopbackServer { _, _ in
            .init(status: 200, statusText: "OK", contentType: "audio/mp4", body: payload)
        }
        defer { server.stop() }

        let manager = makeManager()
        let url = server.baseURL.appendingPathComponent("api/items/ssr/file/1")
        manager.start(
            item: try makeItem("ssr", title: "The Stainless Steel Rat"),
            parts: [.init(index: 1, url: url, fileName: "ssr.m4b", startOffset: 0, duration: 600, expectedBytes: staleExpectedSize)],
            token: "tok-1",
            allowsCellular: true
        )

        await waitUntil("stale-smaller download to settle") {
            let status = self.store.record(for: "ssr")?.status
            return status == .completed || status == .failed
        }

        let record = try XCTUnwrap(store.record(for: "ssr"))
        XCTAssertEqual(record.status, .completed, "lastError: \(record.lastError ?? "nil")")
        XCTAssertEqual(record.totalBytes, Int64(actualSize))
        XCTAssertEqual(record.downloadedBytes, Int64(actualSize))
        XCTAssertEqual(server.requests.count, 1, "should succeed on the first transfer without retrying")

        let tracks = try XCTUnwrap(store.localTracks(for: "ssr"))
        let saved = try Data(contentsOf: tracks[0].url)
        XCTAssertEqual(saved.count, actualSize)
        XCTAssertEqual(sha256(saved), expectedHash)
    }

    /// The symmetric case: the file grew on disk after Audiobookshelf's last
    /// scan (e.g. embedded cover art), so `Content-Length` is larger than
    /// cached `metadata.size`.
    func test_staleMetadataSizeSmallerThanServedFileCompletesOverRealTransport() async throws {
        let actualSize = 2_000_000
        let staleExpectedSize = Int64(actualSize - 138_539)
        let payload = makePayload(size: actualSize, seed: 2)
        let expectedHash = sha256(payload)

        let server = try DownloadLoopbackServer { _, _ in
            .init(status: 200, statusText: "OK", contentType: "audio/mp4", body: payload)
        }
        defer { server.stop() }

        let manager = makeManager()
        let url = server.baseURL.appendingPathComponent("api/items/grown/file/1")
        manager.start(
            item: try makeItem("grown", title: "Embedded Cover Book"),
            parts: [.init(index: 1, url: url, fileName: "grown.m4b", startOffset: 0, duration: 600, expectedBytes: staleExpectedSize)],
            token: "tok-1",
            allowsCellular: true
        )

        await waitUntil("stale-larger download to settle") {
            let status = self.store.record(for: "grown")?.status
            return status == .completed || status == .failed
        }

        let record = try XCTUnwrap(store.record(for: "grown"))
        XCTAssertEqual(record.status, .completed, "lastError: \(record.lastError ?? "nil")")
        XCTAssertEqual(record.totalBytes, Int64(actualSize))
        XCTAssertEqual(record.downloadedBytes, Int64(actualSize))
        let tracks = try XCTUnwrap(store.localTracks(for: "grown"))
        let saved = try Data(contentsOf: tracks[0].url)
        XCTAssertEqual(sha256(saved), expectedHash)
    }

    /// Multi-part multi-megabyte download over real background URLSession:
    /// validates auth headers, bounded concurrency, progress, and exact bytes.
    func test_multiPartDownloadCompletesByteForByteOverRealTransport() async throws {
        let part1 = makePayload(size: 3_000_000, seed: 11)
        let part2 = makePayload(size: 2_500_000, seed: 22)
        let part3 = makePayload(size: 2_000_000, seed: 33)
        let part4 = makePayload(size: 1_500_000, seed: 44)
        let payloads = [part1, part2, part3, part4]

        let server = try DownloadLoopbackServer { req, _ in
            let idx = Int(req.path.split(separator: "/").last ?? "1") ?? 1
            let body = payloads[max(0, min(idx - 1, payloads.count - 1))]
            return .init(status: 200, statusText: "OK", contentType: "audio/mpeg", body: body)
        }
        defer { server.stop() }

        let manager = makeManager(refreshToken: { _ in "fresh-token" })
        let parts = payloads.enumerated().map { offset, data in
            DownloadManager.PartRequest(
                index: offset + 1,
                url: server.baseURL.appendingPathComponent("api/items/multi/file/\(offset + 1)"),
                fileName: "multi-\(offset + 1).mp3",
                startOffset: Double(offset * 100),
                duration: 100,
                expectedBytes: Int64(data.count)
            )
        }
        manager.start(item: try makeItem("multi"), parts: parts, token: "initial-token", allowsCellular: true)

        await waitUntil("multi-part download to finish") {
            let status = self.store.record(for: "multi")?.status
            return status == .completed || status == .failed
        }

        let record = try XCTUnwrap(store.record(for: "multi"))
        XCTAssertEqual(record.status, .completed, "lastError: \(record.lastError ?? "nil")")
        XCTAssertTrue(store.isComplete("multi"))
        XCTAssertEqual(record.downloadedBytes, Int64(payloads.reduce(0) { $0 + $1.count }))
        let tracks = try XCTUnwrap(store.localTracks(for: "multi"))
        XCTAssertEqual(tracks.count, 4)
        for (track, expected) in zip(tracks, payloads) {
            let saved = try Data(contentsOf: track.url)
            XCTAssertEqual(sha256(saved), sha256(expected))
        }
        XCTAssertTrue(server.requests.allSatisfy { $0.headers["authorization"] == "Bearer fresh-token" })
    }

    /// Real pause/resume over background URLSession with HTTP 206 Partial
    /// Content and a refreshed token injected in `willBeginDelayedRequest`.
    func test_pauseAndResumeMidTransferCompletesByteForByteOverRealTransport() async throws {
        let actualSize = 2_000_000
        let staleExpectedSize = Int64(actualSize + 138_539)
        let payload = makePayload(size: actualSize, seed: 7)
        let expectedHash = sha256(payload)

        let server = try DownloadLoopbackServer { _, attempt in
            .init(
                status: 200,
                statusText: "OK",
                contentType: "audio/mp4",
                body: payload,
                chunkSize: 65_536,
                chunkDelay: attempt == 1 ? 0.04 : 0
            )
        }
        defer { server.stop() }

        var activeToken = "token-before-pause"
        let manager = makeManager(refreshToken: { _ in activeToken })
        let url = server.baseURL.appendingPathComponent("api/items/resumable/file/1")
        manager.start(
            item: try makeItem("resumable"),
            parts: [.init(index: 1, url: url, fileName: "resumable.m4b", startOffset: 0, duration: 600, expectedBytes: staleExpectedSize)],
            token: activeToken,
            allowsCellular: true
        )

        await waitUntil("partial bytes written") {
            (self.store.record(for: "resumable")?.downloadedBytes ?? 0) >= 200_000
        }
        manager.pause(id: "resumable")
        await waitUntil("resume data persisted") {
            self.store.resumeData(recordID: "resumable", partIndex: 1) != nil
        }

        activeToken = "token-after-resume"
        manager.resume(id: "resumable", allowsCellular: true, token: activeToken)

        await waitUntil("resumed download to complete") {
            let status = self.store.record(for: "resumable")?.status
            return status == .completed || status == .failed
        }

        let record = try XCTUnwrap(store.record(for: "resumable"))
        XCTAssertEqual(record.status, .completed, "lastError: \(record.lastError ?? "nil")")
        XCTAssertGreaterThanOrEqual(server.requests.count, 2)
        let resumedReq = try XCTUnwrap(server.requests.last)
        XCTAssertTrue(resumedReq.headers["range"]?.hasPrefix("bytes=") ?? false, "expected Range header, got \(resumedReq.headers)")
        XCTAssertEqual(resumedReq.headers["authorization"], "Bearer token-after-resume")

        let tracks = try XCTUnwrap(store.localTracks(for: "resumable"))
        let saved = try Data(contentsOf: tracks[0].url)
        XCTAssertEqual(saved.count, actualSize)
        XCTAssertEqual(sha256(saved), expectedHash)
    }

    /// A captive portal or auth proxy returning HTTP 200 with an HTML body
    /// must never be saved as a completed audiobook even though its
    /// `Content-Length` matches the received bytes.
    func test_captivePortalHTML200IsRejectedAndNeverSavedAsAudio() async throws {
        let html = Data("<html><body><h1>Sign in to airport Wi-Fi</h1></body></html>".utf8)
        let server = try DownloadLoopbackServer { _, _ in
            .init(status: 200, statusText: "OK", contentType: "text/html; charset=utf-8", body: html)
        }
        defer { server.stop() }

        let manager = makeManager()
        let url = server.baseURL.appendingPathComponent("api/items/portal/file/1")
        manager.start(
            item: try makeItem("portal"),
            parts: [.init(index: 1, url: url, fileName: "portal.m4b", startOffset: 0, duration: 600, expectedBytes: 50_000_000)],
            token: "tok",
            allowsCellular: true
        )

        await waitUntil("captive portal download to fail") {
            let status = self.store.record(for: "portal")?.status
            return status == .completed || status == .failed
        }

        let record = try XCTUnwrap(store.record(for: "portal"))
        XCTAssertEqual(record.status, .failed)
        XCTAssertNil(store.localTracks(for: "portal"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0 != "downloads.json" }
        XCTAssertEqual(leftovers, [])
    }

    /// A server that drops the connection before `Content-Length` bytes are
    /// sent must be detected as truncated, retried, and completed once the
    /// full file arrives.
    func test_truncatedTransferIsDetectedRetriedAndCompletesOverRealTransport() async throws {
        let full = makePayload(size: 1_000_000, seed: 9)
        let truncated = full.prefix(250_000)
        let expectedHash = sha256(full)

        let server = try DownloadLoopbackServer { _, attempt in
            if attempt == 1 {
                return .init(
                    status: 200,
                    statusText: "OK",
                    contentType: "audio/mp4",
                    body: Data(truncated),
                    declaredLength: full.count
                )
            }
            return .init(status: 200, statusText: "OK", contentType: "audio/mp4", body: full)
        }
        defer { server.stop() }

        let manager = makeManager()
        let url = server.baseURL.appendingPathComponent("api/items/trunc/file/1")
        manager.start(
            item: try makeItem("trunc"),
            parts: [.init(index: 1, url: url, fileName: "trunc.m4b", startOffset: 0, duration: 600, expectedBytes: Int64(full.count))],
            token: "tok",
            allowsCellular: true
        )

        await waitUntil("truncated download to recover and complete") {
            let status = self.store.record(for: "trunc")?.status
            return status == .completed || status == .failed
        }

        let record = try XCTUnwrap(store.record(for: "trunc"))
        XCTAssertEqual(record.status, .completed, "lastError: \(record.lastError ?? "nil")")
        XCTAssertGreaterThanOrEqual(server.requests.count, 2)
        let tracks = try XCTUnwrap(store.localTracks(for: "trunc"))
        let saved = try Data(contentsOf: tracks[0].url)
        XCTAssertEqual(sha256(saved), expectedHash)
    }
}
