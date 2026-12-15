import ShelfCore
import UIKit
import ShelfPhoneCore

/// Receives the background URLSession relaunch callback, which SwiftUI's
/// `App` has no equivalent for.
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Gives the phone's window scene a delegate that receives Home Screen
    /// quick actions. Every other scene (CarPlay) keeps the configuration
    /// Info.plist declares for it.
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        guard connectingSceneSession.role == .windowApplication else { return connectingSceneSession.configuration }
        let configuration = UISceneConfiguration(name: connectingSceneSession.configuration.name, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = WindowSceneDelegate.self
        return configuration
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundDownloadEvents.store(completionHandler, for: identifier)
    }
}
