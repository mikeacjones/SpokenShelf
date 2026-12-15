import ShelfCore
import SwiftUI
import TipKit
import ShelfPhoneCore

/// Every disclosure on Book Detail lives in one hoisted value on
/// `BookDetailView` rather than in child sections, so live Split View
/// resizes and iPhone Duo folds across 760pt preserve state 1:1.
struct BookDetailDisclosures: Equatable {
    var description = false
    var chapters = false
    var authors = false
    var narrators = false
    var genres = false
    var tags = false
}

/// Everything visible on first appearance comes from the cache; the
/// expanded item fills chapters and file details and is then cached.
/// Sections that depend on it reserve no space until they have content,
/// below the fold, so nothing above shifts.
struct BookDetailView: View {
    let itemID: String

    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(PlayerEngine.self) private var player
    @Environment(UpNextQueue.self) private var queue
    @State private var details: ItemDetails?
    @State private var disclosures: BookDetailDisclosures

    init(itemID: String, initialDisclosures: BookDetailDisclosures = .init()) {
        self.itemID = itemID
        _disclosures = State(initialValue: initialDisclosures)
    }

    var body: some View {
        if let item = cache.book(id: itemID) ?? model.downloads.cachedItem(for: itemID) {
            content(item)
                .task(id: itemID) { await loadDetails(item) }
        } else {
            ContentUnavailableView("Book Not Found", systemImage: "book.closed",
                                   description: Text("It may have been removed from the server."))
        }
    }

    private func content(_ item: LibraryItem) -> some View {
        // Each kind of thing is its own panel, so the page reads as a few
        // blocks instead of one run of text. Wide, the cover, the buttons
        // and the facts stay beside the rest as it scrolls.
        DetailScroll { columns, viewport in
            if columns.isTwoColumn {
                DetailSplit(columns: columns, viewport: viewport) {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        HeroCover(item: item, side: columns.heroCover)
                        PrimaryActions(item: item)
                        DetailsFooter(item: item, details: details)
                    }
                } trailing: {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        Masthead(item: item, centered: false, authorsExpanded: $disclosures.authors, narratorsExpanded: $disclosures.narrators)
                        sections(item, columns)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    VStack(alignment: .center, spacing: Spacing.l) {
                        HeroCover(item: item, side: columns.heroCover)
                        Masthead(item: item, centered: true, authorsExpanded: $disclosures.authors, narratorsExpanded: $disclosures.narrators)
                    }
                    .frame(maxWidth: .infinity)
                    PrimaryActions(item: item)
                        .frame(maxWidth: columns.primaryActionsMaxWidth ?? .infinity)
                        .frame(maxWidth: .infinity)
                    sections(item, columns)
                    DetailsFooter(item: item, details: details)
                }
                .detailSingleColumn(columns)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    PlayedMenuItems(item: item)
                    if queue.contains(item.id) {
                        Button("Remove from Up Next", systemImage: "text.badge.minus") { queue.remove(item.id) }
                    } else {
                        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { queue.playNext(item.id) }
                        Button("Add to Up Next", systemImage: "text.badge.plus") { queue.append(item.id) }
                    }
                    Button("Add to Playlist…", systemImage: "text.badge.star") { model.addingToList = item }
                    EditTagsMenuItem(item: item)
                    FixMatchMenuItem(item: item)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More")
                .accessibilityIdentifier("detail.more")
            }
        }
    }

    /// About through Tags: the main column when wide, under the buttons
    /// otherwise.
    @ViewBuilder
    private func sections(_ item: LibraryItem, _ columns: DetailColumns) -> some View {
        if let description = item.description?.htmlStripped, !description.isEmpty {
            AboutCard(text: description, lineLimit: columns.aboutLineLimit, expanded: $disclosures.description)
        }
        ChapterSection(item: item, chapters: chapters(for: item), preview: columns.chapterPreview, showAll: $disclosures.chapters)
        BookmarkSection(item: item)
        SeriesSection(item: item, coverCap: columns.seriesShelfCover, singleColumnMargin: columns.margin)
        let genres = LabelSection(title: "Genres", names: item.shownGenres, hint: "Shows books in this genre",
                                  showsAll: $disclosures.genres) { model.show(.genre($0)) }
        let tags = LabelSection(title: "Tags", names: item.shownTags, hint: "Shows books with this tag",
                                showsAll: $disclosures.tags) { model.show(.tag($0)) }
        if columns.pairsLabels(genres: item.shownGenres.count, tags: item.shownTags.count) {
            HStack(alignment: .top, spacing: Spacing.l) {
                genres
                tags
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            genres
            tags
        }
    }

    private func chapters(for item: LibraryItem) -> [BookChapter] {
        if player.loadedItem?.id == item.id, !player.chapters.isEmpty { return player.chapters }
        if let details, !details.chapters.isEmpty { return details.chapters }
        return model.downloads.chapters(for: item.id)
    }

    private func loadDetails(_ item: LibraryItem) async {
        details = cache.details(for: item.id)
        guard !cache.isOffline, details == nil || details!.fetchedAt.timeIntervalSinceNow < -6 * 3600 else { return }
        guard let expanded = try? await model.service.expandedItem(id: item.id) else { return }
        let fresh = ItemDetails(itemId: item.id, chapters: expanded.media.chapters ?? [], tracks: expanded.media.tracks ?? [], fetchedAt: Date())
        cache.save(details: fresh)
        details = fresh
    }
}

