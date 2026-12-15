import ShelfCore
import SwiftUI
import WatchKit
import ShelfWatchCore

/// The watch shelf as the phone published it: the phone's current book,
/// Up Next, then the books in progress.
struct ShelfView: View {
    let model: WatchModel
    let showNowPlaying: () -> Void

    var body: some View {
        let shelf = model.link.shelf
        // Books on this watch that the phone's shelf does not list: sent
        // from the phone, or downloaded here and since off the shelf.
        let onShelf = Set(shelf.books.map(\.id))
        let onlyHere = (model.listening?.downloads.records.values.filter { !onShelf.contains($0.id) } ?? [])
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        Group {
            if shelf.books.isEmpty, onlyHere.isEmpty {
                // Scrolls, with Storage at its foot, rather than running
                // under the foot of the screen on a small watch.
                ScrollView {
                    ContentUnavailableView {
                        Label("No Books Yet", systemImage: "books.vertical")
                    } description: {
                        Text("On your iPhone, start a book, or tap Apple Watch on a book's page to download it here.")
                    }
                    .accessibilityIdentifier("watch.shelf.empty")
                    if model.listening != nil {
                        NavigationLink("Storage", value: ShelfDestination.storage)
                            .font(.caption2)
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)
                            .accessibilityIdentifier("watch.storage")
                    }
                }
            } else {
                List {
                    ForEach(WatchShelfBook.Place.allCases, id: \.self) { place in
                        let books = shelf.books.filter { $0.place == place }
                        if !books.isEmpty {
                            Section(Self.title(place)) {
                                ForEach(books) { book in
                                    NavigationLink(value: book.id) {
                                        ShelfRow(book: book, cover: model.link.coverURL(for: book.id), downloads: model.listening?.downloads)
                                    }
                                    .accessibilityIdentifier("watch.shelf.book.\(book.id)")
                                }
                            }
                        }
                    }
                    if !onlyHere.isEmpty {
                        Section("On This Watch") {
                            ForEach(onlyHere) { record in
                                NavigationLink(value: ShelfDestination.onWatch(record.id)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(record.title).font(.headline).lineLimit(2)
                                        HStack(spacing: 3) {
                                            DownloadBadge(itemID: record.id, onCover: false).accessibilityHidden(true)
                                            Text(record.author).lineLimit(1)
                                        }
                                        .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .accessibilityValue(DownloadBadge.spoken(record) ?? "")
                                .accessibilityIdentifier("watch.onWatch.book.\(record.id)")
                            }
                        }
                    }
                    // Rows of their own, at full height: as small links
                    // over the list's bottom edge they sat on top of the
                    // books and could not be tapped.
                    if model.listening != nil {
                        Section {
                            NavigationLink("Storage", value: ShelfDestination.storage)
                                .accessibilityIdentifier("watch.storage")
                        }
                    }
                }
                // For the download marks.
                .environment(model.listening?.downloads)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let status = model.accountStatus, let line = Self.accountLine(status) {
                Text(line)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                    // Rows scroll under it, edge to edge.
                    .frame(maxWidth: .infinity)
                    .background(.background)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("watch.account")
            }
        }
        .navigationDestination(for: ShelfDestination.self) { destination in
            if let listening = model.listening {
                switch destination {
                case .deviceLog: DeviceLogView(model: model, listening: listening)
                case .storage: WatchStorageView(listening: listening)
                case .onWatch(let id): OnWatchBookView(model: model, listening: listening, bookID: id, showNowPlaying: showNowPlaying)
                }
            }
        }
        .navigationTitle("Shelf")
        .navigationDestination(for: String.self) { id in
            BookView(model: model, bookID: id, showNowPlaying: showNowPlaying)
        }
    }

    /// One line about this watch's own sign-in. Nil when there is nothing
    /// the listener needs to know or do.
    static func accountLine(_ status: WatchAccountSession.Status) -> String? {
        switch status {
        case .waitingForPhone, .signedOut: nil
        case .needsPhone: "Bring your iPhone near to sign this watch in."
        case .signingIn: "Signing in…"
        case .signedIn(let username): "Signed in as \(username)"
        case .needsPhoneToRenew: "Bring your iPhone near to keep syncing. Books on this watch still play."
        case .failed(let message): "Couldn't sign in: \(message)"
        }
    }

    /// Why a book page offers no download while this watch is not signed
    /// in. Nil when there is nothing the listener can do about it.
    static func downloadLine(_ status: WatchAccountSession.Status) -> String? {
        switch status {
        case .needsPhone: "Bring your iPhone near to download to this watch."
        case .signingIn, .failed: accountLine(status)
        default: nil
        }
    }

    static func title(_ place: WatchShelfBook.Place) -> String {
        switch place {
        case .current: "On iPhone"
        case .upNext: "Up Next"
        case .inProgress: "In Progress"
        }
    }
}

private struct ShelfRow: View {
    let book: WatchShelfBook
    let cover: URL?
    /// Nil when this watch cannot hold books.
    let downloads: DownloadStore?

