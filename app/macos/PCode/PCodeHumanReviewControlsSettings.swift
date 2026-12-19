import AppKit
import SwiftUI

extension PCodeCompletionPolicy {
    static func validLogin(_ value: String) -> Bool {
        value.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9-]{0,38}/#) != nil
            && !value.hasSuffix("-") && !value.contains("--")
    }

    var validReviewLogins: Bool {
        guard let botLogin else { return humanLogin == nil }
        guard Self.validLogin(botLogin) else { return false }
        guard let humanLogin else { return true }
        return Self.validLogin(humanLogin) && humanLogin.lowercased() != botLogin.lowercased()
    }
}

// Keep the token in AppKit's secure editor, not in SwiftUI state or a binding.
@MainActor private final class TokenEntry: ObservableObject {
    weak var field: NSSecureTextField?

    func take() -> String {
        guard let field else { return "" }
        let token = field.stringValue
        field.abortEditing()
        field.stringValue = ""
        return token
    }
}

private struct ReviewTokenField: NSViewRepresentable {
    let entry: TokenEntry
    let enabled: Bool

    func makeNSView(context: Context) -> NSSecureTextField {
        let field = NSSecureTextField()
        field.placeholderString = "Human GitHub token"
        field.setAccessibilityLabel("Human GitHub token")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        entry.field = field
        return field
    }

    func updateNSView(_ field: NSSecureTextField, context: Context) { field.isEnabled = enabled }

    static func dismantleNSView(_ field: NSSecureTextField, coordinator: ()) {
        field.abortEditing()
        field.stringValue = ""
    }
}

struct PCodeHumanReviewSettings: View {
    @Binding var policy: PCodeCompletionPolicy
    @Binding var busy: Bool
    @StateObject private var entry = TokenEntry()
    @State private var status: String?
    @State private var confirmRemove = false

    private func login(_ key: WritableKeyPath<PCodeCompletionPolicy, String?>) -> Binding<String> {
        Binding(get: { policy[keyPath: key] ?? "" }, set: { value in
            policy[keyPath: key] = value.isEmpty ? nil : value
            status = nil
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Public logins only. Pin the bot used by the project. Add a different human login to opt in to manual GitHub reviews.").font(.caption)
            TextField("Bot login", text: login(\.botLogin))
            TextField("Human reviewer login", text: login(\.humanLogin))
            if !policy.validReviewLogins {
                Text("Use valid, distinct logins without @. A human requires a bot.").foregroundStyle(.orange).font(.caption)
            }
            if let human = policy.humanLogin, PCodeCompletionPolicy.validLogin(human) {
                Text("Use a fine-grained token with Pull requests: Read and write. Keychain changes apply immediately across projects on this Mac, even if you cancel. Requires Secure Enclave and user presence.").font(.caption)
                ReviewTokenField(entry: entry, enabled: !busy).id(human)
                HStack {
                    Button("Verify & Store") {
                        let token = entry.take()
                        guard !token.isEmpty else { status = "Enter a token first."; return }
                        perform { service in
                            let login = try await service.setup(token: token, expectedHuman: human)
                            return "Stored for @\(login). Save to apply project settings."
                        }
                    }.disabled(!policy.validReviewLogins)
                    Button("Recheck") {
                        perform { service in
                            let login = try await service.recheck(expectedHuman: human)
                            return "Verified @\(login)."
                        }
                    }
                    Button("Remove…") { confirmRemove = true }
                        .alert("Remove @\(human)’s credential from this Mac?", isPresented: $confirmRemove) {
                            Button("Cancel", role: .cancel) {}
                            Button("Remove", role: .destructive) {
                                perform { service in
                                    try await service.remove(expectedHuman: human)
                                    return "Removed locally. Revoke the token on GitHub to invalidate it."
                                }
                            }
                        } message: { Text("This affects all projects. It does not revoke the token on GitHub.") }
                    if busy { ProgressView().controlSize(.small) }
                }
            }
            if let status { Text(status).font(.caption) }
        }.disabled(busy)
    }

    private func perform(_ action: @escaping @MainActor (PCodeGitHubHumanService) async throws -> String) {
        guard !busy else { return }
        busy = true
        status = nil
        Task {
            defer { busy = false }
            do { status = try await action(PCodeGitHubHumanService()) }
            catch let failure as PCodeGitHubHumanError { status = failure.localizedDescription }
            catch { status = "Credential change could not be confirmed. Recheck this account." }
        }
    }
}
