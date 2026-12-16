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
            case .access: "Finish pending browser actions and try again in a regular profile."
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

    func load(_ data: Data, desktop: PCodeBitwardenDesktopLink? = nil,
              requestDesktop: (@MainActor () async -> PCodeBitwardenDesktopLink?)? = nil) async throws {
        guard !closed else { throw Failure.unavailable }
        let directory = directory
        let root = try await Task.detached { try Self.unpack(data, in: directory) }.value
        try Task.checkCancellation()
        guard !closed, let controller = store.activeTab.webView.configuration.webExtensionController else { throw Failure.unavailable }
        let pairing = desktop.map { Pairing(root: root, link: $0) }
        let context = try await host.load(root, into: controller, identifier: "bitwarden-trial", pairing: pairing)
        // Only this verified load can provide a runtime pairing capability. An
        // extension with the same name or manifest ID must never qualify.
        if profile != nil, desktop == nil, let requestDesktop {
            host.requestPairing = { [weak context, weak self] requester in
                guard requester === context, let self, !self.closed,
                      let link = await requestDesktop(), !self.closed else { return nil }
                return Pairing(root: root, link: link)
            }
        }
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
    private(set) weak var source: PCodeBrowserTab?
    private var sourceSerial = 0
    private var manualSettings: PCodeBrowserSettingsStore?

    func inlineStore(for tab: PCodeBrowserTab) -> PCodeInspectorBrowserStore? {
        source === tab && !tab.isClosed ? embedded : nil
    }
    @Published private(set) var session: PCodeBitwardenSession?
    private var pendingPopup: UUID?
    @Published private(set) var login: PCodeBrowserAuthHandoff?

    @Published private(set) var reviewBrowser: PCodeInspectorBrowserStore?

    func openLogin(_ boundary: PCodeBrowserAuthHandoff, share: Bool = false) {
        guard boundary.current, allowed, !busy, session == nil, reviewBrowser == nil,
              let profileID, let source = boundary.source else { return }
        if share && !boundary.scoped {
            let alert = NSAlert()
            alert.messageText = "Use this profile with Bitwarden?"
            alert.informativeText = "Use the profile’s cookies and sign-ins. Agent control stays on, but every page will require your approval from now on, even if you remove Bitwarden."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Use This Profile")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        guard boundary.current, allowed, !busy, embedded == nil else { return }
        let sites = share ? PCodeBitwardenSession.Sites(sharing: source) : nil
        guard !share || sites != nil else {
            error = "Wait for other browser actions to finish, then try again or sign in separately."
            return
        }
        bind(boundary)
        open(from: source, pairDesktop: paired, profile: profileID, sites: sites, rememberSites: share)
    }

    private func bind(_ boundary: PCodeBrowserAuthHandoff) {
        if source == nil { sourceSerial = boundary.source?.documentSerial ?? 0 }
        source = boundary.source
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
    }

    /// Expired login in the extension-free review. Discard the whole document
    /// and its references; return to explicit sign-in without releasing the pause.
    func retryLogin(_ boundary: PCodeBrowserAuthHandoff) {
        guard login === boundary, boundary.current, !busy, !boundary.checking,
              let reviewBrowser, boundary.destination === reviewBrowser else { return }
        boundary.pauseReview()
        boundary.destination = nil
        self.reviewBrowser = nil
        reviewBrowser.teardown()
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

    func openProfile(from tab: PCodeBrowserTab) {
        guard !busy, embedded == nil, !tab.isClosed, !tab.settings.isBitwardenIsolated,
              let source = tab.settings.profile(id: tab.historyProfileID) else { return }
        if let boundary = tab.settings.loginBoundary {
            if boundary.source === tab { openLogin(boundary, share: true) }
            return
        }
        // A legacy separate-session preference is not consent to share cookies.
        let ask = source.id.uuidString != websiteChoice || (source.allowAgent && !tab.settings.requiresPageApproval(source.id))
        if !allowed || profileID == nil || error != nil || ask {
            let alert = NSAlert()
            alert.messageText = allowed ? "Enable Bitwarden?" : "Bitwarden requires Model Access off"
            guard allowed else {
                alert.informativeText = "Turn off Settings → General → Model access to Pcode and close any debug socket before opening Bitwarden."
                alert.runModal()
                return
            }
            var detail = "Sign in here using the “\(source.name)” profile. Website logins stay in this profile. Bitwarden stays private."
            if source.allowAgent {
                detail += " Agents pause during sign-in and will need your approval for each page in this profile from now on, even after removing Bitwarden."
            }
            alert.informativeText = [error, detail].compactMap { $0 }.joined(separator: "\n\n")
            let checkbox = NSButton(checkboxWithTitle: "Allow Bitwarden Desktop pairing for Touch ID", target: nil, action: nil)
            checkbox.state = paired ? .on : .off
            checkbox.sizeToFit()
            alert.accessoryView = checkbox
            alert.addButton(withTitle: "Use This Profile")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            paired = checkbox.state == .on
        }
        guard allowed, !busy, embedded == nil, !tab.settings.loginPaused,
              let sites = source.allowAgent ? PCodeBitwardenSession.Sites(sharing: tab) : PCodeBitwardenSession.Sites(tab) else {
            let alert = NSAlert()
            alert.messageText = PCodeBitwardenSession.Failure.access.localizedDescription
            alert.runModal()
            return
        }
        open(from: tab, pairDesktop: paired, profile: profileID ?? UUID(), sites: sites, rememberSites: true)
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

    func beginSignIn(from tab: PCodeBrowserTab) -> Bool {
        guard !busy, embedded == nil, source == nil || source === tab, !tab.isClosed,
              !tab.settings.isBitwardenIsolated, !tab.settings.loginPaused || login?.current == true else { return false }
        source = tab
        sourceSerial = tab.documentSerial
        if login == nil {
            manualSettings = tab.settings
            tab.settings.setManualSignIn(true)
        }
        return true
    }

    func mount(_ trial: PCodeBitwardenSession) throws {
        guard let source, !source.isClosed, source.documentSerial == sourceSerial,
              source.settings.loginPaused, trial.profile != nil, embedded == nil,
              login?.current != false else { throw PCodeBitwardenSession.Failure.access }
        if let sites = trial.sites {
            guard sites.valid, sites.settings === source.settings, sites.id == source.historyProfileID,
                  sites.data === source.dataStore else { throw PCodeBitwardenSession.Failure.access }
        } else if login == nil {
            throw PCodeBitwardenSession.Failure.access
        }
        login?.destination = trial.store
        if let url = login?.origin ?? trial.sites?.start { trial.store.activeTab.open(url) }
        pendingPopup = trial.store.activeTabID
        session = trial
    }

    private func open(from tab: PCodeBrowserTab, pairDesktop: Bool, profile: UUID,
                      sites: PCodeBitwardenSession.Sites?, rememberSites: Bool) {
        guard allowed, beginSignIn(from: tab) else { return }
        error = nil
        busy = true
        startTask = Task {
            defer {
                busy = false
                startTask = nil
                if session == nil { end() }
            }
            do {
                if pairDesktop {
                    let registered = await Task.detached { PCodeBitwardenDesktop.isRegistered() }.value
                    guard registered else { throw PCodeBitwardenSession.Failure.desktopMissing }
                    try Task.checkCancellation()
                }
                let cache = Self.cache
                let data: Data
                if let cached = await Task.detached(operation: { try? Data(contentsOf: cache) }).value {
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
                try await trial.load(data, desktop: pairDesktop ? PCodeBitwardenDesktopLink() : nil) { [weak self, weak trial] in
                    let registered = await Task.detached { PCodeBitwardenDesktop.isRegistered() }.value
                    guard let self, let trial, self.session === trial, self.allowed, trial.host.isActive else { return nil }
                    guard registered else {
                        let alert = NSAlert()
                        alert.messageText = "Bitwarden Desktop isn’t available"
                        alert.informativeText = PCodeBitwardenSession.Failure.desktopMissing.localizedDescription
                        alert.runModal()
                        return nil
                    }
                    self.paired = true
                    return PCodeBitwardenDesktopLink()
                }
                try Task.checkCancellation()
                guard allowed else { return }
                try mount(trial)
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
            } catch {
                guard !Task.isCancelled, (error as? CocoaError)?.code != .userCancelled else { return }
                if error as? PCodeBitwardenSession.Failure == .package {
                    try? FileManager.default.removeItem(at: Self.cache)
                }
                self.error = (error as? PCodeBitwardenSession.Failure)?.errorDescription
                    ?? "Couldn’t start Bitwarden. Check your network connection and try again."
                if let message = self.error {
                    let alert = NSAlert()
                    alert.messageText = message
                    alert.runModal()
                }
            }
        }
    }

    /// Only an explicit Done navigates the original tab. Never replay a POST,
    /// an OAuth callback, or a protected page's path, query or fragment.
    func finish() {
        let tab = source
        let sites = session?.sites
        let root = login?.origin ?? sites?.start ?? PCodeBitwardenSession.Sites.siteRoot(embedded?.activeTab.committedURL)
        let shared = sites?.valid == true || reviewBrowser != nil
        let serial = sourceSerial
        end()
        guard shared, let tab, !tab.isClosed, tab.documentSerial == serial, let root else { return }
        tab.open(root)
    }

    func end() {
        source = nil
        let boundary = login
        login = nil
        reviewBrowser?.teardown()
        reviewBrowser = nil
        boundary?.stop()
        pendingPopup = nil
        startTask?.cancel()
        preparing?.cancel()
        session?.close()
        session = nil
        manualSettings?.setManualSignIn(false)
        manualSettings = nil
    }
}
