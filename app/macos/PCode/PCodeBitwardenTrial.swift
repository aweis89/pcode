import AppKit
import CryptoKit
import SwiftUI
import WebKit

/// One temporary browser window. This store never enters the workspace, restore
/// registry or agent tab list. Only the verified package is loaded, not a folder
/// of user extensions, and the normal browser extension switch is independent.
@available(macOS 15.4, *)
@MainActor
final class PCodeBitwardenSession {
    static let version = "2026.11.1"
    static let release = URL(string: "https://github.com/bitwarden/clients/releases/download/browser-v\(version)/bit-dist-firefox-\(version).zip")!
    private nonisolated static let digest = "a3f23b7c8677f7d6a014407e913448e52ca10e638955918fa6395a48dd87566a"

    let store: PCodeInspectorBrowserStore
    let host: PCodeBrowserExtensionHost
    private let directory: URL
    private let suite: String
    private var closed = false
    private weak var permissionSheet: NSWindow?

    init(prompter: PCodeBrowserExtensionPrompter? = nil) throws {
        let name = "bitwarden-trial-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else { throw CocoaError(.fileWriteUnknown) }
        suite = name
        // Keep executable resources out of the general agent-writable temp tree.
        directory = PCodeBrowserExtensions.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("bitwarden-trials", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let settings = PCodeBrowserSettingsStore(defaults: defaults, bitwardenTrial: true)
        host = PCodeBrowserExtensionHost(directory: nil, persistent: false,
                                         decisions: PCodeBrowserExtensionDecisions(defaults: defaults),
                                         trialStore: settings.bitwardenTrialStore, prompter: { _ in false })
        settings.extensionHost = host
        store = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings,
                                           history: PCodeBrowserHistory(directory: directory.appendingPathComponent("history")))
        store.installedCredentialProviders = []
        if let prompter {
            host.prompter = prompter
        } else {
            host.prompter = { [weak self] request in
                guard let self, self.host.isActive, let window = request.window ?? NSApp.keyWindow,
                      window.isVisible, window.attachedSheet == nil else { return false }
                let alert = PCodeBrowserExtensionPrompt.alert(for: request)
                self.permissionSheet = alert.window
                defer { self.permissionSheet = nil }
                return await withCheckedContinuation { done in
                    alert.beginSheetModal(for: window) { done.resume(returning: $0 == .alertSecondButtonReturn) }
                }
            }
        }
    }

    enum Failure: LocalizedError {
        case package, unavailable, desktopMissing
        var errorDescription: String? {
            switch self {
            case .package: "Could not verify the Bitwarden download. Nothing was loaded."
            case .unavailable: "The trial couldn’t start in an isolated browser."
            case .desktopMissing: "No verified Bitwarden Desktop connector. Open Bitwarden Desktop and enable browser integration, or start without pairing."
            }
        }
    }

    private nonisolated static func unpack(_ data: Data, in directory: URL) throws -> URL {
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else { throw Failure.package }
        let archive = directory.appendingPathComponent("bitwarden.zip")
        try data.write(to: archive)
        return try PCodeBrowserExtensionArchive.unpack(archive, in: directory.appendingPathComponent("unpacked"))
    }

    /// Only issued after verifying the release digest. An installed extension's
    /// manifest ID alone never authorizes a desktop connection.
    struct Pairing {
        let root: URL
        let link: PCodeBitwardenDesktopLink

        fileprivate init(root: URL, link: PCodeBitwardenDesktopLink) {
            self.root = root
            self.link = link
        }
    }

    func load(_ data: Data, desktop: PCodeBitwardenDesktopLink? = nil) async throws {
        guard !closed else { throw Failure.unavailable }
        let directory = directory
        let root = try await Task.detached { try Self.unpack(data, in: directory) }.value
        try Task.checkCancellation()
        guard !closed, let controller = store.activeTab.webView.configuration.webExtensionController else { throw Failure.unavailable }
        let pairing = desktop.map { Pairing(root: root, link: $0) }
        _ = try await host.load(root, into: controller, identifier: "bitwarden-trial", pairing: pairing)
    }

