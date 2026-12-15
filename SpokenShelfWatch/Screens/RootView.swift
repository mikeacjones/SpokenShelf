import ShelfCore
import SwiftUI
import ShelfWatchCore

/// Two pages, swiped or scrolled with the crown: Now Playing and the
/// Shelf. The app opens on Now Playing when the phone has a book loaded,
/// and on the Shelf when it does not.
struct RootView: View {
    let model: WatchModel

    private enum Page: Hashable { case nowPlaying, shelf }
    @State private var page: Page = .shelf
    /// Whether the opening page has been chosen from the phone's state.
    @State private var hasChosenPage = false

    var body: some View {
        TabView(selection: $page) {
            NavigationStack {
                NowPlayingView(model: model)
            }
            .tag(Page.nowPlaying)

            NavigationStack {
                ShelfView(model: model, showNowPlaying: { page = .nowPlaying })
            }
            .tag(Page.shelf)
        }
        .tabViewStyle(.verticalPage)
        .onChange(of: model.link.player?.bookID, initial: true) { _, bookID in
            // Only the first answer from the phone picks the page; after
            // that the listener is in charge of where they are.
            guard !hasChosenPage, model.link.player != nil else { return }
            hasChosenPage = true
            page = bookID == nil ? .shelf : .nowPlaying
        }
    }
}
