import Foundation
import Network
import ShelfCore

/// Asks the server a small question and describes how it went: whether it
/// answered, how long it took, over what kind of connection and to what
/// kind of address. It is for the device log, to learn how a watch reaches
/// a home server with and without its phone, so the description never
/// includes the address itself.
public enum ServerReachCheck {
    @MainActor
    public static func run(auth: AuthStore) async -> String {
        guard let base = auth.serverStore.config.baseURL else { return "Server check: no server address on this device" }
        let address = "\(base.scheme ?? "?") to a \(isPrivate(host: base.host ?? "") ? "home-network" : "public") address"
        let path = await currentPath()
        let started = Date()
        do {
            let me: AuthUser = try await auth.client.get("/api/me")
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            return "Server check: answered in \(elapsed) ms as \(me.type ?? "user") over \(path), \(address)"
        } catch {
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return "Server check: no answer after \(elapsed) ms over \(path), \(address): \(reason)"
        }
    }

    /// "Wi-Fi", "cellular", "the paired iPhone" and so on, for the
    /// connection the system would use now.
    static func currentPath() async -> String {
        let monitor = NWPathMonitor()
        let path: NWPath = await withCheckedContinuation { continuation in
            let resumed = Flag()
            monitor.pathUpdateHandler = { path in
                if resumed.setIfUnset() { continuation.resume(returning: path) }
            }
            monitor.start(queue: DispatchQueue(label: "tv.cruzjones.spokenshelf.reachcheck"))
        }
        monitor.cancel()
        return describe(path)
    }

    static func describe(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "no connection" }
        var kinds: [String] = []
        if path.usesInterfaceType(.wifi) { kinds.append("Wi-Fi") }
        if path.usesInterfaceType(.cellular) { kinds.append("cellular") }
        if path.usesInterfaceType(.wiredEthernet) { kinds.append("Ethernet") }
        // A watch near its phone borrows the phone's connection, which
        // shows as none of the above.
        if path.usesInterfaceType(.other) || kinds.isEmpty { kinds.append("another device's connection") }
        return kinds.joined(separator: " and ") + (path.isExpensive ? " (expensive)" : "") + (path.isConstrained ? " (low data mode)" : "")
    }

    /// Addresses that only mean something on the local network.
    static func isPrivate(host: String) -> Bool {
        let host = host.lowercased()
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, host.split(separator: ".").count == 4 else { return host.hasPrefix("fe80:") || host.hasPrefix("fd") || host.hasPrefix("fc") }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true  // carrier-grade and Tailscale-style ranges
        default: return false
        }
    }

    /// Set once, from whichever thread gets there first.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        func setIfUnset() -> Bool {
            lock.withLock {
                if isSet { return false }
                isSet = true
                return true
            }
        }
    }
}
