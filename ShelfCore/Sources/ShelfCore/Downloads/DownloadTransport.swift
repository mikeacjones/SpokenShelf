import Foundation

/// A transfer the transport is running, as reported after a relaunch.
public struct DownloadTransportTask: Sendable, Hashable {
    public let id: Int
    /// The `TaskTag` the task was started with.
    public let tag: String
}

/// Why a transfer ended without a file.
public struct DownloadTransportFailure: Sendable, Hashable {
    public let domain: String
    public let code: Int
    public let message: String

    public init(domain: String, code: Int, message: String) {
        self.domain = domain
        self.code = code
        self.message = message
    }

    public init(_ error: Error) {
        let ns = error as NSError
        self.init(domain: ns.domain, code: ns.code, message: ns.localizedDescription)
    }

    /// Network conditions that usually clear up on their own.
    public var isTransient: Bool {
        guard domain == NSURLErrorDomain else { return false }
        return Self.transientURLErrors.contains(code)
    }

    private static let transientURLErrors: Set<Int> = [
        NSURLErrorTimedOut,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorNotConnectedToInternet,
        NSURLErrorCannotConnectToHost,
        NSURLErrorCannotFindHost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorDataNotAllowed,
        NSURLErrorInternationalRoamingOff,
        NSURLErrorCallIsActive,
        NSURLErrorBackgroundSessionWasDisconnected,
        NSURLErrorSecureConnectionFailed,
        NSURLErrorResourceUnavailable,
    ]
}

/// What a transport reports about a transfer. Events arrive on the main
/// actor, in the order the transport saw them.
public enum DownloadTransportEvent: Sendable {
    /// `written` counts from the start of the file, including any resumed
    /// prefix. `expected` is the transfer's own size estimate.
    case progress(taskID: Int, tag: String, written: Int64, expected: Int64?)
    /// The server answered and the body is in `file`, a staging file the
    /// receiver now owns (moves or deletes). `file` is nil when staging
    /// failed. `expectedBytes` is the full file size from the response
    /// (Content-Range total, or Content-Length of a 200), when known.
    /// `mimeType` is the HTTP response's media type, when present.
    case finished(taskID: Int, tag: String, file: URL?, statusCode: Int?, expectedBytes: Int64?, mimeType: String? = nil)
    /// The transfer ended without a response body. Cancellations the
    /// receiver asked for are not reported.
    case failed(taskID: Int, tag: String, failure: DownloadTransportFailure, resumeData: Data?)
}

/// The network side of `DownloadManager`. A background `URLSession` can't
/// be stubbed with `URLProtocol`, so tests swap in a fake that drives
/// these events directly.
@MainActor
public protocol DownloadTransport: AnyObject {
    var onEvent: (@MainActor (DownloadTransportEvent) -> Void)? { get set }
    /// Asked for a transfer's `Authorization` header as it is let go,
    /// which can be long after it was made, by the id `start` returned.
    /// Nil leaves the request as is.
    var authorization: (@MainActor (_ taskID: Int, _ tag: String) async -> String?)? { get set }
    /// Starts a transfer, from `resumeData` when given, to be let go no
    /// sooner than `notBefore`, and returns its id.
    func start(_ request: URLRequest, resumeData: Data?, tag: String, notBefore: Date) -> Int
    /// Stops a transfer. With `producingResumeData`, `completion` receives
    /// the data to resume it from later, when the server allows it.
    func cancel(taskID: Int, producingResumeData: Bool, completion: @escaping @MainActor (Data?) -> Void)
    /// Transfers still running from an earlier launch.
    func existingTasks(_ completion: @escaping @MainActor ([DownloadTransportTask]) -> Void)
}

/// The production transport: a background `URLSession`, so transfers carry
/// on while the app is suspended or terminated. Each task's
/// `taskDescription` holds its `TaskTag`, which the system persists with
/// the task.
@MainActor
public final class URLSessionDownloadTransport: NSObject, DownloadTransport {
    public var onEvent: (@MainActor (DownloadTransportEvent) -> Void)?
    public var authorization: (@MainActor (_ taskID: Int, _ tag: String) async -> String?)?
    private var session: URLSession!
    private var tasks: [Int: URLSessionDownloadTask] = [:]

    public static let connectionsAtOnce = 3

