import ShelfCore
import SwiftUI

/// What to listen to now. Sections in a fixed order, each hidden when
/// empty: Now, Up Next, Continue, Continue Series, Recently Added; and
/// Downloaded, promoted under Now when offline. Everything is computed
/// from the cache, so Home draws on the first frame.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(AuthStore.self) private var auth
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isShowingDownloads = false

    /// One section's shelf; nothing when the section is empty.
    @ViewBuilder
    private func shelf(_ section: HomeSection, _ sections: HomeSections) -> some View {
        switch section {
        case .downloaded:
            if !sections.downloaded.isEmpty {
                Shelf(title: section.label, items: sections.downloaded, id: "downloaded")
            }
        case .upNext:
            if !sections.upNext.isEmpty {
                UpNextShelf(items: sections.upNext)
            }
        case .continueListening:
            if !sections.continueListening.isEmpty {
                Shelf(title: section.label, items: sections.continueListening, id: "continue", removal: .continueListening)
            }
        case .continueSeries:
            if !sections.continueSeries.isEmpty {
                Shelf(title: section.label, items: sections.continueSeries, id: "continueSeries", removal: .continueSeries)
            }
        case .recentlyAdded:
            if !sections.recentlyAdded.isEmpty {
                Shelf(title: section.label, items: sections.recentlyAdded, id: "recent")
            }
        }
    }

    var body: some View {
        // Read here so the view depends on what the sections are built from.
        let sections = model.homeSections()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.xl) {
                if auth.sessionEnded {
                    SignInAgainNotice()
                } else if cache.isOffline {
                    // Not "Offline": a server that is down looks the same.
                    Label("Can't reach server: showing downloads and cached library", systemImage: "network.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .accessibilityIdentifier("home.offline")
                }
                ForEach(settings.homeLayout.shown(offline: cache.isOffline)) { section in
                    shelf(section, sections)
                }
                if sections.isEmpty {
                    EmptyHome()
                }
            }
            .padding(.vertical)
        }
        .navigationTitle("Home")
        .toolbar {
            // While books are downloading, and until every one is in.
            ToolbarItem(placement: .topBarTrailing) { DownloadsIndicator(isShowingList: $isShowingDownloads) }
            // Only where it would change something: with shelves on show,
            // and not at the accessibility text sizes, where Home is a
            // list whatever is chosen.
            if !sections.isEmpty, !settings.homeLayout.shown(offline: cache.isOffline).isEmpty, !typeSize.isAccessibilitySize {
                ToolbarItem(placement: .topBarTrailing) {
                    @Bindable var settings = settings
                    BookLayoutToggle(showsList: $settings.homeShowsList)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    model.isSettingsPresented = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("home.settings")
            }
        }
        .sheet(isPresented: $isShowingDownloads) { DownloadsSheet().themed() }
        .refreshable { await model.syncNow(full: true) }
        .onAppear { PerfSignpost.endLaunch() }
        .themedScreen()
    }
}

/// A Home section the user can hide or move.
enum HomeSection: String, Codable, CaseIterable, Identifiable, Sendable {
    case upNext, continueListening, continueSeries, recentlyAdded, downloaded
    var id: String { rawValue }
    var label: String {
        switch self {
        case .upNext: "Up Next"
        case .continueListening: "Continue"
        case .continueSeries: "Continue Series"
        case .recentlyAdded: "Recently Added"
        case .downloaded: "Downloaded"
        }
    }
}

/// Which Home sections show, and in what order.
struct HomeLayout: Codable, Equatable, Sendable {
    /// Every section exactly once.
    private(set) var order: [HomeSection]
    private(set) var hidden: Set<HomeSection>

    /// The order Home has always had. Downloaded is off: online, those
    /// books are already in the other sections.
    static let standard = HomeLayout(order: HomeSection.allCases, hidden: [.downloaded])

    /// Repairs a stored layout: duplicates and unknown sections go, and a
    /// section added in a later version joins at the end.
    init(order: [HomeSection], hidden: Set<HomeSection>) {
        var seen = Set<HomeSection>()
        self.order = order.filter { seen.insert($0).inserted } + HomeSection.allCases.filter { !order.contains($0) }
        self.hidden = hidden
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Raw strings, so a section this version does not know is skipped
        // instead of failing the whole layout.
        let order = try container.decode([String].self, forKey: .order).compactMap(HomeSection.init(rawValue:))
        let hidden = try container.decode([String].self, forKey: .hidden).compactMap(HomeSection.init(rawValue:))
        self.init(order: order, hidden: Set(hidden))
    }