private struct HeroCover: View {
    let item: LibraryItem
    let side: CGFloat

    var body: some View {
        CoverImage(url: LibraryService.coverURL(for: item), title: item.title, cornerRadius: Radius.coverLarge)
            .frame(maxWidth: side)
            .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Cover: \(item.title)")
            .accessibilityAddTraits(.isImage)
    }
}

/// Title, subtitle, who wrote and reads it, and its series: centred under
/// the cover in one column, at the leading edge of the main column in two.
private struct Masthead: View {
    let item: LibraryItem
    let centered: Bool
    @Binding var authorsExpanded: Bool
    @Binding var narratorsExpanded: Bool
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache

    var body: some View {
        let alignment: TextAlignment = centered ? .center : .leading
        // The links are 44 points tall to be tappable; no extra space
        // between them, or the three lines drift apart.
        VStack(alignment: centered ? .center : .leading, spacing: 0) {
            Text(item.title)
                .font(.title2.weight(.bold))
                .themedText()
                .multilineTextAlignment(alignment)
                .accessibilityAddTraits(.isHeader)
                .accessibilitySortPriority(10)
            if let subtitle = item.subtitle {
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(alignment)
                    .padding(.top, Spacing.xs)
            }
            PeopleLinks(names: item.authorName, prefix: "", route: Route.author, centered: centered, showsAll: $authorsExpanded)
                .accessibilitySortPriority(9)
            if let narrator = item.narratorName {
                PeopleLinks(names: narrator, prefix: "Narrated by ", route: Route.narrator, centered: centered, showsAll: $narratorsExpanded)
                    .accessibilitySortPriority(8)
            }
            ForEach(seriesLinks, id: \.0.id) { series, sequence in
                Button {
                    model.show(.series(series.id))
                } label: {
                    Text(sequence.map { "\(series.name), book \($0)" } ?? series.name)
                        .font(.subheadline)
                        .multilineTextAlignment(alignment)
                        .detailLinkTarget()
                }
                .accessibilitySortPriority(7)
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }

    private var seriesLinks: [(SeriesEntry, String?)] {
        cache.series.compactMap { series in
            series.books.first { $0.bookID == item.id }.map { (series, $0.sequence) }
        }
    }
}

/// "A, B" as separate links into the Library stack.
private struct PeopleLinks: View {
    let names: String
    let prefix: String
    let route: (String) -> Route
    var centered = true
    @Binding var showsAll: Bool
    @Environment(AppModel.self) private var model

    /// Names shown before "and N more": a full-cast recording can list a
    /// dozen narrators.
    static let collapsedCount = 3

    var body: some View {
        let list = names.components(separatedBy: ", ").filter { !$0.isEmpty }
        // One more than the limit is shown as itself, not as "and 1 more".
        let collapses = list.count > Self.collapsedCount + 1 && !showsAll
        let shown = collapses ? Array(list.prefix(Self.collapsedCount)) : list
        // Wraps onto as many centred lines as the names need; a name is
        // never cut short to fit beside the others.
        CenteredFlow(spacing: Spacing.s, centered: centered) {
            if !prefix.isEmpty { Text(prefix).foregroundStyle(.secondary).frame(minHeight: 44) }
            ForEach(shown, id: \.self) { name in
                Button {
                    model.show(route(name))
                } label: {
                    Text(name)
                        .detailLinkTarget()
                }
                .accessibilityLabel("\(prefix)\(name)")
            }
            if collapses {
                Button {
                    withAnimation { showsAll = true }
                } label: {
                    Text("and \(list.count - shown.count) more")
                        .detailLinkTarget()
                }
                .foregroundStyle(.secondary)
                .accessibilityLabel("Show \(list.count - shown.count) more")
                .accessibilityIdentifier("detail.morePeople")
            }
        }
        .font(.subheadline)
        .lineLimit(1)
    }
}

/// Lays children out left to right at their own widths, wrapping to a new
/// line when the next one does not fit, with each line centred or, with
/// `centered` false, at the leading edge.
private struct CenteredFlow: Layout {
    var spacing: CGFloat
    var centered = true

    private func rows(_ subviews: Subviews, width: CGFloat) -> [(items: [(index: Int, size: CGSize)], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [(index: Int, size: CGSize)], width: CGFloat, height: CGFloat)] = []
        for index in subviews.indices {
            // A child wider than the line is given the line's width and truncates.
            var size = subviews[index].sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if let last = rows.indices.last, rows[last].width + spacing + size.width <= width {
                rows[last].items.append((index, size))
                rows[last].width += spacing + size.width
                rows[last].height = max(rows[last].height, size.height)
            } else {
                rows.append(([(index, size)], size.width, size.height))
            }
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = rows(subviews, width: width)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.map(\.height).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            var x = bounds.minX + (centered ? (bounds.width - row.width) / 2 : 0)
            for item in row.items {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                                           proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += row.height
        }
    }
}

/// One primary button (Play, Resume with time left, Play Again) and the
/// download control. Reflects player progress live.
private struct PrimaryActions: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        let playable = model.isPlayable(item)
        VStack(spacing: Spacing.m) {
            Button {
                primaryAction()
            } label: {
                PrimaryLabel(item: item).frame(maxWidth: .infinity).onAccentLabel()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!playable)
            .accessibilityIdentifier("detail.play")
            .accessibilitySortPriority(6)
            if !playable {
                if item.isUnavailable {
                    Label(model.notPlayableNote(for: item), systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("detail.unavailable")
                } else {
                    Text(model.notPlayableNote(for: item))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            DownloadRow(item: item)
        }
    }

    private func primaryAction() {
        let isLoaded = player.loadedItem?.id == item.id
        if isLoaded, player.isPlaying {
            model.togglePlayPause()
        } else if cache.progress(for: item.id)?.isFinished == true {
            model.play(item, at: 0, cause: .reload)
            model.markFinishedLocallyCleared(item)
        } else {
            model.play(item)
        }
    }
}

private struct PrimaryLabel: View {
    let item: LibraryItem
    @Environment(\.listeningTime) private var time
    @Environment(LibraryCache.self) private var cache
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        let isLoaded = player.loadedItem?.id == item.id
        let progress = cache.progress(for: item.id)
        if isLoaded, player.isPlaying {
            Label("Pause", systemImage: "pause.fill")
        } else if progress?.isFinished == true {
            Label("Play Again", systemImage: "arrow.counterclockwise")
        } else if isLoaded || (progress?.currentTime ?? 0) > 0 {
            let left = isLoaded ? player.bookTimeLeft : max(item.duration - (progress?.currentTime ?? 0), 0)
            Label("Resume · \(TimeFormat.left(time.duration(left, itemID: item.id)))", systemImage: "play.fill")
        } else {
            Label("Play · \(TimeFormat.short(time.duration(item.duration, itemID: item.id)))", systemImage: "play.fill")
        }
    }
}

/// The book's downloads in one row: a button for this iPhone and, with
/// SpokenShelf on the watch, one for the Apple Watch beside it. Each
/// button's glyph says where the book stands; its menu holds what can be
/// done about it. A line beneath appears only when something needs
/// saying. With no Apple Watch it is the one Download button.
private struct DownloadRow: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model
    @Environment(DownloadStore.self) private var downloads
    @Environment(\.dynamicTypeSize) private var typeSize
    /// When the watch was last asked how far it has got: a figure older
    /// than ten seconds by this is no longer shown.
    @State private var now = Date()

    var body: some View {
        let watch = model.watchStorage
        let showsWatch = model.showsWatchBooks
        let watchState = model.watchState(of: item.id)
        let watchProgress = watch.progress(of: item.id, now: now)
        let record = downloads.record(for: item.id)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.s))
        VStack(alignment: .leading, spacing: Spacing.s) {
            layout {
                PhoneDownloadButton(item: item, alone: !showsWatch)
                if showsWatch { WatchDownloadButton(item: item, state: watchState, progress: watchProgress) }
            }
            Group {
                if record?.status == .failed {
                    Text(record?.lastError ?? "Download failed")
                } else if record == nil, model.lowStorageBlocked.contains(item.id) {
                    Text("Not enough space to download automatically")
                    let reclaimable = model.automaticDownloads.reclaimableBytes(loadedItemID: model.player.loadedItem?.id)
                    if reclaimable > 0 {
                        Button("Remove Finished Books (\(StorageView.bytes(reclaimable)))") {
                            model.automaticDownloads.removeAllFinished(loadedItemID: model.player.loadedItem?.id)
                            model.download(item)
                        }
                        .fontWeight(.semibold)
                        .foregroundStyle(.tint)
                    }
                }
                if case .refused(let reason) = watchState {
                    Text(reason)
                } else if watchState == .downloading, watchProgress == nil {
                    Text("Waiting for your watch to report…")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            if watch.needsWatchApp, !model.isDemo {
                TipView(WatchInstallTip()) { _ in model.isExplainingWatchInstall = true }
            }
        }
        // Not under the player or a sheet either.
        .asksWatchForProgress(while: watchState == .downloading && !model.coversPages, now: $now)
        .animation(.default, value: record?.status)
    }
}

/// Tells a listener whose paired watch lacks SpokenShelf that books can
/// go on the watch, and how to install it.
struct WatchInstallTip: Tip {
    var title: Text { Text("Listen on Apple Watch") }
    var message: Text? { Text("SpokenShelf isn't on your watch yet. Install it to download books to your watch.") }
    var actions: [Action] { [Action(title: "How to Install")] }
    var options: [any TipOption] { [MaxDisplayCount(5)] }
}

/// The iPhone's button. Alone it names its state ("Download",
/// "Downloaded"); beside the watch's it is "iPhone".
private struct PhoneDownloadButton: View {
    let item: LibraryItem
    let alone: Bool
    @Environment(AppModel.self) private var model
    @Environment(DownloadStore.self) private var downloads

