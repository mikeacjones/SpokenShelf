import Foundation

/// Downloads audiobook files for offline play.
///
/// A book is one transfer per audio file. At most `maxConcurrentTransfers`
/// run at once across all books; the remaining parts wait in the record as
/// `queued` and start as earlier transfers finish. Keeping an explicit cap
/// here matters even for the system's background session because HTTP/2
/// multiplexes streams over a single TCP connection and bypasses
/// `httpMaximumConnectionsPerHost`, so launching every file of a multi-track
/// book at once overwhelms reverse proxies and request timeouts. A record
/// completes when every file is in the downloads folder at the size the
/// server reported.
///
/// Failures are sorted by kind. Network trouble, 5xx, 429 and short files
/// are retried with exponential backoff, from resume data when the
/// transfer left some, up to `maxRetries` times per file. The retry is
/// handed over at once, to begin when its backoff is over: a timer here
/// would stop with the app. A 401 asks `refreshToken` for a new token and
/// retries once. A 404 or any other refusal fails the whole book, because
/// one missing file makes it unplayable, and removes what was downloaded.
///
/// Each transfer carries its record id and part index as a `TaskTag`,
/// which the background session persists, so after a relaunch the
/// manager reattaches running transfers to their parts, then starts the
/// parts that were still queued.
@MainActor
public final class DownloadManager {
    public nonisolated static let sessionIdentifier = "tv.cruzjones.spokenshelf.downloads"

    public let store: DownloadStore
    private let transport: DownloadTransport

    /// Transfers this manager lets run at once across every book.
    public var maxConcurrentTransfers = URLSessionDownloadTransport.connectionsAtOnce
    /// Retries per file for transient failures before the book fails.
    private let maxRetries = 5
    /// Seconds to wait before retry number `attempt` (1-based).
    public var retryDelay: @MainActor (Int) -> TimeInterval
    /// Returns a fresh token after the server rejected `rejected` with a
    /// 401, or nil when there is none; with nothing rejected, the token as
    /// it is now. The app wires this to `AuthStore.recoverToken(rejected:)`.
    /// Without it a 401 fails the book.
    public var refreshToken: (@MainActor (_ rejected: String?) async -> String?)?
    /// When it returns a file URL for a part's remote URL, that file is
    /// copied into place instead of fetched (demo mode; background
    /// sessions ignore custom `URLProtocol`s).
    public var localSourceProvider: (@Sendable (URL) -> URL?)?
    /// The server's custom request headers (proxies that need one).
    public var extraHeaders: @MainActor () -> [String: String] = { [:] }
    /// The server's current base address, used to retarget paused or failed
    /// downloads when the server address changes.
    public var serverBaseURL: @MainActor () -> URL? = { nil }

    private struct PartKey: Hashable {
        let recordID: String
        let partIndex: Int
    }

    /// Transfers in flight, by part. Local copies use negative ids.
    private var running: [PartKey: Int] = [:]
    /// Parts waiting for a token refresh.
    private var waitingToRetry: Set<PartKey> = []
    /// Parts whose paused transfer hasn't handed over its resume data yet.
    private var awaitingResumeData: Set<PartKey> = []
    /// Parts that already had their one token refresh.
    private var refreshedAfter401: Set<PartKey> = []
    /// Access tokens by record, in memory only. After a relaunch there is
    /// none until a transfer is let go and asks for one.
    private var tokens: [String: String] = [:]
    private var localTaskIDs: Set<Int> = []
    private var nextLocalTaskID = -1
    /// False until transfers from an earlier launch are reattached, so the
    /// slot count is right before anything new starts.
    private var hasAdoptedExistingTasks = false
    private let relaunchGrace: TimeInterval
    /// Called with a book's cover address when its download starts, so the
    /// app can put the cover in its image cache while the server is still
    /// reachable. Images are the platform's business, not this package's.
    public var prefetchCover: (@MainActor (URL) -> Void)?

    /// - Parameters:
    ///   - transport: The network side; a background `URLSession` with
    ///     `identifier` by default.
    ///   - relaunchGrace: How long to wait after reattaching for events the
    ///     system delivers for transfers that ended while the app was gone,
    ///     before restarting parts that have no transfer.
    public init(
        store: DownloadStore,
        identifier: String = DownloadManager.sessionIdentifier,
        transport: DownloadTransport? = nil,
        refreshToken: (@MainActor (_ rejected: String?) async -> String?)? = nil,
        localSourceProvider: (@Sendable (URL) -> URL?)? = nil,
        retryDelay: @escaping @MainActor (Int) -> TimeInterval = { min(pow(2, Double(max($0, 1) - 1)), 60) },
        relaunchGrace: TimeInterval = 3
    ) {
        self.store = store
        self.transport = transport ?? URLSessionDownloadTransport(identifier: identifier)
        self.refreshToken = refreshToken
        self.localSourceProvider = localSourceProvider
        self.retryDelay = retryDelay
        self.relaunchGrace = relaunchGrace
        self.transport.onEvent = { [weak self] event in self?.handle(event) }
        self.transport.authorization = { [weak self] taskID, tag in await self?.authorization(taskID: taskID, tag: tag) }
        adoptExistingTasks()
    }

