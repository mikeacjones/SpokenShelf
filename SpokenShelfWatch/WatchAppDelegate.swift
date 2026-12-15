import ShelfCore
import WatchKit
import ShelfWatchCore

/// Receives what SwiftUI's `App` has no hook for: the background tasks the
/// system starts the app for.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            if let download = task as? WKURLSessionRefreshBackgroundTask {
                // The download session delivers its events when the
                // download manager reattaches to it; the task is finished
                // once they have all been handled.
                let identifier = download.sessionIdentifier
                MainActor.assumeIsolated {
                    BackgroundDownloadEvents.store({ download.setTaskCompletedWithSnapshot(false) }, for: identifier)
                }
            } else {
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }
}

extension AppLifecycle {
    /// The watch app's lifecycle, as `WKApplication` announces it. watchOS
    /// does not announce termination.
    static let watch = AppLifecycle(
        didBecomeActive: WKApplication.didBecomeActiveNotification,
        didEnterBackground: WKApplication.didEnterBackgroundNotification,
        willTerminate: nil
    )
}
