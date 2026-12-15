import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// The Library's lists: the listener's playlists, then the library's
/// collections.
struct ListsOverview: View {
    @Environment(LibraryCache.self) private var cache
    @Environment(BookLists.self) private var lists

    var body: some View {
        let all = lists.lists(libraryID: cache.selectedLibraryID)
        let playlists = all.filter { $0.kind == .playlist }
        let collections = all.filter { $0.kind == .collection }
        if all.isEmpty {
            ContentUnavailableView("No Lists", systemImage: "rectangle.stack",
                                   description: Text("To make a playlist, touch and hold a book and choose Add to Playlist. Collections made on the server appear here too."))
                .emptyStateBottomOffset()
                .accessibilityIdentifier("library.collections")
        } else {
            List {
                if !playlists.isEmpty {
                    Section("Playlists") { ForEach(playlists) { ListRow(list: $0) } }
                }
                if !collections.isEmpty {
                    Section("Collections") { ForEach(collections) { ListRow(list: $0) } }
                }
            }
            .listStyle(.plain)
            .readableListWidth()
            .accessibilityIdentifier("library.collections")
        }
    }
}

private struct ListRow: View {
    let list: BookList
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let isRegular = sizeClass == .regular
        NavigationLink(value: Route.collection(list.id)) {
            HStack(spacing: isRegular ? 20 : Spacing.l) {
                CoverStack(items: list.bookIDs.prefix(3).compactMap { model.knownBook(id: $0) })
                VStack(alignment: .leading, spacing: isRegular ? 4 : nil) {
                    Text(list.name)
                        .font(isRegular ? .title3.weight(.medium) : .body.weight(.medium))
                        .lineLimit(3)
                    Text(list.bookIDs.count == 1 ? "1 book" : "\(list.bookIDs.count) books")
                        .font(isRegular ? .callout : .subheadline)
                        .foregroundStyle(.secondary)
                    ListStateLine(list: list)
                }
            }
            .padding(.vertical, isRegular ? 6 : 0)
            .themedText()
            .accessibilityElement(children: .combine)
        }
        .themedPlainRows()
        .accessibilityIdentifier("list.\(list.kind.rawValue)")
    }
}

/// A quiet line for a list the server does not have: waiting, or refused.
/// Never an alert: it is a state, shown where the list is.
private struct ListStateLine: View {
    let list: BookList
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let font: Font = sizeClass == .regular ? .subheadline : .footnote
        switch list.state.shown {
        case .saved, .sending, .catchingUp, .deleting: EmptyView()
        case .waiting: Label("Waiting to sync", systemImage: "arrow.triangle.2.circlepath").font(font).foregroundStyle(.secondary)
        case .refused: Label("Not saved to the server", systemImage: "exclamationmark.triangle").font(font).foregroundStyle(.secondary)
        }
    }
}

/// One playlist or collection: play it, and (when it may be edited) reorder
/// it, remove books, rename or delete it.
struct BookListView: View {
    let listID: String

    @Environment(AppModel.self) private var model
    @Environment(BookLists.self) private var lists
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var renaming = false
    @State private var name = ""
    @State private var confirmingDelete = false
    @State private var removingLast: String?
    @State private var explainingState = false

    static func playButtonMaxWidth(isRegular: Bool, isAccessibilitySize: Bool) -> CGFloat {
        isRegular && !isAccessibilitySize ? 320 : .infinity
    }

    var body: some View {
        if let list = lists.list(id: listID) {
            content(list)
        } else {
            ContentUnavailableView("List Not Found", systemImage: "rectangle.stack", description: Text("It may have been deleted."))
                .emptyStateBottomOffset()
        }
    }

