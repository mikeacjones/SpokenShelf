import ShelfCore
import SwiftUI

/// Shown where the account is, when the server has ended its session:
/// what happened, in a line, and the way to sign in again. Not an alert
/// and not the sign-in screen: the library and downloads on this phone
/// are still there to be used.
struct SignInAgainNotice: View {
    @State private var isSigningIn = false

    var body: some View {
        Button { isSigningIn = true } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign In Again").font(.subheadline.weight(.semibold))
                    Text("The server signed this phone out. Downloads still play; nothing syncs until you sign in.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
            } icon: {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .accessibilityIdentifier("signInAgain.notice")
        .sheet(isPresented: $isSigningIn) { SignInAgainSheet().themed() }
    }
}

/// Signs in again to the same server as the same user. The account on
/// this phone (its library, downloads, places and unsent changes) is that
/// user's, so neither can be changed here; signing out is how to change
/// them.
struct SignInAgainSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(AuthStore.self) private var auth
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var isSubmitting = false
    @State private var confirmSignOut = false
    /// Whether the server offers single sign-on; asked when the sheet opens.
    @State private var offersSingleSignOn = false

    var body: some View {
        let config = auth.serverStore.config
        NavigationStack {
            ThemedForm {
                Section {
                    // With the port: two servers on one host are different servers.
                    LabeledContent("Server", value: config.primaryURL.map { url in
                        url.host().map { host in url.port.map { "\(host):\($0)" } ?? host } ?? config.url
                    } ?? config.url)
                    LabeledContent("User", value: config.username)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .submitLabel(.go)
                        .onSubmit { Task { await signIn() } }
                        .accessibilityIdentifier("signInAgain.password")
                } footer: {
                    if let error = auth.lastError {
                        Text(error).foregroundStyle(.red)
                    }
                }
                if offersSingleSignOn {
                    Section {
                        Button("Use Single Sign-On") { Task { await signInWithSingleSignOn() } }
                            .disabled(isSubmitting)
                    }
                }
                Section {
                    Button("Sign Out", role: .destructive) { confirmSignOut = true }
                        .confirmationDialog("Sign out?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                            Button("Sign Out", role: .destructive) {
                                dismiss()
                                model.signOut()
                            }
                        } message: {
                            Text("Downloads stay on this device. Listening not yet synced is kept and sent when you sign in again.")
                        }
                }
            }
            .task { offersSingleSignOn = await auth.serverOffersOpenID(url: config.url) }
            // Signed in again, here or quietly with the saved password.
            .onChange(of: auth.sessionEnded) { _, ended in if !ended { dismiss() } }
            .navigationTitle("Sign In Again")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In") { Task { await signIn() } }
                        .disabled(password.isEmpty || isSubmitting)
                        .accessibilityIdentifier("signInAgain.submit")
                }
            }
        }
    }

    private func signIn() async {
        guard !password.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        await auth.signInAgain(password: password)
    }

    private func signInWithSingleSignOn() async {
        isSubmitting = true
        defer { isSubmitting = false }
        // Only as the user this account is: the provider decides who
        // signs in, and someone else's session is refused, not laid over
        // this account's library and unsent changes.
        await auth.signInWithOpenID(url: auth.serverStore.config.url, expecting: auth.serverStore.config.username)
    }
}
