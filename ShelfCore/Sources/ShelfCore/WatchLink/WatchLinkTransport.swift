import Foundation

/// The wire between the phone and the watch, reduced to what the link
/// needs. `WatchConnectivityTransport` is the real one; tests join two
/// `InMemoryWatchLinkTransport`s.
///
/// Three kinds of delivery, as WatchConnectivity has them:
/// - the *context* is a small dictionary of which only the latest version
///   matters. It reaches the other side when it next runs, even if that is
///   much later.
/// - a *message* is delivered at once, and only while the other side is
///   reachable. Sending one otherwise throws.
/// - a *file* is queued and delivered when the system gets to it, in
///   order, whether or not the other side is running.
@MainActor
public protocol WatchLinkTransport: AnyObject {
    var isReachable: Bool { get }
    /// On the phone: whether a watch is paired with the app on it. On the
    /// watch it is always true.
    var hasCounterpartApp: Bool { get }
    /// On the phone: whether a watch is paired at all, with the app on
    /// it or not. On the watch it is always true.
    var isCounterpartPaired: Bool { get }
    /// The latest context received from the other side, kept by the system
    /// across launches.
    var receivedContext: [String: Data] { get }
    var onContext: (([String: Data]) -> Void)? { get set }
    var onMessage: ((Data) -> Void)? { get set }
    var onReachabilityChange: (() -> Void)? { get set }
    /// Called with a received file and the name it was sent under. The
    /// file is the receiver's to move or delete.
    var onFile: ((URL, String) -> Void)? { get set }

    func activate()
    func updateContext(_ context: [String: Data]) throws
    /// Returns once the other side has the message.
    func send(_ message: Data) async throws
    /// Queues the file at `url` for the other side under `name`. The
    /// transport takes the file over and deletes it once it has gone.
    func sendFile(at url: URL, name: String)
}

public enum WatchLinkError: LocalizedError, Equatable {
    /// The other device cannot be reached right now.
    case notReachable
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notReachable: "The other device isn't reachable"
        case .failed(let message): message
        }
    }
}

/// One end of a link that lives in memory, for tests and previews. Make a
/// connected pair with `pair()`.
@MainActor
public final class InMemoryWatchLinkTransport: WatchLinkTransport {
    public var onContext: (([String: Data]) -> Void)?
    public var onMessage: ((Data) -> Void)?
    public var onReachabilityChange: (() -> Void)?
    public var onFile: ((URL, String) -> Void)?
    public private(set) var receivedContext: [String: Data] = [:]
    public private(set) var isActivated = false
    public var hasCounterpartApp = true
    public var isCounterpartPaired = true
    /// Every context this end has sent, oldest first.
    public private(set) var sentContexts: [[String: Data]] = []
    /// Every message this end has delivered, oldest first.
    public private(set) var sentMessages: [Data] = []
    /// The name of every file this end has sent, oldest first.
    public private(set) var sentFileNames: [String] = []

    private weak var other: InMemoryWatchLinkTransport?
    private var reachable = true
    /// A context sent while the other end was not running, delivered when
    /// it activates. Only the latest is kept, as the system does.
    private var undelivered: [String: Data]?
    /// Files sent while the other end was not running, in order.
    private var undeliveredFiles: [(URL, String)] = []

    public init() {}

    /// Two ends joined to each other.
    public static func pair() -> (phone: InMemoryWatchLinkTransport, watch: InMemoryWatchLinkTransport) {
        let phone = InMemoryWatchLinkTransport(), watch = InMemoryWatchLinkTransport()
        phone.other = watch
        watch.other = phone
        return (phone, watch)
    }

    public var isReachable: Bool { reachable && isActivated && other?.isActivated == true }

    /// Makes the two ends reachable or not, as when the watch goes out of
    /// range. Contexts still get through; messages do not.
    public func setReachable(_ value: Bool) {
        guard value != reachable else { return }
        reachable = value
        other?.reachable = value
        onReachabilityChange?()
        other?.onReachabilityChange?()
    }

    public func activate() {
        guard !isActivated else { return }
        isActivated = true
        if let pending = other?.undelivered {
            other?.undelivered = nil
            receivedContext = pending
            onContext?(pending)
        }
        if let waiting = other?.undeliveredFiles, !waiting.isEmpty {
            other?.undeliveredFiles = []
            waiting.forEach { onFile?($0.0, $0.1) }
        }
        onReachabilityChange?()
        other?.onReachabilityChange?()
    }

    public func updateContext(_ context: [String: Data]) throws {
        sentContexts.append(context)
        guard let other else { return }
        if other.isActivated {
            other.receivedContext = context
            other.onContext?(context)
        } else {
            undelivered = context
        }
    }

    public func send(_ message: Data) async throws {
        guard isReachable, let other else { throw WatchLinkError.notReachable }
        sentMessages.append(message)
        other.onMessage?(message)
    }

    public func sendFile(at url: URL, name: String) {
        sentFileNames.append(name)
        guard let other else { return }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard (try? FileManager.default.moveItem(at: url, to: copy)) != nil else { return }
        if other.isActivated { other.onFile?(copy, name) } else { undeliveredFiles.append((copy, name)) }
    }
}
