import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// Navigation row linking to `CustomHeadersView`, showing the configured
/// header count when non-empty. Shared by `LoginView` and `SettingsView`.
struct CustomHeadersLink: View {
    @Environment(AuthStore.self) private var auth

    var body: some View {
        NavigationLink {
            CustomHeadersView()
        } label: {
            if auth.serverStore.customHeaders.isEmpty {
                Text("Custom Headers")
            } else {
                LabeledContent("Custom Headers", value: "\(auth.serverStore.customHeaders.count)")
            }
        }
    }
}

/// Name and value pairs, kept in the Keychain, sent on every request.
/// Used both before sign-in (under Advanced on the login screen) and in Settings.
struct CustomHeadersView: View {
    @Environment(AuthStore.self) private var auth
    @State private var rows: [HeaderRow] = []
    @State private var didLoad = false

    struct HeaderRow: Identifiable, Equatable {
        let id: UUID
        var name: String
        var value: String

        init(id: UUID = UUID(), name: String = "", value: String = "") {
            self.id = id
            self.name = name
            self.value = value
        }
    }

    static func rows(from headers: [String: String]) -> [HeaderRow] {
        headers.sorted { $0.key < $1.key }.map { HeaderRow(name: $0.key, value: $0.value) }
    }

    static func headers(from rows: [HeaderRow]) -> [String: String] {
        var result: [String: String] = [:]
        for row in rows {
            let name = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            result[name] = row.value.trimmingCharacters(in: .newlines)
        }
        return result
    }

    var body: some View {
        ThemedForm {
            Section {
                ForEach($rows) { $row in
                    VStack(alignment: .leading) {
                        TextField("Name", text: $row.name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("customHeaders.name")
                        SecureField("Value", text: $row.value)
                            .accessibilityIdentifier("customHeaders.value")
                        let trimmed = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty, !ServerConfigStore.isValidHeaderName(trimmed) {
                            Text("Not a valid or allowed header name.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .onDelete { rows.remove(atOffsets: $0) }
                Button("Add Header") { rows.append(HeaderRow()) }
                    .accessibilityIdentifier("customHeaders.add")
            } footer: {
                Text("Added to every request to your server, for proxies that need them. Values are stored in the Keychain.")
            }
        }
        .readableListWidth(maxWidth: ReadableListWidth.formMaxWidth)
        .keepsNavigationBar()
        .navigationTitle("Custom Headers")
        .toolbar {
            if !rows.isEmpty { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
        }
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            rows = Self.rows(from: auth.serverStore.customHeaders)
        }
        .onChange(of: rows) { _, updated in
            guard didLoad else { return }
            auth.serverStore.setCustomHeaders(Self.headers(from: updated))
        }
        .onDisappear {
            guard didLoad else { return }
            auth.serverStore.setCustomHeaders(Self.headers(from: rows))
        }
    }
}