    var body: some View {
        let record = downloads.record(for: item.id)
        let name = alone ? "Download" : "Download to iPhone"
        Group {
            switch record?.status {
            case .completed? where downloads.isComplete(item.id):
                DownloadButton(title: alone ? "Downloaded" : "iPhone", name: name, state: "Downloaded",
                               symbol: "checkmark.circle.fill") {
                    Button("Remove", systemImage: "trash", role: .destructive) { model.removeDownload(item) }
                }
            case .downloading?, .queued?:
                let progress = record?.progress ?? 0
                DownloadButton(title: alone ? "Downloading" : "iPhone", name: name, state: "Downloading, \(Int(progress * 100)) percent",
                               symbol: nil, fraction: progress) {
                    Button("Pause", systemImage: "pause") { model.pauseDownload(item) }
                    Button("Cancel", systemImage: "xmark") { model.removeDownload(item) }
                }
            case .paused?:
                DownloadButton(title: alone ? "Paused" : "iPhone", name: name, state: "Paused", symbol: "pause.circle") {
                    Button("Resume", systemImage: "arrow.down") { model.download(item) }
                    Button("Cancel", systemImage: "xmark") { model.removeDownload(item) }
                }
            case .failed?:
                DownloadButton(title: alone ? "Download Failed" : "iPhone", name: name, state: "Failed",
                               symbol: "exclamationmark.circle.fill", tint: AnyShapeStyle(.orange)) {
                    Button("Retry", systemImage: "arrow.clockwise") { model.download(item) }
                    Button("Cancel", systemImage: "xmark") { model.removeDownload(item) }
                }
            default:
                DownloadButton(title: alone ? "Download" : "iPhone", name: name, state: "Not downloaded",
                               symbol: "arrow.down.circle", start: { model.download(item) }) {}
                    .disabled(model.cache.isOffline || item.isUnavailable)
            }
        }
        .accessibilityIdentifier("detail.download")
    }
}

/// The Apple Watch's button. Shown whenever SpokenShelf is on the watch,
/// in reach or not: a book asked for while the watch is away waits for
/// it, and says so with the clock.
private struct WatchDownloadButton: View {
    let item: LibraryItem
    let state: WatchStorageOnPhone.BookState
    /// From the watch, while fresh.
    let progress: Double?
    @Environment(AppModel.self) private var model

