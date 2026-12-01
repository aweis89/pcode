import AppKit
import SwiftUI

/// The saved language-server overrides plus where each server resolves, for Settings.
///
/// Every edit saves through `PCodeLSPConfigStore`, which restarts the Files editors'
/// servers; text edits are only saved when committed, so typing doesn't restart them.
@MainActor
final class PCodeLSPSettingsModel: ObservableObject {
    @Published private(set) var overrides: [PCodeLSPServerOverride]
    @Published private(set) var resolutions: [String: PCodeLSPResolution] = [:]

    private let defaults: UserDefaults
    private let dismissals: PCodeLSPHintDismissals
    private let environment: PCodeLSPEnvironment
    private let notificationCenter: NotificationCenter
    private var refreshTask: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        dismissals: PCodeLSPHintDismissals = .shared,
        environment: PCodeLSPEnvironment = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.dismissals = dismissals
        self.environment = environment
        overrides = PCodeLSPConfigStore.loadOverrides(defaults: defaults)
    }

    var registry: PCodeLSPRegistry {
        PCodeLSPRegistry.builtIn.applying(overrides)
    }

    func override(for id: String) -> PCodeLSPServerOverride? {
        overrides.first { $0.id == id }
    }

    /// The user's command for `id` as typed, or "" for auto-detect.
    func commandLine(for id: String) -> String {
        override(for: id)?.command?.commandLine ?? ""
    }

    func setEnabled(_ enabled: Bool, id: String) {
        save(PCodeLSPOverrideEdits.setEnabled(enabled, id: id, in: overrides))
    }

    func setCommandLine(_ commandLine: String, id: String) {
        guard commandLine.trimmingCharacters(in: .whitespaces) != self.commandLine(for: id) else { return }
        save(PCodeLSPOverrideEdits.setCommandLine(commandLine, id: id, in: overrides))
    }

    /// Whether `id` differs from a fresh install: a saved override or a hidden editor hint.
    func canReset(id: String) -> Bool {
        override(for: id) != nil || dismissals.isDismissed(id)
    }

    /// Back to the built-in server, with its editor hint shown again.
    func reset(id: String) {
        dismissals.restore(id)
        save(PCodeLSPOverrideEdits.reset(id: id, in: overrides))
    }

    private func save(_ updated: [PCodeLSPServerOverride]) {
        guard updated != overrides else { return }
        overrides = updated
        PCodeLSPConfigStore.saveOverrides(updated, defaults: defaults, notificationCenter: notificationCenter)
        refresh()
    }

    /// Re-checks every server from scratch and tells open Files editors to re-check
    /// any missing servers immediately.
    func checkAgain() {
        refresh(recapture: true)
        notificationCenter.post(name: PCodeLSPConfigStore.recheckNotification, object: nil)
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
                var results: [String: PCodeLSPResolution] = [:]
                for server in registry.servers {
                    switch PCodeLSPLaunchResolver.resolve(server, environment: env, workingDirectory: home) {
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
struct PCodeLSPSettingsPane: View {
    static let tab = "languageServers"

    @StateObject private var model = PCodeLSPSettingsModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("The Files editor starts a language server for go to definition (⌘-click) and completions. Leave the command empty to use the first one found on your login shell's PATH.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 0) {
                ForEach(Array(model.registry.servers.enumerated()), id: \.element.id) { index, server in
                    if index > 0 { Divider() }
                    PCodeLSPServerRow(model: model, server: server)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
            )

            HStack(alignment: .firstTextBaseline) {
                Text("Paths are resolved from your home folder; a project with its own tool versions (mise, direnv) may resolve differently.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Check Again") { model.checkAgain() }
                    .controlSize(.small)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { model.refresh(recapture: true) }
    }
}

private struct PCodeLSPServerRow: View {
    @ObservedObject var model: PCodeLSPSettingsModel
    let server: PCodeLSPServerConfig
    /// Observed so Reset enables when the editor hint is closed while Settings is open.
    @ObservedObject private var dismissals: PCodeLSPHintDismissals = .shared

    @State private var draft = ""
    @FocusState private var isEditing: Bool

    private var builtIn: PCodeLSPServerConfig? {
        PCodeLSPRegistry.builtIn.server(id: server.id)
    }

    private var placeholder: String {
        var lines: [String] = []
        for line in (builtIn?.commands ?? []).map(\.commandLine) where !lines.contains(line) {
            lines.append(line)
        }
        return lines.joined(separator: "  or  ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Toggle(server.displayName, isOn: Binding(
                    get: { server.isEnabled },
                    set: { model.setEnabled($0, id: server.id) }
                ))
                .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Button("Reset") {
                    draft = ""
                    model.reset(id: server.id)
                    isEditing = false
                }
                .controlSize(.small)
                .disabled(!model.canReset(id: server.id))
                .help("Use the built-in settings for \(server.displayName)")
            }

            VStack(alignment: .leading, spacing: 4) {
                TextField(placeholder, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.system(size: 11).monospaced())
                    .focused($isEditing)
                    .onSubmit(commit)
                    .disabled(!server.isEnabled)

                status
            }
            .padding(.leading, 20)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .onAppear { draft = model.commandLine(for: server.id) }
        .onChange(of: isEditing) { editing in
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
            Text(PCodeLSPHint.settingsStatus(for: server, resolution: resolution))
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
