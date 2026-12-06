import ShelfCore
import SwiftUI

/// Library options, persisted per library.
struct LibraryOptions: Codable, Equatable {
    enum Scope: String, Codable, CaseIterable, Identifiable {
        case books, series, authors, collections
        var id: String { rawValue }
        /// "Lists": playlists and collections. Short, so four segments fit.
        var label: String { self == .collections ? "Lists" : rawValue.capitalized }
    }

    enum Sort: String, Codable, CaseIterable, Identifiable {
        case title, author, recentlyAdded, recentlyListened, duration
        var id: String { rawValue }
        var label: String {
            switch self {
            case .title: "Title"
            case .author: "Author"
            case .recentlyAdded: "Recently Added"
            case .recentlyListened: "Recently Listened"
            case .duration: "Duration"
            }
        }
    }

    enum Filter: String, Codable, CaseIterable, Identifiable {
        case all, inProgress, notStarted, finished, downloaded, onWatch
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: "All"
            case .inProgress: "In Progress"
            case .notStarted: "Not Started"
            case .finished: "Finished"
            case .downloaded: "Downloaded"
            case .onWatch: "On Apple Watch"
            }
        }
    }

    var scope: Scope = .books
    var sort: Sort = .title
    var filter: Filter = .all
    var grid = true
    /// The genres and tags the Books scope is narrowed to, by their exact
    /// names, in the order ticked: a book is listed with any of the
    /// genres and any of the tags. A name is kept while the library does
    /// not list it (`genres(in:)`, `tags(in:)`), and removed only when
    /// this device sees it go (`forget(tags:genres:libraryID:defaults:)`).
    var genres: [String] = []
    var tags: [String] = []

    init() {}

    /// The filter in force. "On Apple Watch" is kept while the watch's
    /// books are not shown, and lists everything meanwhile: the watch
    /// app can be read as missing for a moment at launch.
    func filter(showingWatch: Bool) -> Filter { filter == .onWatch && !showingWatch ? .all : filter }

    /// The tags in force, in the library's order: the saved ones the
    /// library's tags include. A cache not yet loaded, offline, or of an
    /// account that cannot see a tag's books leaves that tag out and the
    /// choice alone.
    func tags(in index: LabelIndex) -> [String] { index.names.filter(tags.contains) }

    /// The genres in force, by the same rule as the tags.
    func genres(in index: LabelIndex) -> [String] { index.names.filter(genres.contains) }

    /// Options saved before a field existed still load: a missing field
    /// takes its default instead of discarding the rest.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scope = (try? c.decodeIfPresent(Scope.self, forKey: .scope)) ?? .books
        sort = (try? c.decodeIfPresent(Sort.self, forKey: .sort)) ?? .title
        filter = (try? c.decodeIfPresent(Filter.self, forKey: .filter)) ?? .all
        grid = (try? c.decodeIfPresent(Bool.self, forKey: .grid)) ?? true
        genres = (try? c.decodeIfPresent([String].self, forKey: .genres)) ?? []
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
    }

    static func load(libraryID: String?, defaults: UserDefaults) -> LibraryOptions {
        guard let libraryID, let data = defaults.data(forKey: "library.options.\(libraryID)"),
              let options = try? JSONDecoder().decode(LibraryOptions.self, from: data) else { return LibraryOptions() }
        return options
    }

    func save(libraryID: String?, defaults: UserDefaults) {
        // Sorted, so an unchanged choice is the same bytes and is not
        // synced again; 1.1.2 reads the keys in any order.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let libraryID, let data = try? encoder.encode(self) else { return }
        defaults.set(data, forKey: "library.options.\(libraryID)")
    }

    /// A library's tags and genres seen to go: the saved ones among them
    /// are removed and the rest kept, in one write. Nothing is written
    /// otherwise.
    static func forget(tags: Set<String>, genres: Set<String>, libraryID: String, defaults: UserDefaults) {
        let saved = load(libraryID: libraryID, defaults: defaults)
        var options = saved
        options.tags.removeAll(where: tags.contains)
        options.genres.removeAll(where: genres.contains)
        if options != saved { options.save(libraryID: libraryID, defaults: defaults) }
    }
}