    var body: some View {
        let watch = model.watchStorage
        let name = "Download to Apple Watch"
        Group {
            switch state {
            case .notOnWatch:
                DownloadButton(title: "Apple Watch", name: name, state: "Not downloaded", symbol: "arrow.down.circle",
                               start: { model.downloadToWatch(item) }) {}
                    .disabled(item.isUnavailable)
            case .waiting:
                DownloadButton(title: "Apple Watch", name: name, state: "Waiting for your watch", symbol: "clock") {
                    Button("Cancel", systemImage: "xmark") { watch.remove(item.id) }
                }
            case .downloading:
                DownloadButton(title: "Apple Watch", name: name,
                               state: progress.map { "Downloading, \(Int($0 * 100)) percent" } ?? "Downloading",
                               symbol: nil, fraction: progress) {
                    Button("Cancel", systemImage: "xmark") { model.removeFromWatch(item.id) }
                }
            case .onWatch:
                DownloadButton(title: "Apple Watch", name: name, state: "On your watch",
                               symbol: "checkmark.circle.fill") {
                    Button("Remove", systemImage: "trash", role: .destructive) { model.removeFromWatch(item.id) }
                }
            case .refused:
                DownloadButton(title: "Apple Watch", name: name, state: "Couldn't download to your watch",
                               symbol: "exclamationmark.circle.fill", tint: AnyShapeStyle(.orange)) {
                    Button("Retry", systemImage: "arrow.clockwise") { model.downloadToWatch(item) }
                    Button("Cancel", systemImage: "xmark") { watch.remove(item.id) }
                }
            }
        }
        .accessibilityIdentifier("detail.watch")
    }
}

/// One download button: a glyph for the state (a spinner when nil) and
/// a short title or, while a figure is known, the title, the percentage
/// and a bar along its bottom edge. With `start` a tap starts the download;
/// otherwise it opens the menu of `actions`, which VoiceOver also offers
/// as actions.
private struct DownloadButton<Actions: View>: View {
    let title: String
    /// What VoiceOver calls it, whatever its state.
    let name: String
    /// The state, in words.
    let state: String
    let symbol: String?
    var tint: AnyShapeStyle?
    var fraction: Double?
    var start: (() -> Void)?
    @ViewBuilder let actions: Actions
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if let start {
                Button(action: start) { label }
            } else {
                Menu { actions } label: { label }
                    .menuStyle(.button)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .overlay {
            if let fraction {
                // Inset by a share of the height, so the bar stays inside
                // the capsule however tall large text makes it.
                GeometryReader { button in
                    ProgressView(value: fraction)
                        .padding(.horizontal, button.size.height * 0.3)
                        .padding(.bottom, Spacing.xs)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(name)
        .accessibilityValue(state)
        .accessibilityActions { actions }
    }

    private var label: some View {
        HStack(spacing: Spacing.s) {
            // With a figure the bar and the percentage say it all, and a
            // glyph would leave "Apple Watch" too little room beside them.
            if fraction == nil {
                if let symbol {
                    Image(systemName: symbol).foregroundStyle(tint ?? AnyShapeStyle(.tint))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            Text(title).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            if let fraction {
                Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity)
    }
}

private struct ChapterSection: View {
    let item: LibraryItem
    let chapters: [BookChapter]
    /// Chapters listed before "Show All".
    let preview: Int
    @Binding var showAll: Bool
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        if !chapters.isEmpty {
            let current = player.loadedItem?.id == item.id ? player.currentChapterIndex : nil
            let shown = showAll ? chapters : Array(chapters.prefix(preview))
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "Chapters", detail: "\(chapters.count)")
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, chapter in
                    Divider()
                    Button {
                        model.play(item, at: chapter.start, cause: .chapter)
                    } label: {
                        HStack(spacing: Spacing.m) {
                            // The position in the book, or a speaker on
                            // the chapter that is playing.
                            Group {
                                if index == current {
                                    Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                                } else {
                                    Text("\(index + 1)").foregroundStyle(.secondary)
                                }
                            }
                            .font(.footnote.monospacedDigit())
                            .frame(width: 30, alignment: .leading)
                            Text(chapter.title).lineLimit(2)
                                .font(.subheadline)
                                .fontWeight(index == current ? .semibold : .regular)
                                .foregroundStyle(index == current ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                            Spacer()
                            Text(TimeFormat.clock(chapter.duration)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .themedText()
                    }
                    .buttonStyle(.plain)
                    .contentShape(.hoverEffect, .rect(cornerRadius: 8))
                    .hoverEffect(.highlight)
                    .accessibilityLabel("\(chapter.title), \(TimeFormat.spoken(chapter.duration))\(index == current ? ", current chapter" : "")")
                    .accessibilityHint("Plays from this chapter")
                }
                if chapters.count > preview {
                    Divider()
                    Button {
                        showAll.toggle()
                    } label: {
                        Text(showAll ? "Show Fewer" : "Show All \(chapters.count) Chapters")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(.interaction, Rectangle())
                            .contentShape(.hoverEffect, .rect(cornerRadius: 8))
                            .hoverEffect(.highlight)
                    }
                }
            }
            .card()
        }
    }
}

/// A panel's heading: its title, and optionally a count or note at the
/// trailing edge.
private struct SectionHeader: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline).themedText().accessibilityAddTraits(.isHeader)
            Spacer()
            if let detail { Text(detail).font(.footnote.monospacedDigit()).foregroundStyle(.secondary) }
        }
        .padding(.bottom, Spacing.s)
    }
}

private struct BookmarkSection: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model
    @Environment(BookmarkStore.self) private var bookmarks

