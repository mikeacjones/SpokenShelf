import Foundation

/// The notifications that mark the host app coming forward, going to the
/// background and ending. The player saves the position on the last two
/// and refreshes itself on the first. Each platform has its own names
/// (`UIApplication`'s on iPhone, `WKApplication`'s on the watch), so the
/// app passes them in. A player created without one, as most tests do,
/// reacts to audio session events only.
public struct AppLifecycle: Sendable {
    public var didBecomeActive: Notification.Name
    public var didEnterBackground: Notification.Name
    /// Not every platform announces termination.
    public var willTerminate: Notification.Name?
    /// Asks the system for background execution time across a short transition
    /// (such as finishing one book and starting the next). Returns a closure
    /// that ends the assertion; safe to call more than once.
    public var beginBackgroundTask: (@MainActor @Sendable (String) -> @MainActor () -> Void)?

    public init(
        didBecomeActive: Notification.Name,
        didEnterBackground: Notification.Name,
        willTerminate: Notification.Name?,
        beginBackgroundTask: (@MainActor @Sendable (String) -> @MainActor () -> Void)? = nil
    ) {
        self.didBecomeActive = didBecomeActive
        self.didEnterBackground = didEnterBackground
        self.willTerminate = willTerminate
        self.beginBackgroundTask = beginBackgroundTask
    }
}
