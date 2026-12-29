import AppKit
import SwiftUI

/// One provider: its logo, what it is or how it's connected, and the button that connects it.
/// Entering a key happens in place, under the row. Used by Settings > Providers and first-run setup.
struct ProviderRow: View {
    @ObservedObject var store: ProviderStore
    let provider: ProviderInfo
    let profileID: UUID

    @State private var editing = false
    @State private var code = ""

    private var signIn: ProviderStore.SignIn? {
        guard let active = store.activeSignIn, active.provider == provider.id, active.profileID == profileID
        else { return nil }
        return active
    }

    private var failure: String? {
        guard let failure = store.failure, failure.provider == provider.id, failure.profileID == profileID
        else { return nil }
        return failure.message
    }

    /// A half-finished setup (a Google Cloud project without its sign-in) says what is left.
    private var subtitle: String {
        if provider.connected { return provider.detail }
        if case .install = provider.action, provider.kind == .subscription {
            return "\(provider.summary). Needs its command-line tool."
        }
        if provider.kind != .subscription, provider.action != .enterValues { return provider.detail }
        guard provider.summary.isEmpty else { return provider.summary }
        return "Needs " + provider.fields.filter(\.required).map(\.label).formatted(.list(type: .and))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProviderTile(provider: provider.id)
                VStack(alignment: .leading, spacing: 1) {
                    Text(provider.label)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                controls
            }
            if let signIn { signInProgress(signIn) }
            if editing {
                ProviderValuesForm(store: store, provider: provider, profileID: profileID) { editing = false }
                    .padding(.leading, ProviderTile.size + 10)
            }
            if let failure {
                Text(failure)
                    .settingsFooter(color: .red)
                    .textSelection(.enabled)
                    .padding(.leading, ProviderTile.size + 10)
            }
        }
        .padding(.vertical, 2)
        .onChange(of: signIn?.needsCode) { _, _ in code = "" }
    }

    // MARK: Controls

    @ViewBuilder private var controls: some View {
        if signIn != nil {
            ProgressView().controlSize(.small)
            Button("Cancel") { store.cancelSignIn() }
                .controlSize(.small)
        } else if provider.connected {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel("Connected")
            if hasMenu { menu }
        } else if !editing {
            if provider.action != .enterValues, provider.canEditValues {
                Button("Edit…") { editing = true }
                    .controlSize(.small)
            }
            connectButton
        }
    }

    @ViewBuilder private var connectButton: some View {
        switch provider.action {
        case .install(let url):
            Button("Install…") { NSWorkspace.shared.open(url) }
                .controlSize(.small)
                .help("Opens the install guide. Come back and refresh when it's installed.")
                .accessibilityLabel("Install the \(provider.label) command-line tool")
        case .signIn:
            Button("Sign In") { store.signIn(provider.id, profileID: profileID) }
                .controlSize(.small)
                .disabled(store.activeSignIn != nil)
                .accessibilityLabel("Sign in to \(provider.label)")
        case .enterValues:
            Button("Connect") { editing = true }
                .controlSize(.small)
                .accessibilityLabel("Connect \(provider.label)")
        }
    }

    private var hasMenu: Bool { provider.signIn || provider.canEditValues || provider.canDisconnect }

    private var menu: some View {
        Menu {
            if provider.signIn {
                Button("Sign In Again") { store.signIn(provider.id, profileID: profileID) }
                    .disabled(store.activeSignIn != nil)
            }
            if provider.canEditValues {
                Button(provider.fields.count == 1 ? "Replace \(provider.fields[0].label)…" : "Edit…") { editing = true }
            }
            if provider.canDisconnect {
                Button(provider.fields.isEmpty ? "Sign Out" : "Disconnect", role: .destructive) {
                    store.disconnect(provider, profileID: profileID)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel("\(provider.label) options")
    }

    @ViewBuilder private func signInProgress(_ signIn: ProviderStore.SignIn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(signIn.message)
                .settingsFooter()
                .textSelection(.enabled)
            if signIn.needsCode {
                HStack(spacing: 6) {
                    TextField("Code", text: $code, prompt: Text("Code or callback URL"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { store.submitCode(code) }
                    Button("Submit") { store.submitCode(code) }
                        .controlSize(.small)
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.leading, ProviderTile.size + 10)
    }
}

/// Tracks a single in-flight save/verify attempt for `ProviderValuesForm` so clicking Cancel
/// or dismissing the form cancels the task and ignores any late completion callback.
@MainActor
final class ProviderValuesSaveController: ObservableObject {
    @Published private(set) var saving = false
    @Published private(set) var error: String?

    nonisolated(unsafe) private var saveTask: Task<Void, Never>?
    private var generation = 0

    var hasInFlightTask: Bool { saveTask != nil }

    func start(
        operation: @escaping @MainActor () async -> String?,
        onSuccess: @escaping @MainActor () -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) {
        cancel()
        generation += 1
        let token = generation
        saving = true
        error = nil
        saveTask = Task { @MainActor [weak self] in
            let result = await operation()
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.saveTask = nil
            self.saving = false
            self.error = result
            if result == nil {
                onSuccess()
            } else {
                onFailure()
            }
        }
    }

    func cancel() {
        generation += 1
        saveTask?.cancel()
        saveTask = nil
        saving = false
    }

    deinit {
        saveTask?.cancel()
    }
}

/// The key, project or server address a provider needs. What is typed lives only here until
/// it is saved, and the CLI checks a key with the provider before keeping it.
private struct ProviderValuesForm: View {
    @ObservedObject var store: ProviderStore
    let provider: ProviderInfo
    let profileID: UUID
    let close: () -> Void

    @State private var values: [String: String] = [:]
    @StateObject private var saveController = ProviderValuesSaveController()
    @FocusState private var focused: String?

    private func trimmed(_ field: ProviderInfo.Field) -> String {
        (values[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !saveController.saving && provider.fields.contains { !trimmed($0).isEmpty }
            && provider.fields.allSatisfy { !$0.required || $0.source != nil || !trimmed($0).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(provider.fields) { field in
                input(field)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($focused, equals: field.name)
                    .onSubmit { save() }
                    .disabled(saveController.saving)
            }
            if let error = saveController.error {
                Text(error).settingsFooter(color: .red).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if let link = provider.keyUrl.flatMap(URL.init(string:)) {
                    Link(provider.kind == .local ? "Get \(provider.label) ↗" : "Get a key ↗", destination: link)
                        .font(.caption)
                }
                Spacer(minLength: 0)
                if saveController.saving {
                    ProgressView().controlSize(.small)
                    Text("Checking…").font(.caption).foregroundStyle(.secondary)
                }
                Button("Cancel") { cancelAndClose() }
                    .controlSize(.small)
                Button("Save") { save() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .onAppear {
            // A local server's usual address is the likely answer, so start with it.
            for field in provider.fields where provider.kind == .local && field.required && field.source == nil {
                values[field.name] = field.placeholder
            }
            focused = provider.fields.first?.name
        }
        .onDisappear {
            saveController.cancel()
            values = [:]
        }
    }

    @ViewBuilder private func input(_ field: ProviderInfo.Field) -> some View {
        let text = Binding(get: { values[field.name] ?? "" }, set: { values[field.name] = $0 })
        let prompt = Text(Self.prompt(field))
        if field.secret {
            SecureField(field.label, text: text, prompt: prompt)
        } else {
            TextField(field.label, text: text, prompt: prompt)
        }
    }

    static func prompt(_ field: ProviderInfo.Field) -> String {
        var text = field.label
        if field.source != nil {
            text += " (saved, leave empty to keep)"
        } else if !field.required {
            text += " (optional)"
        }
        return field.placeholder.isEmpty ? text : "\(text), such as \(field.placeholder)"
    }

    private func cancelAndClose() {
        saveController.cancel()
        close()
    }

    private func save() {
        guard canSave else { return }
        let entered = values.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let store = store
        let providerID = provider.id
        let profileID = profileID
        saveController.start(
            operation: { await store.connect(providerID, values: entered, profileID: profileID) },
            onSuccess: { close() },
            onFailure: {
                // Disabling the fields while checking dropped the focus; a rejected key is retyped here.
                focused = provider.fields.first?.name
            })
    }
}

/// A provider's logo on a rounded tile, or its first letter when there is no logo.
struct ProviderTile: View {
    static let size: CGFloat = 28
    let provider: String

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(0.06))
            .frame(width: Self.size, height: Self.size)
            .overlay {
                if let logo = ProviderLogo(provider: provider) {
                    ProviderLogoView(logo: logo, size: 17)
                } else {
                    Text(provider.prefix(1).uppercased())
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Picks the model new sessions start on, from the connected providers' models or typed in full.
struct DefaultModelField: View {
    @ObservedObject var store: ProviderStore
    @ObservedObject var profiles: ProfileStore = .shared
    let profileID: UUID
    var alignment: HorizontalAlignment = .trailing

    @State private var draft = ""
    @State private var error: String?
    @State private var saving = false
    @State private var saveTask: Task<Void, Never>?

    private var saved: String { store.snapshots[profileID]?.defaultModel ?? "" }

    /// The connected providers that list their models; the rest take a typed one.
    private var choices: [(provider: ProviderInfo, models: [String])] {
        let models = profiles.fallbackCatalogByProfile[profileID]?.models ?? []
        return (store.snapshots[profileID]?.connected ?? []).compactMap { provider in
            let own = models.filter { $0.hasPrefix(provider.id + ":") }
            return own.isEmpty ? nil : (provider, own)
        }
    }

    /// With nothing saved, the provider's part is already typed, leaving only the model's name.
    private var suggestion: String {
        guard saved.isEmpty, let first = store.snapshots[profileID]?.connected.first else { return saved }
        return first.id + ":"
    }

    var body: some View {
        let choices = choices
        VStack(alignment: alignment, spacing: 4) {
            HStack(spacing: 6) {
                SettingsComboBox(help: "Pick a model", showsMenu: !choices.isEmpty) {
                    TextField("Default model", text: $draft, prompt: Text("provider:model"))
                        .labelsHidden()
                        .onSubmit { save(draft) }
                } choices: {
                    ForEach(choices, id: \.provider.id) { choice in
                        Menu(choice.provider.label) {
                            ForEach(choice.models, id: \.self) { model in
                                Button(String(model.dropFirst(choice.provider.id.count + 1))) { save(model) }
                            }
                        }
                    }
                }
                .frame(minWidth: 220, maxWidth: 320)
                if saving {
                    ProgressView().controlSize(.small)
                } else if draft != saved, !draft.isEmpty, !draft.hasSuffix(":") {
                    Button("Save") { save(draft) }.controlSize(.small)
                }
            }
            if let error { Text(error).settingsFooter(color: .red) }
        }
        .onAppear { draft = suggestion }
        .onChange(of: suggestion) { _, next in draft = next }
        .onChange(of: profileID) { _, _ in
            saveTask?.cancel()
            saveTask = nil
            saving = false
            draft = suggestion
            error = nil
        }
        .onDisappear {
            saveTask?.cancel()
            saveTask = nil
            saving = false
        }
        .task(id: store.snapshots[profileID]?.connected.map(\.id)) {
            await profiles.refreshFallbackCatalog(for: profileID).value
        }
    }

    private func save(_ model: String) {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = model
        guard !model.isEmpty, model != saved else { return }
        saveTask?.cancel()
        saving = true
        let store = store
        let profileID = profileID
        saveTask = Task { @MainActor in
            let result = await store.setDefaultModel(model, profileID: profileID)
            guard !Task.isCancelled else { return }
            error = result
            saving = false
            saveTask = nil
        }
    }
}
