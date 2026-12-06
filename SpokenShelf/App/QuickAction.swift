import ShelfCore
import UIKit

/// The Home Screen quick actions (long-press the app icon), declared in
/// Info.plist. Each is one more way to ask for something the app already
/// does, so each goes through the entry point that already does it.
enum QuickAction: String, CaseIterable {
    case resume, search, bookmarks, downloads

    /// The `UIApplicationShortcutItemType` in Info.plist.
    var type: String { "tv.cruzjones.spokenshelf.quick.\(rawValue)" }

    init?(type: String) {
        guard let match = Self.allCases.first(where: { $0.type == type }) else { return nil }
        self = match
    }

    /// Does it, once the app knows whether it is signed in. Signed out,
    /// there is nothing to open and the sign-in screen stays.
    @MainActor
    func perform(on model: AppModel) async {
        await model.launchIfNeeded()
        guard case .signedIn = model.auth.state else { return }
        switch self {
        case .resume:
            // The same path as the Resume Listening shortcut and the
            // widget. With nothing to resume the app just opens.
            try? await model.intentResume()
        case .search:
            model.showSearch()
        case .bookmarks:
            model.showBookmarks()
        case .downloads:
            model.showDownloads()
        }
    }
}

/// Holds an action chosen while the app was not running until the app can
/// perform it, and performs one chosen while it is.
@MainActor
enum QuickActionCenter {
    private static var pending: QuickAction?

    /// The system handed over a shortcut item. True when it is one of ours.
    @discardableResult
    static func receive(type: String, launching: Bool) -> Bool {
        guard let action = QuickAction(type: type) else { return false }
        if launching || AppModel.current == nil {
            pending = action
        } else if let model = AppModel.current {
            Task { await action.perform(on: model) }
        }
        return true
    }

    /// Called once the root view has started the app.
    static func runPending(on model: AppModel) async {
        #if DEBUG
        // UI tests cannot press the app icon: `-quickAction resume`.
        let arguments = ProcessInfo.processInfo.arguments
        if pending == nil, let index = arguments.firstIndex(of: "-quickAction"), arguments.indices.contains(index + 1) {
            pending = QuickAction(rawValue: arguments[index + 1])
        }
        #endif
        guard let action = pending else { return }
        pending = nil
        await action.perform(on: model)
    }
}

/// The phone window's scene delegate, there only to receive quick actions:
/// SwiftUI's `App` has no equivalent. SwiftUI still owns the window.
final class WindowSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem {
            QuickActionCenter.receive(type: item.type, launching: true)
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(QuickActionCenter.receive(type: shortcutItem.type, launching: false))
    }
}
