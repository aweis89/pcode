import AppKit
import Combine
import SwiftUI

/// Whether this install still needs an AI provider. A new session without a saved default
/// model only runs the offline preview, so that is what "not set up" means here.
@MainActor
final class ProviderSetup: ObservableObject {
    static let shared = ProviderSetup()
    static let skippedKey = "PCodeProviderSetupSkipped"

    /// First-run setup takes the place of the project launcher until it is finished or skipped.
    @Published private(set) var isPresented: Bool
    @Published private(set) var hasDefaultModel: Bool

    private let defaults: UserDefaults
    private let preferences: () -> [String: Any]
    private var snapshots: AnyCancellable?

    init(
        store: ProviderStore = .shared,
        defaults: UserDefaults = .standard,
        preferences: @escaping () -> [String: Any] = { Preferences.load() }
    ) {
        self.defaults = defaults
        self.preferences = preferences
        let ready = Self.hasDefaultModel(preferences())
        hasDefaultModel = ready
        isPresented = !ready && !defaults.bool(forKey: Self.skippedKey)
        snapshots = store.$snapshots
            .compactMap { $0[Profile.defaultID] }
            .sink { [weak self] snapshot in self?.hasDefaultModel = snapshot.defaultModel != nil }
    }

    /// As `pcode.preferences.default_startup_model` decides it for the Default profile.
    static func hasDefaultModel(_ preferences: [String: Any]) -> Bool {
        if preferences["auto_model"] as? String == "on" { return true }
        return ["model", "team"].contains { key in
            !(preferences[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Notice a model saved elsewhere, such as `/model --save` in a terminal.
    func reload() {
        let ready = Self.hasDefaultModel(preferences())
        if ready != hasDefaultModel { hasDefaultModel = ready }
    }

    func skip() {
        defaults.set(true, forKey: Self.skippedKey)
        isPresented = false
    }

    func finish() { isPresented = false }

    /// What Conductor is asked when it takes over the rest of setup.
    static let conductorPrompt = """
        Help me finish setting up Pcode. Using its docs, ask what I work on, then suggest the few steps that fit: \
        projects, work and personal profiles, MCP tools, backup models. One step at a time, and ask before \
        changing anything. For passwords or API keys, send me to Settings instead of asking here.
        """
}

/// First run, in the empty Sessions space: connect a provider, check the model, then open a
/// project or let Conductor walk through the rest.
struct ProviderSetupView: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var setup: ProviderSetup = .shared
    @ObservedObject var store: ProviderStore = .shared

    @State private var ready = false
    @State private var showsAll = false
    @State private var filter = ""
    @State private var error: String?
    @State private var continuing = false
    @State private var advanceTask: Task<Void, Never>?

    private let profileID = Profile.defaultID
    /// API providers shown before "Show all".
    private static let shortList = 4

    private var snapshot: ProviderSnapshot? { store.snapshots[profileID] }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if ready { readyStep } else { connectStep }
                }
                .frame(maxWidth: 540, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.vertical, 36)
                .frame(maxWidth: .infinity)
            }
            Divider()
            footer
        }
        .task { store.refresh(profileID) }
        // Back from installing a CLI or signing in elsewhere.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if store.activeSignIn == nil { store.refresh(profileID) }
        }
        .onDisappear {
            advanceTask?.cancel()
            advanceTask = nil
            continuing = false
        }
    }

    // MARK: Connect

    @ViewBuilder private var connectStep: some View {
        heading(
            "Welcome to Pcode",
            "Connect an AI provider to get started. You can add more, or change this, any time in Settings.")
        if let loadError = store.loadErrors[profileID] {
            VStack(alignment: .leading, spacing: 8) {
                Text(loadError).foregroundStyle(.red).textSelection(.enabled)
                Button("Try Again") { store.refresh(profileID) }
            }
        }
        if let snapshot {
            card("Use a plan you already have", snapshot.providers.filter { $0.kind == .subscription })
            let keyed = snapshot.providers.filter { $0.kind != .subscription }
            // Anything already connected stays in sight, so it's clear setup can continue.
            let short = keyed.enumerated().filter { $0.offset < Self.shortList || $0.element.connected }.map(\.element)
            card(
                showsAll ? "API keys, cloud and local models" : "Or use an API key",
                showsAll ? keyed.filter { $0.matches(filter) } : short,
                searchable: showsAll)
            if !showsAll {
                Button("Show all \(keyed.count) providers, including cloud and local") { showsAll = true }
                    .buttonStyle(.link)
            }
        } else if store.loadErrors[profileID] == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Looking for providers you already use…").foregroundStyle(.secondary)
            }
        }
    }

    private func card(_ title: String, _ providers: [ProviderInfo], searchable: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(spacing: 0) {
                if searchable {
                    ProviderSearchField(text: $filter)
                        .padding(10)
                }
                ForEach(providers) { provider in
                    if searchable || provider.id != providers.first?.id { Divider().padding(.leading, 50) }
                    ProviderRow(store: store, provider: provider, profileID: profileID)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }
                if providers.isEmpty {
                    Text("No matching provider").foregroundStyle(.secondary).padding(12)
                }
            }
            .background(SettingsListBackground())
        }
    }

    // MARK: Ready

    @ViewBuilder private var readyStep: some View {
        let names = (snapshot?.connected ?? []).map(\.label)
        heading(
            "Almost done",
            "Connected to \(names.formatted(.list(type: .and))). Check the model, then choose where to start.")
        VStack(alignment: .leading, spacing: 8) {
            Text("Model for new sessions").font(.headline)
            HStack {
                DefaultModelField(store: store, profileID: profileID, alignment: .leading)
                Spacer(minLength: 0)
            }
            if let provider = snapshot?.disconnectedDefault {
                Text("\(provider.label) isn't connected. Pick a model from a provider that is.")
                    .settingsFooter(color: .orange)
            }
            Text(snapshot?.defaultModel == nil
                ? "Add the name of the model to use after the provider, then save it."
                : "You can switch any session with \(ShortcutAction.modelPicker.help("the model picker")).")
                .settingsFooter()
        }
        VStack(alignment: .leading, spacing: 8) {
            Text("What next?").font(.headline)
            nextStep(
                "Finish setup with Conductor", symbol: "wand.and.stars",
                detail: "Chat through projects, profiles and tools. Uses the model above.",
                action: finishWithConductor)
            nextStep(
                "Open a project", symbol: "folder",
                detail: "Pick a folder and start your first session.",
                action: setup.finish)
        }
        .disabled(snapshot?.defaultModel == nil || snapshot?.disconnectedDefault != nil)
    }

    private func nextStep(
        _ title: String, symbol: String, detail: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(12)
            .contentShape(Rectangle())
            .background(SettingsListBackground())
        }
        .buttonStyle(.plain)
    }

    private func finishWithConductor() {
        setup.finish()
        workspace.submitConductorPrompt(ProviderSetup.conductorPrompt)
    }

    // MARK: Pieces

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let icon = NSApp?.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
            }
            Text(title).font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if ready {
                Button("Back") {
                    advanceTask?.cancel()
                    advanceTask = nil
                    continuing = false
                    ready = false
                }
            } else {
                Button("Skip for Now") {
                    advanceTask?.cancel()
                    advanceTask = nil
                    continuing = false
                    store.cancelSignIn()
                    setup.skip()
                }
            }
            Spacer()
            if let error { Text(error).settingsFooter(color: .red) }
            if !ready {
                Button("Continue") { advance() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(snapshot?.connected.isEmpty != false || continuing)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    /// Connecting here already saved a first model; a provider that was signed in before
    /// Pcode was installed still needs one.
    private func advance() {
        error = nil
        // Setup's own earlier pick is no use once its provider was disconnected again.
        guard let snapshot, snapshot.defaultModel == nil || snapshot.disconnectedDefault != nil,
              let model = snapshot.connected.compactMap(\.starterModel).first
        else {
            ready = true
            return
        }
        advanceTask?.cancel()
        continuing = true
        let store = store
        let profileID = profileID
        advanceTask = Task { @MainActor in
            let result = await store.setDefaultModel(model, profileID: profileID)
            guard !Task.isCancelled else { return }
            error = result
            continuing = false
            advanceTask = nil
            ready = result == nil
        }
    }
}

/// A nudge where a session would start, for someone who skipped setup.
struct ProviderSetupNotice: View {
    @ObservedObject var setup: ProviderSetup = .shared

    var body: some View {
        if !setup.hasDefaultModel {
            HStack(spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("Connect an AI provider so new sessions can answer.")
                    .font(.callout)
                Spacer(minLength: 8)
                Button("Set Up…") { SettingsController.shared.show(tab: ProvidersSettingsPane.tab) }
                    .controlSize(.small)
            }
            .padding(10)
            .background(SettingsListBackground())
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                setup.reload()
            }
        }
    }
}