    /// One audio file to fetch.
    public struct PartRequest {
        public let index: Int
        public let url: URL
        public let fileName: String
        public let startOffset: Double
        public let duration: Double
        /// The server's cached size for the file, used for progress up front
        /// and as a fallback length check when the response omits one.
        public var expectedBytes: Int64? = nil
    }

    /// Looks up the book's audio files and starts downloading them.
    ///
    /// The files come from the expanded item, so no playback session is
    /// opened just to learn their URLs. The token travels in the
    /// `Authorization` header, never in the URL, so it is not written to
    /// `downloads.json`.
    public func startDownload(item: LibraryItem, auth: AuthStore, allowsCellular: Bool) async throws {
        let service = LibraryService(client: auth.client)
        let expanded = try await service.expandedItem(id: item.id)
        let tracks = (expanded.media.tracks ?? []).sorted { $0.index < $1.index }
        guard !tracks.isEmpty else { throw DownloadError.noAudioFiles }

        var offset = 0.0
        var parts: [PartRequest] = []
        for (position, track) in tracks.enumerated() {
            guard let url = service.contentURL(for: track) else { throw DownloadError.invalidTrackURL }
            let fileName = tracks.count == 1
                ? Self.makeFileName(for: item, ext: track.fileExtension)
                : Self.makeFileName(for: item, ext: track.fileExtension, part: position + 1)
            let start = track.startOffset ?? offset
            let size = track.metadata?.size.flatMap { $0 > 0 ? $0 : nil }
            parts.append(PartRequest(index: track.index, url: url, fileName: fileName, startOffset: start, duration: track.duration, expectedBytes: size))
            offset = start + track.duration
        }

        start(
            item: item,
            parts: parts,
            // Read after the request above, which refreshes an expired token.
            token: auth.token,
            allowsCellular: allowsCellular,
            coverURL: service.coverURL(for: item),
            chapters: expanded.media.chapters
        )
    }

    /// Replaces any download of the book with a new one and queues its
    /// files.
    public func start(
        item: LibraryItem,
        parts: [PartRequest],
        token: String?,
        allowsCellular: Bool,
        coverURL: URL? = nil,
        chapters: [BookChapter]? = nil
    ) {
        guard let first = parts.first else { return }
        stopTransfers(recordID: item.id)
        store.removeResumeData(recordID: item.id)
        refreshedAfter401 = refreshedAfter401.filter { $0.recordID != item.id }

        let downloadParts = parts.map {
            DownloadPart(
                index: $0.index,
                fileName: $0.fileName,
                startOffset: $0.startOffset,
                duration: $0.duration,
                totalBytes: $0.expectedBytes,
                downloadedBytes: 0,
                state: .queued,
                remoteURL: DownloadStore.removingToken(from: $0.url.absoluteString),
                expectedBytes: $0.expectedBytes
            )
        }
        var record = DownloadRecord(
            id: item.id,
            title: item.title,
            author: item.authorName,
            duration: item.duration,
            fileName: first.fileName,
            remoteURL: DownloadStore.removingToken(from: first.url.absoluteString),
            totalBytes: nil,
            downloadedBytes: 0,
            status: .queued,
            lastError: nil,
            startedAt: .now,
            completedAt: nil,
            cachedItem: item,
            chapters: chapters,
            parts: downloadParts,
            allowsCellular: allowsCellular,
            lastPlayedAt: store.record(for: item.id)?.lastPlayedAt
        )
        record.recomputeBytes()
        if let token, !token.isEmpty { tokens[item.id] = token } else { tokens.removeValue(forKey: item.id) }
        store.batch {
            store.upsert(record)
            pump()
        }
        if let coverURL { prefetchCover?(coverURL) }
    }