    var body: some View {
        HStack(spacing: 8) {
            // On the cover's corner, as on the iPhone, so the detail line
            // keeps its width.
            CoverThumbnail(url: cover, side: 36)
                .overlay(alignment: .bottomTrailing) {
                    if downloads != nil { DownloadBadge(itemID: book.id, onCover: true) }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(book.title).font(.body).lineLimit(2)
                Text(Self.detail(book)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(book.title), \(book.author)")
        .accessibilityValue([Self.spokenDetail(book), DownloadBadge.spoken(downloads?.record(for: book.id))].compactMap(\.self).joined(separator: ", "))
    }

    /// "Jane Austen · 5h 12m left", or just the author when untouched.
    static func detail(_ book: WatchShelfBook) -> String {
        if book.isFinished { return "\(book.author) · Finished" }
        guard book.position > 0, book.duration > book.position else { return book.author }
        return "\(book.author) · \(TimeFormat.left(book.timeLeft))"
    }

    static func spokenDetail(_ book: WatchShelfBook) -> String {
        if book.isFinished { return "Finished" }
        guard book.position > 0, book.duration > book.position else { return "Not started" }
        return "\(TimeFormat.spoken(book.timeLeft)) left"
    }
}

/// A small square cover from a file the phone sent, or a placeholder.
struct CoverThumbnail: View {
    let url: URL?
    let side: CGFloat

    var body: some View {
        Group {
            if let url, let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "book.closed").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side / 8))
        .accessibilityHidden(true)
    }
}

/// One shelf book: where the listener is, a way to start it on the phone,
/// and its chapters.
struct BookView: View {
    let model: WatchModel
    let bookID: String
    let showNowPlaying: () -> Void

    var body: some View {
        if let book = model.link.shelf.books.first(where: { $0.id == bookID }) {
            let isCurrent = model.link.player?.bookID == book.id
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .top, spacing: 8) {
                            CoverThumbnail(url: model.link.coverURL(for: book.id), side: 48)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(book.title).font(.headline)
                                Text(book.author).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        ProgressView(value: book.progress).tint(.accentColor).accessibilityHidden(true)
                        Text(ShelfRow.spokenDetail(book)).font(.caption2).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Color.clear)

                    Button {
                        if !isCurrent { model.send(.playBook(id: book.id)) }
                        showNowPlaying()
                    } label: {
                        Label(isCurrent ? "Now Playing" : "Play on iPhone", systemImage: isCurrent ? "waveform" : "play.fill")
                    }
                    .disabled(!isCurrent && !model.link.isPhoneReachable)
                    .accessibilityIdentifier("watch.book.play")

                    if !model.link.isPhoneReachable {
                        Text("iPhone not reachable").font(.caption2).foregroundStyle(.orange)
                    }
                }
                if let listening = model.listening {
                    if model.isSignedInOnWatch {
                        OnThisWatchSection(model: model, listening: listening, bookID: book.id, showNowPlaying: showNowPlaying)
                    } else if listening.state(of: book.id) == .notDownloaded, let status = model.accountStatus,
                              let line = ShelfView.downloadLine(status) {
                        // Where the download button would be. A book
                        // already here is left as it was.
                        Section("On This Watch") {
                            Text(line).font(.caption2).foregroundStyle(.secondary)
                                .accessibilityIdentifier("watch.book.downloadBlocked")
                        }
                    }
                }
                if !book.chapters.isEmpty {
                    Section("Chapters") {
                        ForEach(book.chapters) { chapter in
                            HStack {
                                Text(chapter.title).lineLimit(2)
                                Spacer()
                                Text(TimeFormat.short(chapter.duration)).font(.caption2).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(chapter.title), \(TimeFormat.spoken(chapter.duration))")
                            .accessibilityIdentifier("watch.book.chapter.\(chapter.id)")
                        }
                    }
                }
            }
            // The title is in the page itself; a long one in the bar
            // would scroll past the back button.
            .navigationTitle("")
        } else {
            // The book left the shelf while its page was open.
            ContentUnavailableView("No Longer on the Shelf", systemImage: "books.vertical")
        }
    }
}

/// Having the book on the watch itself: download it straight from the
/// server, play it here, or take it off again.
private struct OnThisWatchSection: View {
    let model: WatchModel
    let listening: WatchListening
    let bookID: String
    let showNowPlaying: () -> Void

