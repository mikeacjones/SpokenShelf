import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// A series: what it is and how far through it the listener is, one button
/// for the obvious next thing, then its books in order with each one's
/// state shown rather than spelled out.
struct SeriesDetailView: View {
    let seriesID: String
    @Environment(LibraryCache.self) private var cache
    @Environment(AppModel.self) private var model
    @Environment(DownloadStore.self) private var downloads
    @Environment(UpNextQueue.self) private var queue
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dynamicTypeSize) private var typeSize

    /// How many books "Download Next Three" takes.
    static let downloadBatch = 3

    /// Three ways to download a series, or queue what is left.
    @ViewBuilder
    private func bulkMenu(_ reading: SeriesReading) -> some View {
        // On the device or on its way. A download that failed or was
        // paused is neither: it is offered again, and choosing it
        // carries on from what it already has.
        let hasDownload: (String) -> Bool = { downloads.record(for: $0)?.isHereOrComing == true }
        let nextFew = reading.toDownload(limit: Self.downloadBatch, hasDownload: hasDownload)
        let unplayed = reading.toDownload(hasDownload: hasDownload)
        let everything = reading.books.filter { !hasDownload($0.id) }
        let toQueue = reading.toQueue(queued: { queue.contains($0) }, loadedID: player.loadedItem?.id)
        Menu {
            Section {
                Button("Download Next Three", systemImage: "arrow.down.circle") { download(nextFew) }
                    .disabled(nextFew.isEmpty)
                Button("Download Unplayed", systemImage: "arrow.down.circle") { download(unplayed) }
                    .disabled(unplayed.isEmpty)
                // Always there to be chosen: with nothing left to fetch
                // it says so, where a greyed-out row would leave the
                // listener wondering why.
                Button("Download All", systemImage: "arrow.down.circle.fill") { download(everything) }
            }
            if model.watchStorage.hasWatchApp {
                Section {
                    Button("Download Unplayed to Apple Watch", systemImage: "applewatch") { model.sendToWatch(series: reading.books) }
                }
            } else if model.watchStorage.needsWatchApp {
                Section {
                    Button("Download Unplayed to Apple Watch…", systemImage: "applewatch") { model.isExplainingWatchInstall = true }
                }
            }
            Section {
                Button(toQueue.count == 1 ? "Add Remaining Book to Up Next" : "Add \(toQueue.count) Remaining to Up Next", systemImage: "text.badge.plus") {
                    toQueue.forEach { queue.append($0.id) }
                    model.showToast(toQueue.count == 1 ? "Added 1 book to Up Next" : "Added \(toQueue.count) books to Up Next")
                }
                .disabled(toQueue.isEmpty)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Series actions")
        .accessibilityIdentifier("series.more")
    }

    private func download(_ books: [LibraryItem]) {
        guard !books.isEmpty else { return model.showToast("Every book is already downloaded") }
        guard !cache.isOffline else { return model.showToast("Can't download while offline") }
        books.forEach { model.download($0) }
        model.showToast(books.count == 1 ? "Downloading 1 book" : "Downloading \(books.count) books")
    }

    var body: some View {
        if let series = cache.series.first(where: { $0.id == seriesID }) {
            let summary = cache.reading(of: series)
            let books = summary.books
            DetailScroll { columns, viewport in
                let header = SeriesHeader(
                    name: series.name,
                    books: books,
                    summary: summary,
                    centered: !columns.isTwoColumn,
                    coverFanSize: columns.coverFanTile,
                    coverFanMaxWidth: columns.isTwoColumn ? columns.leading.width : nil
                )
                if columns.isTwoColumn {
                    DetailSplit(columns: columns, viewport: viewport) {
                        VStack(alignment: .leading, spacing: Spacing.l) {
                            header
                            SeriesPrimaryAction(summary: summary)
                        }
                    } trailing: {
                        booksCard(books: books, summary: summary, columns: columns)
                    }
                } else {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        header
                        if !typeSize.isAccessibilitySize {
                            SeriesPrimaryAction(summary: summary)
                                .frame(maxWidth: columns.primaryActionsMaxWidth ?? .infinity)
                                .frame(maxWidth: .infinity)
                        }
                        booksCard(books: books, summary: summary, columns: columns)
                    }
                    .detailSingleColumn(columns)
                }
            }
            .themedScreen()
            .navigationTitle(series.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { bulkMenu(summary) }
            }
            .accessibilityIdentifier("series.detail")
            // At the accessibility sizes the header alone fills the
            // screen, and the button under it was left beneath the mini
            // player: it is kept in view above it instead.
            // Outside the page's identifier, which would replace its own.
            .safeAreaBar(edge: .bottom) {
                if typeSize.isAccessibilitySize {
                    SeriesPrimaryAction(summary: summary).padding([.horizontal, .bottom])
                }
            }
        } else {
            ContentUnavailableView("Series Not Found", systemImage: "square.stack")
        }
    }

    private func booksCard(books: [LibraryItem], summary: SeriesReading, columns: DetailColumns) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(books.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Divider().padding(.leading, SeriesBookRow.numeralWidth + Spacing.m) }
                BookLink(item: item) {
                    SeriesBookRow(
                        item: item,
                        sequence: summary.sequences[item.id] ?? "\(index + 1)",
                        isNext: summary.next?.id == item.id,
                        coverSize: columns.seriesRowCover,
                        progressMaxWidth: columns.seriesRowProgressMaxWidth
                    )
                }
                .contentShape(.hoverEffect, .rect(cornerRadius: 8))
                .hoverEffect(.highlight)
                .bookMenu(item)
            }
        }
        .card(padding: Spacing.m)
    }
}

