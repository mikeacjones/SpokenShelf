import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// A run of bookmarks under one heading: a book's name in a list across
/// books, or no heading for one book's bookmarks.
struct BookmarkGroup: Identifiable {
    let id: String
    var title: String?
    var entries: [BookmarkEntry]

    /// One group per book, in the order the books first appear.
    static func byBook(_ entries: [BookmarkEntry]) -> [BookmarkGroup] {
        var order: [String] = []
        var groups: [String: BookmarkGroup] = [:]
        for entry in entries {
            let key = entry.bookmark.libraryItemId
            if groups[key] == nil {
                order.append(key)
                groups[key] = BookmarkGroup(id: key, title: entry.bookTitle ?? "Unknown Book", entries: [])
            }
            groups[key]?.entries.append(entry)
        }
        return order.compactMap { groups[$0] }
    }
}

extension Bookmark {
    /// The note as a row shows it. A note the app wrote ends with the
    /// bookmark's own time ("Chapter 2 · 1:47"), which the row shows
    /// beneath anyway, so it is left off here and not said twice.
    var displayTitle: String {
        let clock = TimeFormat.clock(time)
        if title == clock { return "Bookmark" }
        // Only the separator the app itself writes: a note someone typed,
        // such as "Call Bob - 1:47", is theirs and is shown whole.
        let separator = " · "
        if title.hasSuffix(separator + clock) { return String(title.dropLast(separator.count + clock.count)) }
        return title
    }
}

/// The one list of bookmarks: in the player's sheet, in Library and
/// anywhere else they are listed. Tap to go there; swipe, the context menu
/// or Edit to change the note or delete. It brings its own Edit button,
/// and the Add button when the caller can add; callers supply what a tap
/// does, any other toolbar items and the empty state.
struct BookmarkList: View {
    let groups: [BookmarkGroup]
    /// Adds a bookmark, where that makes sense (the player's sheet). The
    /// list places the button, so it can step aside while editing.
    var onAdd: (() -> Void)?
    let onSelect: (BookmarkEntry) -> Void

    @Environment(AppModel.self) private var model
    @Environment(BookmarkStore.self) private var bookmarks
    @Environment(\.theme) private var theme
    /// A bookmark whose book must be downloaded before it can be heard.
    @State private var needsDownload: Bookmark?
    /// Owned here and handed to both the list and its Edit button, so a
    /// row can tell whether a tap means "go there" or "edit the note".
    @State private var editMode = EditMode.inactive
    @State private var editing: Bookmark?
    @State private var note = ""

    private var isEmpty: Bool { groups.allSatisfy(\.entries.isEmpty) }

    var body: some View {
        ThemedList {
            ForEach(groups) { group in
                if let title = group.title {
                    Section(title) { rows(group) }
                } else {
                    Section { rows(group) }
                }
            }
        }
        .toolbar {
            if !isEmpty {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            // The one primary action, at the trailing edge. While editing,
            // Done is the action that matters and this steps aside.
            if let onAdd, !editMode.isEditing {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Bookmark", systemImage: "plus", action: onAdd)
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("bookmarks.add")
                }
            }
        }
        .environment(\.editMode, $editMode)
        // Deleting the last row leaves nothing to edit, and no Done button
        // to leave edit mode with.
        .onChange(of: isEmpty) { _, empty in
            if empty { editMode = .inactive }
        }
        .alert("Edit Note", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("Note", text: $note)
            Button("Save") {
                if let editing { Task { await bookmarks.rename(editing, to: note) } }
                editing = nil
            }
            if model.canTranscribe, let bookmark = editing {
                // Here as well as on the row's swipe and menu, so it can
                // be found without either. A dialog cannot follow this
                // alert, so here the button itself offers the download.
                Button(mustDownload(for: bookmark) ? "Download to Transcribe" : "Transcribe Passage") {
                    editing = nil
                    model.transcribeWhenDownloaded(bookmark)
                }
            }
            Button("Cancel", role: .cancel) { editing = nil }
        }
    }