    func isShown(_ section: HomeSection) -> Bool { !hidden.contains(section) }

    mutating func setShown(_ section: HomeSection, _ shown: Bool) {
        if shown { hidden.remove(section) } else { hidden.insert(section) }
    }

    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        order.move(fromOffsets: source, toOffset: destination)
    }

    /// The sections to draw, in order. Offline, Downloaded leads whatever
    /// the layout says: it is what can be played.
    func shown(offline: Bool) -> [HomeSection] {
        let chosen = order.filter { isShown($0) }
        guard offline else { return chosen }
        return [.downloaded] + chosen.filter { $0 != .downloaded }
    }
}

/// The Home sections as data, so the rules are testable without views.
@MainActor
struct HomeSections {
    var upNext: [LibraryItem] = []
    /// Books in progress, most recently played first. Home has no player
    /// of its own: the loaded book is an ordinary item here and the mini
    /// player is its transport.
    var continueListening: [LibraryItem] = []
    var continueSeries: [LibraryItem] = []
    /// The series each Continue Series book stands for, by book id.
    var continueSeriesIDs: [String: String] = [:]
    var recentlyAdded: [LibraryItem] = []
    var downloaded: [LibraryItem] = []

    var isEmpty: Bool {
        upNext.isEmpty && continueListening.isEmpty && continueSeries.isEmpty && recentlyAdded.isEmpty && downloaded.isEmpty
    }

    /// `hidesFinished` keeps finished books out of the sections Home fills
    /// by itself (Recently Added, Downloaded). Up Next is the listener's
    /// own queue and is shown as queued.
    init(cache: LibraryCache, downloads: DownloadStore, queue: UpNextQueue, loadedID: String?, hidesFinished: Bool = true) {
        let books = cache.books
        let progress = cache.progress
        func isHidden(_ id: String) -> Bool { hidesFinished && progress[id]?.isFinished == true }

        // In progress: started, not finished, not hidden; newest first.
        let inProgress = books
            .compactMap { book -> (LibraryItem, Int64)? in
                guard let p = progress[book.id], p.isStarted,
                      p.hideFromContinueListening != true else { return nil }
                return (book, p.lastUpdate ?? 0)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)

        let recent = books.sorted { $0.addedAt > $1.addedAt }

        // Continue is in order of last played. The loaded book is in it
        // even before it has any progress, since it is what the mini
        // player is showing: it then has no place in that order and
        // goes first. Not once it is finished: a book marked as played,
        // or played to its end, is not one to continue, whatever the
        // player still holds. Removing it from Continue still removes it.
        let loaded = loadedID.flatMap { cache.book(id: $0) ?? downloads.cachedItem(for: $0) }
            .flatMap { progress[$0.id]?.hideFromContinueListening == true ? nil : $0 }
        if let loaded, progress[loaded.id]?.isFinished != true, !inProgress.contains(where: { $0.id == loaded.id }) {
            continueListening = [loaded] + inProgress
        } else {
            continueListening = inProgress
        }

        upNext = queue.itemIDs.compactMap { cache.book(id: $0) }.filter { $0.id != loaded?.id }
        let nextInSeries = Self.continueSeries(cache: cache, excluding: Set(continueListening.map(\.id)))
        continueSeries = nextInSeries.map(\.book)
        continueSeriesIDs = Dictionary(nextInSeries.map { ($0.book.id, $0.seriesID) }, uniquingKeysWith: { first, _ in first })
        let shownSoFar = Set((upNext + continueListening + continueSeries).map(\.id))
        recentlyAdded = Array(recent.filter { !shownSoFar.contains($0.id) && !isHidden($0.id) }.prefix(20))
        downloaded = downloads.completed.compactMap { cache.book(id: $0.id) ?? $0.cachedItem }
            .filter { !isHidden($0.id) }
    }

