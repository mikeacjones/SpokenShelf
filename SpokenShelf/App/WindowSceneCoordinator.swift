import CoreSpotlight
import Observation
import ShelfCore
import SwiftUI
import UIKit
import ShelfPhoneCore

/// System boundary for `UIApplication` scene management so single-window
/// enforcement and forwarding are unit-tested in-process without touching
/// the test host's live window scene.
@MainActor
struct WindowSceneEnvironment {
    var connectedScenes: () -> Set<UIScene>
    var openSessions: () -> Set<UISceneSession>
    var activateSession: (UISceneSession) -> Void
    var destroySession: (UISceneSession, UIWindowSceneDestructionRequestOptions) -> Void
    var sessionIDForWindow: (UIWindow) -> String?
    var currentModel: () -> AppModel?

    static let live = WindowSceneEnvironment(
        connectedScenes: { UIApplication.shared.connectedScenes },
        openSessions: { UIApplication.shared.openSessions },
        activateSession: { session in
            UIApplication.shared.activateSceneSession(
                for: UISceneSessionActivationRequest(session: session),
                errorHandler: nil
            )
        },
        destroySession: { session, options in
            UIApplication.shared.requestSceneSessionDestruction(session, options: options, errorHandler: nil)
        },
        sessionIDForWindow: { $0.windowScene?.session.persistentIdentifier },
        currentModel: { AppModel.current }
    )
}

/// Enforces a single `.windowApplication` UI scene unconditionally alongside
/// CarPlay, routing external activations and duplicate-scene connection
/// payloads to the primary window.
@Observable
@MainActor
final class WindowSceneCoordinator {
    static let shared = WindowSceneCoordinator()

    @ObservationIgnored private let environment: WindowSceneEnvironment
    private(set) var primarySessionID: String?
    @ObservationIgnored private var primarySession: UISceneSession?
    @ObservationIgnored private var mountedWindowSessionID: String?
    @ObservationIgnored private var rejectedSessionIDs: Set<String> = []
    @ObservationIgnored private weak var lastHandledActivity: NSUserActivity?
    @ObservationIgnored private var pendingActivities: [NSUserActivity] = []
    @ObservationIgnored private var pendingURLs: [URL] = []

    init(environment: WindowSceneEnvironment = .live) {
        self.environment = environment
    }

    func sessionID(for window: UIWindow) -> String? {
        environment.sessionIDForWindow(window)
    }

    func allowsRootContent(forWindowSessionID windowSessionID: String?) -> Bool {
        if let windowSessionID {
            if let primarySessionID {
                return windowSessionID == primarySessionID
            }
            return !rejectedSessionIDs.contains(windowSessionID)
        }
        return mountedWindowSessionID == nil && rejectedSessionIDs.isEmpty
    }

    func noteWindowMounted(sessionID: String) {
        guard !rejectedSessionIDs.contains(sessionID) else { return }
        if primarySessionID == nil || primarySessionID == sessionID {
            primarySessionID = sessionID
            mountedWindowSessionID = sessionID
        }
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard session.role == .windowApplication else { return }

        if let existingID = primarySessionID, existingID != session.persistentIdentifier {
            rejectedSessionIDs.insert(session.persistentIdentifier)
            forwardConnectionOptions(connectionOptions, launching: false)
            if let primarySession {
                environment.activateSession(primarySession)
            }
            requestDeclineDestruction(of: session)
            return
        }

        primarySessionID = session.persistentIdentifier
        primarySession = session
        rejectedSessionIDs.remove(session.persistentIdentifier)

        scene.activationConditions.canActivateForTargetContentIdentifierPredicate = NSPredicate(value: true)
        scene.activationConditions.prefersToActivateForTargetContentIdentifierPredicate = NSPredicate(value: true)

        purgeDisconnectedWindowGhosts(keepingPrimaryID: session.persistentIdentifier)
        forwardConnectionOptions(connectionOptions, launching: true)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        let id = scene.session.persistentIdentifier
        rejectedSessionIDs.remove(id)
        guard id == primarySessionID else { return }
        primarySessionID = nil
        primarySession = nil
        mountedWindowSessionID = nil
        rejectedSessionIDs.removeAll()
    }

    @discardableResult
    func handleShortcutItem(_ shortcutItem: UIApplicationShortcutItem, launching: Bool) -> Bool {
        QuickActionCenter.receive(type: shortcutItem.type, launching: launching, model: environment.currentModel())
    }

    func handleUserActivity(_ activity: NSUserActivity) {
        guard SystemSearch.bookID(from: activity) != nil else { return }
        guard lastHandledActivity !== activity else { return }
        lastHandledActivity = activity
        if let model = environment.currentModel(), model.isSignedIn {
            _ = model.openSpotlightBook(from: activity)
        } else if environment.currentModel()?.auth.state == .loading || environment.currentModel() == nil {
            pendingActivities.append(activity)
        }
    }