    /// Stops the book's transfers but keeps what was downloaded: finished
    /// files stay, and running ones leave resume data so `resume(id:)`
    /// continues where they stopped.
    ///
    /// - Parameter keepingResumeData: false when the sign-in the
    ///   transfers were made under is ending. What the system keeps to
    ///   resume a transfer holds its whole request, token included: kept,
    ///   a token from an ended sign-in would stay on disk and be sent
    ///   again when the download is taken up. Without it the files that
    ///   were part-way start again; finished files stay.
    public func pause(id: String, keepingResumeData: Bool = true) {
        stopHoldingProgress(of: id, keep: keepingResumeData)
        guard var record = store.record(for: id), record.isActive else { return }
        waitingToRetry = waitingToRetry.filter { $0.recordID != id }
        for (key, taskID) in running where key.recordID == id {
            running.removeValue(forKey: key)
            if localTaskIDs.contains(taskID) {
                // A local copy finishes on its own; its result is dropped.
                localTaskIDs.remove(taskID)
                continue
            }
            guard keepingResumeData else {
                transport.cancel(taskID: taskID, producingResumeData: false) { _ in }
                continue
            }
            awaitingResumeData.insert(key)
            transport.cancel(taskID: taskID, producingResumeData: true) { [weak self] data in
                // Nothing to keep if the book was cancelled or removed meanwhile.
                guard let self, self.awaitingResumeData.remove(key) != nil else { return }
                if let data { self.store.saveResumeData(data, recordID: key.recordID, partIndex: key.partIndex) }
                self.pump()
            }
        }
        record.parts = record.parts?.map { part in
            var part = part
            if part.state == .downloading { part.state = .queued }
            // Nothing to go on from: a file that was part-way counts
            // as not begun.
            if !keepingResumeData, part.state != .complete { part.downloadedBytes = 0 }
            return part
        }
        if !keepingResumeData {
            store.removeResumeData(recordID: id)
            tokens.removeValue(forKey: id)
            record.progressHighWater = nil
            record.recomputeBytes()
        }
        record.status = .paused
        store.batch {
            store.upsert(record)
            pump()
        }
    }

    /// Lets go of what a paused or failed download kept of the sign-in
    /// it was made under: its token, and resume data, which holds one.
    public func forgetSignIn(id: String) {
        guard var record = store.record(for: id), !record.isActive else { return }
        tokens.removeValue(forKey: id)
        guard store.hasResumeData(recordID: id) else { return }
        store.removeResumeData(recordID: id)
        record.parts = record.parts?.map { part in
            var part = part
            if part.state != .complete { part.downloadedBytes = 0 }
            return part
        }
        record.progressHighWater = nil
        record.recomputeBytes()
        store.upsert(record)
    }

    /// Continues a paused or failed download. Parts with resume data pick
    /// up where they stopped; a failed book starts its files afresh.
    ///
    /// - Parameter token: the sign-in token as it is now. The one the
    ///   download began with may be from a sign-in since ended: after a
    ///   sign-out and back in, or a relaunch, it is refused, or worse,
    ///   still taken for a while by a server that should not see it.
    public func resume(id: String, allowsCellular: Bool? = nil, token: String? = nil) {
        guard var record = store.record(for: id), record.isResumable else { return }
        if let token, !token.isEmpty { tokens[id] = token }
        if record.parts == nil { record.parts = record.resolvedParts }
        let wasFailed = record.status == .failed
        record.parts = record.parts?.map { part in
            var part = part
            if part.state != .complete { part.state = .queued }
            if wasFailed { part.attempts = 0 }
            return part
        }
        if let allowsCellular { record.allowsCellular = allowsCellular }
        refreshedAfter401 = refreshedAfter401.filter { $0.recordID != id }
        record.status = .queued
        record.lastError = nil
        store.batch {
            store.upsert(record)
            pump()
        }
    }

    /// Stops the book and removes everything downloaded for it. The record
    /// stays, paused, so the book shows as not downloaded.
    public func cancel(id: String) {
        stopTransfers(recordID: id)
        store.removeResumeData(recordID: id)
        guard var record = store.record(for: id) else { return }
        store.removeFiles(for: record)
        record.parts = record.parts?.map { part in
            var part = part
            part.state = .queued
            part.downloadedBytes = 0
            part.attempts = 0
            return part
        }
        record.progressHighWater = nil
        record.recomputeBytes()
        record.status = .paused
        record.completedAt = nil
        store.batch {
            store.upsert(record)
            pump()
        }
    }

    /// Stops the book and deletes its record, files and resume data.
    public func remove(id: String) {
        remove(ids: [id])
    }

    /// Stops and deletes several books together. The queue moves on only
    /// once all are gone, so no book in the set is started on the way.
    public func remove(ids: Set<String>) {
        for id in ids {
            stopTransfers(recordID: id)
            tokens.removeValue(forKey: id)
        }
        store.remove(ids: ids)
        pump()
    }

    /// Stops every transfer and deletes every download. Progress and
    /// library data, which live outside the downloads folder, are kept.
    public func removeAll() {
        for id in Set(running.keys.map(\.recordID)) { stopTransfers(recordID: id) }
        waitingToRetry.removeAll()
        awaitingResumeData.removeAll()
        refreshedAfter401.removeAll()
        tokens.removeAll()
        store.removeAll()
    }

    /// Number of transfers in flight, for tests and diagnostics.
    public var activeTransferCount: Int { running.count }

