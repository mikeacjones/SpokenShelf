import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// "Edit Tags…" in a book page's menu: for an account that may change a
/// book's tags on the server.
struct EditTagsMenuItem: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.canEditTags, !model.isDemoWithoutEditing {
            Button("Edit Tags…", systemImage: "tag") { model.editingTags = item }
        }
    }
}

/// A book's tags: the ones on it, the library's others, and a field that
/// narrows both and adds a new one. Done puts the changes onto the book
/// as the server has it then.
struct EditTagsSheet: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(AuthStore.self) private var auth
    @Environment(\.dismiss) private var dismiss

    /// The book's tags as the sheet shows them, new ones last.
    @State private var chosen: [String]
    @State private var text = ""
    @State private var isSaving = false
    @State private var message: String?

    init(item: LibraryItem) {
        self.item = item
        _chosen = State(initialValue: item.shownTags)
    }

    var body: some View {
        let unavailable = cache.isOffline || auth.sessionEnded
        NavigationStack {
            ThemedForm {
                if unavailable {
                    Section {
                        ContentUnavailableView("Not Available Offline", systemImage: "wifi.slash",
                                               description: Text("Tags are changed on your server. Try again when it can be reached."))
                    }
                } else {
                    choices
                }
            }
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .keepsNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if !unavailable {
                    ToolbarItem(placement: .confirmationAction) {
                        if isSaving {
                            ProgressView()
                        } else {
                            Button("Done") { save() }
                                .disabled(TagEdit(from: item.shownTags, to: chosen).isEmpty && typed == nil)
                                .accessibilityIdentifier("tags.done")
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    /// The field's text as it would be added.
    private var typed: String? { cache.tags.spelling(for: text) }

    @ViewBuilder private var choices: some View {
        let onBook = chosen.filter { SearchIndex.matches(text, in: $0) }
        let others = cache.tags.names.filter { !chosen.contains($0) && SearchIndex.matches(text, in: $0) }
        Section {
            TextField("Add a tag", text: $text)
                .autocorrectionDisabled()
                .onSubmit { if let typed { choose(typed) } }
                .disabled(isSaving)
                .accessibilityIdentifier("tags.field")
            if let typed, !cache.tags.contains(typed) {
                Button("Add \u{201C}\(typed)\u{201D}") { choose(typed) }
                    .accessibilityIdentifier("tags.add")
            }
            if let message { Text(message).foregroundStyle(.orange) }
        }
        if !onBook.isEmpty {
            Section("On This Book") {
                ForEach(onBook, id: \.self) { tag in
                    Button {
                        chosen.removeAll { $0 == tag }
                    } label: {
                        HStack {
                            Text(tag).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                    .accessibilityAddTraits(.isSelected)
                    .accessibilityHint("Removes from this book")
                }
            }
            .disabled(isSaving)
        }
        if !others.isEmpty {
            Section("Other Tags") {
                ForEach(others, id: \.self) { tag in
                    Button { choose(tag) } label: { Text(tag).foregroundStyle(.primary) }
                        .accessibilityHint("Adds to this book")
                }
            }
            .disabled(isSaving)
        }
    }

    private func choose(_ tag: String) {
        if !chosen.contains(tag) { chosen.append(tag) }
        text = ""
    }

    private func save() {
        if let typed { choose(typed) }
        let edit = TagEdit(from: item.shownTags, to: chosen)
        guard !edit.isEmpty else { return dismiss() }
        isSaving = true
        message = nil
        Task {
            defer { isSaving = false }
            do {
                try await model.setTags(edit, for: item)
                dismiss()
            } catch {
                message = Self.message(for: error)
            }
        }
    }

    /// What a failed save says. Only a refusal is known to have changed
    /// nothing: without an answer the change may have been made, and
    /// Done can be tapped again, since it reads the book first and sends
    /// nothing if the change is there.
    static func message(for error: Error) -> String {
        switch error {
        case APIError.http(403, _): "Your account isn't allowed to change this on the server."
        case APIError.http(let status, _) where status < 500: "The server didn't take the change. Nothing was changed."
        default: "The server didn't confirm the change. It may have been saved; tap Done to try again."
        }
    }
}