/// The first covers fanned out, the name, who wrote it, how big it is, and
/// a bar for how much of it is finished.
private struct SeriesHeader: View {
    let name: String
    let books: [LibraryItem]
    let summary: SeriesReading
    let centered: Bool
    let coverFanSize: CGFloat
    var coverFanMaxWidth: CGFloat? = nil

    var body: some View {
        let stackAlignment: HorizontalAlignment = centered ? .center : .leading
        let textAlignment: TextAlignment = centered ? .center : .leading
        VStack(alignment: stackAlignment, spacing: Spacing.m) {
            CoverFan(items: Array(books.prefix(4)), size: coverFanSize, maxWidth: coverFanMaxWidth)
                .padding(.vertical, Spacing.s)
            Text(name)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(textAlignment)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: stackAlignment, spacing: Spacing.xs) {
                if let author = summary.author {
                    Text(author).font(.subheadline)
                        .multilineTextAlignment(textAlignment)
                }
                Text(summary.facts).font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(textAlignment)
            }
            VStack(alignment: stackAlignment, spacing: Spacing.xs + 2) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.25))
                        Capsule().fill(.tint).frame(width: max(geo.size.width * summary.fractionFinished, summary.finished > 0 ? 6 : 0))
                    }
                }
                .frame(height: 6)
                HStack(spacing: Spacing.xs) {
                    if summary.state == .finished {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(.tint)
                    }
                    Text(summary.progressLine)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Series progress")
            .accessibilityValue(summary.progressLine)
            .accessibilityIdentifier("series.progress")
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .themedText()
    }
}

/// Up to four covers overlapping left to right, the first on top.
private struct CoverFan: View {
    let items: [LibraryItem]
    let size: CGFloat
    var maxWidth: CGFloat? = nil
    private let baseStep: CGFloat = 58

    private var step: CGFloat {
        guard items.count > 1, let maxWidth, size + CGFloat(items.count - 1) * baseStep > maxWidth else {
            return baseStep
        }
        return max(24, ((maxWidth - size) / CGFloat(items.count - 1)).rounded(.down))
    }

    var body: some View {
        let resolvedStep = step
        ZStack(alignment: .leading) {
            ForEach(Array(items.enumerated().reversed()), id: \.element.id) { index, item in
                CoverImage(url: LibraryService.coverURL(for: item), title: item.title, cornerRadius: Radius.cover)
                    .frame(width: size, height: size)
                    .scaleEffect(1 - CGFloat(index) * 0.06, anchor: .center)
                    .offset(x: CGFloat(index) * resolvedStep)
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
            }
        }
        .frame(width: size + CGFloat(max(items.count - 1, 0)) * resolvedStep, height: size, alignment: .leading)
        // One image with the titles as its description: the covers show
        // text, and hidden text is text VoiceOver users never get.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Covers: " + items.map(\.title).joined(separator: ", "))
        .accessibilityAddTraits(.isImage)
    }
}

/// The one thing to do next: carry on, start, or go round again.
private struct SeriesPrimaryAction: View {
    let summary: SeriesReading
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    /// The book the button plays, and its place in the series.
    private var target: (item: LibraryItem, sequence: String)? {
        guard let item = summary.state == .finished ? summary.books.first : summary.next else { return nil }
        return (item, summary.sequences[item.id] ?? "1")
    }