    private func stopTransfers(recordID: String) {
        stopHoldingProgress(of: recordID, keep: false)
        for (key, taskID) in running where key.recordID == recordID {
            running.removeValue(forKey: key)
            if localTaskIDs.remove(taskID) == nil {
                transport.cancel(taskID: taskID, producingResumeData: false) { _ in }
            }
        }
        waitingToRetry = waitingToRetry.filter { $0.recordID != recordID }
        awaitingResumeData = awaitingResumeData.filter { $0.recordID != recordID }
    }

    // MARK: - Scheduling

    /// Starts queued parts, oldest book first and in playback order within
    /// a book, until every slot is taken.
    private func pump() {
        guard hasAdoptedExistingTasks else { return }
        store.batch {
            let books = store.records.values
                .filter(\.isActive)
                .sorted { $0.startedAt != $1.startedAt ? $0.startedAt < $1.startedAt : $0.id < $1.id }
            for book in books {
                for part in book.resolvedParts where part.state == .queued {
                    guard running.count < maxConcurrentTransfers else { break }
                    let key = PartKey(recordID: book.id, partIndex: part.index)
                    if waitingToRetry.contains(key) || awaitingResumeData.contains(key) || running[key] != nil { continue }
                    startTransfer(key)
                }
            }
            refreshBookStatuses()
        }
    }

    /// A book with a file in flight is `downloading`; one whose files are
    /// all waiting is `queued`.
    private func refreshBookStatuses() {
        for book in store.records.values where book.isActive {
            let busy = running.keys.contains { $0.recordID == book.id }
            let status: DownloadRecord.Status = busy ? .downloading : .queued
            if book.status != status {
                var record = book
                record.status = status
                store.upsert(record)
            }
        }
    }

    private func startTransfer(_ key: PartKey, notBefore: Date = .now) {
        guard var record = store.record(for: key.recordID), record.isActive else { return }
        if record.parts == nil { record.parts = record.resolvedParts }
        guard let position = record.parts?.firstIndex(where: { $0.index == key.partIndex }),
              let part = record.parts?[position], part.state == .queued
        else { return }
        guard let urlString = part.remoteURL ?? (position == 0 ? record.remoteURL : nil),
              let storedURL = URL(string: urlString)
        else {
            failBook(key.recordID, message: "This download is missing its file address; download the book again")
            return
        }
        let url = Self.resolvedURL(for: storedURL, serverBaseURL: serverBaseURL())
        let urlChanged = url != storedURL
        if urlChanged {
            record.parts?[position].remoteURL = url.absoluteString
            if position == 0 { record.remoteURL = url.absoluteString }
            record.parts?[position].downloadedBytes = 0
            record.progressHighWater = nil
            record.recomputeBytes()
        }
        record.parts?[position].state = .downloading
        record.status = .downloading
        store.upsert(record)

        let tag = TaskTag(recordID: key.recordID, partIndex: key.partIndex).encoded
        if let source = localSourceProvider?(url), source.isFileURL {
            copyLocalSource(source, key: key, tag: tag)
            return
        }

        var request = URLRequest(url: url)
        request.allowsCellularAccess = record.allowsCellular ?? false
        for (name, value) in extraHeaders() { request.setValue(value, forHTTPHeaderField: name) }
        if let token = tokens[key.recordID], !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let resumeData = urlChanged ? nil : store.resumeData(recordID: key.recordID, partIndex: key.partIndex)
        if urlChanged || resumeData != nil {
            // Drop stale resume data (which embeds the old URL) or consume it
            // for this transfer; a new failure will leave fresh resume data.
            store.removeResumeData(recordID: key.recordID, partIndex: key.partIndex)
        }
        running[key] = transport.start(request, resumeData: resumeData, tag: tag, notBefore: notBefore)
    }

