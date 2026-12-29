import AppKit
import Combine
import SwiftUI

/// The saved language-server overrides plus where each server resolves, for Settings.
///
/// Every edit saves through `LSPConfigStore`, which restarts the Files editors'
/// servers; text edits are only saved when committed, so typing doesn't restart them.
@MainActor
final class LSPSettingsModel: ObservableObject {
    static let shared = LSPSettingsModel()

    @Published private(set) var overrides: [LSPServerOverride]
    @Published private(set) var resolutions: [String: LSPResolution] = [:]

    private let defaults: UserDefaults
    private let dismissals: LSPHintDismissals
    private let environment: LSPEnvironment
    private let notificationCenter: NotificationCenter
    private var refreshTask: Task<Void, Never>?
    private var configObserver: AnyCancellable?
    private var hasLoaded = false

    init(
        defaults: UserDefaults = .standard,
        dismissals: LSPHintDismissals = .shared,
        environment: LSPEnvironment = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.dismissals = dismissals
        self.environment = environment
        overrides = LSPConfigStore.loadOverrides(defaults: defaults)
        configObserver = notificationCenter.publisher(for: LSPConfigStore.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadOverridesIfNeeded() }
            }
    }

    var registry: LSPRegistry {
        LSPRegistry.builtIn.applying(overrides)
    }

    func override(for id: String) -> LSPServerOverride? {
        overrides.first { $0.id == id }
    }

    /// The user's command for `id` as typed, or "" for auto-detect.
    func commandLine(for id: String) -> String {
        override(for: id)?.command?.commandLine ?? ""
    }

    func setEnabled(_ enabled: Bool, id: String) {
        save(LSPOverrideEdits.setEnabled(enabled, id: id, in: overrides))
    }

    func setCommandLine(_ commandLine: String, id: String) {
        guard commandLine.trimmingCharacters(in: .whitespaces) != self.commandLine(for: id) else { return }
        save(LSPOverrideEdits.setCommandLine(commandLine, id: id, in: overrides))
    }

    /// Whether `id` differs from a fresh install: a saved override or a hidden editor hint.
    func canReset(id: String) -> Bool {
        override(for: id) != nil || dismissals.isDismissed(id)
    }

    /// Whether any server has a saved override or a hidden editor hint.
    var hasCustomizations: Bool {
        !overrides.isEmpty || registry.servers.contains { dismissals.isDismissed($0.id) }
    }

    /// Back to the built-in server, with its editor hint shown again.
    func reset(id: String) {
        dismissals.restore(id)
        save(LSPOverrideEdits.reset(id: id, in: overrides))
    }

    /// Return every language server to its built-in settings and restore dismissed hints.
    func resetAll() {
        for server in registry.servers {
            dismissals.restore(server.id)
        }
        save([])
    }

    /// Sync overrides if changed outside this model (e.g., via Settings' Changed filter Reset).
    func reloadOverridesIfNeeded() {
        let latest = LSPConfigStore.loadOverrides(defaults: defaults)
        guard latest != overrides else { return }
        overrides = latest
        refresh(recapture: false)
    }

    private func save(_ updated: [LSPServerOverride]) {
        guard updated != overrides else { return }
        overrides = updated
        LSPConfigStore.saveOverrides(updated, defaults: defaults, notificationCenter: notificationCenter)
        refresh()
    }

    /// Populate resolutions on the first visit without wiping cached results or re-capturing
    /// the login shell environment on subsequent visits.
    func refreshIfNeeded() {
        reloadOverridesIfNeeded()
        let allResolved = registry.servers.allSatisfy { resolutions[$0.id] != nil }
        guard !hasLoaded || !allResolved else { return }
        hasLoaded = true
        refresh(recapture: false)
    }

    /// Re-checks every server from scratch and tells open Files editors to re-check
    /// any missing servers immediately.
    func checkAgain() {
        hasLoaded = true
        refresh(recapture: true)
        notificationCenter.post(name: LSPConfigStore.recheckNotification, object: nil)
    }

    /// Re-resolves every server against the login shell's environment in the home
    /// folder; `recapture` reads that environment afresh (something may have just been
    /// installed).
    func refresh(recapture: Bool = false) {
        refreshTask?.cancel()
        let registry = registry
        for server in registry.servers where recapture || resolutions[server.id] == nil {
            resolutions[server.id] = .checking
        }
        let environment = environment
        refreshTask = Task { [weak self] in
            let home = NSHomeDirectory()
            if recapture { await environment.invalidate(directory: home) }
            let env = await environment.environment(for: home)
            let results = await Task.detached(priority: .userInitiated) {
                var results: [String: LSPResolution] = [:]
                for server in registry.servers {
                    switch LSPLaunchResolver.resolve(server, environment: env, workingDirectory: home) {
                    case .success(let launch): results[server.id] = .found(launch.executablePath)
                    case .failure(let reason): results[server.id] = .unavailable(reason)
                    }
                }
                return results
            }.value
            guard !Task.isCancelled, let self else { return }
            self.resolutions = results
        }
    }
}

