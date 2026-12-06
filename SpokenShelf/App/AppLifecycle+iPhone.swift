import ShelfCore
import UIKit

extension AppLifecycle {
    /// The iPhone app's lifecycle, as `UIApplication` announces it.
    static let iPhone = AppLifecycle(
        didBecomeActive: UIApplication.didBecomeActiveNotification,
        didEnterBackground: UIApplication.didEnterBackgroundNotification,
        willTerminate: UIApplication.willTerminateNotification
    )
}
