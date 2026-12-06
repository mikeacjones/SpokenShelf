import Foundation
import Observation

/// The watch's end of the link to the phone: the shelf and the phone's
/// player as last heard, and a way to send the player commands.
@Observable
@MainActor
public final class WatchSideLink {
    /// The shelf the phone last published; empty until it has.
    public private(set) var shelf = WatchShelf()
    /// The phone's player as last heard; nil until the phone has said.
    public private(set) var player: PhonePlayerState?
    public private(set) var isPhoneReachable = false
    /// The account the phone says it is signed in to; nil until it has
    /// said.
    public private(set) var account: WatchAccountMarker?
    /// What the phone wants on this watch and off it.
    public private(set) var requests = WatchRequests()
    /// Bumped when a cover arrives or goes, so views that show covers
    /// redraw.
    public private(set) var coverRevision = 0

    @ObservationIgnored private let transport: WatchLinkTransport
    @ObservationIgnored private let encoder = JSONEncoder()
    @ObservationIgnored private let decoder = JSONDecoder()

    @ObservationIgnored private let coverDirectory: URL
    /// Called when `account` changes.
    @ObservationIgnored public var onAccountChange: (() -> Void)?
    /// Called with credentials the phone handed over.
    @ObservationIgnored public var onCredentials: ((WatchCredentials) -> Void)?
    /// The phone lent its access token.
    @ObservationIgnored public var onLentToken: ((WatchLentToken) -> Void)?
    /// The phone has no token to lend just now.
    @ObservationIgnored public var onNoTokenToLend: (() -> Void)?
    /// The phone asked what is on the watch.
    @ObservationIgnored public var onStorageRequest: (() -> Void)?
    /// The phone asked for a book to be taken off the watch.
    @ObservationIgnored public var onRemoveDownload: ((String) -> Void)?
    /// Called when the phone comes into reach or goes out of it.
    @ObservationIgnored public var onReachabilityChange: (() -> Void)?

    /// - Parameter coverDirectory: Where received covers are kept; the
    ///   caches folder by default, since the phone can send them again.
    public init(transport: WatchLinkTransport, coverDirectory: URL? = nil) {
        self.transport = transport
        self.coverDirectory = coverDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ShelfCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.coverDirectory, withIntermediateDirectories: true)
        transport.onFile = { [weak self] url, name in self?.receive(file: url, name: name) }
        transport.onContext = { [weak self] context in self?.apply(context) }
        transport.onMessage = { [weak self] data in self?.receive(data) }
        transport.onReachabilityChange = { [weak self] in
            guard let self else { return }
            let reachable = self.transport.isReachable
            guard reachable != self.isPhoneReachable else { return }
            self.isPhoneReachable = reachable
            self.onReachabilityChange?()
        }
    }

    public func start() {
        transport.activate()
        apply(transport.receivedContext)
        isPhoneReachable = transport.isReachable
    }

    /// Sends `command` to the phone's player. Throws
    /// `WatchLinkError.notReachable` when the phone is out of reach;
    /// commands are not queued, because a "pause" that arrives an hour
    /// late is worse than one that never does.
    public func send(_ command: WatchCommand) async throws {
        try await transport.send(try encoder.encode(WatchLinkMessage.command(command)))
    }

    /// Forwards a line of the watch's device log to the phone, if it is
    /// in reach; the line stays in the watch's own log either way.
    public func forward(deviceLog line: String) {
        guard transport.isReachable, let message = try? encoder.encode(WatchLinkMessage.deviceLog(line)) else { return }
        Task { try? await transport.send(message) }
    }

    /// Tells the phone what is on the watch, if it is in reach.
    public func send(storage report: WatchStorageReport) {
        guard transport.isReachable, let message = try? encoder.encode(WatchLinkMessage.storage(report)) else { return }
        Task { try? await transport.send(message) }
    }

    /// Asks the phone for the credentials of its current account. They
    /// arrive through `onCredentials`.
    public func requestCredentials() async throws {
        try await transport.send(try encoder.encode(WatchLinkMessage.requestCredentials))
    }

    /// Asks the phone to lend its access token, naming by fingerprint a
    /// token the server refused. It arrives through `onLentToken`.
    public func requestToken(refused: String?) async throws {
        try await transport.send(try encoder.encode(WatchLinkMessage.requestToken(refused: refused)))
    }

    /// The cover the phone sent for a book, if it has arrived.
    public func coverURL(for bookID: String) -> URL? {
        _ = coverRevision
        let url = coverFile(bookID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func coverFile(_ bookID: String) -> URL {
        // Book ids come from the server; only a safe token reaches the
        // file system.
        coverDirectory.appendingPathComponent(FileNameSanitizer.token(bookID, maxLength: 80, fallback: "book") + ".jpg")
    }

    private func receive(file: URL, name: String) {
        defer { try? FileManager.default.removeItem(at: file) }
        guard let bookID = WatchLinkFileName.coverBookID(name) else { return }
        let destination = coverFile(bookID)
        try? FileManager.default.removeItem(at: destination)
        guard (try? FileManager.default.copyItem(at: file, to: destination)) != nil else { return }
        coverRevision += 1
    }

    /// Removes covers of books that left the shelf more than a day ago.
    /// Not at once: a cover can arrive before the shelf that lists its
    /// book, and the phone sends each cover only once per launch.
    private func pruneCovers() {
        let fm = FileManager.default
        let wanted = Set(shelf.books.map { coverFile($0.id).lastPathComponent })
        let stale = ((try? fm.contentsOfDirectory(atPath: coverDirectory.path)) ?? []).filter { name in
            guard !wanted.contains(name) else { return false }
            let modified = (try? fm.attributesOfItem(atPath: coverDirectory.appendingPathComponent(name).path))?[.modificationDate] as? Date
            return Date().timeIntervalSince(modified ?? .distantPast) > 24 * 3600
        }
        guard !stale.isEmpty else { return }
        stale.forEach { try? fm.removeItem(at: coverDirectory.appendingPathComponent($0)) }
        coverRevision += 1
    }

    private func apply(_ context: [String: Data]) {
        if let data = context[WatchLinkContextKey.shelf], let decoded = try? decoder.decode(WatchShelf.self, from: data), decoded != shelf {
            shelf = decoded
            pruneCovers()
        }
        if let data = context[WatchLinkContextKey.player], let decoded = try? decoder.decode(PhonePlayerState.self, from: data) {
            take(decoded)
        }
        if let data = context[WatchLinkContextKey.requests], let decoded = try? decoder.decode(WatchRequests.self, from: data), decoded != requests {
            requests = decoded
        }
        if let data = context[WatchLinkContextKey.account], let decoded = try? decoder.decode(WatchAccountMarker.self, from: data), decoded != account {
            account = decoded
            onAccountChange?()
        }
    }

    private func receive(_ data: Data) {
        switch try? decoder.decode(WatchLinkMessage.self, from: data) {
        case .player(let state): take(state)
        case .credentials(let credentials): onCredentials?(credentials)
        case .lentToken(let lent): onLentToken?(lent)
        case .noTokenToLend: onNoTokenToLend?()
        case .requestStorage: onStorageRequest?()
        case .removeDownload(let id): onRemoveDownload?(id)
        default: break
        }
    }

    /// Keeps the newer of what is held and what arrived: a context can be
    /// delivered after a message that was sent later.
    private func take(_ state: PhonePlayerState) {
        if let player, player.asOf > state.asOf { return }
        if state != player { player = state }
    }
}
