import ShelfCore
import SwiftUI
import os
import ShelfPhoneCore

/// Recent searches: at most ten, newest first, persisted.
@MainActor
final class RecentSearches {
    static let limit = 10
    private let defaults: UserDefaults
    private let key = "search.recent"

    init(defaults: UserDefaults) { self.defaults = defaults }

    var items: [String] { defaults.stringArray(forKey: key) ?? [] }

    func add(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = items.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        list.insert(trimmed, at: 0)
        defaults.set(Array(list.prefix(Self.limit)), forKey: key)
    }

    func clear() { defaults.removeObject(forKey: key) }
}

/// Search over the local cache as you type, grouped as Books, Series,
/// Authors and Narrators. Online, the server's search runs after 250 ms of
/// no typing, and books the cache doesn't have yet are appended — never
/// reordering what is already on screen.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @State private var query = ""
    @State private var results = SearchIndex.Results()
    @State private var serverBooks: [LibraryItem] = []
    @State private var bookmarkResults: [BookmarkEntry] = []
    @FocusState private var searchFocused: Bool
    @Environment(BookmarkStore.self) private var bookmarks
    @State private var recents: [String] = []
    private var recentStore: RecentSearches { RecentSearches(defaults: model.defaults) }

    static func showsIdlePrompt(query: String, recents: [String]) -> Bool {
        query.trimmingCharacters(in: .whitespaces).isEmpty && recents.isEmpty
    }

    var body: some View {
        let trimmedQuery = query.trimmingCharacters(in: .whitespaces)
        let isIdle = Self.showsIdlePrompt(query: query, recents: recents)
        let hasNoResults = !trimmedQuery.isEmpty && results.isEmpty && serverBooks.isEmpty && bookmarkResults.isEmpty
        List {
            if trimmedQuery.isEmpty {
                if !recents.isEmpty {
                    Section {
                        ForEach(recents, id: \.self) { recent in
                            Button {
                                query = recent
                            } label: {
                                Label(recent, systemImage: "clock.arrow.circlepath")
                            }
                            .foregroundStyle(.primary)
                        }
                    } header: {
                        HStack {
                            Text("Recent")
                            Spacer()
                            Button("Clear") {
                                recentStore.clear()
                                recents = []
                            }
                            .font(.subheadline)
                            .accessibilityLabel("Clear recent searches")
                        }
                    }
                    .themedGroupedRows()
                }
            } else if !hasNoResults {
                resultSections.themedGroupedRows()
            }
        }
        .listStyle(.insetGrouped)
        .readableListWidth()
        .overlay {
            if isIdle {
                ContentUnavailableView(
                    "Search Your Library",
                    systemImage: "magnifyingglass",
                    description: Text("Find books, series, authors, narrators, tags, and bookmarks.")
                )
                .emptyStateBottomOffset()
            } else if hasNoResults {
                ContentUnavailableView.search(text: query)
                    .emptyStateBottomOffset()
            }
        }
        .themedScreen()
        .navigationTitle("Search")
        // A bookmark edited or deleted elsewhere must not linger here.
        .onChange(of: bookmarks.revision) { _, _ in searchBookmarks(query) }
        .searchable(text: $query, prompt: "Books, people, series, bookmarks")
        .searchFocused($searchFocused)
        .onChange(of: model.searchFocusRequests, initial: true) { old, new in
            // A request made before this tab was first shown still counts.
            if new > 0, new != old || !searchFocused { searchFocused = true }
        }
        .onSubmit(of: .search) { recentStore.add(query); recents = recentStore.items }
        .onAppear { recents = recentStore.items }
        .onChange(of: query) { _, new in
            // Same run loop turn as the keystroke: no timer to feel.
            let signpost = PerfSignpost.begin("Search query")
            results = cache.searchIndex.search(new)
            searchBookmarks(new)
            PerfSignpost.end("Search query", signpost)
            serverBooks = serverBooks.filter { book in !results.bookIDs.contains(book.id) && matchesStill(book, new) }
        }
        .task(id: query) { await searchServer(query) }
    }

    @ViewBuilder private var resultSections: some View {
        let localBooks = results.bookIDs.compactMap { cache.book(id: $0) }
        if !localBooks.isEmpty || !serverBooks.isEmpty {
            Section("Books") {
                ForEach(localBooks + serverBooks) { item in
                    BookLink(item: item) { BookRow(item: item) }
                        .bookMenu(item)
                        .simultaneousGesture(TapGesture().onEnded { remember() })
                }
            }
        }
        // After Books: a note that matches is the listener's own words.
        bookmarkSection
        if !results.seriesNames.isEmpty {
            Section("Series") {
                ForEach(results.seriesNames, id: \.self) { name in
                    if let series = cache.series.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                        NavigationLink(value: Route.series(series.id)) { SeriesRow(series: series) }
                    }
                }
            }
        }
        if !results.authorNames.isEmpty {
            Section("Authors") {
                ForEach(results.authorNames, id: \.self) { name in
                    NavigationLink(value: Route.author(name)) {
                        Label { Text(name) } icon: { Monogram(name: name).scaleEffect(0.7) }
                    }
                }
            }
        }
        if !results.narratorNames.isEmpty {
            Section("Narrators") {
                ForEach(results.narratorNames, id: \.self) { name in
                    NavigationLink(value: Route.narrator(name)) {
                        Label(name, systemImage: "mic")
                    }
                }
            }
        }
        if !results.genreNames.isEmpty {
            Section("Genres") {
                ForEach(results.genreNames, id: \.self) { name in
                    NavigationLink(value: Route.genre(name)) {
                        Label(name, systemImage: "theatermasks")
                    }
                }
            }
        }
        if !results.tagNames.isEmpty {
            Section("Tags") {
                ForEach(results.tagNames, id: \.self) { name in
                    NavigationLink(value: Route.tag(name)) {
                        Label(name, systemImage: "tag")
                    }
                }
            }
        }
    }

    /// Bookmarks whose note or book matches: the one place to search them.
    @ViewBuilder private var bookmarkSection: some View {
        if !bookmarkResults.isEmpty {
            Section("Bookmarks") {
                ForEach(bookmarkResults) { entry in
                    Button {
                        remember()
                        model.play(bookmark: entry.bookmark)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.bookmark.displayTitle).lineLimit(2)
                                Text([entry.bookTitle, TimeFormat.clock(entry.bookmark.time)].compactMap { $0 }.joined(separator: " · "))
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } icon: {
                            Image(systemName: "bookmark")
                        }
                    }
                    .foregroundStyle(.primary)
                    .accessibilityHint("Plays from this bookmark")
                    .accessibilityIdentifier("search.bookmark")
                }
            }
        }
    }

    private func searchBookmarks(_ text: String) {
        bookmarkResults = BookmarkEntry.matching(text, in: bookmarks.all().filter { model.knownBook(id: $0.bookmark.libraryItemId) != nil })
    }

    private func remember() {
        recentStore.add(query)
        recents = recentStore.items
    }

    private func matchesStill(_ book: LibraryItem, _ query: String) -> Bool {
        SearchIndex(books: [book]).search(query).bookIDs.isEmpty == false
    }

    private func searchServer(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, !cache.isOffline, let libraryID = cache.selectedLibraryID else { return }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        guard let response = try? await model.service.search(libraryId: libraryID, query: trimmed) else { return }
        guard !Task.isCancelled, trimmed == query.trimmingCharacters(in: .whitespaces) else { return }
        let known = Set(results.bookIDs)
        let extra = (response.book ?? []).map(\.libraryItem).filter { $0.isLibraryBook && !known.contains($0.id) && cache.book(id: $0.id) == nil }
        if !extra.isEmpty {
            // Cache them too, so detail and playback work.
            cache.upsert(items: extra)
            serverBooks.append(contentsOf: extra.filter { b in !serverBooks.contains { $0.id == b.id } })
        }
    }
}
