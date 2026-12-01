import AppKit
import SwiftUI

/// User-facing text for language-server state, shared by the Files editor's hint strip
/// and the Language Servers settings pane.
enum PCodeLSPHint {
    /// Whether `config` launches its built-in candidates rather than a user's command.
    static func usesBuiltInCommands(_ config: PCodeLSPServerConfig, builtIn: PCodeLSPRegistry = .builtIn) -> Bool {
        builtIn.server(id: config.id)?.commands == config.commands
    }

    /// What to do about a missing server: its install hint, or a pointer back at a
    /// user command that didn't resolve.
    static func installAdvice(for config: PCodeLSPServerConfig, builtIn: PCodeLSPRegistry = .builtIn) -> String {
        if !usesBuiltInCommands(config, builtIn: builtIn) {
            return "check the command in Settings"
        }
        return config.installHint.isEmpty ? "install it and make sure it is on PATH" : config.installHint
    }

    /// The editor hint for a file whose language server has `status`, or nil when there
    /// is nothing worth saying (running, starting, or turned off on purpose).
    static func editorMessage(
        for config: PCodeLSPServerConfig, status: PCodeLSPServerStatus?, builtIn: PCodeLSPRegistry = .builtIn
    ) -> String? {
        switch status {
        case .unavailable(.notInstalled(let names)):
            let what = usesBuiltInCommands(config, builtIn: builtIn)
                ? "\(config.displayName) language server not found"
                : "\(names.first ?? config.displayName) not found"
            return "\(what) — \(installAdvice(for: config, builtIn: builtIn))"
        case .crashed(let message):
            return "\(config.displayName) language server crashed (\(message)); it restarts on the next edit"
        case .failed(let message):
            return "\(config.displayName) language server stopped after repeated failures (\(message))"
        case .unavailable(.disabled), .pausedUntrusted, .starting, .running, nil:
            return nil
        }
    }

    /// Button label for re-checking or retrying a server from the editor hint strip.
    static func retryTitle(for status: PCodeLSPServerStatus?) -> String? {
        switch status {
        case .unavailable(.notInstalled): return "Re-check"
        case .crashed, .failed: return "Retry"
        case .unavailable(.disabled), .pausedUntrusted, .starting, .running, nil: return nil
        }
    }

    /// The settings pane's one-line status for a server.
    static func settingsStatus(
        for config: PCodeLSPServerConfig, resolution: PCodeLSPResolution?, builtIn: PCodeLSPRegistry = .builtIn
    ) -> String {
        switch resolution {
        case nil, .checking?:
            return "Checking…"
        case .found(let path)?:
            return "Using \((path as NSString).abbreviatingWithTildeInPath)"
        case .unavailable(.disabled)?:
            return "Off"
        case .unavailable(.notInstalled(let names))?:
            let looked = names.joined(separator: ", ")
            return "Not found (\(looked)) — \(installAdvice(for: config, builtIn: builtIn))"
        }
    }
}

/// Where a server's launch command resolves, for the settings pane.
enum PCodeLSPResolution: Equatable, Sendable {
    case checking
    case found(String)
    case unavailable(PCodeLSPUnavailable)
}

/// Servers whose editor hint the user closed, saved in user defaults. Resetting the
/// server in Settings shows its hint again.
@MainActor
final class PCodeLSPHintDismissals: ObservableObject {
    static let shared = PCodeLSPHintDismissals()
    static let defaultsKey = "PCodeLSPDismissedHints"

    @Published private(set) var serverIDs: Set<String>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        serverIDs = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func dismiss(_ serverID: String) {
        guard serverIDs.insert(serverID).inserted else { return }
        save()
    }

    func restore(_ serverID: String) {
        guard serverIDs.remove(serverID) != nil else { return }
        save()
    }

    func isDismissed(_ serverID: String) -> Bool {
        serverIDs.contains(serverID)
    }

    private func save() {
        defaults.set(serverIDs.sorted(), forKey: Self.defaultsKey)
    }
}

/// A quiet strip over the Files editor when the active file's language server is missing
/// or keeps crashing: what's wrong, how to fix it, a link to Settings, and a close button.
/// Renders nothing (not even its divider) otherwise.
struct PCodeLSPHintStrip: View {
    @ObservedObject var lsp: PCodeLSPManager
    @ObservedObject var dismissals: PCodeLSPHintDismissals = .shared
    let path: String?

    var body: some View {
        if let path, let config = lsp.registry.server(forPath: path), !dismissals.isDismissed(config.id),
           let status = lsp.status(forPath: path),
           let message = PCodeLSPHint.editorMessage(for: config, status: status) {
            VStack(spacing: 0) {
                strip(
                    message: message,
                    retryTitle: PCodeLSPHint.retryTitle(for: status),
                    path: path,
                    serverID: config.id
                )
                Divider().opacity(0.5)
            }
        }
    }

    private func strip(message: String, retryTitle: String?, path: String, serverID: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .help(message)
            Spacer(minLength: 4)
            if let retryTitle {
                Button(retryTitle) {
                    lsp.retryServer(forPath: path)
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
            Button("Settings") {
                PCodeSettingsController.shared.show(tab: PCodeLSPSettingsPane.tab)
            }
            .buttonStyle(.link)
            .font(.system(size: 11))
            Button {
                dismissals.dismiss(serverID)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Don't show this again (Reset in Settings brings it back)")
            .accessibilityLabel("Dismiss language server hint")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.035))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Language server hint")
    }
}

/// A small "gopls ●" at the end of the open-file tabs while the active file's language
/// server is running. Renders nothing otherwise.
struct PCodeLSPStatusBadge: View {
    @ObservedObject var lsp: PCodeLSPManager
    let path: String?

    var body: some View {
        if let path, case .running(let serverName) = lsp.status(forPath: path) {
            HStack(spacing: 4) {
                Text(serverName)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Circle()
                    .fill(Color.green.opacity(0.75))
                    .frame(width: 5, height: 5)
            }
            .padding(.horizontal, 8)
            .fixedSize()
            .help("\(serverName) is running: completions and ⌘-click jump to definition")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Language server \(serverName) running")
        }
    }
}
