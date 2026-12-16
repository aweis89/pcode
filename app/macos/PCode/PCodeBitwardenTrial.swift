import AppKit
import Combine
import CryptoKit
import SwiftUI
import WebKit

/// One human-only browser profile (persistent or temporary). This store never enters the workspace, restore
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

    let profile: UUID?
    static func domain(_ id: UUID) -> String { "bitwarden-profile-\(id.uuidString)" }

    /// A website session is not a tab transfer. No scripts, history, opener,
    /// device permissions or agent grants come along with the website store.
    @MainActor
    struct Sites {
        let settings: PCodeBrowserSettingsStore
        let id: UUID
        var name: String { settings.profile(id: id)?.name ?? "Unavailable" }
        let data: WKWebsiteDataStore
        let start: URL?
        let scoped: Bool
        var valid: Bool {
            if scoped {
                return settings.profile(id: id)?.allowAgent == true && settings.requiresPageApproval(id)
                    && data === settings.dataStore(for: id)
            }
            return settings.isHumanOnly(id)
        }

        init?(sharing tab: PCodeBrowserTab) {
            guard tab.settings.loginBoundary?.source === tab || Self.eligible(tab),
                  tab.settings.requirePageApproval(for: tab) else { return nil }
            settings = tab.settings
            id = tab.historyProfileID
            data = tab.dataStore
            start = Self.siteRoot(tab.committedURL)
            scoped = true
        }

        static func eligible(_ tab: PCodeBrowserTab) -> Bool {
            !tab.isClosed && !tab.isBusyForExtensionMutation && !tab.isPausedOrWaiting
                && !tab.settings.isBitwardenIsolated && tab.dataStore.isPersistent
                && tab.settings.profile(id: tab.historyProfileID) != nil
                && tab.settings.dataStore(for: tab.historyProfileID) === tab.dataStore
        }

        init?(_ tab: PCodeBrowserTab) {
            let settings = tab.settings
            let id = tab.historyProfileID
            guard Self.eligible(tab), settings.isHumanOnly(id) else { return nil }
            scoped = false
            self.settings = settings
            self.id = id
            data = tab.dataStore
            start = Self.siteRoot(tab.committedURL)
        }

        /// Do not replay form submissions, callbacks, URL credentials or tokens.
        static func siteRoot(_ url: URL?) -> URL? {
            guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
                  parts.user == nil, parts.password == nil else { return nil }
            parts.path = "/"
            parts.query = nil
            parts.fragment = nil
            return parts.url
        }
    }

    private var accessObservation: AnyCancellable?
    var onAccessRevoked: (() -> Void)?
    let sites: Sites?

    init(profile: UUID? = nil, sites: Sites? = nil, prompter: PCodeBrowserExtensionPrompter? = nil) throws {
        if let sites {
            guard let profile, profile != sites.id, sites.valid else { throw Failure.access }
        }
        self.sites = sites
        self.profile = profile
        let name = "bitwarden-trial-\(UUID().uuidString)"
        suite = profile.map(Self.domain) ?? name
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        // Keep executable resources out of the general agent-writable temp tree.
        directory = PCodeBrowserExtensions.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("bitwarden-trials", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let settings = PCodeBrowserSettingsStore(defaults: defaults, isolatedBitwarden: true,
                                                 bitwardenProfile: profile, protectedSites: sites?.data)
        host = PCodeBrowserExtensionHost(directory: nil, persistent: profile != nil,
                                         decisions: PCodeBrowserExtensionDecisions(defaults: defaults),
                                         isolatedStore: settings.bitwardenStore, sites: sites, prompter: { _ in false })
        settings.extensionHost = host
        store = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings,
                                           history: PCodeBrowserHistory(directory: directory.appendingPathComponent("history")))
        store.installedCredentialProviders = []
        if let sites {
            accessObservation = sites.settings.observeAgentAccess(sites.id, expected: sites.scoped) { [weak self] in
                guard let self else { return }
                self.close()
                self.onAccessRevoked?()
            }
        }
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
        case package, unavailable, desktopMissing, access
        var errorDescription: String? {
            switch self {
            case .access: "Finish pending browser actions and try again in a regular profile, or choose Keep Separate."
            case .package: "Could not verify the Bitwarden download. Nothing was loaded."
            case .unavailable: "Couldn’t open the isolated Bitwarden profile."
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
        accessObservation = nil
        cancel()
        store.teardown()
        host.removeController(for: PCodeBrowserProfile.defaultID, forgetPermissions: profile == nil)
        if profile == nil { UserDefaults.standard.removePersistentDomain(forName: suite) }
        try? FileManager.default.removeItem(at: directory)
    }
}

@available(macOS 15.4, *)
@MainActor
final class PCodeBitwardenBrowser: ObservableObject {
    static let shared = PCodeBitwardenBrowser()
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var controller: PCodeBrowserWindowController?
    @Published private(set) var session: PCodeBitwardenSession?
    private var pendingPopup: UUID?
    @Published private(set) var login: PCodeBrowserAuthHandoff?

    @Published private(set) var reviewBrowser: PCodeInspectorBrowserStore?

    func openLogin(_ boundary: PCodeBrowserAuthHandoff, share: Bool = false) {
        guard boundary.current, allowed, !busy, session == nil, reviewBrowser == nil,
              let profileID, let source = boundary.source else { return }
        let sites = share ? PCodeBitwardenSession.Sites(sharing: source) : nil
        guard !share || sites != nil else {
            error = "Wait for other browser actions to finish, then try again or sign in separately."
            return
        }
        bind(boundary)
        open(pairDesktop: paired, profile: profileID, sites: sites, rememberSites: share)
    }

    private func bind(_ boundary: PCodeBrowserAuthHandoff) {
        login = boundary
        boundary.onStop = { [weak self, weak boundary] in
            if let self, let boundary, self.login === boundary { self.end() }
        }
    }

    /// Tear down the entire extension controller before creating a fresh, unrelated
    /// WebView. Only website data crosses this transition, never DOM or tab history.
    func openReview(_ boundary: PCodeBrowserAuthHandoff, url: URL) {
        guard allowed, !busy, boundary.current, reviewBrowser == nil,
              let source = boundary.source, source.settings.requiresPageApproval(source.historyProfileID),
              session == nil || (login === boundary && session?.sites?.scoped == true),
              let clean = boundary.makeReviewBrowser(at: url) else { return }
        pendingPopup = nil
        session?.close()
        session = nil
        bind(boundary)
        boundary.destination = clean
        reviewBrowser = clean
        clean.activeTab.open(url)
        PCodeWorkspaceController.existing?.workspace.presentGlobalBrowser()
    }

    /// The shield was clicked before the profile was on screen. Present the real
    /// action only once its original tab has a window to anchor the popup to.
    func presentRequestedPopup(in store: PCodeInspectorBrowserStore) async {
        guard let id = pendingPopup, store === embedded else { return }
        defer { if pendingPopup == id { pendingPopup = nil } }
        // Give the initial site a chance to commit for matching logins, but
        // still open the vault when a slow or failed navigation hasn't committed.
        for attempt in 0...40 {
            guard !Task.isCancelled, store === embedded, store.activeTabID == id, allowed else { return }
            let tab = store.activeTab
            if tab.webView.window?.isKeyWindow == true, !tab.extensionActions.isEmpty,
               (session?.sites?.start == nil && login == nil) || tab.committedURL != nil || attempt == 40 {
                PCodeBitwardenToolbar.showPopup(for: tab)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
    var embedded: PCodeInspectorBrowserStore? { reviewBrowser ?? (session?.profile == nil ? nil : session?.store) }
    @Published private(set) var profileID = UserDefaults.standard.string(forKey: "BitwardenProfileID").flatMap(UUID.init(uuidString:))
    @Published var paired = UserDefaults.standard.bool(forKey: "BitwardenProfileDesktop") {
        didSet {
            UserDefaults.standard.set(paired, forKey: "BitwardenProfileDesktop")
            if !paired, let profileID {
                if embedded != nil || preparing?.profile != nil { end() }
                UserDefaults.standard.removePersistentDomain(forName: PCodeBitwardenSession.domain(profileID))
            }
        }
    }
    @Published var pinned = !UserDefaults.standard.bool(forKey: "BitwardenUnpinned") {
        didSet { UserDefaults.standard.set(!pinned, forKey: "BitwardenUnpinned") }
    }
    private static var cache: URL {
        PCodeBrowserExtensions.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("bitwarden-\(PCodeBitwardenSession.version).zip")
    }

    private static let sitesKey = "BitwardenWebsiteProfile"
    @Published private(set) var websiteChoice = UserDefaults.standard.string(forKey: sitesKey)

    func resetWebsiteChoice() {
        guard !busy else { return }
        if embedded != nil { end() }
        UserDefaults.standard.removeObject(forKey: Self.sitesKey)
        websiteChoice = nil
    }

    func openProfile(from tab: PCodeBrowserTab? = nil) {
        guard !busy, embedded == nil else { return }
        if let boundary = tab?.settings.loginBoundary {
            if boundary.source === tab { openLogin(boundary, share: boundary.scoped) }
            return
        }
        if let controller {
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        let source = tab.flatMap { $0.settings.profile(id: $0.historyProfileID) }
        var useSites = source != nil && websiteChoice != "separate"
        let scoped = tab.map { $0.settings.requiresPageApproval($0.historyProfileID) } ?? false
        let ask = useSites && (source?.id.uuidString != websiteChoice || (source?.allowAgent == true && !scoped))
        if !allowed || profileID == nil || error != nil || ask {
            let alert = NSAlert()
            alert.messageText = allowed ? "Enable Bitwarden?" : "Bitwarden requires Model Access off"
            guard allowed else {
                alert.informativeText = "Turn off Settings → General → Model access to Pcode and close any debug socket before opening Bitwarden."
                alert.runModal()
                return
            }
            var detail = "Use Bitwarden to save and fill passwords in Browser."
            if let source, useSites {
                detail = "Use “\(source.name)” cookies and logins in a protected view. Your current tab stays open."
                if source.allowAgent {
                    detail += " Agent control stays on. From now on, agents will need your approval for each page in this profile, even after removing Bitwarden. Bitwarden and its forms stay private."
                }
            }
            alert.informativeText = [error, detail].compactMap { $0 }.joined(separator: "\n\n")
            let checkbox = NSButton(checkboxWithTitle: "Allow Bitwarden Desktop pairing for Touch ID", target: nil, action: nil)
            checkbox.state = paired ? .on : .off
            checkbox.sizeToFit()
            alert.accessoryView = checkbox
            alert.addButton(withTitle: useSites ? "Use This Profile" : "Enable Bitwarden")
            alert.addButton(withTitle: "Cancel")
            if useSites { alert.addButton(withTitle: "Keep Separate") }
            switch alert.runModal() {
            case .alertFirstButtonReturn: break
            case .alertThirdButtonReturn: useSites = false
            default: return
            }
            paired = checkbox.state == .on
        }
        var sites: PCodeBitwardenSession.Sites?
        if useSites, let tab, let source {
            guard allowed, let approved = source.allowAgent ? PCodeBitwardenSession.Sites(sharing: tab) : PCodeBitwardenSession.Sites(tab) else {
                let alert = NSAlert()
                alert.messageText = PCodeBitwardenSession.Failure.access.localizedDescription
                alert.runModal()
                return
            }
            sites = approved
        }
        open(pairDesktop: paired, profile: profileID ?? UUID(), sites: sites, rememberSites: source != nil)
    }

    func removeProfile() {
        guard !busy, let id = profileID else { return }
        end()
        busy = true
        Task {
            defer { busy = false }
            await Self.clearStorage(id)
            UserDefaults.standard.removeObject(forKey: "BitwardenProfileID")
            profileID = nil
            websiteChoice = nil
            UserDefaults.standard.removeObject(forKey: Self.sitesKey)
            paired = false
            pinned = true
            error = nil
            try? FileManager.default.removeItem(at: Self.cache)
        }
    }

    static func clearStorage(_ id: UUID) async {
        let config = WKWebExtensionController.Configuration(identifier: id)
        let data = WKWebsiteDataStore(forIdentifier: id)
        config.defaultWebsiteDataStore = data
        let controller = WKWebExtensionController(configuration: config)
        let types = WKWebExtensionController.allExtensionDataTypes
        let records = await controller.dataRecords(ofTypes: types)
        await controller.removeData(ofTypes: types, from: records)
        await data.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        UserDefaults.standard.removePersistentDomain(forName: PCodeBitwardenSession.domain(id))
    }
    private var preparing: PCodeBitwardenSession?
    private var startTask: Task<Void, Never>?
    private var termination: NSObjectProtocol?

    private init() {
        termination = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    var allowed: Bool { PCodeModelAccess.shared.mode == .off && DebugSocket.shared == nil }

    func open(pairDesktop: Bool = false, profile: UUID? = nil,
              sites: PCodeBitwardenSession.Sites? = nil, rememberSites: Bool = false) {
        guard allowed, !busy, embedded == nil else { return }
        if let controller {
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        error = nil
        busy = true
        startTask = Task {
            defer {
                busy = false
                startTask = nil
                if session == nil { login = nil }
            }
            do {
                if pairDesktop {
                    let registered = await Task.detached { PCodeBitwardenDesktop.isRegistered() }.value
                    guard registered else { throw PCodeBitwardenSession.Failure.desktopMissing }
                    try Task.checkCancellation()
                }
                let cache = Self.cache
                let data: Data
                if profile != nil, let cached = await Task.detached(operation: { try? Data(contentsOf: cache) }).value {
                    data = cached // Session.load checks the release digest on every open.
                } else {
                    let client = URLSession(configuration: .ephemeral)
                    defer { client.invalidateAndCancel() }
                    let download = try await client.data(from: PCodeBitwardenSession.release)
                    guard (download.1 as? HTTPURLResponse)?.statusCode == 200 else { throw PCodeBitwardenSession.Failure.package }
                    data = download.0
                }
                try Task.checkCancellation()
                guard allowed else { return }
                let trial = try PCodeBitwardenSession(profile: profile, sites: sites)
                preparing = trial
                trial.onAccessRevoked = { [weak browser = self] in browser?.end() }
                defer {
                    preparing = nil
                    if session !== trial { trial.close() }
                }
                try await trial.load(data, desktop: pairDesktop ? PCodeBitwardenDesktopLink() : nil)
                try Task.checkCancellation()
                guard allowed, let workspace = PCodeWorkspaceController.existing?.workspace else { throw PCodeBitwardenSession.Failure.unavailable }
                if let profile {
                    if !FileManager.default.fileExists(atPath: cache.path) {
                        try? data.write(to: cache, options: .atomic)
                    }
                    if profileID == nil {
                        UserDefaults.standard.set(profile.uuidString, forKey: "BitwardenProfileID")
                        profileID = profile
                    }
                    if rememberSites {
                        websiteChoice = sites?.id.uuidString ?? "separate"
                        UserDefaults.standard.set(websiteChoice, forKey: Self.sitesKey)
                    }
                    if let login {
                        guard login.current else { return }
                        login.destination = trial.store
                    }
                    if let url = login?.origin ?? sites?.start { trial.store.activeTab.open(url) }
                    pendingPopup = trial.store.activeTabID
                    session = trial
                    workspace.browserPalette = nil
                    workspace.presentGlobalBrowser()
                    return
                }
                let window = PCodeBrowserWindowController(store: trial.store, ghostty: workspace.ghostty) { _ in
                    PCodeBitwardenBrowser.shared.end()
                }
                session = trial
                controller = window
                window.present(cascadingFrom: NSApp.keyWindow)
            } catch {
                guard !Task.isCancelled, (error as? CocoaError)?.code != .userCancelled else { return }
                if profile != nil, error as? PCodeBitwardenSession.Failure == .package {
                    try? FileManager.default.removeItem(at: Self.cache)
                }
                self.error = (error as? PCodeBitwardenSession.Failure)?.errorDescription
                    ?? "Couldn’t start Bitwarden. Check your network connection and try again."
                if profile != nil, let message = self.error {
                    let alert = NSAlert()
                    alert.messageText = message
                    alert.runModal()
                }
            }
        }
    }

    func end() {
        let boundary = login
        login = nil
        reviewBrowser?.teardown()
        reviewBrowser = nil
        boundary?.stop()
        pendingPopup = nil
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
    @ObservedObject private var trial = PCodeBitwardenBrowser.shared
    @ObservedObject private var access = PCodeModelAccess.shared
    @State private var pairDesktop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                Button(trial.controller == nil ? "Start trial…" : "Show window") {
                    trial.open(pairDesktop: pairDesktop)
                    pairDesktop = false
                }
                .disabled(!trial.allowed || trial.busy || trial.embedded != nil)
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