    var body: some View {
        let list = bookmarks.bookmarks(for: item.id)
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "Bookmarks", detail: "\(list.count)")
                ForEach(list) { bookmark in
                    Divider()
                    Button {
                        model.play(item, at: bookmark.time, cause: .bookmark)
                    } label: {
                        HStack(spacing: Spacing.m) {
                            Image(systemName: "bookmark.fill").foregroundStyle(.tint)
                                .font(.footnote)
                                .frame(width: 30, alignment: .leading)
                            Text(bookmark.title).font(.subheadline).lineLimit(2)
                            Spacer()
                            Text(TimeFormat.clock(bookmark.time)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .themedText()
                    }
                    .buttonStyle(.plain)
                    .contentShape(.hoverEffect, .rect(cornerRadius: 8))
                    .hoverEffect(.highlight)
                    .accessibilityHint("Plays from this bookmark")
                }
            }
            .card()
        }
    }
}

private struct SeriesSection: View {
    let item: LibraryItem
    /// In two columns: the covers' width, and the shelf kept inside the
    /// main column. Otherwise Home's shelf, out to the page's edges.
    let coverCap: CGFloat?
    let singleColumnMargin: CGFloat
    @Environment(LibraryCache.self) private var cache

    var body: some View {
        let others = cache.series
            .filter { $0.books.contains { $0.bookID == item.id } }
            .flatMap { $0.books.map(\.bookID) }
            .filter { $0 != item.id }
            .compactMap { cache.book(id: $0) }
        if !others.isEmpty {
            Shelf(title: "More in the Series", items: others, id: "series", coverWidth: coverCap)
                .padding(.horizontal, coverCap == nil ? -singleColumnMargin : 0)
        }
    }
}