    /// Rebuilds a stored file URL against the current server base address,
    /// replacing scheme, host, port, and any subdirectory prefix while keeping
    /// the Audiobookshelf path and query intact.
    nonisolated static func resolvedURL(for storedURL: URL, serverBaseURL: URL?) -> URL {
        guard let serverBaseURL,
              let storedComps = URLComponents(url: storedURL, resolvingAgainstBaseURL: false),
              let baseComps = URLComponents(url: serverBaseURL, resolvingAgainstBaseURL: false),
              baseComps.host?.isEmpty == false
        else { return storedURL }

        let storedPath = storedComps.percentEncodedPath
        let relativePath: String
        if let marker = ["/api/", "/s/item/", "/public/"].compactMap({ storedPath.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            relativePath = String(storedPath[marker.lowerBound...])
        } else {
            relativePath = storedPath.hasPrefix("/") ? storedPath : "/" + storedPath
        }

        let basePath = ServerConfig.strippingTrailingSlashes(baseComps.percentEncodedPath)
        var result = URLComponents()
        result.scheme = baseComps.scheme
        result.host = baseComps.host
        result.port = baseComps.port
        result.percentEncodedPath = basePath + relativePath
        result.percentEncodedQuery = storedComps.percentEncodedQuery
        result.fragment = storedComps.fragment
        return result.url ?? storedURL
    }

    private func copyLocalSource(_ source: URL, key: PartKey, tag: String) {
        let taskID = nextLocalTaskID
        nextLocalTaskID -= 1
        running[key] = taskID
        localTaskIDs.insert(taskID)
        Task { @MainActor [weak self] in
            let staged = await Self.stageCopy(of: source)
            guard let self else {
                if let staged { try? FileManager.default.removeItem(at: staged.url) }
                return
            }
            if let staged {
                self.handle(.finished(taskID: taskID, tag: tag, file: staged.url, statusCode: nil, expectedBytes: staged.size, mimeType: nil))
            } else {
                self.handle(.failed(
                    taskID: taskID,
                    tag: tag,
                    failure: DownloadTransportFailure(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, message: "Couldn't copy the local audio file"),
                    resumeData: nil
                ))
            }
        }
    }

    /// Copies off the main actor into a staging file, like a transfer's.
    private nonisolated static func stageCopy(of source: URL) async -> (url: URL, size: Int64)? {
        let fm = FileManager.default
        let staged = fm.temporaryDirectory.appendingPathComponent("download-\(UUID().uuidString)")
        guard (try? fm.copyItem(at: source, to: staged)) != nil else { return nil }
        let size = (try? fm.attributesOfItem(atPath: staged.path)[.size] as? NSNumber)?.int64Value ?? 0
        return (staged, size)
    }

    // MARK: - Relaunch

    /// Reattaches transfers the system kept running while the app was
    /// gone and starts parts that were queued. Parts marked downloading
    /// with no transfer behind them are requeued after `relaunchGrace`, by
    /// which time the system has delivered any completion that happened
    /// while the app was dead.
    private func adoptExistingTasks() {
        transport.existingTasks { [weak self] existing in
            guard let self else { return }
            self.store.batch {
                for task in existing {
                    guard let tag = TaskTag(task.tag) else { continue }
                    let key = PartKey(recordID: tag.recordID, partIndex: tag.partIndex)
                    guard var record = self.store.record(for: tag.recordID), record.isActive, self.running[key] == nil else {
                        self.transport.cancel(taskID: task.id, producingResumeData: false) { _ in }
                        continue
                    }
                    if record.parts == nil { record.parts = record.resolvedParts }
                    guard let position = record.parts?.firstIndex(where: { $0.index == tag.partIndex }),
                          record.parts?[position].state != .complete
                    else {
                        self.transport.cancel(taskID: task.id, producingResumeData: false) { _ in }
                        continue
                    }
                    record.parts?[position].state = .downloading
                    self.store.upsert(record)
                    self.running[key] = task.id
                }
                self.hasAdoptedExistingTasks = true
                self.pump()
            }
            Task { @MainActor [weak self] in
                guard let grace = self?.relaunchGrace else { return }
                if grace > 0 { try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000)) }
                self?.requeueStrandedParts()
            }
        }
    }

    private func requeueStrandedParts() {
        store.batch {
            for book in store.records.values where book.isActive {
                var record = book
                if record.parts == nil { record.parts = record.resolvedParts }
                var changed = book.parts == nil
                for position in record.parts?.indices ?? (0..<0) {
                    guard let part = record.parts?[position], part.state == .downloading else { continue }
                    if running[PartKey(recordID: book.id, partIndex: part.index)] == nil {
                        record.parts?[position].state = .queued
                        changed = true
                    }
                }
                if changed { store.upsert(record) }
            }
            pump()
        }
    }

    // MARK: - Transfer events

    private func handle(_ event: DownloadTransportEvent) {
        switch event {
        case let .progress(taskID, tag, written, expected):
            guard let (key, _) = accept(taskID: taskID, tag: tag) else { return }
            updateProgress(key, written: written, expected: expected)
        case let .finished(taskID, tag, file, statusCode, expectedBytes, mimeType):
            guard let (key, isLocal) = accept(taskID: taskID, tag: tag) else {
                if let file { try? FileManager.default.removeItem(at: file) }
                return
            }
            running.removeValue(forKey: key)
            store.batch {
                finish(key, file: file, statusCode: statusCode, responseBytes: expectedBytes, mimeType: mimeType, isLocal: isLocal)
                pump()
            }
        case let .failed(taskID, tag, failure, resumeData):
            guard let (key, _) = accept(taskID: taskID, tag: tag) else { return }
            running.removeValue(forKey: key)
            if let resumeData { store.saveResumeData(resumeData, recordID: key.recordID, partIndex: key.partIndex) }
            store.batch {
                if failure.isTransient {
                    retry(key, reason: failure.message)
                } else {
                    failBook(key.recordID, message: failure.message)
                }
                pump()
            }
        }
    }

    /// The part an event belongs to, or nil for a stale event: one from a
    /// transfer that was cancelled, replaced by a retry, or whose book is
    /// no longer downloading. A transfer from an earlier launch is adopted
    /// when its part is still marked downloading with nothing running.
    private func accept(taskID: Int, tag: String) -> (PartKey, isLocal: Bool)? {
        guard let tag = TaskTag(tag), let record = store.record(for: tag.recordID), record.isActive else { return nil }
        let key = PartKey(recordID: tag.recordID, partIndex: tag.partIndex)
        guard let part = record.resolvedParts.first(where: { $0.index == tag.partIndex }) else { return nil }
        if let current = running[key] {
            guard current == taskID else { return nil }
        } else {
            guard part.state == .downloading, taskID >= 0 else { return nil }
            running[key] = taskID
        }
        return (key, localTaskIDs.remove(taskID) != nil)
    }

    /// The token as it is when the transport lets a transfer go: the one
    /// in its request may be an hour old by then, or missing after a
    /// relaunch. Kept, so a 401 refreshes the token that was sent.
    private func authorization(taskID: Int, tag: String) async -> String? {
        guard let tag = TaskTag(tag) else { return nil }
        let key = PartKey(recordID: tag.recordID, partIndex: tag.partIndex)
        let held = tokens[key.recordID]
        guard let token = await refreshToken?(nil), !token.isEmpty,
              store.record(for: key.recordID)?.isActive == true
        else { return nil }
        // Only the part's transfer as it is now keeps the answer: one
        // stopped meanwhile, as for a sign-out, asked under that sign-in
        // even when the book holds no token to show it ended. A part with
        // none recorded is one not yet taken back after a relaunch.
        guard (running[key] ?? taskID) == taskID else { return "Bearer \(token)" }
        // Nor does the answer replace a token the book was given in that
        // time, by a resume or another part's 401: that one is newer, and
        // is the one sent, so a 401 here refreshes what was sent.
        if tokens[key.recordID] == held { tokens[key.recordID] = token }
        return "Bearer \(tokens[key.recordID] ?? token)"
    }

    /// A transfer reports hundreds of times a second and every store
    /// change redraws each screen showing a download; a progress bar
    /// needs a few a second. So a book's reports are held, and the latest
    /// of each part stored at most every quarter second, the last one
    /// too when none follows it. Finishing and failing are not held.
    private var heldProgress: [PartKey: (written: Int64, expected: Int64?)] = [:]
    /// Books whose progress was stored under a quarter second ago.
    private var progressWindows: [String: Task<Void, Never>] = [:]

    private func updateProgress(_ key: PartKey, written: Int64, expected: Int64?) {
        heldProgress[key] = (written, expected)
        if progressWindows[key.recordID] == nil { storeHeldProgress(of: key.recordID) }
    }

    private func storeHeldProgress(of recordID: String) {
        guard writeHeldProgress(of: recordID) else { progressWindows[recordID] = nil; return }
        progressWindows[recordID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.storeHeldProgress(of: recordID) }
        }
    }

    /// The book's transfers stopped or start again: the next report is
    /// stored at once, and what is held now is stored with `keep`, or
    /// dropped where the bytes on record are about to be reset.
    private func stopHoldingProgress(of recordID: String, keep: Bool) {
        progressWindows.removeValue(forKey: recordID)?.cancel()
        if keep {
            writeHeldProgress(of: recordID)
        } else {
            for key in heldProgress.keys where key.recordID == recordID {
                heldProgress.removeValue(forKey: key)
            }
        }
    }

    /// - Returns: whether anything was held.
    @discardableResult
    private func writeHeldProgress(of recordID: String) -> Bool {
        var held: [(key: PartKey, report: (written: Int64, expected: Int64?))] = []
        for (key, report) in heldProgress where key.recordID == recordID {
            held.append((key, report))
        }
        guard !held.isEmpty else { return false }
        for (key, _) in held { heldProgress.removeValue(forKey: key) }
        guard var record = store.record(for: recordID) else { return true }
        let before = record
        if record.parts == nil { record.parts = record.resolvedParts }
        var changed = false
        for (key, report) in held {
            guard let position = record.parts?.firstIndex(where: { $0.index == key.partIndex }),
                  var part = record.parts?[position]
            else { continue }
            let oldTotal = part.totalBytes
            let oldDownloaded = part.downloadedBytes
            if part.totalBytes == nil, let expected = report.expected, expected > 0 { part.totalBytes = expected }
            let capped = part.totalBytes.map { min(report.written, $0) } ?? report.written
            // Bytes shown only grow: a retry that starts over from zero leaves
            // the bar where it was until it catches up.
            part.downloadedBytes = max(part.downloadedBytes, max(capped, 0))
            if part.totalBytes != oldTotal || part.downloadedBytes != oldDownloaded {
                record.parts?[position] = part
                changed = true
            }
        }
        guard changed else { return true }
        record.lastError = nil
        record.recomputeBytes()
        if record != before { store.upsert(record, persist: false) }
        return true
    }

    /// Rejects non-media responses (HTML captive portals, JSON/XML proxy
    /// error pages) that arrive with a 2xx status code so they are never
    /// saved as audio files.
    private nonisolated static func isRejectedAudioMimeType(_ mimeType: String?) -> Bool {
        guard let mime = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !mime.isEmpty
        else { return false }
        return mime.hasPrefix("text/")
            || mime == "application/json"
            || mime == "application/xml"
            || mime == "application/xhtml+xml"
    }

    private func finish(_ key: PartKey, file: URL?, statusCode: Int?, responseBytes: Int64?, mimeType: String?, isLocal: Bool) {
        let fm = FileManager.default
        guard var record = store.record(for: key.recordID) else {
            if let file { try? fm.removeItem(at: file) }
            return
        }
        if record.parts == nil { record.parts = record.resolvedParts }
        guard let partPosition = record.parts?.firstIndex(where: { $0.index == key.partIndex }),
              let part = record.parts?[partPosition]
        else {
            if let file { try? fm.removeItem(at: file) }
            return
        }

        // A download task "succeeds" on any HTTP response, so an error
        // page would otherwise be saved as the audio file.
        if let statusCode, !(200..<300).contains(statusCode) {
            if let file { try? fm.removeItem(at: file) }
            store.removeResumeData(recordID: key.recordID, partIndex: key.partIndex)
            switch statusCode {
            case 401:
                handleUnauthorized(key)
            case 404:
                failBook(key.recordID, message: "An audio file of this book is no longer on the server (HTTP 404)")
            case 403:
                failBook(key.recordID, message: "Server rejected the download (HTTP 403)")
            case 408, 429, 500...599:
                retry(key, reason: "Server returned HTTP \(statusCode)")
            default:
                failBook(key.recordID, message: "Server returned HTTP \(statusCode)")
            }
            return
        }
        guard let file else {
            retry(key, reason: "Couldn't stage the downloaded file")
            return
        }
        if !isLocal, Self.isRejectedAudioMimeType(mimeType) {
            try? fm.removeItem(at: file)
            store.removeResumeData(recordID: key.recordID, partIndex: key.partIndex)
            retry(key, reason: "Server returned \(mimeType ?? "non-audio") instead of audio")
            return
        }
        let received = (try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        if received == 0 {
            try? fm.removeItem(at: file)
            store.removeResumeData(recordID: key.recordID, partIndex: key.partIndex)
            retry(key, reason: "Received an empty file")
            return
        }
        // Prefer the HTTP response's own Content-Length / Content-Range total
        // over cached track metadata: Audiobookshelf's `metadata.size` can be
        // stale after in-place file edits (re-tagging, embedded covers, remux)
        // without a rescan, while the HTTP response reflects the actual file
        // on disk. Fall back to `part.expectedBytes` when the response omitted
        // a length (e.g. chunked or compressed transfer).
        let expected = isLocal ? responseBytes : (responseBytes ?? part.expectedBytes)
        if let expected, received != expected {
            try? fm.removeItem(at: file)
            retry(key, reason: "Received \(received) of \(expected) bytes")
            return
        }
        let dest = store.localURL(for: part)
        try? fm.removeItem(at: dest)
        do {
            // Copied, not moved: the copy (an APFS clone) drops the room set
            // aside past the end of a file that came in a little at a time.
            try fm.copyItem(at: file, to: dest)
            try? fm.removeItem(at: file)
        } catch {
            try? fm.removeItem(at: file)
            failBook(key.recordID, message: "Couldn't save the downloaded file: \(error.localizedDescription)")
            return
        }
        store.removeResumeData(recordID: key.recordID, partIndex: key.partIndex)
        record.parts?[partPosition].state = .complete
        record.parts?[partPosition].totalBytes = received
        record.parts?[partPosition].downloadedBytes = received
        record.parts?[partPosition].attempts = 0
        record.lastError = nil
        record.recomputeBytes()
        if record.parts?.allSatisfy(\.isComplete) ?? false {
            record.status = .completed
            record.completedAt = .now
            record.lastError = nil
            record.downloadedBytes = record.totalBytes ?? record.downloadedBytes
            record.progressHighWater = 1
            tokens.removeValue(forKey: record.id)
        }
        store.upsert(record)
    }

    /// Refreshes the token once per file, then retries straight away.
    private func handleUnauthorized(_ key: PartKey) {
        guard let refreshToken, !refreshedAfter401.contains(key) else {
            failBook(key.recordID, message: "Server rejected the download (HTTP 401); sign in again")
            return
        }
        refreshedAfter401.insert(key)
        setPartState(key, .queued)
        waitingToRetry.insert(key)
        let rejected = tokens[key.recordID]
        Task { @MainActor [weak self] in
            let fresh = await refreshToken(rejected)
            guard let self, self.waitingToRetry.remove(key) != nil else { return }
            guard let fresh, !fresh.isEmpty else {
                self.failBook(key.recordID, message: "Server rejected the download (HTTP 401); sign in again")
                return
            }
            self.tokens[key.recordID] = fresh
            self.pump()
        }
    }

    /// Starts the part again, to begin after a backoff, or fails the book
    /// once the part has used its retries.
    private func retry(_ key: PartKey, reason: String) {
        guard var record = store.record(for: key.recordID),
              let position = record.parts?.firstIndex(where: { $0.index == key.partIndex })
        else {
            failBook(key.recordID, message: reason)
            return
        }
        let attempt = (record.parts?[position].attempts ?? 0) + 1
        guard attempt <= maxRetries else {
            failBook(key.recordID, message: "\(reason); gave up after \(maxRetries) retries")
            return
        }
        record.parts?[position].attempts = attempt
        record.parts?[position].state = .queued
        record.lastError = "\(reason); retrying"
        store.upsert(record)
        startTransfer(key, notBefore: Date.now.addingTimeInterval(max(retryDelay(attempt), 0)))
    }

    private func setPartState(_ key: PartKey, _ state: DownloadPart.State) {
        guard var record = store.record(for: key.recordID),
              let position = record.parts?.firstIndex(where: { $0.index == key.partIndex })
        else { return }
        record.parts?[position].state = state
        store.upsert(record)
    }

    /// Fails the whole book: one missing file makes it unplayable, so the
    /// remaining transfers stop and the files and resume data go.
    private func failBook(_ recordID: String, message: String) {
        stopTransfers(recordID: recordID)
        store.removeResumeData(recordID: recordID)
        guard var record = store.record(for: recordID) else { return }
        store.removeFiles(for: record)
        if record.parts == nil { record.parts = record.resolvedParts }
        record.parts = record.parts?.map { part in
            var part = part
            part.state = .failed
            part.downloadedBytes = 0
            return part
        }
        record.progressHighWater = nil
        record.recomputeBytes()
        record.status = .failed
        record.lastError = message
        record.completedAt = nil
        store.upsert(record)
    }

    // MARK: - File names

    /// Build a Files-app-friendly filename and include a short item id so
    /// same-title books cannot overwrite each other's downloaded audio.
    /// `part` numbers the files of a multi-file book.
    ///
    /// The title, id and extension all come from the server, so each is
    /// reduced to characters that cannot leave the downloads folder, hide
    /// the file, or exceed the file system's 255-byte name limit.
    public nonisolated static func makeFileName(for item: LibraryItem, ext: String, part: Int? = nil) -> String {
        let suffix = FileNameSanitizer.token(item.id, maxLength: 8, fallback: "book")
        let title = FileNameSanitizer.title(item.title, maxBytes: 150)
        let base = title.isEmpty ? "Audiobook" : title
        let safeExt = FileNameSanitizer.fileExtension(ext) ?? "m4b"
        if let part {
            return "\(base) - \(suffix) - \(String(format: "%03d", part)).\(safeExt)"
        }
        return "\(base) - \(suffix).\(safeExt)"
    }
}

