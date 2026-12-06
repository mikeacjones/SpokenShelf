import ShelfCore
import SwiftUI
import AuthenticationServices

/// Sign-in, with the saved server address and user name prefilled. The
/// address can be tested before any credentials are sent. Advanced, closed
/// until asked for, sets the local address that Settings also offers.
/// Offers single sign-on when the server advertises OpenID, and the
/// built-in demo library.
struct LoginView: View {
    let onTryDemo: () -> Void

    @Environment(AuthStore.self) private var auth
    @Environment(Accounts.self) private var accounts
    @Environment(\.accountActions) private var accountActions
    @State private var url = ""
    @State private var username = ""
    @State private var password = ""
    @State private var localURL = ""
    @State private var showsAdvanced = false
    @State private var isSubmitting = false
    @State private var offersSSO = false
    @FocusState private var focus: Field?

    enum Field { case url, username, password }

    private var canSubmit: Bool {
        !url.trimmingCharacters(in: .whitespaces).isEmpty && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty && !isSubmitting
    }

    var body: some View {
        NavigationStack {
            ThemedForm {
                Section {
                    TextField("audiobooks.example.com", text: $url)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .url)
                        .submitLabel(.next)
                        .onSubmit { focus = .username }
                        .accessibilityLabel("Server address")
                        .accessibilityIdentifier("login.url")
                    ConnectionTest(address: url, headers: auth.serverStore.customHeaders, identifier: "login.url")
                } header: {
                    Text("Server")
                } footer: {
                    Text("Your AudiobookShelf server's address.")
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
                            if !showsAdvanced, !localURL.trimmingCharacters(in: .whitespaces).isEmpty {
                                Text("Local address set").font(.footnote).foregroundStyle(.secondary)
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
                    }
                } footer: {
                    if showsAdvanced {
                        Text("Optional. A second address for the same server on your home network. It is tried first and used only while it answers as the same server; otherwise the address above is used. You can change it later in Settings.")
                    }
                }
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
                if let error = auth.lastError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                }
                Section {
                    Button(action: submit) {
                        HStack {
                            Spacer()
                            if isSubmitting { ProgressView() } else { Text("Sign In").bold() }
                            Spacer()
                        }
                    }
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("login.submit")
                    if offersSSO {
                        Button("Sign In with SSO") { Task { await signInWithSSO() } }
                            .frame(maxWidth: .infinity)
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
            .navigationTitle("SpokenShelf")
            .onAppear {
                url = auth.serverStore.config.url
                username = auth.serverStore.config.username
                localURL = auth.serverStore.config.localURL
                focus = url.isEmpty ? .url : (username.isEmpty ? .username : .password)
            }
            .task(id: url) { await checkSSO() }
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

    private func checkSSO() async {
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        offersSSO = await auth.serverOffersOpenID(url: url)
    }

    private func signInWithSSO() async {
        isSubmitting = true
        defer { isSubmitting = false }
        auth.serverStore.setLocalURL(localURL)
        await auth.signInWithOpenID(url: url)
    }
}