    func cancel() {
        host.deactivate()
        if let sheet = permissionSheet { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        cancel()
        store.teardown()
        host.removeController(for: PCodeBrowserProfile.defaultID)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@available(macOS 15.4, *)
@MainActor
final class PCodeBitwardenTrial: ObservableObject {
    static let shared = PCodeBitwardenTrial()
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var controller: PCodeBrowserWindowController?
    private var session: PCodeBitwardenSession?
    private var preparing: PCodeBitwardenSession?
    private var startTask: Task<Void, Never>?
    private var termination: NSObjectProtocol?

    private init() {
        termination = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    var allowed: Bool { PCodeModelAccess.shared.mode == .off && DebugSocket.shared == nil }

    func open(pairDesktop: Bool = false) {
        guard allowed, !busy else { return }
        if let controller {
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        error = nil
        busy = true
        startTask = Task {
            defer { busy = false; startTask = nil }
            do {
                if pairDesktop {
                    let registered = await Task.detached { PCodeBitwardenDesktop.isRegistered() }.value
                    guard registered else { throw PCodeBitwardenSession.Failure.desktopMissing }
                    try Task.checkCancellation()
                }
                let client = URLSession(configuration: .ephemeral)
                defer { client.invalidateAndCancel() }
                let (data, response) = try await client.data(from: PCodeBitwardenSession.release)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw PCodeBitwardenSession.Failure.package }
                try Task.checkCancellation()
                guard allowed else { return }
                let trial = try PCodeBitwardenSession()
                preparing = trial
                defer {
                    preparing = nil
                    if session !== trial { trial.close() }
                }
                try await trial.load(data, desktop: pairDesktop ? PCodeBitwardenDesktopLink() : nil)
                try Task.checkCancellation()
                guard allowed, let workspace = PCodeWorkspaceController.existing?.workspace else { throw PCodeBitwardenSession.Failure.unavailable }
                let window = PCodeBrowserWindowController(store: trial.store, ghostty: workspace.ghostty) { _ in
                    PCodeBitwardenTrial.shared.end()
                }
                session = trial
                controller = window
                window.present(cascadingFrom: NSApp.keyWindow)
            } catch {
                guard !Task.isCancelled, (error as? CocoaError)?.code != .userCancelled else { return }
                self.error = (error as? PCodeBitwardenSession.Failure)?.errorDescription
                    ?? "Couldn’t start Bitwarden. Check your network connection and try again."
            }
        }
    }

    func end() {
        startTask?.cancel()
        preparing?.cancel()
        session?.close()
        controller?.closeProgrammatically()
        controller = nil
        session = nil
    }
}

@available(macOS 15.4, *)
struct PCodeBitwardenDesktopStatus: View {
    @ObservedObject var link: PCodeBitwardenDesktopLink

    var body: some View {
        Label(link.state.rawValue, systemImage: "touchid")
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("This reports the desktop connection, not vault unlock. Enable biometrics in the extension after signing in.")
    }
}

@available(macOS 15.4, *)
struct PCodeBitwardenTrialSetting: View {
    @ObservedObject private var trial = PCodeBitwardenTrial.shared
    @ObservedObject private var access = PCodeModelAccess.shared
    @State private var pairDesktop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                Button(trial.controller == nil ? "Start trial…" : "Show window") {
                    trial.open(pairDesktop: pairDesktop)
                    pairDesktop = false
                }
                .disabled(!trial.allowed || trial.busy)
                if trial.busy || trial.controller != nil {
                    Button(trial.busy ? "Cancel" : "End trial") { trial.end() }
                }
            } label: {
                Text("Bitwarden extension (experimental)")
            }
            Group {
                if access.mode != .off || !trial.allowed {
                    Text("Set Settings → General → Model access to Pcode to Off and close any debug socket. Enabling model access ends the trial.")
                } else {
                    Text("Downloads and verifies Bitwarden’s Firefox ZIP (\(PCodeBitwardenSession.version)), then adapts it for WebKit. Use a test vault first. The extension can read pages and use the clipboard. Closing the window or enabling Model Access ends the session.")
                    if !trial.busy && trial.controller == nil {
                        Toggle("Allow Bitwarden Desktop pairing for this trial", isOn: $pairDesktop)
                            .toggleStyle(.checkbox)
                            .foregroundStyle(.primary)
                        Text("For Touch ID, enable browser integration in Bitwarden Desktop and biometrics in the extension. Sign in first. Pairing shares unlock data with Desktop. No agents or native Fill.")
                    }
                }
            }
            .foregroundStyle(.secondary)
            .font(.callout)
            if trial.busy { ProgressView("Preparing Bitwarden…").controlSize(.small) }
            if let error = trial.error { Text(error).foregroundStyle(.red) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
