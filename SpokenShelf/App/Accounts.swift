import Foundation
import Observation
import SwiftUI

/// The accounts saved on this device and which one the app is showing.
/// There is always at least one, the primary, signed in or not. The app is
/// built around one account at a time (`AppModel`); switching rebuilds it
/// around another account's environment, so two accounts never share a
/// cache, a download or a secret.
@Observable
@MainActor
final class Accounts {
    struct Saved: Codable, Identifiable, Equatable {
        let id: String
        /// "user · server", once it has signed in; empty until then.
        var label: String
        /// The server's address and the user, once it has signed in: two
        /// saved accounts with the same one are the same account.
        var identity: String?
    }

    private(set) var saved: [Saved]
    private(set) var activeID: String
    /// A book to open once the account being switched to is on screen.
    @ObservationIgnored var openAfterSwitch: String?
    @ObservationIgnored private let defaults: UserDefaults
    private static let savedKey = "accounts.saved"
    private static let activeKey = "accounts.active"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode([Saved].self, from: $0) } ?? []
        let accounts = stored.isEmpty ? [Saved(id: AccountEnvironment.primaryID, label: "")] : stored
        let active = defaults.string(forKey: Self.activeKey)
        saved = accounts
        activeID = accounts.first { $0.id == active }?.id ?? accounts[0].id
    }

    var activeEnvironment: AccountEnvironment { .live(id: activeID) }

    /// The accounts other than the one on screen.
    var others: [Saved] { saved.filter { $0.id != activeID } }

    /// Adds an account with nothing in it yet, ready to be signed in to.
    /// One that was added before and never signed in to is used again,
    /// so backing out of adding does not leave a row behind each time.
    @discardableResult
    func add() -> Saved {
        if let unused = saved.first(where: { $0.label.isEmpty && $0.id != activeID }) { return unused }
        let account = Saved(id: UUID().uuidString.lowercased(), label: "")
        saved.append(account)
        persist()
        return account
    }

    /// Leaving an account that was added and never signed in to takes
    /// it off the list: it has nothing, and "Not signed in" rows would
    /// otherwise pile up.
    func activate(_ id: String) {
        guard saved.contains(where: { $0.id == id }) else { return }
        let left = activeID
        activeID = id
        if left != id, saved.first(where: { $0.id == left })?.label.isEmpty == true {
            AccountEnvironment.live(id: left).eraseEverything()
            saved.removeAll { $0.id == left }
        }
        persist()
    }

    func setLabel(_ label: String, identity: String? = nil, for id: String) {
        guard let index = saved.firstIndex(where: { $0.id == id }),
              saved[index].label != label || saved[index].identity != identity else { return }
        saved[index].label = label
        saved[index].identity = identity
        persist()
    }

    /// Another saved account that is this same server and user.
    func twin(of id: String, identity: String) -> Saved? {
        saved.first { $0.id != id && $0.identity == identity }
    }

    /// Removes an account and everything it has on this device. If it was
    /// the one on screen, another becomes active; the last account is
    /// emptied and replaced by a fresh primary, so there is always one.
    func remove(_ id: String) {
        guard saved.contains(where: { $0.id == id }) else { return }
        AccountEnvironment.live(id: id).eraseEverything()
        saved.removeAll { $0.id == id }
        if saved.isEmpty { saved = [Saved(id: AccountEnvironment.primaryID, label: "")] }
        if activeID == id { activeID = saved[0].id }
        persist()
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(saved), forKey: Self.savedKey)
        defaults.set(activeID, forKey: Self.activeKey)
    }
}

/// What a screen can ask of the app about accounts. Switching rebuilds the
/// app model, which only the app itself can do.
struct AccountActions: Sendable {
    var switchTo: @MainActor @Sendable (String) -> Void = { _ in }
    var add: @MainActor @Sendable () -> Void = {}
    var remove: @MainActor @Sendable (String) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var accountActions = AccountActions()
}
