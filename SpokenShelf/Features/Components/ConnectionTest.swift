import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// A "Test Connection" button for a server address, with its result on the
/// line below. Used on the sign-in screen and for the local address in
/// Settings. A result is cleared when the address is edited, so a green
/// tick never describes an address that has since changed.
struct ConnectionTest: View {
    let address: String
    let headers: [String: String]
    /// Distinguishes the buttons for tests and VoiceOver.
    let identifier: String

    @State private var result: ServerProbe.Result?
    @State private var isTesting = false

    private var isEmpty: Bool { address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Button {
                Task { await test() }
            } label: {
                HStack(spacing: Spacing.s) {
                    Text("Test Connection")
                    if isTesting { ProgressView().controlSize(.small) }
                }
            }
            .disabled(isEmpty || isTesting)
            .accessibilityIdentifier("\(identifier).test")
            if let result {
                Label(result.message, systemImage: result.isReachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(result.isReachable ? Color.green : Color.orange)
                    .accessibilityIdentifier("\(identifier).result")
                    .accessibilityValue(result.isReachable ? "Reachable" : "Not reachable")
            }
        }
        .onChange(of: address) { _, _ in result = nil }
        .onChange(of: headers) { _, _ in result = nil }
    }

    private func test() async {
        isTesting = true
        let tested = address
        let testedHeaders = headers
        let outcome = await ServerProbe().check(tested, headers: testedHeaders)
        isTesting = false
        // Edited while the test ran: the answer is about another address or header set.
        guard tested == address, testedHeaders == headers else { return }
        result = outcome
        UIAccessibility.post(notification: .announcement, argument: outcome.message)
    }
}