/// Sorting and filtering over the cache: pure functions, so they are
/// instant, work offline and are unit tested.
enum LibraryQuery {
    @MainActor
    static func books(_ books: [LibraryItem], sort: LibraryOptions.Sort, filter: LibraryOptions.Filter, genres: [String], tags: [String],
                      progress: [String: MediaProgress], isDownloaded: (String) -> Bool,
                      watch: (String) -> WatchStorageOnPhone.BookState) -> [LibraryItem] {
        var books = books
        if !genres.isEmpty { books = books.filter { $0.shownGenres.contains(where: genres.contains) } }
        if !tags.isEmpty { books = books.filter { $0.shownTags.contains(where: tags.contains) } }
        let filtered: [LibraryItem]
        switch filter {
        case .all: filtered = books
        case .inProgress: filtered = books.filter { progress[$0.id]?.isStarted == true }
        case .notStarted: filtered = books.filter { b in
            guard let p = progress[b.id] else { return true }
            return !p.isFinished && p.effectiveProgress == 0 && p.currentTime == 0
        }
        case .finished: filtered = books.filter { progress[$0.id]?.isFinished == true }
        case .downloaded: filtered = books.filter { isDownloaded($0.id) }
        // What the watch holds or is fetching.
        case .onWatch: filtered = books.filter { [.onWatch, .downloading].contains(watch($0.id)) }
        }
        return sorted(filtered, by: sort, progress: progress)
    }

