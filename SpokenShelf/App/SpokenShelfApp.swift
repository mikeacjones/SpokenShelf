import ShelfCore
import SwiftUI
import TipKit
import ShelfPhoneCore

@main
struct SpokenShelfApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var accounts = SpokenShelfApp.launch.accounts
    @State private var model: AppModel? = SpokenShelfApp.launch.model
    @State private var keyboardInput = KeyboardInputMonitor()

    /// What the app starts with, built exactly once. SwiftUI may create
    /// this struct more than once, and building the model in its `init`
    /// did the whole of launch twice (launch to Home went from 0.26 s to
    /// 0.50 s).
    @MainActor private static let launch: (accounts: Accounts, model: AppModel?) = {
        #if DEBUG
        // UI tests that sign in to real servers start from no accounts.
        // Before anything reads the saved list.
        if ProcessInfo.processInfo.arguments.contains("-resetAccounts") {
            let saved = Accounts()
            for account in saved.saved { saved.remove(account.id) }
            AccountEnvironment.live().eraseEverything()
        }
        #endif
        let accounts = Accounts()
        if !isHostingUnitTests { try? Tips.configure() }
        // The demo when it was asked for, else the account last on screen.
        let model = isHostingUnitTests ? nil
            : AppModel(environment: DemoMode.isActive ? .demo : accounts.activeEnvironment)
        return (accounts, model)
    }()

    /// True when this process was launched only to host the unit tests.
    /// (UI tests launch the app as its own process, without this variable,
    /// and get the real app.)
    ///
    /// The tests build every object they need themselves. Without this the
    /// host also started the real app beside them: the sign-in screen with
    /// its keyboard, an app session on the simulator's real Keychain, a
    /// network monitor, and a sync if that simulator happened to be signed
    /// in. That slowed the run, filled the log with keyboard warnings, and
    /// let the app's own activity leak into tests through shared state.
    static let isHostingUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        WindowGroup {
            PrimaryWindowGate {
                if let model {
                    RootView(model: model, onEnterDemo: enterDemo, onLeaveDemo: leaveDemo)
                        .id(ObjectIdentifier(model))
                        .environment(accounts)
                        .environment(\.accountActions, AccountActions(switchTo: switchAccount, add: addAccount, remove: removeAccount))
                        .onChange(of: model.accountLabel, initial: true) { _, label in
                            guard let label, !model.isDemo else { return }
                            let id = model.environment.id
                            // Signed in to a server and user that are already
                            // saved: go to that account, with its downloads and
                            // places, and drop this second copy of it.
                            if let identity = model.accountIdentity, let twin = accounts.twin(of: id, identity: identity) {
                                // A slot that was another account before (it
                                // has a name) keeps its row and its downloads:
                                // it is only signed out again. Removing an
                                // account is something the listener is asked
                                // about, never a side effect of signing in.
                                let wasAnAccount = accounts.saved.first { $0.id == id }?.label.isEmpty == false
                                if wasAnAccount { model.signOut() }
                                switchAccount(twin.id)
                                if !wasAnAccount { accounts.remove(id) }
                                self.model?.showToast("Already signed in: switched to that account")
                                return
                            }
                            accounts.setLabel(label, identity: model.accountIdentity, for: id)
                        }
                } else {
                    Text("Running unit tests")
                }
            }
        }
        .commands {
            SpokenShelfCommands(model: model, inputMonitor: keyboardInput)
        }
    }

    /// "Try the demo library": rebuild the app around the demo server.
    private func enterDemo() {
        DemoMode.setActive(true)
        rebuild(around: .demo)
    }

    private func leaveDemo() {
        DemoMode.setActive(false)
        rebuild(around: accounts.activeEnvironment)
    }

    // MARK: Accounts

    /// The app is one account's world at a time: changing account stops
    /// what the old one was doing and builds a new model around the other.
    private func rebuild(around environment: AccountEnvironment) {
        model?.prepareToBeReplaced()
        model = AppModel(environment: environment)
    }

    private func switchAccount(_ id: String) {
        guard id != accounts.activeID || model?.isDemo == true else { return }
        accounts.activate(id)
        rebuild(around: accounts.activeEnvironment)
    }

    private func addAccount() {
        switchAccount(accounts.add().id)
    }

    private func removeAccount(_ id: String) {
        let wasActive = id == accounts.activeID
        if wasActive { model?.prepareToBeReplaced(erasing: true) }
        accounts.remove(id)
        if wasActive { model = AppModel(environment: accounts.activeEnvironment) }
    }
}