    func handleOpenURL(_ url: URL) {
        guard url.host()?.caseInsensitiveCompare("oauth") != .orderedSame else { return }
        if let model = environment.currentModel(), model.isSignedIn {
            _ = model.openURL(url)
        } else if environment.currentModel()?.auth.state == .loading || environment.currentModel() == nil {
            pendingURLs.append(url)
        }
    }

    func runPending(on model: AppModel) {
        let activities = pendingActivities
        pendingActivities.removeAll()
        for activity in activities {
            _ = model.openSpotlightBook(from: activity)
        }
        let urls = pendingURLs
        pendingURLs.removeAll()
        for url in urls {
            _ = model.openURL(url)
        }
    }

    private func forwardConnectionOptions(_ connectionOptions: UIScene.ConnectionOptions, launching: Bool) {
        if let item = connectionOptions.shortcutItem {
            _ = handleShortcutItem(item, launching: launching)
        }
        for activity in connectionOptions.userActivities {
            handleUserActivity(activity)
        }
        for context in connectionOptions.urlContexts {
            handleOpenURL(context.url)
        }
    }

    private func purgeDisconnectedWindowGhosts(keepingPrimaryID primaryID: String) {
        let connectedWindowIDs = Set(
            environment.connectedScenes()
                .filter { $0.session.role == .windowApplication }
                .map(\.session.persistentIdentifier)
        ).union([primaryID])

        for candidate in environment.openSessions()
        where candidate.role == .windowApplication && !connectedWindowIDs.contains(candidate.persistentIdentifier) {
            requestDeclineDestruction(of: candidate)
        }
    }

    private func requestDeclineDestruction(of session: UISceneSession) {
        let options = UIWindowSceneDestructionRequestOptions()
        options.windowDismissalAnimation = .decline
        environment.destroySession(session, options)
    }
}

/// Gates `WindowGroup` so non-primary `.windowApplication` scenes render an
/// inert `Color.clear` placeholder while UIKit destroys them, preventing
/// `RootView` double-mounting or spurious `didEnterBackground()` triggers.
struct PrimaryWindowGate<Content: View>: View {
    var coordinator: WindowSceneCoordinator = .shared
    @ViewBuilder let content: () -> Content
    @State private var box = WindowSessionBox()
    @State private var resolvedSessionID: String?

    private var showsContent: Bool {
        coordinator.allowsRootContent(forWindowSessionID: resolvedSessionID ?? box.sessionID)
    }

    var body: some View {
        let allowed = showsContent
        Group {
            if allowed {
                content()
            } else {
                Color.clear
            }
        }
        .background {
            WindowSessionProbe(coordinator: coordinator) { sessionID in
                let wasAllowed = coordinator.allowsRootContent(forWindowSessionID: resolvedSessionID ?? box.sessionID)
                box.sessionID = sessionID
                coordinator.noteWindowMounted(sessionID: sessionID)
                let nowAllowed = coordinator.allowsRootContent(forWindowSessionID: sessionID)
                if wasAllowed != nowAllowed {
                    Task { @MainActor in resolvedSessionID = sessionID }
                }
            }
        }
    }
}

@MainActor
private final class WindowSessionBox {
    var sessionID: String?
}

private struct WindowSessionProbe: UIViewRepresentable {
    let coordinator: WindowSceneCoordinator
    let onResolve: @MainActor (String) -> Void

    func makeUIView(context: Context) -> ProbeUIView {
        let view = ProbeUIView()
        view.isUserInteractionEnabled = false
        view.isHidden = true
        view.onWindowChange = { [coordinator, onResolve] window in
            guard let window, let id = coordinator.sessionID(for: window) else { return }
            onResolve(id)
        }
        return view
    }

    func updateUIView(_ uiView: ProbeUIView, context: Context) {
        if let window = uiView.window, let id = coordinator.sessionID(for: window) {
            onResolve(id)
        }
    }

    final class ProbeUIView: UIView {
        var onWindowChange: (@MainActor (UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// The UI window's scene delegate: enforces a single `.windowApplication`
/// scene alongside CarPlay and routes Quick Actions, Spotlight items, and
/// scene URL contexts to the primary `AppModel`.
final class WindowSceneDelegate: NSObject, UIWindowSceneDelegate {
    private let coordinator: WindowSceneCoordinator

    override convenience init() {
        self.init(coordinator: .shared)
    }

    init(coordinator: WindowSceneCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        coordinator.scene(scene, willConnectTo: session, options: connectionOptions)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        coordinator.sceneDidDisconnect(scene)
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(coordinator.handleShortcutItem(shortcutItem, launching: false))
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        coordinator.handleUserActivity(userActivity)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for context in URLContexts {
            coordinator.handleOpenURL(context.url)
        }
    }
}
