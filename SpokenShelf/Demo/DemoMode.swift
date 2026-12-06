import Foundation

/// Entry points and constants for the built-in demo library.
///
/// In demo mode the app talks to `baseURLString` as if it were an
/// AudiobookShelf server. `DemoServer` answers every request to that host
/// in-process from bundled fixtures, so nothing goes over the network.
enum DemoMode {
    /// Launch argument that asks for the demo library.
    static let launchArgument = "-demo"

    /// True when the app was launched with `-demo`.
    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(launchArgument)
    }

    /// Host of the demo server. `.invalid` is reserved (RFC 2606), so a
    /// request that escaped the demo protocol could never reach a real
    /// machine.
    static let host = "demo.spokenshelf.invalid"
    static let baseURLString = "https://\(host)"
    static var baseURL: URL { URL(string: baseURLString)! }

    /// Credentials the demo server accepts on `POST /login`.
    static let username = "demo"
    static let password = "demo"

    /// True when `url` points at the demo server.
    static func isDemoURL(_ url: URL?) -> Bool {
        url?.host?.lowercased() == host
    }
}