/// Settings > Language Servers: turn each built-in server on or off, point it at a
/// specific command, and see which executable it would launch.
struct LSPSettingsPane: View {
    static let tab = "languageServers"

    @ObservedObject var model: LSPSettingsModel
    @ObservedObject private var dismissals: LSPHintDismissals = .shared

    @MainActor
    init(model: LSPSettingsModel = .shared) {
        self.model = model
    }

    var body: some View {
        Form {
            Section {
                ForEach(model.registry.servers, id: \.id) { server in
                    LSPServerRow(model: model, server: server)
                }
            } header: {
                Text("Servers")
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    Text(
                        "The Files editor starts a language server for go to definition (⌘-click) and completions. "
                            + "Leave a command empty to use the first one found on your login shell's PATH. Paths "
                            + "resolve from your home folder, so a project with its own tool versions (mise, direnv) "
                            + "may resolve differently.")
                        .settingsFooter()
                    Spacer(minLength: 8)
                    Button {
                        model.checkAgain()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("Re-check installed language servers from your login shell")
                }
            }

            Section {
                SettingsResetRow(
                    title: "Reset language servers",
                    detail: "Return every language server to its built-in command and enabled state.",
                    disabled: !model.hasCustomizations
                ) {
                    model.resetAll()
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshIfNeeded() }
    }
}

private struct LSPServerRow: View {
    @ObservedObject var model: LSPSettingsModel
    let server: LSPServerConfig
    /// Observed so Reset enables when the editor hint is closed while Settings is open.
    @ObservedObject private var dismissals: LSPHintDismissals = .shared

    @State private var draft = ""
    @FocusState private var isEditing: Bool

    private var builtIn: LSPServerConfig? {
        LSPRegistry.builtIn.server(id: server.id)
    }

    private var placeholder: String {
        var lines: [String] = []
        for line in (builtIn?.commands ?? []).map(\.commandLine) where !lines.contains(line) {
            lines.append(line)
        }
        return lines.joined(separator: "  or  ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(server.displayName)
                Spacer()
                Button("Reset") {
                    draft = ""
                    model.reset(id: server.id)
                    isEditing = false
                }
                .controlSize(.small)
                .disabled(!model.canReset(id: server.id))
                .help("Use the built-in settings for \(server.displayName)")
                Toggle(server.displayName, isOn: Binding(
                    get: { server.isEnabled },
                    set: { model.setEnabled($0, id: server.id) }
                ))
                .labelsHidden()
                .toggleStyle(.pcodeSettingsSwitch)
                .controlSize(.small)
            }

            // A Form shows a TextField's title as its label, so the placeholder goes in `prompt`.
            TextField("Command", text: $draft, prompt: Text(placeholder))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospaced())
                .focused($isEditing)
                .onSubmit(commit)
                .disabled(!server.isEnabled)

            status
        }
        .padding(.vertical, 2)
        .settingsAnchor(SettingsSearch.Anchor.languageServer(server.id))
        .onAppear { draft = model.commandLine(for: server.id) }
        .onChange(of: model.commandLine(for: server.id)) { _, next in
            if !isEditing && draft != next { draft = next }
        }
        .onChange(of: isEditing) { _, editing in
            if !editing { commit() }
        }
        .onDisappear(perform: commit)
    }

    private func commit() {
        model.setCommandLine(draft, id: server.id)
        draft = model.commandLine(for: server.id)
    }

    private var status: some View {
        let resolution = model.resolutions[server.id]
        let color: Color
        switch resolution {
        case .found?: color = .green
        case .unavailable(.notInstalled)?: color = .orange
        default: color = .secondary
        }
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Circle()
                .fill(color.opacity(0.8))
                .frame(width: 6, height: 6)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            Text(LSPHint.settingsStatus(for: server, resolution: resolution))
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
