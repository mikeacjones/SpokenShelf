import ShelfCore
import SwiftUI
import AuthenticationServices
import ShelfPhoneCore

/// Sign-in, with the saved server address and user name prefilled. The
/// address can be tested before any credentials are sent. Advanced, closed
/// until asked for, sets the local address and custom headers that Settings
/// also offers. Offers single sign-on when the server advertises OpenID,
/// and the built-in demo library.
struct LoginView: View {
    let onTryDemo: () -> Void

    @Environment(AuthStore.self) private var auth
    @Environment(Accounts.self) private var accounts
    @Environment(\.accountActions) private var accountActions
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var url = ""
    @State private var username = ""
    @State private var password = ""
    @State private var localURL = ""
    @State private var showsAdvanced = false
    @State private var isSubmitting = false
    @State private var authOptions = ServerAuthOptions.default
    @State private var didPrefill = false
    @FocusState private var focus: Field?

    enum Field { case url, username, password }

    private struct StatusCheckKey: Equatable {
        let url: String
        let headers: [String: String]
    }

    static func advancedSummary(localURL: String, headerCount: Int) -> String? {
        let hasLocal = !localURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let headerText = headerCount > 0 ? "\(headerCount) \(headerCount == 1 ? "header" : "headers")" : nil
        switch (hasLocal, headerText) {
        case (true, let headers?): return "Local address, \(headers)"
        case (true, nil): return "Local address set"
        case (false, let headers?): return headers
        case (false, nil): return nil
        }
    }

    private var canSubmit: Bool {
        authOptions.canSubmitLocal(url: url, username: username, isSubmitting: isSubmitting)
    }

    var body: some View {
        NavigationStack {
            ThemedForm {
                if sizeClass == .regular {
                    Section {
                        Text("SpokenShelf")
                            .font(.largeTitle.bold())
                            .themedText()
                            .frame(maxWidth: .infinity, alignment: .center)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("login.header")
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: Spacing.s, leading: 0, bottom: 0, trailing: 0))
                    }
                }
                Section {
                    TextField("audiobooks.example.com", text: $url)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .url)
                        .submitLabel(authOptions.allowsLocal ? .next : .done)
                        .onSubmit { focus = authOptions.allowsLocal ? .username : nil }
                        .accessibilityLabel("Server address")
                        .accessibilityIdentifier("login.url")
                    ConnectionTest(address: url, headers: auth.serverStore.customHeaders, identifier: "login.url")
                } header: {
                    Text("Server")
                } footer: {
                    Text("Your Audiobookshelf server's address.")
                }
                Section {
                    // A plain row, not a DisclosureGroup: the whole row is
                    // the button, and VoiceOver hears one control.
                    Button {
                        withAnimation { showsAdvanced.toggle() }
                    } label: {
                        HStack {
                            Text("Advanced").foregroundStyle(.primary)
                            Spacer()
                            if !showsAdvanced,
                               let summary = Self.advancedSummary(localURL: localURL, headerCount: auth.serverStore.customHeaders.count) {
                                Text(summary).font(.footnote).foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(showsAdvanced ? 90 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Advanced")
                    .accessibilityValue(showsAdvanced ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("login.advanced")
                    if showsAdvanced {
                        TextField("http://192.168.1.10:13378", text: $localURL)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Local address")
                            .accessibilityIdentifier("login.localURL")
                        ConnectionTest(address: localURL, headers: auth.serverStore.customHeaders, identifier: "login.localURL")
                        CustomHeadersLink()
                            .accessibilityIdentifier("login.customHeaders")
                    }
                } footer: {
                    if showsAdvanced {
                        Text("Optional. A local address is tried first on your home network and used only while it answers as the same server. Custom headers are sent on every request for proxies that require them. Both can be changed later in Settings.")
                    }
                }
                if authOptions.allowsLocal {
                    Section("Account") {
                        TextField("User name", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { focus = .password }
                            .accessibilityIdentifier("login.username")
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                            .focused($focus, equals: .password)
                            .submitLabel(.go)
                            .onSubmit(submit)
                            .accessibilityIdentifier("login.password")
                    }
                }
                if let error = auth.lastError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                }
                Section {
                    if authOptions.allowsLocal {
                        Button(action: submit) {
                            HStack {
                                Spacer()
                                if isSubmitting { ProgressView() } else { Text("Sign In").bold() }
                                Spacer()
                            }
                        }
                        .disabled(!canSubmit)
                        .accessibilityIdentifier("login.submit")
                    }
                    if authOptions.allowsOpenID {
                        Button { Task { await signInWithSSO() } } label: {
                            HStack {
                                Spacer()
                                if isSubmitting && !authOptions.allowsLocal {
                                    ProgressView()
                                } else {
                                    Text(authOptions.openIDButtonLabel(fallback: "Sign In with SSO"))
                                        .bold(!authOptions.allowsLocal)
                                }
                                Spacer()
                            }
                        }
                        .disabled(!authOptions.canSubmitOpenID(url: url, isSubmitting: isSubmitting))
                        .accessibilityIdentifier("login.sso")
                    }
                }
                if !accounts.others.isEmpty {
                    // An account being added, or one signed out, with
                    // others to go back to.
                    Section("Other Accounts") {
                        ForEach(accounts.others) { account in
                            Button(account.label.isEmpty ? "Not signed in" : account.label) { accountActions.switchTo(account.id) }
                                .accessibilityIdentifier("login.otherAccount")
                        }
                        Button("Remove This Account", role: .destructive) { accountActions.remove(accounts.activeID) }
                            .accessibilityIdentifier("login.removeAccount")
                    }
                }
                Section {
                    Button("Try the Demo Library", action: onTryDemo)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("login.demo")
                } footer: {
                    Text("Public-domain audiobooks built into the app. No server needed.")
                        .frame(maxWidth: .infinity)
                }
            }
            .readableListWidth(maxWidth: ReadableListWidth.formMaxWidth)
            .navigationTitle("SpokenShelf")
            .navigationBarTitleDisplayMode(sizeClass == .regular ? .inline : .automatic)
            .toolbar {
                if sizeClass == .regular {
                    ToolbarItem(placement: .principal) { EmptyView() }
                }
            }
            .onAppear {
                guard !didPrefill else { return }
                didPrefill = true
                url = auth.serverStore.config.url
                username = auth.serverStore.config.username
                localURL = auth.serverStore.config.localURL
                focus = url.isEmpty ? .url : (username.isEmpty ? .username : .password)
            }
            .task(id: StatusCheckKey(url: url, headers: auth.serverStore.customHeaders)) { await checkAuthOptions() }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        isSubmitting = true
        // Saved first: once signed in, the app picks between the two
        // addresses straight away.
        auth.serverStore.setLocalURL(localURL)
        Task {
            await auth.signIn(url: url, username: username.trimmingCharacters(in: .whitespaces), password: password)
            isSubmitting = false
        }
    }

    private func checkAuthOptions() async {
        authOptions = .default
        guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        authOptions = await auth.serverAuthOptions(url: url)
    }

    private func signInWithSSO() async {
        isSubmitting = true
        defer { isSubmitting = false }
        auth.serverStore.setLocalURL(localURL)
        await auth.signInWithOpenID(url: url)
    }
}