    /// The next unstarted book of every series with a finished book, most
    /// recently finished series first. Series the user removed are left
    /// out, as is a second series offering a book already listed.
    static func continueSeries(cache: LibraryCache, excluding: Set<String>) -> [(book: LibraryItem, seriesID: String)] {
        var result: [(LibraryItem, String, Int64)] = []
        for series in cache.series where !cache.hiddenSeriesIDs.contains(series.id) {
            let reading = cache.reading(of: series)
            // Started books in the series appear under Continue instead.
            guard let lastFinished = reading.lastFinishedAt, let book = reading.firstUnstarted,
                  !excluding.contains(book.id), cache.progress(for: book.id)?.hideFromContinueListening != true else { continue }
            result.append((book, series.id, lastFinished))
        }
        var seen = Set<String>()
        return result.sorted { $0.2 > $1.2 }.filter { seen.insert($0.0.id).inserted }.map { (book: $0.0, seriesID: $0.1) }
    }
}

struct Shelf: View {
    let title: String
    let items: [LibraryItem]
    let id: String
    var removal: BookMenu.Removal?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text(title)
                .font(.sectionTitle)
                .themedText()
                .padding(.horizontal)
                .accessibilityAddTraits(.isHeader)
            ShelfBooks(items: items, removal: removal)
                .accessibilityIdentifier("shelf.\(id)")
        }
    }
}

/// A shelf's books: covers side by side to scroll through, or one book
/// to a row. Rows when the listener chose a list for Home, and always at
/// the accessibility text sizes: under a cover of fixed width a title at
/// those sizes gets a few letters a line; a row gives it the width of
/// the screen.
private struct ShelfBooks: View {
    let items: [LibraryItem]
    let removal: BookMenu.Removal?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        if typeSize.isAccessibilitySize || settings.homeShowsList {
            LazyVStack(alignment: .leading, spacing: Spacing.m) {
                ForEach(items) { item in
                    BookLink(item: item) { BookRow(item: item) }
                        .bookMenu(item, removal: removal)
                }
            }
            .padding(.horizontal)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Spacing.l) {
                    ForEach(items) { item in
                        BookLink(item: item) {
                            BookGridCell(item: item)
                                // Two covers and a good part of a third
                                // across whatever width there is, so the
                                // shelf always shows there is more.
                                .containerRelativeFrame(.horizontal) { width, _ in CoverSize.shelf(in: width) }
                        }
                        .bookMenu(item, removal: removal)
                    }
                }
                .padding(.horizontal)
            }
            // Else it draws on under the side rail on iPhone Duo's outer display.
            .clipped()
        }
    }
}

private struct UpNextShelf: View {
    let items: [LibraryItem]
    @State private var isEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Text("Up Next").font(.sectionTitle).themedText().accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Edit") { isEditing = true }
                    .accessibilityLabel("Edit Up Next")
            }
            .padding(.horizontal)
            ShelfBooks(items: items, removal: nil)
        }
        .sheet(isPresented: $isEditing) { UpNextEditor().themed() }
    }
}

/// Reorder and remove Up Next.
struct UpNextEditor: View {
    @Environment(UpNextQueue.self) private var queue
    @Environment(LibraryCache.self) private var cache
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ThemedList {
                ForEach(queue.itemIDs, id: \.self) { id in
                    if let item = cache.book(id: id) {
                        BookRow(item: item)
                    }
                }
                .onMove { queue.move(from: $0, to: $1) }
                .onDelete { queue.remove(atOffsets: $0) }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Up Next")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .destructiveAction) {
                    Button("Clear", role: .destructive) { queue.removeAll() }.disabled(queue.itemIDs.isEmpty)
                }
            }
        }
    }
}

private struct EmptyHome: View {
    @Environment(LibraryCache.self) private var cache

    var body: some View {
        Group {
            if case .initialLoad(let fraction) = cache.syncStatus {
                VStack(spacing: Spacing.m) {
                    ProgressView(value: fraction)
                    Text("Loading your library…").font(.subheadline).foregroundStyle(.secondary)
                }
            } else if cache.isOffline {
                ContentUnavailableView("Can't Reach Your Server", systemImage: "network.slash",
                                       description: Text("Books you download will be here when you're offline."))
            } else {
                ContentUnavailableView("Nothing Here Yet", systemImage: "books.vertical",
                                       description: Text("Books added to your server will appear here."))
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}
