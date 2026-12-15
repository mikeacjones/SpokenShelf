import ShelfCore
import UIKit
import ShelfPhoneCore

extension AppLifecycle {
    /// The iPhone app's lifecycle, as `UIApplication` announces it.
    static let iPhone = AppLifecycle(
        didBecomeActive: UIApplication.didBecomeActiveNotification,
        didEnterBackground: UIApplication.didEnterBackgroundNotification,
        willTerminate: UIApplication.willTerminateNotification,
        beginBackgroundTask: { name in
            let token = BackgroundTaskToken(name: name)
            return { token.end() }
        }
    )
}

@MainActor
private final class BackgroundTaskToken {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        self.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        let id = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
}