    public init(identifier: String) {
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.isDiscretionary = false
        // Caps TCP connections per host; DownloadManager.maxConcurrentTransfers
        // enforces the concurrent task limit across HTTP/2 streams as well.
        config.httpMaximumConnectionsPerHost = Self.connectionsAtOnce
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true // narrowed per request
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public func start(_ request: URLRequest, resumeData: Data?, tag: String, notBefore: Date) -> Int {
        var task: URLSessionDownloadTask?
        if let resumeData {
            // Resume data that's corrupt or from another OS version can
            // raise instead of returning a task; that path is ObjC-only,
            // so validate the plist shape first.
            if (try? PropertyListSerialization.propertyList(from: resumeData, format: nil)) != nil {
                task = session.downloadTask(withResumeData: resumeData)
            }
        }
        let resolved = task ?? session.downloadTask(with: request)
        resolved.taskDescription = tag
        // With a date, even one already here, the session asks
        // `willBeginDelayedRequest` as it lets the transfer go.
        resolved.earliestBeginDate = notBefore
        tasks[resolved.taskIdentifier] = resolved
        resolved.resume()
        return resolved.taskIdentifier
    }

    public func cancel(taskID: Int, producingResumeData: Bool, completion: @escaping @MainActor (Data?) -> Void) {
        guard let task = tasks.removeValue(forKey: taskID) else {
            completion(nil)
            return
        }
        if producingResumeData {
            task.cancel { data in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { completion(data) }
                }
            }
        } else {
            task.cancel()
            completion(nil)
        }
    }

    public func existingTasks(_ completion: @escaping @MainActor ([DownloadTransportTask]) -> Void) {
        session.getAllTasks { @Sendable existing in
            let downloads = existing
                .compactMap { $0 as? URLSessionDownloadTask }
                .filter { $0.state != .completed && $0.state != .canceling }
            let found = downloads.compactMap { task in
                task.taskDescription.map { (task.taskIdentifier, $0) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for task in downloads { self.tasks[task.taskIdentifier] = task }
                    completion(found.map { DownloadTransportTask(id: $0.0, tag: $0.1) })
                }
            }
        }
    }

    /// Delivers on the main queue, in order, so a progress event can't
    /// overtake the completion that follows it.
    private nonisolated func deliver(_ event: DownloadTransportEvent, forget taskID: Int? = nil) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let taskID { self.tasks.removeValue(forKey: taskID) }
                self.onEvent?(event)
            }
        }
    }

    /// The full size of the file the response is for.
    public nonisolated static func expectedFileSize(from response: HTTPURLResponse?) -> Int64? {
        guard let response else { return nil }
        // If a proxy compressed the response on the wire, Content-Length is
        // the compressed size rather than the decompressed file URLSession
        // writes to disk.
        if let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !encoding.isEmpty, encoding != "identity" {
            return nil
        }
        if response.statusCode == 206,
           let range = response.value(forHTTPHeaderField: "Content-Range"),
           let slash = range.lastIndex(of: "/"),
           let total = Int64(range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
            return total
        }
        if response.statusCode == 200, response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return nil
    }
}

extension URLSessionDownloadTransport: URLSessionDownloadDelegate {
    public nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let tag = downloadTask.taskDescription else { return }
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        deliver(.progress(taskID: downloadTask.taskIdentifier, tag: tag, written: totalBytesWritten, expected: expected))
    }

    public nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let tag = downloadTask.taskDescription else { return }
        let response = downloadTask.response as? HTTPURLResponse
        // Move synchronously: the system deletes `location` when this
        // callback returns.
        let fm = FileManager.default
        let staged = fm.temporaryDirectory.appendingPathComponent("download-\(UUID().uuidString)")
        let file: URL? = (try? fm.moveItem(at: location, to: staged)) != nil ? staged : nil
        deliver(
            .finished(
                taskID: downloadTask.taskIdentifier,
                tag: tag,
                file: file,
                statusCode: response?.statusCode,
                expectedBytes: Self.expectedFileSize(from: response),
                mimeType: response?.mimeType
            ),
            forget: downloadTask.taskIdentifier
        )
    }

    public nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willBeginDelayedRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLSession.DelayedRequestDisposition, URLRequest?) -> Void
    ) {
        let (taskID, tag) = (task.taskIdentifier, task.taskDescription)
        Task { @MainActor in
            guard let tag, let authorization = await self.authorization?(taskID, tag) else {
                return completionHandler(.continueLoading, nil)
            }
            // The request as the session has it: for a resumed transfer
            // it names the bytes still to come.
            var request = request
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            completionHandler(.useNewRequest, request)
        }
    }

    public nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let tag = task.taskDescription else { return }
        let ns = error as NSError
        // Cancellations are the manager's own (pause, cancel, remove).
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        let resumeData = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        deliver(
            .failed(taskID: task.taskIdentifier, tag: tag, failure: DownloadTransportFailure(error), resumeData: resumeData),
            forget: task.taskIdentifier
        )
    }

    public nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { BackgroundDownloadEvents.finish(identifier) }
        }
    }
}