/// The book's genres or tags as chips; a tap shows the books with that
/// one.
private struct LabelSection: View {
    let title: String
    let names: [String]
    let hint: String
    @Binding var showsAll: Bool
    let show: (String) -> Void

    /// Chips shown before "N more", collapsed as `PeopleLinks` does.
    static let collapsedCount = 6

    var body: some View {
        if !names.isEmpty {
            let collapses = names.count > Self.collapsedCount + 1 && !showsAll
            let shown = collapses ? Array(names.prefix(Self.collapsedCount)) : names
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: title)
                CenteredFlow(spacing: Spacing.s, centered: false) {
                    ForEach(shown, id: \.self) { name in
                        Button(name) { show(name) }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .lineLimit(1)
                            .contentShape(.hoverEffect, Capsule())
                            .frame(minHeight: 44)
                            .contentShape(.interaction, Rectangle())
                            .accessibilityHint(hint)
                    }
                    if collapses {
                        Button {
                            withAnimation { showsAll = true }
                        } label: {
                            Text("\(names.count - shown.count) more")
                                .font(.subheadline)
                                .detailLinkTarget()
                        }
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Show \(names.count - shown.count) more \(title.lowercased())")
                        .accessibilityIdentifier("detail.more\(title)")
                    }
                }
            }
            // Side by side, the two cards match heights.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .card()
        }
    }
}

