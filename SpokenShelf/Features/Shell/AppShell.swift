import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// Three tabs and nothing else in the bar; the mini player is the system
/// bottom accessory; the player is a full-screen cover zooming from the
/// accessory's cover; Settings is a sheet from Home.
struct AppShell: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var playerTransition

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                NavigationStack(path: $model.homePath) {
                    HomeView()
                        .routeDestinations()
                }
            }
            .accessibilityIdentifier("tab.home")

            Tab("Library", systemImage: "books.vertical", value: AppTab.library) {
                NavigationStack(path: $model.libraryPath) {
                    LibraryView()
                        .routeDestinations()
                }
            }
            .accessibilityIdentifier("tab.library")

            Tab(value: AppTab.search, role: .search) {
                NavigationStack(path: $model.searchPath) {
                    SearchView()
                        .routeDestinations()
                }
            }
            .accessibilityIdentifier("tab.search")
        }
        .tabViewStyle(.tabBarOnly)
        .tabBarMinimizeBehavior(.onScrollDown)
        // Always attached, toggled with isEnabled: rendering the accessory
        // conditionally is reported to crash or lose its identity.
        .tabViewBottomAccessory(isEnabled: player.loadedItem != nil) {
            MiniPlayer(transition: playerTransition)
        }
        .fullScreenCover(isPresented: $model.isPlayerPresented) {
            PlayerView(presentation: model.playerPresentation)
                .themed()
                .modifier(ZoomTransition(enabled: !reduceMotion, namespace: playerTransition))
        }
        .sheet(isPresented: $model.isSettingsPresented) {
            SettingsView()
                .presentationSizing(.form)
                .themed()
        }
        .sheet(isPresented: $model.isSigningInAgain) {
            SignInAgainSheet()
                .presentationSizing(.form)
                .themed()
        }
        .sheet(isPresented: $model.isEditingUpNext) {
            UpNextEditor()
                .presentationSizing(.form)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .themed()
        }
        .alert(WatchStorageOnPhone.installTitle, isPresented: $model.isExplainingWatchInstall) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(WatchStorageOnPhone.installSteps)
        }
        .sheet(item: $model.fixingMatch) { item in
            FixMatchSheet(item: item)
                .presentationSizing(.page)
                .themed()
        }
        .sheet(item: $model.editingTags) { item in
            EditTagsSheet(item: item)
                .presentationSizing(.form)
                .themed()
        }
        .sheet(item: $model.addingToList) { item in
            AddToListSheet(item: item)
                // Full height in compact: at half height the library's titles show
                // above the sheet, visible but out of reach of VoiceOver,
                // which the accessibility audit rightly objects to.
                .presentationSizing(.form)
                .presentationDragIndicator(.visible)
                .themed()
        }
        .overlay(alignment: .top) { ToastView().frame(maxWidth: 520) }
    }
}

private struct ZoomTransition: ViewModifier {
    let enabled: Bool
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if enabled {
            content.navigationTransition(.zoom(sourceID: "player-cover", in: namespace))
        } else {
            content
        }
    }
}

extension View {
    /// The typed destinations every tab's stack can push.
    func routeDestinations() -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case .book(let id): BookDetailView(itemID: id).themedScreen()
            case .series(let id): SeriesDetailView(seriesID: id)
            case .author(let name): BookGroupView(kind: .author(name))
            case .narrator(let name): BookGroupView(kind: .narrator(name))
            case .genre(let name): BookGroupView(kind: .genre(name))
            case .tag(let name): BookGroupView(kind: .tag(name))
            case .collection(let id): BookListView(listID: id)
            case .allAccounts: AllAccountsView()
            case .bookmarks: BookmarksView()
            case .downloaded: BookGroupView(kind: .downloaded)
            }
        }
    }
}

/// A brief message at the top of the screen; it never blocks anything.
struct ToastView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let message = model.toast {
            Text(message)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, Spacing.l)
                .padding(.vertical, Spacing.s + 2)
                // Not a capsule: round several lines it cuts off their ends.
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
                .padding(.top, Spacing.s)
                .padding(.horizontal, Spacing.l)
                .transition(.move(edge: .top).combined(with: .opacity))
                .onTapGesture { model.toast = nil }
                .accessibilityAddTraits(.isStaticText)
                .onAppear { UIAccessibility.post(notification: .announcement, argument: message) }
        }
    }
}