    private func content(_ list: BookList) -> some View {
        let books = list.bookIDs.compactMap { model.knownBook(id: $0) }
        let editable = lists.canEdit(list)
        let noun = list.kind == .playlist ? "Playlist" : "Collection"
        return List {
            Section {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    if list.state.shown != .saved {
                        Button { explainingState = true } label: { ListStateLine(list: list) }
                            .buttonStyle(.plain)
                            .contentShape(.hoverEffect, .rect(cornerRadius: 8))
                            .hoverEffect(.highlight)
                            .accessibilityHint("Explains, and offers to try again or delete")
                            .accessibilityIdentifier("list.state")
                            .confirmationDialog(
                                list.state.shown == .refused ? "Not Saved to the Server" : "Waiting to Sync",
                                isPresented: $explainingState,
                                titleVisibility: .visible
                            ) {
                                if list.state.shown == .refused { Button("Try Again") { lists.retry(list) } }
                                Button("Delete \(noun)", role: .destructive) {
                                    lists.delete(list)
                                    dismiss()
                                }
                            } message: {
                                Text(list.state.shown == .refused
                                     ? "The server would not take this \(noun.lowercased()), so it exists only on this device."
                                     : "This \(noun.lowercased()) is on this device and will be saved to the server when it can be reached.")
                            }
                    }
                    Button {
                        model.play(list: list)
                    } label: {
                        Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity).onAccentLabel()
                    }
                    // The same filled button as a book's Play: readable
                    // on the accent in every theme.
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: Self.playButtonMaxWidth(isRegular: sizeClass == .regular, isAccessibilitySize: typeSize.isAccessibilitySize), alignment: .leading)
                    .disabled(books.isEmpty)
                    .accessibilityIdentifier("list.play")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowSeparator(.hidden)
                .themedPlainRows()
            }
            Section {
                ForEach(books) { item in
                    BookLink(item: item) { BookRow(item: item) }
                        .bookMenu(item)
                        // The screen's colour, as every other plain
                        // list's rows: without it they are the system's
                        // own, black in a dark theme that is not.
                        .themedPlainRows()
                        .confirmationDialog(
                            "Remove the last book?",
                            isPresented: Binding(
                                get: { removingLast == item.id },
                                set: { if !$0, removingLast == item.id { removingLast = nil } }
                            ),
                            titleVisibility: .visible
                        ) {
                            Button("Remove and Delete \(noun)", role: .destructive) {
                                // Every book was asked to go, so the list goes.
                                if removingLast == item.id, let current = lists.list(id: list.id) { lists.delete(current) }
                                dismiss()
                            }
                        } message: {
                            Text("A \(noun.lowercased()) with no books is deleted.")
                        }
                }
                .onMove(perform: editable ? { source, destination in
                    var shown = books.map(\.id)
                    shown.move(fromOffsets: source, toOffset: destination)
                    lists.reorder(list, shown: shown)
                } : nil)
                .onDelete(perform: editable ? { offsets in remove(offsets, from: list, books: books) } : nil)
            } footer: {
                if books.count < list.bookIDs.count {
                    Text("\(list.bookIDs.count - books.count) more in another library or no longer on the server.")
                }
            }
        }
        .listStyle(.plain)
        .readableListWidth()
        .themedScreen()
        .navigationTitle(list.name)
        .accessibilityIdentifier("list.page")
        .toolbar {
            if editable {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Add to Up Next", systemImage: "text.badge.plus") { model.addToUpNext(list: list) }
                    Button("Download All", systemImage: "arrow.down.circle") { model.download(list: list) }
                    if model.watchStorage.hasWatchApp {
                        // Kept in step from then on: the next unfinished
                        // book, and as many more as Settings says.
                        Toggle("Keep on Apple Watch", systemImage: "applewatch", isOn: Binding(
                            get: { model.isKeptOnWatch(list) }, set: { model.keepOnWatch(list, $0) }
                        ))
                    } else if model.watchStorage.needsWatchApp {
                        Button("Keep on Apple Watch…", systemImage: "applewatch") { model.isExplainingWatchInstall = true }
                    }
                    if editable {
                        Section {
                            Button("Rename", systemImage: "pencil") { name = list.name; renaming = true }
                            Button("Delete \(noun)", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More")
                .accessibilityIdentifier("list.more")
                .confirmationDialog("Delete “\(list.name)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete \(noun)", role: .destructive) {
                        lists.delete(list)
                        dismiss()
                    }
                } message: {
                    Text(list.kind == .playlist ? "The books stay in your library." : "It is deleted for everyone on the server. The books stay in the library.")
                }
            }
        }
        .alert("Rename \(noun)", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Save") { lists.rename(list, to: name) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func remove(_ offsets: IndexSet, from list: BookList, books: [LibraryItem]) {
        let ids = offsets.filter(books.indices.contains).map { books[$0].id }
        // Emptying a list deletes it: ask first, and take nothing out
        // until the answer (Cancel must leave the list as it was).
        if Set(list.bookIDs).subtracting(ids).isEmpty, let last = ids.first {
            removingLast = last
        } else {
            for id in ids { lists.remove(bookID: id, from: list) }
        }
    }
}

/// Puts a book in playlists (and collections, when they may be edited) or
/// takes it out, and makes a new playlist starting with it.
struct AddToListSheet: View {
    let item: LibraryItem

    @Environment(BookLists.self) private var lists
    @Environment(\.dismiss) private var dismiss
    /// The kind of list being named, while the name is asked for.
    @State private var naming: BookList.Kind?
    @State private var name = ""

    var body: some View {
        NavigationStack {
            let all = lists.lists(libraryID: item.libraryId).filter { lists.canEdit($0) }
            ThemedList {
                Section {
                    Button("New Playlist", systemImage: "plus") { name = ""; naming = .playlist }
                        .accessibilityIdentifier("addToList.new")
                    // Collections are shared with everyone on the server,
                    // and only those the server lets edit them may make one.
                    if lists.canEditCollections {
                        Button("New Collection", systemImage: "plus") { name = ""; naming = .collection }
                            .accessibilityIdentifier("addToList.newCollection")
                    }
                }
                ForEach(BookList.Kind.allCases, id: \.self) { kind in
                    let ofKind = all.filter { $0.kind == kind }
                    if !ofKind.isEmpty {
                        Section(kind == .playlist ? "Playlists" : "Collections") {
                            ForEach(ofKind) { list in row(list) }
                        }
                    }
                }
            }
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .keepsNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }.accessibilityIdentifier("addToList.close")
                }
            }
            .alert(naming == .collection ? "New Collection" : "New Playlist",
                   isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { kind in
                TextField("Name", text: $name)
                Button("Create") {
                    if lists.create(kind: kind, name: name, libraryID: item.libraryId, bookIDs: [item.id]) != nil { dismiss() }
                }
                Button("Cancel", role: .cancel) {}
            } message: { kind in
                Text(kind == .collection
                     ? "It starts with “\(item.title)”. Everyone on the server can see a collection."
                     : "It starts with “\(item.title)”.")
            }
        }
    }

    private func row(_ list: BookList) -> some View {
        let contains = list.bookIDs.contains(item.id)
        return Button {
            // Taking the last book out would delete the list; that is done
            // from the list's own page, where it is confirmed.
            if contains {
                if list.bookIDs.count > 1 { lists.remove(bookID: item.id, from: list) }
            } else {
                lists.add(bookIDs: [item.id], to: list)
            }
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(list.name).lineLimit(3)
                    Text(list.bookIDs.count == 1 ? "1 book" : "\(list.bookIDs.count) books").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                if contains { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityValue(contains ? "Contains this book" : "")
        .accessibilityHint(contains ? (list.bookIDs.count > 1 ? "Removes this book" : "This is its only book") : "Adds this book")
        .accessibilityIdentifier("addToList.row")
    }
}
