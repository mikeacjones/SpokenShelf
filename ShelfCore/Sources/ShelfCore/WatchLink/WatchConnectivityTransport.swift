#if canImport(WatchConnectivity)
import Foundation
import os
import WatchConnectivity

/// `WatchLinkTransport` over `WCSession`. The same class serves both
/// devices: the context goes through `updateApplicationContext`, messages
/// through `sendMessageData` with a reply, so `send` knows the other side
/// has it.
@MainActor
public final class WatchConnectivityTransport: NSObject, WatchLinkTransport {
    public var onContext: (([String: Data]) -> Void)?
    public var onMessage: ((Data) -> Void)?
    public var onReachabilityChange: (() -> Void)?
    public var onFile: ((URL, String) -> Void)?

    /// `WCSession` is safe to call from any thread; it is not marked
    /// `Sendable`, so say so for it.
    private nonisolated(unsafe) let session: WCSession

    /// Nil where the device cannot pair at all (an iPad, say).
    public static func makeIfSupported() -> WatchConnectivityTransport? {
        WCSession.isSupported() ? WatchConnectivityTransport(session: .default) : nil
    }

    private init(session: WCSession) {
        self.session = session
        super.init()
    }

    public var isReachable: Bool {
        session.activationState == .activated && session.isReachable
    }

    public var hasCounterpartApp: Bool {
        #if os(iOS)
        session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
        #else
        true
        #endif
    }

    public var isCounterpartPaired: Bool {
        #if os(iOS)
        session.activationState == .activated && session.isPaired
        #else
        true
        #endif
    }

    public var receivedContext: [String: Data] {
        Self.dataValues(session.receivedApplicationContext)
    }

    public func activate() {
        session.delegate = self
        session.activate()
    }

    public func updateContext(_ context: [String: Data]) throws {
        guard session.activationState == .activated else { throw WatchLinkError.notReachable }
        do {
            try session.updateApplicationContext(context)
        } catch {
            throw WatchLinkError.failed(error.localizedDescription)
        }
    }

    public func send(_ message: Data) async throws {
        guard isReachable else { throw WatchLinkError.notReachable }
        try await Self.deliver(message, over: session)
    }

    /// Not on the main actor, and that matters: `WCSession` calls the
    /// reply and error handlers on a queue of its own, and a closure
    /// written inside a main-actor method is checked to be on the main
    /// actor when it runs, which stops the app.
    private nonisolated static func deliver(_ message: Data, over session: WCSession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.sendMessageData(message, replyHandler: { _ in
                continuation.resume()
            }, errorHandler: { error in
                let code = (error as? WCError)?.code
                let unreachable = code == .notReachable || code == .companionAppNotInstalled || code == .watchAppNotInstalled
                continuation.resume(throwing: unreachable ? WatchLinkError.notReachable : WatchLinkError.failed(error.localizedDescription))
            })
        }
    }

    public func sendFile(at url: URL, name: String) {
        guard session.activationState == .activated else { return }
        session.transferFile(url, metadata: [Self.fileNameKey: name])
    }

    private nonisolated static let fileNameKey = "name"
    /// File transfers happen out of sight, so what became of each one is
    /// logged (names only, never contents).
    private nonisolated static let log = Logger(subsystem: "tv.cruzjones.spokenshelf", category: "watchlink")

    nonisolated static func dataValues(_ context: [String: Any]) -> [String: Data] {
        context.compactMapValues { $0 as? Data }
    }
}

extension WatchConnectivityTransport: WCSessionDelegate {
    public nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        // A context that arrived while this side was not running is
        // waiting in `receivedApplicationContext`.
        let waiting = Self.dataValues(session.receivedApplicationContext)
        Task { @MainActor in
            if !waiting.isEmpty { self.onContext?(waiting) }
            self.onReachabilityChange?()
        }
    }

    public nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.onReachabilityChange?() }
    }

    public nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let context = Self.dataValues(applicationContext)
        Task { @MainActor in self.onContext?(context) }
    }

    public nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        // Reply first: it is the sender's proof of delivery, and it must
        // not wait on whatever the message sets off.
        replyHandler(Data())
        Task { @MainActor in self.onMessage?(messageData) }
    }

    public nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        Task { @MainActor in self.onMessage?(messageData) }
    }

    public nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // The system deletes the file when this method returns, so it is
        // moved aside before anything is handed to the main actor.
        guard let name = file.metadata?[Self.fileNameKey] as? String else {
            Self.log.error("received a file with no name")
            return
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: file.fileURL, to: kept)
        } catch {
            Self.log.error("could not keep received file \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }
        Self.log.info("received file \(name, privacy: .public)")
        Task { @MainActor in
            if let onFile = self.onFile { onFile(kept, name) } else { try? FileManager.default.removeItem(at: kept) }
        }
    }

    public nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let name = fileTransfer.file.metadata?[Self.fileNameKey] as? String ?? "?"
        if let error {
            Self.log.error("file \(name, privacy: .public) was not sent: \(error.localizedDescription, privacy: .public)")
        } else {
            Self.log.info("file \(name, privacy: .public) sent")
        }
        try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
    }

    #if os(iOS)
    public nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// A watch was paired or unpaired, or the app was installed on it or
    /// removed: what the phone offers follows at once, where it used to
    /// wait for the watch to come into reach or for the next launch.
    public nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.onReachabilityChange?() }
    }

    /// The listener switched to another watch: start a session with it.
    public nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
    #endif
}
#endif