    static func sorted(_ books: [LibraryItem], by sort: LibraryOptions.Sort, progress: [String: MediaProgress]) -> [LibraryItem] {
        func titleKey(_ b: LibraryItem) -> String { b.media.metadata.titleIgnorePrefix ?? SortKey.ignoringArticle(b.title) }
        let byTitle: (LibraryItem, LibraryItem) -> Bool = {
            titleKey($0).localizedStandardCompare(titleKey($1)) == .orderedAscending
        }
        switch sort {
        case .title:
            return books.sorted(by: byTitle)
        case .author:
            return books.sorted {
                let a = $0.media.metadata.authorNameLF ?? $0.authorName, b = $1.media.metadata.authorNameLF ?? $1.authorName
                let order = a.localizedStandardCompare(b)
                return order == .orderedSame ? byTitle($0, $1) : order == .orderedAscending
            }
        case .recentlyAdded:
            return books.sorted { $0.addedAt != $1.addedAt ? $0.addedAt > $1.addedAt : byTitle($0, $1) }
        case .recentlyListened:
            return books.sorted {
                let a = progress[$0.id]?.lastUpdate ?? 0, b = progress[$1.id]?.lastUpdate ?? 0
                return a != b ? a > b : byTitle($0, $1)
            }
        case .duration:
            return books.sorted { $0.duration != $1.duration ? $0.duration > $1.duration : byTitle($0, $1) }
        }
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(Accounts.self) private var accounts
    @State private var options = LibraryOptions()
    @State private var picking: LabelGroup?

    var body: some View {
        Group {
            if case .initialLoad(let fraction) = cache.syncStatus, cache.books.isEmpty {
                VStack(spacing: Spacing.m) {
                    ProgressView(value: fraction).frame(maxWidth: 240)
                    Text("Loading your library… \(Int(fraction * 100))%").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .navigationTitle(cache.selectedLibrary?.name ?? "Library")
        .toolbarTitleMenu {
            // With more than one account: every account's books together.
            if accounts.saved.count > 1, !model.isDemo {
                Button("All Accounts", systemImage: "person.2") { model.show(.allAccounts) }
                    .accessibilityIdentifier("library.allAccounts")
            }
            if cache.libraries.count > 1 {
                ForEach(cache.libraries) { library in
                    Button {
                        cache.selectLibrary(library.id)
                    } label: {
                        if library.id == cache.selectedLibraryID { Label(library.name, systemImage: "checkmark") } else { Text(library.name) }
                    }
                }
            }
        }
        .toolbar {
            // Bookmarks are not another way to browse the books, and a fifth
            // segment below does not fit an iPhone: they have their own
            // screen, one tap from here.
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: Route.bookmarks) { Image(systemName: "bookmark") }
                    .accessibilityLabel("Bookmarks")
                    .accessibilityIdentifier("library.bookmarksButton")
            }
            // Covers or a list, in sight: it used to be at the bottom of
            // the sort menu, where it was not found.
            if options.scope == .books {
                ToolbarItem(placement: .topBarTrailing) {
                    BookLayoutToggle(showsList: Binding(get: { !options.grid }, set: { options.grid = !$0 }))
                }
            }
            ToolbarItem(placement: .topBarTrailing) { optionsMenu }
        }
        .themedScreen()
        // A bar, not an inset: the navigation bar's scroll edge effect then
        // extends under the picker, so books scrolling beneath it are
        // blurred instead of showing through between the segments.
        .safeAreaBar(edge: .top) {
            Picker("Show", selection: $options.scope) {
                ForEach(LibraryOptions.Scope.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.bottom, Spacing.s)
            .accessibilityIdentifier("library.scope")
        }
        .onAppear { options = LibraryOptions.load(libraryID: cache.selectedLibraryID, defaults: model.settingsDefaults) }
        .onChange(of: cache.selectedLibraryID) { _, id in options = LibraryOptions.load(libraryID: id, defaults: model.settingsDefaults) }
        // A tag or genre seen to go has just been removed from the saved
        // options (`LibraryCache.onLabelsGone`): this copy must not save
        // it back.
        .onChange(of: [cache.genres, cache.tags]) { options = LibraryOptions.load(libraryID: cache.selectedLibraryID, defaults: model.settingsDefaults) }
        .onChange(of: options) { _, new in new.save(libraryID: cache.selectedLibraryID, defaults: model.settingsDefaults) }
        .sheet(item: $picking) { group in
            LabelPicker(group: group, names: group == .genres ? cache.genres.names : cache.tags.names,
                        saved: group == .genres ? $options.genres : $options.tags)
                // Half height first, so the Library is seen changing above.
                .presentationDetents([.medium, .large])
                .themed()
        }
    }

    private var filter: LibraryOptions.Filter { options.filter(showingWatch: model.showsWatchBooks) }
    private var genres: [String] { options.genres(in: cache.genres) }
    private var tags: [String] { options.tags(in: cache.tags) }

    private var emptyMessage: String {
        let tagged = (genres.isEmpty ? "" : " in \(genres.formatted(.list(type: .or)))")
            + (tags.isEmpty ? "" : " tagged \(tags.formatted(.list(type: .or)))")
        switch filter {
        case .all: return tagged.isEmpty ? "No books in this library yet." : "No books\(tagged)."
        // "No on Apple Watch books." reads badly.
        case .onWatch: return "No books on your Apple Watch\(tagged)."
        default: return "No \(filter.label.lowercased()) books\(tagged)."
        }
    }

    @ViewBuilder private var content: some View {
        switch options.scope {
        case .books:
            BooksCollection(
                books: model.libraryBooks(options),
                grid: options.grid,
                emptyMessage: emptyMessage
            )
        case .series: SeriesList()
        case .authors: AuthorList()
        case .collections: ListsOverview()
        }
    }

    private var optionsMenu: some View {
        Menu {
            if options.scope == .books {
                Picker("Sort", selection: $options.sort) {
                    ForEach(LibraryOptions.Sort.allCases) { Text($0.label).tag($0) }
                }
                Picker("Filter", selection: Binding(get: { filter }, set: { options.filter = $0 })) {
                    ForEach(LibraryOptions.Filter.allCases) { option in
                        if option != .onWatch || model.showsWatchBooks { Text(option.label).tag(option) }
                    }
                }
                if !cache.genres.names.isEmpty { Button("Genres…", systemImage: "theatermasks") { picking = .genres } }
                if !cache.tags.names.isEmpty { Button("Tags…", systemImage: "tag") { picking = .tags } }
            } else {
                Text("Sorted by name")
            }
        } label: {
            Image(systemName: filter == .all && genres.isEmpty && tags.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("Sort and filter")
        .accessibilityValue(([options.sort.label, filter.label] + genres + tags).joined(separator: ", "))
        .accessibilityIdentifier("library.options")
    }
}

private enum LabelGroup: String, Identifiable {
    case genres = "Genres", tags = "Tags"
    var id: Self { self }
}

/// Picks the genres or the tags the Books are narrowed to: a checklist
/// in a sheet, which stays put while names are ticked and the Library
/// updates behind it. A submenu could not: each tick rebuilt it and the
/// system scrolled it elsewhere.
private struct LabelPicker: View {
    let group: LabelGroup
    let names: [String]
    /// The saved names, which may include some this library does not list.
    @Binding var saved: [String]
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let shown = names.filter { SearchIndex.matches(text, in: $0) }
        NavigationStack {
            ThemedList {
                // Clears saved names this library does not list too.
                row("All \(group.rawValue)", isOn: !names.contains(where: saved.contains)) { saved = [] }
                if shown.isEmpty { ContentUnavailableView.search(text: text) }
                ForEach(shown, id: \.self) { name in
                    row(name, isOn: saved.contains(name)) {
                        if saved.contains(name) { saved.removeAll { $0 == name } } else { saved.append(name) }
                    }
                }
            }
            .searchable(text: $text)
            .keepsNavigationBar()
            .navigationTitle(group.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func row(_ name: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(name).themedText()
                Spacer()
                // Hidden, not removed, so a tick does not move the name.
                Image(systemName: "checkmark").foregroundStyle(.tint).opacity(isOn ? 1 : 0).accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// How the Bookmarks screen is ordered.
enum BookmarkSort: String, CaseIterable, Identifiable {
    case newest, book
    var id: String { rawValue }
    var label: String { self == .newest ? "Newest" : "Book" }
}

/// Every bookmark in this library's books, grouped by book. Tap one to
/// play from there. Reached from Library's top bar, the Home Screen quick
/// action and deep links.
struct BookmarksView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(BookmarkStore.self) private var bookmarks
    @AppStorage("bookmarks.sort") private var sort = BookmarkSort.newest

    var body: some View {
        let entries = Self.entries(bookmarks.all(), sort: sort) { model.knownBook(id: $0) != nil }
        Group {
            if entries.isEmpty {
                ContentUnavailableView("No Bookmarks", systemImage: "bookmark",
                                       description: Text("Bookmarks you add in the player are listed here."))
                    .themedScreen()
            } else {
                BookmarkList(groups: BookmarkGroup.byBook(entries)) { model.play(bookmark: $0.bookmark) }
            }
        }
        .accessibilityIdentifier("library.bookmarks")
        .navigationTitle("Bookmarks")
        .toolbar {
            if !entries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort", selection: $sort) {
                            ForEach(BookmarkSort.allCases) { Text($0.label).tag($0) }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("Sort")
                    .accessibilityValue(sort.label)
                    .accessibilityIdentifier("bookmarks.sort")
                }
            }
        }
    }

    /// The bookmarks of books this device has (the library on screen, and
    /// downloads): newest first with each book's kept together, or by
    /// book title and then by time. A bookmark in another library, or in
    /// a book that has gone, is left out: it could not be played.
    static func entries(_ all: [BookmarkEntry], sort: BookmarkSort, isKnown: (String) -> Bool) -> [BookmarkEntry] {
        let mine = all.filter { isKnown($0.bookmark.libraryItemId) }
        switch sort {
        case .newest:
            return mine
        case .book:
            return mine.sorted { a, b in
                let ta = SortKey.ignoringArticle(a.bookTitle ?? ""), tb = SortKey.ignoringArticle(b.bookTitle ?? "")
                // A book with no title goes last, not first.
                if ta.isEmpty != tb.isEmpty { return tb.isEmpty }
                let order = ta.localizedCaseInsensitiveCompare(tb)
                if order != .orderedSame { return order == .orderedAscending }
                if a.bookmark.libraryItemId != b.bookmark.libraryItemId { return a.bookmark.libraryItemId < b.bookmark.libraryItemId }
                return a.bookmark.time < b.bookmark.time
            }
        }
    }
}

/// Books as a grid with adaptive columns, or as a list. Rows draw from
/// the cache; the only per-cell work is the cover.
struct BooksCollection: View {
    let books: [LibraryItem]
    let grid: Bool
    let emptyMessage: String

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var displayScale
    @State private var gridCellWidth: CGFloat = 0

    /// Loads the covers a scroll is about to reach, so they are in memory
    /// when their cells appear and no placeholder is drawn.
    private func preloadCovers(after item: LibraryItem, width: CGFloat) {
        guard width > 0, let index = books.firstIndex(where: { $0.id == item.id }) else { return }
        if grid { CoverPreloader.rememberGridCellWidth(width) }
        let ahead = books[(index + 1)...].prefix(CoverPreloader.scrollAhead)
        CoverImageCache.shared.preload(ahead.compactMap { CoverRequest(item: $0, width: width, scale: displayScale) })
    }

    // The empty message lies in the same, empty grid or list, so a long
    // one scrolls. The padding: the scroll view is not inset for the mini
    // player above a full-size tab bar.
    @ViewBuilder private var empty: some View {
        if books.isEmpty { ContentUnavailableView(emptyMessage, systemImage: "books.vertical").padding(.bottom, 48) }
    }

    var body: some View {
        if grid {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 260 : CoverSize.gridMinimum),
                                             spacing: Spacing.l, alignment: .top)],
                          spacing: Spacing.xl) {
                    ForEach(books) { item in
                        BookLink(item: item) { BookGridCell(item: item) }
                            .bookMenu(item)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridCellWidth = $0 }
                            .onAppear { preloadCovers(after: item, width: gridCellWidth) }
                    }
                }
                .padding(.horizontal)
                .padding(.bottom)
                empty
            }
            .defaultScrollAnchor(books.isEmpty ? .center : nil, for: .alignment)
            .accessibilityIdentifier("library.grid")
        } else {
            List {
                ForEach(books) { item in
                    BookLink(item: item) { BookRow(item: item) }
                        .bookMenu(item)
                        .themedPlainRows()
                        .onAppear { preloadCovers(after: item, width: CoverSize.row) }
                }
                empty.themedPlainRows()
            }
            .listStyle(.plain)
            .defaultScrollAnchor(books.isEmpty ? .center : nil, for: .alignment)
            .accessibilityIdentifier("library.list")
        }
    }
}

