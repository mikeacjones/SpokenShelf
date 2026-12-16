import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// A cover in a grid or shelf: cover, title, author, progress and a
/// downloaded mark. Draws from the cache only; the cover is the one async
/// piece.
struct BookGridCell: View {
    static let titleLineLimit = 2

    let item: LibraryItem

    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(\.listeningTime) private var time
    @Environment(DownloadStore.self) private var downloads

    var body: some View {
        let downloaded = downloads.isComplete(item.id)
        let unavailable = item.isUnavailable && !downloaded
        let progress = cache.progress(for: item.id)
        let watch = model.watchState(of: item.id)
        VStack(alignment: .leading, spacing: Spacing.xs + 2) {
            CoverImage(url: coverURL, title: item.title, dimmed: (cache.isOffline && !downloaded) || unavailable)
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: Spacing.xs) {
                        if unavailable {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .orange)
                                .font(.callout)
                        }
                        WatchBadge(state: watch, onCover: true)
                        DownloadBadge(itemID: item.id, onCover: true)
                    }
                    .padding(Spacing.xs + 2)
                }
                .overlay(alignment: .bottom) {
                    if let progress, !progress.isFinished, progress.effectiveProgress > 0 {
                        ProgressLine(value: progress.effectiveProgress)
                            .padding(.horizontal, Spacing.s)
                            .padding(.bottom, Spacing.xs + 2)
                            // Clear of the badges, whatever they show.
                            .padding(.trailing, CGFloat((unavailable ? 1 : 0) + (downloads.record(for: item.id) != nil ? 1 : 0) + (watch != .notOnWatch ? 1 : 0)) * 22)
                    }
                }
                // Keep the square cover at the cell's full width so taller
                // multi-line titles or authors in a horizontal LazyHStack
                // cannot compress the artwork.
                .fixedSize(horizontal: false, vertical: true)
                // Cover-scoped lift so the title and author baseline beneath never warp.
                .contentShape(.hoverEffect, .rect(cornerRadius: Radius.cover))
                .hoverEffect(.lift)
            Text(item.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(Self.titleLineLimit)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if unavailable {
                Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else if !item.authorName.isEmpty {
                Text(item.authorName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .themedText()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(BookAccessibility.label(item, progress: progress, downloaded: downloaded, download: downloads.record(for: item.id),
                                                    watch: watch, time: time))
        .accessibilityAddTraits(.isButton)
    }

    private var coverURL: URL? { LibraryService.coverURL(for: item) }
}

/// A row in a list: cover, title, author, time left.
struct BookRow: View {
    let item: LibraryItem

    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(\.listeningTime) private var time
    @Environment(DownloadStore.self) private var downloads
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let downloaded = downloads.isComplete(item.id)
        let unavailable = item.isUnavailable && !downloaded
        let progress = cache.progress(for: item.id)
        let watch = model.watchState(of: item.id)
        HStack(spacing: Spacing.m) {
            CoverImage(url: LibraryService.coverURL(for: item), title: item.title, cornerRadius: 6,
                       dimmed: (cache.isOffline && !downloaded) || unavailable)
                .frame(width: CoverSize.row, height: CoverSize.row)
            VStack(alignment: .leading, spacing: 2) {
                // At the accessibility sizes a line holds two words or so:
                // the title and author get a line more each.
                Text(item.title)
                    .font(.body.weight(.medium))
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                Text(item.authorName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                HStack(spacing: Spacing.xs) {
                    if unavailable {
                        Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else {
                        WatchBadge(state: watch, onCover: false)
                        DownloadBadge(itemID: item.id, onCover: false)
                        Text(BookAccessibility.status(item, progress: progress, time: time))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .themedText()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(BookAccessibility.label(item, progress: progress, downloaded: downloaded, download: downloads.record(for: item.id),
                                                    watch: watch, time: time))
        .accessibilityAddTraits(.isButton)
    }
}

struct ProgressLine: View {
    let value: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.black.opacity(0.35))
                Capsule().fill(Color.white).frame(width: max(geo.size.width * value, 3))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

/// Mark as Played and Mark as Unplayed, for any menu about a book. A
/// book that has been started gets both: marking it played only to mark
/// it unplayed straight after was the way to set it back to the start.
struct PlayedMenuItems: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache

    var body: some View {
        let progress = cache.progress(for: item.id)
        let finished = progress?.isFinished == true
        let started = (progress?.effectiveProgress ?? 0) > 0
        if !finished {
            Button("Mark as Played", systemImage: "checkmark.circle") { model.markFinished(item, true) }
        }
        if finished || started {
            Button("Mark as Unplayed", systemImage: "arrow.counterclockwise") { model.markFinished(item, false) }
        }
    }
}

/// Download to Apple Watch, or Remove from Apple Watch, for any menu about a
/// book. Only with a paired watch that has the app. The watch fetches
/// the book itself, from the server, when its app next runs.
struct WatchMenuItem: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model

    var body: some View {
        let watch = model.watchStorage
        if watch.needsWatchApp, !model.isDemo {
            // Offered all the same, and it says what is missing.
            Button("Download to Apple Watch…", systemImage: "applewatch") { model.isExplainingWatchInstall = true }
        }
        if model.showsWatchBooks {
            switch watch.state(of: item.id) {
            case .notOnWatch:
                Button("Download to Apple Watch", systemImage: "applewatch") { model.downloadToWatch(item) }
            case .refused:
                Button("Retry Download to Apple Watch", systemImage: "applewatch") { watch.send(item) }
                Button("Cancel Download to Apple Watch", systemImage: "applewatch.slash") { watch.remove(item.id) }
            case .waiting:
                // Not there yet: there is nothing to remove, only an
                // asking to take back.
                Button("Cancel Download to Apple Watch", systemImage: "applewatch.slash") { watch.remove(item.id) }
            case .downloading, .onWatch:
                Button("Remove from Apple Watch", systemImage: "applewatch.slash", role: .destructive) { model.removeFromWatch(item.id) }
            }
        }
    }
}

extension AppModel {
    /// Asks the watch for a book, and says when it will come.
    func downloadToWatch(_ item: LibraryItem) {
        watchStorage.send(item)
        showToast(watchStorage.isWatchReachable ? "Downloading to your watch" : "It will download when SpokenShelf is next open on your watch")
    }

    func removeFromWatch(_ id: String) {
        watchStorage.remove(id)
        showToast(watchStorage.isWatchReachable ? "Removed from your watch" : "It will be removed when SpokenShelf is next open on your watch")
    }
}

extension View {
    /// Asks the watch every two seconds how far it has got, while
    /// `downloading` and this page is in front with the app active, and
    /// sets `now` at each asking so a figure gone stale stops showing.
    /// The watch reports progress only when asked, so it sends nothing
    /// unless a page showing its download is in front. Out of reach,
    /// asking sends nothing either.
    func asksWatchForProgress(while downloading: Bool, now: Binding<Date>) -> some View {
        modifier(WatchProgressAsking(downloading: downloading, now: now))
    }
}

private struct WatchProgressAsking: ViewModifier {
    let downloading: Bool
    @Binding var now: Date
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// False while another page is pushed over this one.
    @State private var isShown = false

    func body(content: Content) -> some View {
        let asks = downloading && isShown && scenePhase == .active
        content
            .onAppear { isShown = true }
            .onDisappear { isShown = false }
            .task(id: asks) {
                guard asks else { return }
                while !Task.isCancelled {
                    model.watchStorage.refresh()
                    now = .now
                    try? await Task.sleep(for: .seconds(2))
                }
            }
    }
}

/// Where a book stands with the Apple Watch, beside its download mark:
/// tinted once it is there, grey while it is on its way, orange when it
/// could not download there (turned down, or its download failed),
/// nothing otherwise. That last also has its own glyph: a theme's tint
/// can be orange too. No progress: the watch reports that only while a
/// book's page asks for it.
struct WatchBadge: View {
    let state: WatchStorageOnPhone.BookState
    /// On a cover the badge needs a ground to be seen against.
    let onCover: Bool
    @ScaledMetric(relativeTo: .callout) private var size: CGFloat = 18

    var body: some View {
        if let color {
            let symbol = if case .refused = state { "exclamationmark.applewatch" } else { "applewatch" }
            if onCover {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.6, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: size, height: size)
                    .background(Circle().fill(.white))
            } else {
                Image(systemName: symbol).foregroundStyle(color)
            }
        }
    }

    private var color: AnyShapeStyle? {
        switch state {
        case .notOnWatch: nil
        case .onWatch: AnyShapeStyle(.tint)
        // Grey on a cover's white ground in either appearance.
        case .waiting, .downloading: onCover ? AnyShapeStyle(Color.gray) : AnyShapeStyle(.secondary)
        case .refused: AnyShapeStyle(.orange)
        }
    }

    /// The same, in words.
    static func spoken(_ state: WatchStorageOnPhone.BookState) -> String? {
        switch state {
        case .notOnWatch: nil
        case .onWatch: "on Apple Watch"
        case .waiting, .downloading: "waiting for Apple Watch"
        case .refused: "couldn't download to Apple Watch"
        }
    }
}

enum BookAccessibility {
    @MainActor
    static func status(_ item: LibraryItem, progress: MediaProgress?, time: ListeningTime) -> String {
        if progress?.isFinished == true { return "Finished" }
        if let progress, progress.effectiveProgress > 0 {
            return TimeFormat.left(time.duration(max(item.duration - progress.currentTime, 0), itemID: item.id))
        }
        return item.duration > 0 ? TimeFormat.short(time.duration(item.duration, itemID: item.id)) : ""
    }

    @MainActor
    static func label(_ item: LibraryItem, progress: MediaProgress?, downloaded: Bool, download: DownloadRecord?,
                      watch: WatchStorageOnPhone.BookState, time: ListeningTime) -> String {
        var parts = [item.title]
        if !item.authorName.isEmpty { parts.append("by \(item.authorName)") }
        if progress?.isFinished == true {
            parts.append("finished")
        } else if let progress, progress.effectiveProgress > 0 {
            parts.append("\(Int(progress.effectiveProgress * 100)) percent, \(TimeFormat.spoken(time.duration(max(item.duration - progress.currentTime, 0), itemID: item.id))) left")
        }
        // "downloading, 40 percent" while it is on its way.
        if item.isUnavailable, !downloaded { parts.append("unavailable on server") }
        if let state = DownloadBadge.spoken(download) { parts.append(state) } else if downloaded { parts.append("downloaded") }
        if let state = WatchBadge.spoken(watch) { parts.append(state) }
        return parts.joined(separator: ", ")
    }
}

extension LibraryService {
    /// The cover URL base for the signed-in server. Set once by the app;
    /// covers need no token.
    @MainActor static var coverBase: URL?

    @MainActor static func coverURL(for item: LibraryItem) -> URL? {
        coverURL(for: item, base: coverBase)
    }
}

/// The long-press menu and VoiceOver actions for a book, everywhere.
struct BookMenu: ViewModifier {
    let item: LibraryItem
    /// The shelf-specific "remove from this shelf" action, if any.
    enum Removal { case continueListening, continueSeries }
    var removal: Removal?

    @Environment(AppModel.self) private var model
    @Environment(DownloadStore.self) private var downloads
    @Environment(UpNextQueue.self) private var queue

    func body(content: Content) -> some View {
        let record = downloads.record(for: item.id)
        content
            .contextMenu {
                Section {
                    Button("Play", systemImage: "play.fill") { model.play(item) }
                    if queue.contains(item.id) {
                        Button("Remove from Up Next", systemImage: "text.badge.minus") { queue.remove(item.id) }
                    } else {
                        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { queue.playNext(item.id) }
                        Button("Add to Up Next", systemImage: "text.badge.plus") { queue.append(item.id) }
                    }
                    Button("Add to Playlist…", systemImage: "text.badge.star") { model.addingToList = item }
                }
                Section {
                    if record?.isResumable ?? true {
                        Button("Download", systemImage: "arrow.down.circle") { model.download(item) }
                    } else {
                        Button("Remove Download", systemImage: "trash", role: .destructive) { model.removeDownload(item) }
                    }
                    WatchMenuItem(item: item)
                }
                Section {
                    PlayedMenuItems(item: item)
                    FixMatchMenuItem(item: item)
                    switch removal {
                    case .continueListening:
                        Button("Remove from Continue", systemImage: "eye.slash") { model.removeFromContinue(item) }
                    case .continueSeries:
                        Button("Remove from Continue Series", systemImage: "eye.slash") { model.removeFromContinueSeries(item) }
                    case nil:
                        EmptyView()
                    }
                }
            }
            .accessibilityAction(named: "Play") { model.play(item) }
            .accessibilityAction(named: record == nil ? "Download" : "Remove download") {
                record == nil ? model.download(item) : model.removeDownload(item)
            }
            .accessibilityAction(named: "Add to Up Next") { queue.append(item.id) }
            .accessibilityAction(named: "Add to Playlist") { model.addingToList = item }
            .accessibilityActions {
                switch removal {
                case .continueListening: Button("Remove from Continue") { model.removeFromContinue(item) }
                case .continueSeries: Button("Remove from Continue Series") { model.removeFromContinueSeries(item) }
                case nil: EmptyView()
                }
            }
    }
}

extension View {
    func bookMenu(_ item: LibraryItem, removal: BookMenu.Removal? = nil) -> some View {
        modifier(BookMenu(item: item, removal: removal))
    }
}

/// A book cover that opens detail, or explains it can't while offline.
struct BookLink<Label: View>: View {
    let item: LibraryItem
    @ViewBuilder let label: () -> Label

    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.show(.book(item.id))
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("book.\(item.id)")
    }
}

/// Switches a screen of books between covers and a list. The one control
/// for it, wherever books are shown as covers: Home, the Library's books,
/// an author's or narrator's books, the downloads.
struct BookLayoutToggle: View {
    /// True when the screen shows a list.
    @Binding var showsList: Bool

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.2)) { showsList.toggle() }
        } label: {
            // The icon is what a tap gives, as on the system's own screens.
            Image(systemName: showsList ? "square.grid.2x2" : "list.bullet")
        }
        .accessibilityLabel(showsList ? "Show as covers" : "Show as list")
        .accessibilityIdentifier("books.layout")
    }
}
