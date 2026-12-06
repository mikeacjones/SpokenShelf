import CoreSpotlight
import ShelfCore
import SwiftUI

/// Sign-in when signed out, the shell when signed in. The shell appears on
/// the first frame for a returning user: `AuthStore` starts in `.loading`
/// only until the Keychain says whether there is a session, and the shell
/// draws from the cache while the network check runs.
struct RootView: View {
    let model: AppModel
    let onEnterDemo: @MainActor @Sendable () -> Void
    let onLeaveDemo: @MainActor @Sendable () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(Accounts.self) private var accounts
    @State private var didLaunch = false

    private var showsShell: Bool {
        switch model.auth.state {
        case .signedIn: true
        case .loading: model.auth.hasStoredSession
        case .signedOut: false
        }
    }

    var body: some View {
        Group {
            // The shell in one place: written once for "signed in" and
            // once for "loading, with a session saved", it was two
            // different views to SwiftUI, and every launch built it,
            // threw it away when the sign-in was confirmed a moment
            // later, and built it again.
            if showsShell {
                AppShell()
            } else if case .signedOut = model.auth.state {
                LoginView(onTryDemo: onEnterDemo)
            } else {
                Color(.systemBackground).ignoresSafeArea().themedScreen()
            }
        }
        .modifier(ThemeRoot(settings: model.settings))
        .environment(model)
        .environment(model.auth)
        .environment(model.settings)
        .environment(\.listeningTime, model.listeningTime)
        .environment(model.cache)
        .environment(model.player)
        .environment(model.downloads)
        .environment(model.history)
        .environment(model.queue)
        .environment(model.bookmarks)
        .environment(model.bookLists)
        .environment(model.sleepTimer)
        .environment(\.leaveDemo, onLeaveDemo)
        .task {
            guard !didLaunch else { return }
            didLaunch = true
            model.launch()
            #if DEBUG
            model.auth.debugEndSessionIfRequested()
            #endif
            // An account's sign-in store outlives the model: coming back
            // to an account already shown in this run, it is signed in
            // before this starts, the state does not change, and the
            // change below is never seen. The model still has to pick
            // up as after a sign-in (sync, live updates, the rest).
            var wasSignedIn = false
            if case .signedIn = model.auth.state { wasSignedIn = true }
            await model.auth.restore()
            if wasSignedIn, case .signedIn = model.auth.state { Task { await model.didSignIn() } }
            if model.isDemo, case .signedOut = model.auth.state {
                await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
            }
            await QuickActionCenter.runPending(on: model)
            // A book chosen from another account's library brought the
            // app here: open it now that this account is on screen.
            if let id = accounts.openAfterSwitch {
                accounts.openAfterSwitch = nil
                if case .signedIn = model.auth.state, model.knownBook(id: id) != nil {
                    model.selectedTab = .library
                    model.libraryPath = NavigationPath([Route.book(id)])
                }
            }
            #if DEBUG
            await model.auth.debugAutoLoginIfRequested()
            #endif
        }
        .onChange(of: model.auth.state) { old, new in
            if case .signedIn = new {
                if case .signedIn = old { return }
                Task { await model.didSignIn() }
            }
        }
        // The session had ended and there is one again (the listener
        // signed in from the notice, or the saved password was accepted
        // after all): pick up as after any sign-in.
        .onChange(of: model.auth.sessionEnded) { was, ended in
            if was, !ended { Task { await model.didSignIn() } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // A window created after the root appeared (a new scene) picks up the appearance here.
                model.settings.appearance.applyToWindows()
                Task {
                    await model.willEnterForeground()
                    // Then the listening of the accounts not on screen.
                    await InactiveAccountUpload.run(accounts.saved)
                }
            }
            if phase == .background { model.didEnterBackground() }
        }
        // A book tapped in Spotlight opens its page.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let id = SystemSearch.bookID(from: activity), model.knownBook(id: id) != nil else { return }
            model.isPlayerPresented = false
            model.show(.book(id))
        }
        .onChange(of: model.downloads.records) { _, _ in model.downloadsChanged() }
        .onChange(of: model.bookmarks.revision) { _, _ in model.settleTranscriptions() }
        .onChange(of: model.player.state) { _, _ in model.publishWidgetSnapshot() }
        .onChange(of: model.player.loadedItem?.id) { _, _ in model.publishWidgetSnapshot(force: true) }
    }
}

private struct LeaveDemoKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable () -> Void = {}
}

extension EnvironmentValues {
    var leaveDemo: @MainActor @Sendable () -> Void {
        get { self[LeaveDemoKey.self] }
        set { self[LeaveDemoKey.self] = newValue }
    }
}
