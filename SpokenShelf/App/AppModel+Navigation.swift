import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// Where the app goes: which tab, which screen, the player. Every way of
/// asking for a place (a tap, a quick action, a Spotlight result, another
/// account's book) ends here.
extension AppModel {
    /// Clears every full-screen cover, sheet, popover, and modal alert so
    /// global routes and deep links never navigate behind an open modal.
    func dismissModals() {
        isPlayerPresented = false
        isSettingsPresented = false
        isSigningInAgain = false
        isEditingUpNext = false
        isShowingDownloads = false
        libraryLabelPicker = nil
        fixingMatch = nil
        editingTags = nil
        addingToList = nil
        isExplainingWatchInstall = false
    }

    func show(_ route: Route) {
        switch selectedTab {
        case .home: homePath.append(route)
        case .library: libraryPath.append(route)
        case .search: searchPath.append(route)
        }
    }

    /// Opens the Search tab with the field ready to type in.
    func showSearch() {
        dismissModals()
        searchPath = NavigationPath()
        selectedTab = .search
        searchFocusRequests += 1
    }

    /// Opens the books downloaded to this device, in the Library tab.
    func showDownloads() {
        dismissModals()
        selectedTab = .library
        libraryPath = NavigationPath([Route.downloaded])
    }

    /// Opens every account's library side by side, in the Library tab.
    func showAllAccounts() {
        dismissModals()
        selectedTab = .library
        libraryPath = NavigationPath([Route.allAccounts])
    }

    /// Opens the list of every bookmark, in the Library tab (Home Screen
    /// quick actions and deep links).
    func showBookmarks() {
        dismissModals()
        selectedTab = .library
        libraryPath = NavigationPath([Route.bookmarks])
    }

    /// From the player's "Go to Book": close the player and open detail.
    func goToBook(_ id: String) {
        isPlayerPresented = false
        show(.book(id))
    }

    /// Opens the book named by a Spotlight search result when signed in.
    @discardableResult
    func openSpotlightBook(from activity: NSUserActivity) -> Bool {
        guard isSignedIn, let id = SystemSearch.bookID(from: activity), knownBook(id: id) != nil else { return false }
        dismissModals()
        show(.book(id))
        return true
    }

    /// Routes an incoming `spokenshelf://` deep link when signed in,
    /// dismissing any open modal before navigating.
    @discardableResult
    func openURL(_ url: URL) -> Bool {
        guard isSignedIn, url.scheme?.caseInsensitiveCompare("spokenshelf") == .orderedSame else { return false }
        let segments = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).removingPercentEncoding ?? String($0) }
        switch url.host()?.lowercased() {
        case "player":
            let wantsChapters: Bool
            if segments.isEmpty {
                wantsChapters = false
            } else if segments.count == 1, segments[0].caseInsensitiveCompare("chapters") == .orderedSame {
                wantsChapters = true
            } else {
                return false
            }
            dismissModals()
            if player.loadedItem != nil {
                isPlayerPresented = true
                if wantsChapters, !isPlayerLocked, !player.chapters.isEmpty {
                    playerPresentation.panel = .chapters
                }
            } else {
                selectedTab = .home
            }
            return true
        case "book":
            guard segments.count == 1, let id = segments.first, !id.isEmpty, knownBook(id: id) != nil else { return false }
            dismissModals()
            show(.book(id))
            return true
        default:
            return false
        }
    }
}