/// The description, collapsed to a few lines with "More" only when that
/// cuts it short: the whole text and the collapsed lines are measured
/// out of sight at the card's width and compared.
struct AboutCard: View {
    let text: String
    let lineLimit: Int
    @Binding var expanded: Bool
    @State private var fullHeight: CGFloat = 0
    @State private var collapsedHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            SectionHeader(title: "About")
            Text(text)
                .font(.subheadline)
                .themedText()
                .lineLimit(expanded ? nil : lineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        measured(Text(text).lineLimit(lineLimit)) { collapsedHeight = $0 }
                        measured(Text(text)) { fullHeight = $0 }
                    }
                    .hidden()
                    .accessibilityHidden(true)
                }
            if DetailColumns.truncates(fullHeight: fullHeight, collapsedHeight: collapsedHeight) {
                Button {
                    withAnimation { expanded.toggle() }
                } label: {
                    Text(expanded ? "Less" : "More")
                        .font(.subheadline.weight(.semibold))
                        .padding(.vertical, Spacing.xs)
                        .contentShape(.hoverEffect, .rect(cornerRadius: 8))
                        .hoverEffect(.highlight)
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(.interaction, Rectangle())
                }
                .accessibilityLabel(expanded ? "Show less of the description" : "Show the full description")
                .accessibilityIdentifier("detail.aboutToggle")
            }
        }
        .card()
    }

    private func measured(_ text: some View, _ height: @escaping (CGFloat) -> Void) -> some View {
        text
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height($0) }
    }
}

private struct DetailsFooter: View {
    let item: LibraryItem
    let details: ItemDetails?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SectionHeader(title: "Details").padding(.bottom, -Spacing.s)
            if item.duration > 0 { row("Length", TimeFormat.short(item.duration)) }
            if let year = item.publishedYear { row("Published", year) }
            if let publisher = item.media.metadata.publisher { row("Publisher", publisher) }
            if let files = details?.tracks.count ?? item.media.numAudioFiles, files > 1 { row("Files", "\(files)") }
            if let size = item.size ?? item.media.size, size > 0 {
                row("Size", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
        }
        .font(.footnote)
        .themedText()
        .card()
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value)
        }
        .accessibilityElement(children: .combine)
    }
}

extension AppModel {
    /// "Play Again" on a finished book: it is no longer finished here.
    func markFinishedLocallyCleared(_ item: LibraryItem) {
        cache.applyProgressEdit(itemID: item.id) {
            $0.isFinished = false
            $0.progress = 0
            $0.currentTime = 0
            $0.lastUpdate = PlaybackProgressStore.nowMillis()
        }
    }
}

private extension View {
    func detailLinkTarget() -> some View {
        padding(.vertical, Spacing.xs)
            .contentShape(.hoverEffect, .rect(cornerRadius: 8))
            .hoverEffect(.highlight)
            .frame(minHeight: 44)
            .contentShape(.interaction, Rectangle())
    }
}