    var body: some View {
        if let target {
            let playable = model.isPlayable(target.item)
            let isPlayingIt = player.loadedItem?.id == target.item.id && player.isPlaying
            VStack(spacing: Spacing.s) {
                Button {
                    act(on: target.item)
                } label: {
                    VStack(spacing: 2) {
                        Label(title(sequence: target.sequence, isPlaying: isPlayingIt),
                              systemImage: isPlayingIt ? "pause.fill" : (summary.state == .finished ? "arrow.counterclockwise" : "play.fill"))
                            .font(.headline)
                        Text(target.item.title).font(.footnote).lineLimit(1).opacity(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .onAccentLabel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!playable)
                .accessibilityIdentifier("series.primary")
                if !playable {
                    Text(model.notPlayableNote(for: target.item))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func title(sequence: String, isPlaying: Bool) -> String {
        if isPlaying { return "Pause" }
        switch summary.state {
        case .finished: return "Listen Again from Book \(sequence)"
        case .notStarted: return "Start Book \(sequence)"
        case .inProgress: return summary.nextIsStarted ? "Continue Book \(sequence)" : "Start Book \(sequence)"
        }
    }

    private func act(on item: LibraryItem) {
        if player.loadedItem?.id == item.id, player.isPlaying {
            model.togglePlayPause()
        } else if summary.state == .finished {
            // As "Play Again" on the book: from the start, no longer finished here.
            model.play(item, at: 0, cause: .reload)
            model.markFinishedLocallyCleared(item)
        } else {
            model.play(item)
        }
    }
}

/// One book of a series: its number as a numeral, the cover (ticked and
/// dimmed once finished), and one line for where it stands: time left with
/// a bar, an "Up next" tag, or its length.
private struct SeriesBookRow: View {
    let item: LibraryItem
    let sequence: String
    let isNext: Bool
    let coverSize: CGFloat
    let progressMaxWidth: CGFloat

    static let numeralWidth: CGFloat = 34

    @Environment(AppModel.self) private var model
    @Environment(\.listeningTime) private var time
    @Environment(LibraryCache.self) private var cache
    @Environment(DownloadStore.self) private var downloads

    var body: some View {
        let progress = cache.progress(for: item.id)
        let finished = progress?.isFinished == true
        let started = !finished && (progress?.effectiveProgress ?? 0) > 0
        let downloaded = downloads.isComplete(item.id)
        let watch = model.watchState(of: item.id)
        HStack(spacing: Spacing.m) {
            Text(sequence)
                .font(.title2.weight(.bold).monospacedDigit())
                .foregroundStyle(isNext ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(width: Self.numeralWidth, alignment: .center)
            CoverImage(url: LibraryService.coverURL(for: item), title: item.title, cornerRadius: Radius.cover,
                       dimmed: cache.isOffline && !downloaded)
                .frame(width: coverSize, height: coverSize)
                .opacity(finished ? 0.6 : 1)
                .overlay(alignment: .bottomTrailing) {
                    if finished {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .tint)
                            .font(.title3)
                            .padding(Spacing.xs)
                    }
                }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(item.title)
                    .font(.body.weight(isNext ? .semibold : .medium))
                    .foregroundStyle(finished ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .lineLimit(2)
                if started, let progress {
                    ProgressView(value: progress.effectiveProgress)
                        .frame(maxWidth: progressMaxWidth)
                        .accessibilityHidden(true)
                }
                HStack(spacing: Spacing.s) {
                    if isNext && !started {
                        Text("Up next")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, Spacing.s)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.tint.opacity(0.2)))
                            .foregroundStyle(.tint)
                    }
                    WatchBadge(state: watch, onCover: false)
                    DownloadBadge(itemID: item.id, onCover: false)
                    Text(detail(progress: progress, finished: finished, started: started))
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, Spacing.s)
        .contentShape(Rectangle())
        .themedText()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Book \(sequence), \(BookAccessibility.label(item, progress: progress, downloaded: downloaded, download: downloads.record(for: item.id), watch: watch, time: time))\(isNext ? ", up next" : "")")
        .accessibilityAddTraits(.isButton)
    }

    private func detail(progress: MediaProgress?, finished: Bool, started: Bool) -> String {
        if started, let progress { return TimeFormat.left(time.duration(max(item.duration - progress.currentTime, 0), itemID: item.id)) }
        return item.duration > 0 ? TimeFormat.short(time.duration(item.duration, itemID: item.id)) : (finished ? "Finished" : "")
    }
}