    private func rows(_ group: BookmarkGroup) -> some View {
        ForEach(group.entries) { entry in
            let status = self.status(of: entry.bookmark)
            Button {
                // In edit mode a tap edits the note, so editing needs no
                // swipe or long press.
                if editMode.isEditing { edit(entry.bookmark) } else { onSelect(entry) }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.bookmark.displayTitle).lineLimit(6)
                        Text(TimeFormat.clock(entry.bookmark.time))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let status {
                            Group {
                                if let progress = status.progress { ProgressView(status.line, value: progress) } else { Text(status.line) }
                            }
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if status?.spins == true { ProgressView() }
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(.primary)
            // The swipe actions and the top of the context menu match.
            .swipeActions {
                Button("Delete", role: .destructive) { delete(entry.bookmark) }
                Button("Edit Note") { edit(entry.bookmark) }.tint(theme?.accent.color ?? .accentColor)
            }
            .swipeActions(edge: .leading) {
                if model.canTranscribe {
                    Button("Transcribe", systemImage: "text.quote") { transcribe(entry.bookmark) }.tint(.indigo)
                }
            }
            .contextMenu {
                Button("Edit Note", systemImage: "pencil") { edit(entry.bookmark) }
                if model.canTranscribe {
                    Button("Transcribe", systemImage: "text.quote") { transcribe(entry.bookmark) }
                }
                ShareLink(item: shareText(entry)) { Label("Share", systemImage: "square.and.arrow.up") }
                Button("Delete", systemImage: "trash", role: .destructive) { delete(entry.bookmark) }
            }
            .confirmationDialog(
                "Download to Transcribe?",
                isPresented: Binding(
                    get: { needsDownload?.id == entry.bookmark.id },
                    set: { if !$0, needsDownload?.id == entry.bookmark.id { needsDownload = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Download Book") {
                    model.transcribeWhenDownloaded(entry.bookmark)
                    needsDownload = nil
                }
            } message: {
                Text("Transcribing listens to the book's audio on this device, so the book has to be downloaded first.")
            }
            .accessibilityLabel("\(entry.bookmark.displayTitle), \(TimeFormat.spoken(entry.bookmark.time)) in")
            .accessibilityValue(status.map { $0.line + ($0.progress.map { ", \(Int($0 * 100)) percent" } ?? "") } ?? "")
            .accessibilityHint(editMode.isEditing ? "Edits the note" : "Plays from this bookmark")
            .accessibilityAction(named: "Edit note") { edit(entry.bookmark) }
            .accessibilityActions {
                if model.canTranscribe { Button("Transcribe") { transcribe(entry.bookmark) } }
            }
            .accessibilityAction(named: "Delete") { delete(entry.bookmark) }
            .accessibilityIdentifier("bookmark.row")
        }
        .onDelete { offsets in
            for index in offsets where group.entries.indices.contains(index) { delete(group.entries[index].bookmark) }
        }
    }

    private func edit(_ bookmark: Bookmark) {
        note = bookmark.title
        editing = bookmark
    }

    /// Whether a bookmark's book has to be asked for before its passage
    /// can be heard: it is neither on this device nor on its way.
    private func mustDownload(for bookmark: Bookmark) -> Bool {
        !model.canTranscribeNow(bookmark) && !model.downloads.active.contains { $0.id == bookmark.libraryItemId }
    }

    /// Hears the passage into the note, offering the download first when
    /// the book has to be asked for.
    private func transcribe(_ bookmark: Bookmark) {
        if mustDownload(for: bookmark) { needsDownload = bookmark } else { model.transcribeWhenDownloaded(bookmark) }
    }

    /// The line under a row's time, with a bar where there is a figure
    /// and a spinner where a wait has none.
    private func status(of bookmark: Bookmark) -> (line: String, progress: Double?, spins: Bool)? {
        switch model.transcriptions[bookmark.id]?.state {
        case .awaitingDownload:
            // A download still queued has no figure yet.
            let record = model.downloads.record(for: bookmark.libraryItemId)
            let progress = record?.status == .downloading ? record?.progress : nil
            return ("Downloading the book", progress, progress == nil)
        case .running(let fraction?): return ("Downloading the speech model", fraction, false)
        case .running(nil): return ("Transcribing", nil, true)
        case .failed(let why): return (why, nil, false)
        case nil: return nil
        }
    }

    private func delete(_ bookmark: Bookmark) {
        Task { await bookmarks.delete(bookmark) }
    }

    private func shareText(_ entry: BookmarkEntry) -> String {
        let place = [entry.bookTitle, TimeFormat.clock(entry.bookmark.time)].compactMap { $0 }.joined(separator: ", ")
        return "\(entry.bookmark.displayTitle)\n\(place)"
    }
}