private struct SeriesList: View {
    @Environment(LibraryCache.self) private var cache

    var body: some View {
        if cache.series.isEmpty {
            ContentUnavailableView("No Series", systemImage: "square.stack")
        } else {
            List(cache.series) { series in
                NavigationLink(value: Route.series(series.id)) {
                    SeriesRow(series: series)
                }
                .themedPlainRows()
            }
            .listStyle(.plain)
            .accessibilityIdentifier("library.series")
        }
    }
}

struct SeriesRow: View {
    let series: SeriesEntry
    @Environment(LibraryCache.self) private var cache

    var body: some View {
        let finished = series.books.filter { cache.progress(for: $0.bookID)?.isFinished == true }.count
        HStack(spacing: Spacing.l) {
            CoverStack(items: series.books.prefix(3).compactMap { cache.book(id: $0.bookID) })
                .frame(width: 72, height: 64)
            VStack(alignment: .leading, spacing: 2) {
                Text(series.name).font(.body.weight(.medium)).lineLimit(2)
                Text("\(finished) of \(series.books.count) finished").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .themedText()
        .accessibilityElement(children: .combine)
    }
}

/// Up to three covers fanned behind each other.
struct CoverStack: View {
    let items: [LibraryItem]

    var body: some View {
        ZStack(alignment: .leading) {
            ForEach(Array(items.enumerated().reversed()), id: \.element.id) { index, item in
                CoverImage(url: LibraryService.coverURL(for: item), title: item.title, cornerRadius: 5)
                    .frame(width: 52, height: 52)
                    .offset(x: CGFloat(index) * 9, y: CGFloat(index) * -3)
                    .shadow(color: .black.opacity(0.15), radius: 2)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct AuthorList: View {
    @Environment(LibraryCache.self) private var cache

    var body: some View {
        if cache.authors.isEmpty {
            ContentUnavailableView("No Authors", systemImage: "person.2")
        } else {
            List(cache.authors) { author in
                NavigationLink(value: Route.author(author.name)) {
                    HStack(spacing: Spacing.m) {
                        Monogram(name: author.name)
                        VStack(alignment: .leading) {
                            Text(author.name).font(.body.weight(.medium))
                            Text(author.numBooks == 1 ? "1 book" : "\(author.numBooks) books")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .themedText()
                    .accessibilityElement(children: .combine)
                }
                .themedPlainRows()
            }
            .listStyle(.plain)
            .accessibilityIdentifier("library.authors")
        }
    }
}

struct Monogram: View {
    let name: String

    var body: some View {
        let letters = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        Text(letters)
            .font(.headline)
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(Circle().fill(TitleCoverColor.color(for: name)))
            .accessibilityHidden(true)
    }
}

enum TitleCoverColor {
    static func color(for text: String) -> Color {
        var h: UInt64 = 5381
        for byte in text.utf8 { h = (h &* 33) &+ UInt64(byte) }
        return Color(hue: Double((h >> 8) & 0xFFFF) / 65535.0, saturation: 0.45, brightness: 0.5)
    }
}

/// An author's, narrator's, genre's or tag's books, or the downloaded
/// ones, with the same cell and menu as the library.
struct BookGroupView: View {
    enum Kind: Hashable {
        case author(String)
        case narrator(String)
        case genre(String)
        case tag(String)
        case downloaded
    }

    let kind: Kind
    @Environment(LibraryCache.self) private var cache
    @Environment(DownloadStore.self) private var downloads
    @Environment(AppModel.self) private var model
    /// The Library's own choice of covers or a list, so it is made once
    /// for the library's books wherever they are listed, and remembered.
    @State private var options = LibraryOptions()

    var body: some View {
        BooksCollection(books: books, grid: options.grid, emptyMessage: kind == .downloaded ? "No downloaded books." : "No books.")
            .themedScreen()
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    BookLayoutToggle(showsList: Binding(get: { !options.grid }, set: { showsList in
                        // Read again first: the Library screen beneath may
                        // have changed its sort or filter since.
                        options = LibraryOptions.load(libraryID: cache.selectedLibraryID, defaults: model.settingsDefaults)
                        options.grid = !showsList
                        options.save(libraryID: cache.selectedLibraryID, defaults: model.settingsDefaults)
                    }))
                }
            }
            .onAppear { options = LibraryOptions.load(libraryID: cache.selectedLibraryID, defaults: model.settingsDefaults) }
    }

    private var title: String {
        switch kind {
        case .author(let name), .narrator(let name), .genre(let name), .tag(let name): name
        case .downloaded: "Downloads"
        }
    }

    private var books: [LibraryItem] {
        switch kind {
        case .author(let name):
            let key = name.lowercased()
            return LibraryQuery.sorted(cache.books.filter { $0.authorName.lowercased().components(separatedBy: ", ").contains(key) },
                                       by: .title, progress: cache.progress)
        case .narrator(let name):
            let ids = Set(cache.narrators.first { $0.name.lowercased() == name.lowercased() }?.bookIDs ?? [])
            return LibraryQuery.sorted(cache.books.filter { ids.contains($0.id) }, by: .title, progress: cache.progress)
        case .genre(let name):
            return LibraryQuery.sorted(cache.books.filter { $0.shownGenres.contains(name) }, by: .title, progress: cache.progress)
        case .tag(let name):
            return LibraryQuery.sorted(cache.books.filter { $0.shownTags.contains(name) }, by: .title, progress: cache.progress)
        case .downloaded:
            let books = downloads.completed.compactMap { cache.book(id: $0.id) ?? downloads.cachedItem(for: $0.id) }
            return LibraryQuery.sorted(books, by: .title, progress: cache.progress)
        }
    }
}
