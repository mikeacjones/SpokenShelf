import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// "Fix Match…" in a book's menus: for an account that may change books
/// on the server.
struct FixMatchMenuItem: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.canEditBooks, !model.isDemoWithoutEditing {
            Button("Fix Match…", systemImage: "wand.and.stars") { model.fixingMatch = item }
        }
    }
}

/// Finds the right details for a book and applies the parts the listener
/// wants: search a provider, pick a result, choose what to take.
struct FixMatchSheet: View {
    let item: LibraryItem
    @Environment(AppModel.self) private var model
    @Environment(LibraryCache.self) private var cache
    @Environment(AuthStore.self) private var auth
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var author = ""
    @State private var provider = ""
    @State private var providers: [MatchProvider] = []
    @State private var results: [BookMatch]?
    @State private var isSearching = false
    @State private var message: String?
    @State private var search: Task<Void, Never>?
    @FocusState private var isTyping: Bool

    private static let providerKey = "match.provider"

    var body: some View {
        NavigationStack {
            ThemedForm {
                if cache.isOffline || auth.sessionEnded {
                    Section {
                        ContentUnavailableView("Not Available Offline", systemImage: "wifi.slash",
                                               description: Text("Fixing a match is done by your server. Try again when it can be reached."))
                    }
                } else {
                    Section {
                        TextField("Title", text: $title)
                            .focused($isTyping)
                            .accessibilityIdentifier("match.title")
                        TextField("Author", text: $author)
                            .focused($isTyping)
                            .textContentType(.name)
                            .accessibilityIdentifier("match.author")
                        if !providers.isEmpty {
                            Picker("Source", selection: $provider) {
                                ForEach(providers) { Text($0.text).tag($0.value) }
                            }
                            .accessibilityIdentifier("match.provider")
                        }
                        Button {
                            runSearch()
                        } label: {
                            HStack {
                                Text(isSearching ? "Searching…" : "Search")
                                if isSearching { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(isSearching || title.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("match.search")
                    } footer: {
                        if let message { Text(message).foregroundStyle(.orange) }
                    }
                    if let results {
                        Section(results.isEmpty ? "" : "Results") {
                            if results.isEmpty {
                                Text("Nothing found. Try another source, or fewer words.").foregroundStyle(.secondary)
                            }
                            ForEach(results) { match in
                                NavigationLink {
                                    MatchReview(item: item, match: match) { dismiss() }
                                } label: {
                                    MatchRow(match: match)
                                }
                                .accessibilityIdentifier("match.result")
                            }
                        }
                    }
                }
            }
            .submitLabel(.search)
            .onSubmit { runSearch() }
            .navigationTitle("Fix Match")
            .navigationBarTitleDisplayMode(.inline)
            .keepsNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .task { await prepare() }
        .onDisappear { search?.cancel() }
        .accessibilityIdentifier("match.sheet")
    }

    private func prepare() async {
        title = item.title
        author = item.authorName
        guard !cache.isOffline, !auth.sessionEnded else { return }
        do {
            providers = try await model.service.matchProviders()
        } catch {
            message = "Your server couldn't be reached just now."
        }
        let remembered = model.settingsDefaults.string(forKey: Self.providerKey)
        provider = providers.first { $0.value == remembered }?.value
            ?? providers.first { $0.value == "audible" }?.value
            ?? providers.first?.value ?? "audible"
    }

    private func runSearch() {
        guard !isSearching else { return }
        isSearching = true
        message = nil
        // The last search's answer is not this one's, and the keyboard
        // would sit over the results.
        results = nil
        isTyping = false
        model.settingsDefaults.set(provider, forKey: Self.providerKey)
        let service = model.service
        let (title, author, provider, id) = (title, author, provider, item.id)
        search = Task {
            defer { isSearching = false }
            do {
                let found = try await service.searchMatches(title: title, author: author, provider: provider, itemID: id)
                guard !Task.isCancelled else { return }
                results = BookMatch.rankedByConfidence(found)
            } catch {
                guard !Task.isCancelled else { return }
                results = nil
                message = "The search didn't work, or took too long. Try again, or try another source."
            }
        }
    }
}

/// One search result: enough to tell editions apart.
private struct MatchRow: View {
    let match: BookMatch
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At the accessibility sizes there is no room for the picture
        // beside the words, and the words are not cut short.
        let large = typeSize.isAccessibilitySize
        HStack(alignment: .top, spacing: Spacing.m) {
            if !large {
                MatchCover(address: match.cover)
                    .frame(width: 56, height: 56)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(match.title ?? "Untitled").lineLimit(large ? nil : 2)
                if let author = match.author { Text(author).font(.footnote).foregroundStyle(.secondary).lineLimit(large ? nil : 1) }
                if let narrator = match.narrator { Text("Read by \(narrator)").font(.footnote).foregroundStyle(.secondary).lineLimit(large ? nil : 1) }
                let facts = [match.publishedYear, match.durationMinutes.map(Self.length), match.series.first.map(MatchChanges.shown)].compactMap { $0 }
                if let details = Self.detailsLine(confidencePercent: match.confidencePercent, facts: facts) {
                    details
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(large ? nil : 1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private static func detailsLine(confidencePercent: Int?, facts: [String]) -> Text? {
        let rest = facts.joined(separator: " · ")
        switch (confidencePercent, rest.isEmpty) {
        case (let percent?, false):
            let badge = Text("\(percent)% match").fontWeight(.semibold).foregroundStyle(.primary)
            return Text("\(badge) · \(rest)")
        case (let percent?, true):
            return Text("\(percent)% match").fontWeight(.semibold).foregroundStyle(.primary)
        case (nil, false):
            return Text(rest)
        case (nil, true):
            return nil
        }
    }

    /// "7h 58m" from minutes.
    static func length(_ minutes: Double) -> String {
        let whole = Int(minutes.rounded())
        return whole >= 60 ? "\(whole / 60)h \(whole % 60)m" : "\(whole)m"
    }
}

/// A result's cover, loaded from the provider's own address.
private struct MatchCover: View {
    let address: String?

    var body: some View {
        AsyncImage(url: address.flatMap(URL.init)) { phase in
            if let image = phase.image {
                image.resizable().aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.2))
                    .overlay { Image(systemName: "book.closed").foregroundStyle(.secondary) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}

/// What a result would change, each line to take or leave, and Apply.
private struct MatchReview: View {
    let item: LibraryItem
    let match: BookMatch
    let onApplied: () -> Void
    @Environment(AppModel.self) private var model
    @State private var changes: MatchChanges?
    @State private var isApplying = false
    @State private var message: String?
    @State private var couldNotRead = false

    var body: some View {
        ThemedForm {
            if changes == nil {
                Section {
                    if couldNotRead {
                        Text("The book couldn't be read from your server just now, so there is nothing to compare with. Go back and try again.")
                            .foregroundStyle(.secondary)
                    } else {
                        HStack { Text("Comparing…").foregroundStyle(.secondary); Spacer(); ProgressView() }
                    }
                }
            }
            if let changes {
                if changes.fields.isEmpty {
                    Section { Text("This result matches the book as it is. There is nothing to change.").foregroundStyle(.secondary) }
                }
                let series = changes.fields.filter { if case .series = $0.kind { true } else { false } }
                let others = changes.fields.filter { if case .series = $0.kind { false } else { true } }
                if !others.isEmpty {
                    Section {
                        ForEach(others) { field in
                            Toggle(isOn: binding(field)) { FieldLabel(field: field) }
                                .accessibilityIdentifier("match.field.\(field.label)")
                        }
                    }
                }
                if !series.isEmpty {
                    Section {
                        ForEach(series) { field in
                            Toggle(isOn: binding(field)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(field.new)
                                    Text(Self.seriesNote(field)).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("match.series")
                        }
                    } header: {
                        Text("Series")
                    } footer: {
                        Text("On, the book is in that series afterwards. A book can be in several: turn off the ones you don't want it filed under.")
                    }
                }
                if let message {
                    Section { Text(message).foregroundStyle(.orange) }
                }
            }
        }
        .navigationTitle("Choose What to Apply")
        .navigationBarTitleDisplayMode(.inline)
        .keepsNavigationBar()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isApplying {
                    ProgressView()
                } else {
                    Button("Apply") { apply() }
                        .disabled(changes?.changesAnything != true)
                        .accessibilityIdentifier("match.apply")
                }
            }
        }
        .interactiveDismissDisabled(isApplying)
        .task {
            guard changes == nil else { return }
            // Compared with the book as the server has it now, in full:
            // the library's own copy may be hours old, and it carries a
            // book's series as one line of text, which cannot be told
            // apart again when a series has a comma in its name. Sending
            // such a guess back would rename the book's series.
            guard let current = try? await model.service.item(id: item.id) else {
                couldNotRead = true
                return
            }
            changes = MatchChanges(current: current, match: match, mayChangeCover: model.canUploadCovers)
        }
    }

    /// What the line means as it is set: where the book stands, and
    /// what leaving the switch as it is will do.
    private static func seriesNote(_ field: MatchChanges.Field) -> String {
        if field.old.isEmpty { return field.isOn ? "Not in it now · will be added" : "Not in it now" }
        if !field.isOn { return "In it now · will be taken out" }
        return field.old.caseInsensitiveCompare(field.new) == .orderedSame ? "In it now" : "Now \(field.old)"
    }

    private func binding(_ field: MatchChanges.Field) -> Binding<Bool> {
        Binding(get: { changes?.fields.first { $0.id == field.id }?.isOn ?? false }, set: { on in
            guard let index = changes?.fields.firstIndex(where: { $0.id == field.id }) else { return }
            changes?.fields[index].isOn = on
        })
    }

    private func apply() {
        guard let update = changes?.update, !update.isEmpty, !isApplying else { return }
        isApplying = true
        message = nil
        Task {
            defer { isApplying = false }
            do {
                try await model.applyMatch(update, to: item)
                model.showToast("Match applied")
                onApplied()
            } catch APIError.http(let status, _) where status == 403 {
                message = "Your account isn't allowed to change this on the server."
            } catch {
                message = "The server didn't take the change. Nothing was applied."
            }
        }
    }
}

/// A field's name, what it is now, and what it would become.
private struct FieldLabel: View {
    let field: MatchChanges.Field
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let large = typeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 2) {
            Text(field.label).font(.footnote).foregroundStyle(.secondary)
            if field.kind == .cover {
                MatchCover(address: field.new).frame(width: 96, height: 96)
            } else {
                Text(shown(field.new)).lineLimit(field.kind == .description ? (large ? 8 : 4) : (large ? nil : 2))
                if !field.old.isEmpty {
                    Text("Now: \(shown(field.old))").font(.footnote).foregroundStyle(.secondary).lineLimit(large ? 4 : 2)
                }
            }
        }
    }

    private func shown(_ value: String) -> String {
        field.kind == .description ? value.htmlStripped : value
    }
}
