import CryptoKit
import Foundation

/// The phone's end of the link to the watch. It keeps the watch's picture
/// of the shelf and the player current and hands back what the watch asks
/// for.
///
/// Both the shelf and the player state are kept in the context, so a watch
/// app opened hours later starts from the latest of each. While the watch
/// is reachable the player state is also sent as a message, which arrives
/// in about a second instead of whenever the system delivers the context.
@MainActor
public final class PhoneSideLink {
    /// Called for each command the watch sends.
    public var onCommand: ((WatchCommand) -> Void)?
    /// Supplies the credentials for the published account when the watch
    /// asks for them; nil when there is nothing to hand over.
    public var credentials: (() -> WatchCredentials?)?
    /// Called with each line of the watch's device log it forwards.
    public var onDeviceLog: ((String) -> Void)?
    /// The access token to lend for the current account, when it is one
    /// with no password to hand over; given the fingerprint of a token
    /// the watch had refused, if any.
    public var lendToken: ((_ refused: String?) async -> WatchLentToken?)?
    /// What is on the watch, whenever the watch says.
    public var onStorage: ((WatchStorageReport) -> Void)?
    /// Called when the watch becomes reachable or stops being so.
    public var onReachabilityChange: ((Bool) -> Void)?

    private let transport: WatchLinkTransport
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var lastRawShelf: WatchShelf?
    private var shelf: WatchShelf?
    private var player: PhonePlayerState?
    private var account: WatchAccountMarker?
    private var requests: WatchRequests?
    private var context: [String: Data] = [:]
    /// A context the transport refused (the session was not up yet), to be
    /// sent when the watch can next be reached.
    private var contextIsStale = false
    /// Digest of what has been sent as each book's cover, so it goes once
    /// without retaining raw JPEG bytes in memory.
    private var sentCovers: [String: SHA256.Digest] = [:]

    public init(transport: WatchLinkTransport) {
        self.transport = transport
        transport.onMessage = { [weak self] data in self?.receive(data) }
        transport.onReachabilityChange = { [weak self] in self?.reachabilityChanged() }
    }

    public var isWatchReachable: Bool { transport.isReachable }
    /// Whether there is a paired watch with the app on it.
    public var hasWatchApp: Bool { transport.hasCounterpartApp }
    /// Whether a watch is paired at all, with the app on it or not.
    public var isWatchPaired: Bool { transport.isCounterpartPaired }

    /// Says what the phone wants on the watch and off it. Kept in the
    /// context: a watch that is away hears of it when it is back.
    public func publish(requests: WatchRequests) {
        guard requests != self.requests else { return }
        self.requests = requests
        context[WatchLinkContextKey.requests] = try? encoder.encode(requests)
        pushContext()
    }

    public func start() {
        transport.activate()
    }

    /// Makes `shelf` the watch's shelf. Publishing the same shelf again
    /// sends nothing.
    public func publish(shelf newShelf: WatchShelf) {
        guard newShelf != lastRawShelf else { return }
        lastRawShelf = newShelf
        let (fitted, data) = newShelf.fittingEncoded(using: encoder)
        guard fitted != shelf else { return }
        shelf = fitted
        context[WatchLinkContextKey.shelf] = data
        pushContext()
    }

    /// Makes `state` the watch's picture of the player. A state that only
    /// says what the watch has already counted to sends nothing.
    public func publish(player state: PhonePlayerState) {
        if let player, player.tellsTheSame(as: state) { return }
        player = state
        context[WatchLinkContextKey.player] = try? encoder.encode(state)
        pushContext()
        guard transport.isReachable, let message = try? encoder.encode(WatchLinkMessage.player(state)) else { return }
        Task { try? await transport.send(message) }
    }

    /// Tells the watch which account the phone is signed in to. A watch in
    /// reach is handed the credentials straight away; one that is not
    /// asks for them when it next can.
    public func publish(account marker: WatchAccountMarker) {
        guard marker != account else { return }
        account = marker
        context[WatchLinkContextKey.account] = try? encoder.encode(marker)
        pushContext()
        if marker.kind == .password { sendCredentials() }
    }

    private func sendCredentials() {
        guard transport.isReachable, let credentials = credentials?(),
              let message = try? encoder.encode(WatchLinkMessage.credentials(credentials)) else { return }
        Task { try? await transport.send(message) }
    }

    /// Sends `image` (JPEG data, small) as the cover of a shelf book. The
    /// same image for the same book is sent once per launch.
    public func publish(cover image: Data, for bookID: String) {
        let digest = SHA256.hash(data: image)
        guard sentCovers[bookID] != digest else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("watch-cover-\(UUID().uuidString).jpg")
        guard (try? image.write(to: file, options: .atomic)) != nil else { return }
        sentCovers[bookID] = digest
        transport.sendFile(at: file, name: WatchLinkFileName.cover(bookID))
    }

    private func pushContext() {
        do {
            try transport.updateContext(context)
            contextIsStale = false
        } catch {
            contextIsStale = true
        }
    }

    /// Asks the watch what is on it; the answer arrives through
    /// `onStorage`. Nothing happens when the watch is out of reach.
    public func requestStorage() {
        send(.requestStorage)
    }

    /// Asks the watch to take a book off itself. Not queued: the watch
    /// answers with a new report when it has done it.
    public func removeWatchDownload(id: String) {
        send(.removeDownload(id: id))
    }

    private func send(_ message: WatchLinkMessage) {
        guard transport.isReachable, let data = try? encoder.encode(message) else { return }
        Task { try? await transport.send(data) }
    }

    private func reachabilityChanged() {
        if contextIsStale { pushContext() }
        // A watch that just came into reach may have missed the live
        // messages; the context it holds can lag by a while.
        if transport.isReachable, let player, let message = try? encoder.encode(WatchLinkMessage.player(player)) {
            Task { try? await transport.send(message) }
        }
        onReachabilityChange?(transport.isReachable)
    }

    private func receive(_ data: Data) {
        switch try? decoder.decode(WatchLinkMessage.self, from: data) {
        case .command(let command): onCommand?(command)
        case .requestCredentials: sendCredentials()
        case .deviceLog(let line): onDeviceLog?(line)
        case .storage(let report): onStorage?(report)
        case .requestToken(let refused):
            Task { [weak self] in
                guard let self else { return }
                let answer: WatchLinkMessage = await self.lendToken?(refused).map(WatchLinkMessage.lentToken) ?? .noTokenToLend
                guard let message = try? self.encoder.encode(answer) else { return }
                try? await self.transport.send(message)
            }
        default: break
        }
    }
}