/// Identifies which record and part a download task belongs to.
public struct TaskTag {
    public let recordID: String
    public let partIndex: Int

    public init(recordID: String, partIndex: Int) {
        self.recordID = recordID
        self.partIndex = partIndex
    }

    public init?(_ encoded: String?) {
        guard let encoded, let separator = encoded.lastIndex(of: "|"),
              separator != encoded.startIndex,
              let index = Int(encoded[encoded.index(after: separator)...])
        else { return nil }
        self.recordID = String(encoded[..<separator])
        self.partIndex = index
    }

    public var encoded: String { "\(recordID)|\(partIndex)" }
}

public enum DownloadError: LocalizedError {
    case noAudioFiles
    case invalidTrackURL

    public var errorDescription: String? {
        switch self {
        case .noAudioFiles: return "This book has no audio files to download"
        case .invalidTrackURL: return "Audio file URL is invalid"
        }
    }
}

/// Holds the completion handler iOS hands over when it relaunches the app
/// to deliver background download events. Calling it tells the system the
/// events have been processed.
@MainActor
public enum BackgroundDownloadEvents {
    private static var handlers: [String: () -> Void] = [:]

    public static func store(_ handler: @escaping () -> Void, for identifier: String) {
        handlers[identifier] = handler
    }

    public static func finish(_ identifier: String) {
        handlers.removeValue(forKey: identifier)?()
    }
}
