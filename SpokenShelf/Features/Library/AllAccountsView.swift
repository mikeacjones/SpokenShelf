import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// Every saved account's library in one place: what is in progress
/// anywhere, then each account's books, with one search across them all.
/// Tapping a book opens it in its own account, switching to it if it is
/// not the one on screen.
struct AllAccountsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Accounts.self) private var accounts
    @Environment(\.accountActions) private var actions
    @State private var library = UnifiedLibrary()
    @State private var query = ""

    var body: some View {
        let trimmedQuery = query.trimmingCharacters(in: .whitespaces)
        let found = trimmedQuery.isEmpty ? [] : library.search(query)
        let showsNoResults = !trimmedQuery.isEmpty && found.isEmpty
        List {
            if trimmedQuery.isEmpty {
                let inProgress = library.inProgress
                if !inProgress.isEmpty {
                    Section("In Progress") { ForEach(inProgress) { row($0, showsAccount: true) } }
                }
                ForEach(library.sources) { source in
                    Section {
                        if source.entries.isEmpty {
                            // Explained, not hidden.
                            Text(source.isSignedIn ? "Nothing synced yet. Switch to this account once to load its library." : "Signed out.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(source.entries) { row($0, showsAccount: false) }
                        }
                    } header: {
                        Text(source.label.isEmpty ? "Not signed in" : source.label)
                    }
                }
            } else if !showsNoResults {
                ForEach(found) { row($0, showsAccount: true) }
            }
        }
        .listStyle(.plain)
        .readableListWidth()
        .overlay {
            if showsNoResults {
                ContentUnavailableView.search(text: query)
                    .emptyStateBottomOffset()
            }
        }
        .themedScreen()
        .navigationTitle("All Accounts")
        .accessibilityIdentifier("allAccounts")
        .searchable(text: $query, prompt: "Books in every account")
        .refreshable { await library.refresh(accounts.saved, activeID: accounts.activeID) }
        .task {
            library.load(accounts.saved)
            await library.refresh(accounts.saved, activeID: accounts.activeID)
        }
    }

    private func row(_ entry: UnifiedLibrary.Entry, showsAccount: Bool) -> some View {
        Button {
            open(entry)
        } label: {
            HStack(spacing: Spacing.m) {
                CoverImage(url: entry.coverURL, title: entry.book.title, cornerRadius: Radius.cover)
                    .frame(width: CoverSize.row, height: CoverSize.row)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.book.title).font(.body.weight(.medium)).lineLimit(2)
                    Text(entry.book.authorName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    // The account as plain text, and only where books of
                    // several accounts are mixed.
                    if showsAccount {
                        Text(entry.accountLabel).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if entry.progress?.isFinished == true {
                    Image(systemName: "checkmark.circle").foregroundStyle(.secondary).accessibilityLabel("Finished")
                } else if let progress = entry.progress, progress.effectiveProgress > 0 {
                    Text("\(Int(progress.effectiveProgress * 100))%").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, .rect(cornerRadius: 8))
        .hoverEffect(.highlight)
        .themedText()
        .themedPlainRows()
        .accessibilityHint(entry.accountID == accounts.activeID ? "Opens this book" : "Switches to \(entry.accountLabel) and opens this book")
        .accessibilityIdentifier("allAccounts.book")
    }

    private func open(_ entry: UnifiedLibrary.Entry) {
        if entry.accountID == accounts.activeID {
            model.show(.book(entry.book.id))
        } else {
            // The book lives in another account: go there, and open it
            // once that account is on screen.
            accounts.openAfterSwitch = entry.book.id
            actions.switchTo(entry.accountID)
        }
    }
}
