import ShelfCore
import SwiftUI

/// Where the app goes: which tab, which screen, the player. Every way of
/// asking for a place (a tap, a quick action, a Spotlight result, another
/// account's book) ends here.
extension AppModel {
    func show(_ route: Route) {
        switch selectedTab {
        case .home: homePath.append(route)
        case .library: libraryPath.append(route)
        case .search: searchPath.append(route)
        }
    }

    /// Opens the Search tab with the field ready to type in.
    func showSearch() {
        isPlayerPresented = false
        searchPath = NavigationPath()
        selectedTab = .search
        searchFocusRequests += 1
    }

    /// Opens the books downloaded to this device, in the Library tab.
    func showDownloads() {
        isPlayerPresented = false
        selectedTab = .library
        libraryPath = NavigationPath([Route.downloaded])
    }

    /// Opens every account's library side by side, in the Library tab.
    func showAllAccounts() {
        isPlayerPresented = false
        isSettingsPresented = false
        selectedTab = .library
        libraryPath = NavigationPath([Route.allAccounts])
    }

    /// Opens the list of every bookmark, in the Library tab (Home Screen
    /// quick actions and deep links).
    func showBookmarks() {
        isPlayerPresented = false
        selectedTab = .library
        libraryPath = NavigationPath([Route.bookmarks])
    }

    /// From the player's "Go to Book": close the player and open detail.
    func goToBook(_ id: String) {
        isPlayerPresented = false
        show(.book(id))
    }
}