    var body: some View {
        Section("On This Watch") {
            switch listening.state(of: bookID) {
            case .notDownloaded:
                Button {
                    Task { await model.downloadToWatch(bookID) }
                } label: {
                    Label("Download to Watch", systemImage: "arrow.down.circle")
                }
                .accessibilityIdentifier("watch.book.download")
            case .downloading(let progress):
                VStack(alignment: .leading, spacing: 4) {
                    Text("Downloading \(Int(progress * 100))%").font(.footnote)
                    ProgressView(value: progress).tint(.accentColor)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Downloading")
                .accessibilityValue("\(Int(progress * 100)) percent")
                .accessibilityIdentifier("watch.book.downloading")
                Button("Cancel Download", role: .destructive) { listening.removeDownload(bookID: bookID) }
            case .paused:
                Button {
                    Task { await model.downloadToWatch(bookID) }
                } label: {
                    Label("Resume Download", systemImage: "arrow.down.circle")
                }
            case .failed(let reason):
                Text(reason).font(.caption2).foregroundStyle(.orange)
                Button {
                    Task { await model.downloadToWatch(bookID) }
                } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                }
            case .downloaded:
                Button {
                    Task {
                        await model.playOnWatch(bookID)
                        if model.source == .watch { showNowPlaying() }
                    }
                } label: {
                    Label("Play on Watch", systemImage: "applewatch")
                }
                .accessibilityIdentifier("watch.book.playHere")
                Button("Remove from Watch", role: .destructive) { listening.removeDownload(bookID: bookID) }
                    .accessibilityIdentifier("watch.book.remove")
            }
            if let notice = model.notice {
                Text(notice).font(.caption2).foregroundStyle(.orange)
            }
        }
        .onChange(of: listening.downloads.records) { _, _ in listening.downloadsChanged() }
    }
}

enum ShelfDestination: Hashable {
    case deviceLog, storage
    /// A book that is on the watch and not on the phone's shelf.
    case onWatch(String)
}

/// A book the watch holds that the phone's shelf does not list: what it
/// is, and the same play, download and remove controls a shelf book has.
struct OnWatchBookView: View {
    let model: WatchModel
    let listening: WatchListening
    let bookID: String
    let showNowPlaying: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let record = listening.downloads.record(for: bookID) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.title).font(.headline)
                        Text(record.author).font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Color.clear)
                }
                OnThisWatchSection(model: model, listening: listening, bookID: bookID, showNowPlaying: showNowPlaying)
            }
            .navigationTitle(record.title)
        } else {
            // Removed while this page was open.
            Color.clear.onAppear { dismiss() }
        }
    }
}

/// What is on this watch and how much room it may take.
struct WatchStorageView: View {
    @Bindable var listening: WatchListening

    var body: some View {
        let report = listening.storageReport
        List {
            Section {
                LabeledContent("Used", value: report.summary)
                    .accessibilityIdentifier("watch.storage.used")
                Picker("Limit", selection: $listening.storagePolicy.limitBytes) {
                    ForEach(WatchStoragePolicy.limitChoices, id: \.self) { choice in
                        Text(WatchStorageReport.limitName(choice)).tag(choice)
                    }
                }
                .accessibilityIdentifier("watch.storage.limit")
                Toggle("Remove Finished Books", isOn: $listening.storagePolicy.removesFinished)
                    .accessibilityIdentifier("watch.storage.removeFinished")
            } footer: {
                Text("Books already here stay when the limit is lowered; new downloads wait until there is room.")
            }
            Section("On This Watch") {
                if report.books.isEmpty {
                    Text("No books are on this watch.").foregroundStyle(.secondary)
                }
                ForEach(report.books) { book in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title).lineLimit(2)
                        // Not done: in the shelf marks' words, which tell
                        // paused and failed from under way.
                        Text(book.isComplete ? WatchStorageReport.size(book.bytes)
                             : "\(WatchStorageReport.size(book.bytes)) · \(DownloadBadge.spoken(listening.downloads.record(for: book.id)) ?? "")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Remove", role: .destructive) { listening.removeDownload(bookID: book.id) }
                    }
                    .accessibilityIdentifier("watch.storage.book.\(book.id)")
                }
            }
            Section {
                NavigationLink("Device Log", value: ShelfDestination.deviceLog)
                    .accessibilityIdentifier("watch.deviceLog")
            }
        }
        .navigationTitle("Storage")
    }
}

/// What this watch did while downloading and playing, newest first, and a
/// button to check how it reaches the server right now. The same lines go
/// to the iPhone's diagnostics export when it is in reach.
struct DeviceLogView: View {
    let model: WatchModel
    let listening: WatchListening
    @State private var isChecking = false

    var body: some View {
        List {
            Section {
                Button {
                    isChecking = true
                    Task {
                        let device = WKInterfaceDevice.current()
                        device.isBatteryMonitoringEnabled = true
                        let battery = Int(device.batteryLevel * 100)
                        device.isBatteryMonitoringEnabled = false
                        let line = await ServerReachCheck.run(auth: listening.auth)
                        listening.log.record(line + (battery >= 0 ? "; battery \(battery)%" : "") + "; iPhone \(model.link.isPhoneReachable ? "in reach" : "out of reach")")
                        isChecking = false
                    }
                } label: {
                    Label(isChecking ? "Checking…" : "Check Server", systemImage: "network")
                }
                .disabled(isChecking)
                .accessibilityIdentifier("watch.deviceLog.check")
            }
            Section {
                if listening.log.entries.isEmpty {
                    Text("Nothing yet. Downloads, playback and audio route changes are noted here.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ForEach(listening.log.entries.reversed()) { entry in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.date, format: .dateTime.month().day().hour().minute().second())
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(entry.text).font(.caption2)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if !listening.log.entries.isEmpty {
                Button("Clear Log", role: .destructive) { listening.log.clear() }
            }
        }
        .navigationTitle("Device Log")
    }
}
