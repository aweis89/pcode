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
    /// A single verified background page owns lock state and the Desktop link.
    /// Website views have independent lifetimes; only the last release unloads it.
    @MainActor
    final class Vault {
        let host: PCodeBrowserExtensionHost
        let directory: URL
        let data: WKWebsiteDataStore
        weak var permissionSheet: NSWindow?
        var users = 0
        var loaded = false
        // Page review markers survive removal and failed installs. They cannot
        // authorize another profile to join this running extension context.
        private var grants: [UUID: Sites] = [:]

        func permits(_ sites: Sites) -> Bool {
            guard let grant = grants[sites.id] else { return false }
            return grant.settings === sites.settings && grant.data === sites.data && grant.scoped == sites.scoped && sites.valid
        }

        func authorize(_ sites: Sites, confirm: () -> Bool) -> Bool {
            if permits(sites) { return true }
            guard loaded, sites.valid, confirm(), sites.valid, host.isActive, users > 0 else { return false }
            grants[sites.id] = sites
            return true
        }

        init(host: PCodeBrowserExtensionHost, directory: URL, data: WKWebsiteDataStore) {
            self.host = host
            self.directory = directory
            self.data = data
        }
    }
    let vault: Vault
    var host: PCodeBrowserExtensionHost { vault.host }
    private let suite: String
    private var closed = false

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
            start = Self.startPage(tab.committedURL)
            scoped = true
        }

        static func eligible(_ tab: PCodeBrowserTab) -> Bool {
            !tab.isClosed && !tab.isBusyForExtensionMutation && tab.activeAgentBlockReasons.isEmpty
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
            start = Self.startPage(tab.committedURL)
        }

        /// The page the user explicitly opened Bitwarden (or chose Done) on, reloaded as a
        /// plain GET: the same as pressing reload. Only HTTPS, and never a URL carrying
        /// credentials in its userinfo.
        static func startPage(_ url: URL?) -> URL? {
            guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
                  parts.user == nil, parts.password == nil else { return nil }
            return url
        }
    }

    private var accessObservation: AnyCancellable?
    var onAccessRevoked: (() -> Void)?
    let sites: Sites?

    init(profile: UUID? = nil, sites: Sites? = nil, sharing existing: Vault? = nil, prompter: PCodeBrowserExtensionPrompter? = nil) throws {
        if let sites {
            guard let profile, profile != sites.id, sites.valid else { throw Failure.access }
        }
        self.sites = sites
        self.profile = profile
        let name = "bitwarden-trial-\(UUID().uuidString)"
        suite = profile.map(Self.domain) ?? name
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        let settings = PCodeBrowserSettingsStore(defaults: defaults, isolatedBitwarden: true,
                                                 bitwardenProfile: profile, protectedSites: sites?.data,
                                                 sharedVault: existing?.data)
        if let existing {
            guard let profile, existing.data.identifier == profile, existing.loaded, existing.host.isActive,
                  existing.users > 0, sites.map(existing.permits) ?? true, prompter == nil else { throw Failure.access }
            vault = existing
        } else {
            let directory = PCodeBrowserExtensions.defaultDirectory.deletingLastPathComponent()
                .appendingPathComponent("bitwarden-trials", isDirectory: true).appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard let data = settings.bitwardenStore else { throw Failure.access }
            let host = PCodeBrowserExtensionHost(directory: nil, persistent: profile != nil,
                                                 decisions: PCodeBrowserExtensionDecisions(defaults: defaults),
                                                 isolatedStore: data, sites: sites, prompter: { _ in false })
            vault = Vault(host: host, directory: directory, data: data)
        }
        vault.users += 1
        let host = vault.host
        host.protectedStores[ObjectIdentifier(settings)] = sites?.data ?? vault.data
        settings.extensionHost = host
        store = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings,
                                           history: PCodeBrowserHistory(directory: vault.directory.appendingPathComponent(name)))
        store.installedCredentialProviders = []
        if let sites {
            accessObservation = sites.settings.observeAgentAccess(sites.id, expected: sites.scoped) { [weak self] in
                guard let self else { return }
                self.close()
                self.onAccessRevoked?()
            }
        }
        guard existing == nil else { return }
        if let prompter {
            host.prompter = prompter
        } else {
            host.prompter = { [weak vault] request in
                guard let vault, vault.host.isActive, let window = request.window ?? NSApp.keyWindow,
                      window.isVisible, window.attachedSheet == nil else { return false }
                let alert = PCodeBrowserExtensionPrompt.alert(for: request)
                vault.permissionSheet = alert.window
                defer { vault.permissionSheet = nil }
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
        guard !closed, !vault.loaded else { throw Failure.unavailable }
        let directory = vault.directory
        let root = try await Task.detached { try Self.unpack(data, in: directory) }.value
        try Task.checkCancellation()
        guard !closed, let controller = store.activeTab.webView.configuration.webExtensionController else { throw Failure.unavailable }
        let pairing = desktop.map { Pairing(root: root, link: $0) }
        let context = try await host.load(root, into: controller, identifier: "bitwarden-trial", pairing: pairing)
        vault.loaded = true
        // host.load just checked the verified package's profile-specific fingerprint.
        if let sites, !vault.authorize(sites, confirm: { true }) { throw Failure.access }
        // Only this verified load can provide a runtime pairing capability. An
        // extension with the same name or manifest ID must never qualify.
        if profile != nil, desktop == nil, let requestDesktop {
            host.requestPairing = { [weak context, weak vault] requester in
                guard requester === context, let vault, vault.host.isActive,
                      let link = await requestDesktop(), vault.host.isActive else { return nil }
                return Pairing(root: root, link: link)
            }
        }
    }

    func cancel() {
        guard vault.users <= 1 else { return }
        host.deactivate()
        if let sheet = vault.permissionSheet { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        accessObservation = nil
        host.protectedStores[ObjectIdentifier(store.settings)] = nil
        store.teardown()
        vault.users -= 1
        guard vault.users == 0 else { return }
        cancel()
        host.removeController(for: PCodeBrowserProfile.defaultID, forgetPermissions: profile == nil)
        if profile == nil { UserDefaults.standard.removePersistentDomain(forName: suite) }
        try? FileManager.default.removeItem(at: vault.directory)
    }
}

@available(macOS 15.4, *)
@MainActor
final class PCodeBitwardenBrowser: ObservableObject {
    static let shared = PCodeBitwardenBrowser()
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @MainActor
    private final class Slot {
        weak var source: PCodeBrowserTab?
        let serial: Int
        let settings: PCodeBrowserSettingsStore
        let manual: Bool
        var session: PCodeBitwardenSession?
        init(_ source: PCodeBrowserTab, manual: Bool) {
            self.source = source
            serial = source.documentSerial
            settings = source.settings
            self.manual = manual
        }
    }
    @Published private var slots: [UUID: Slot] = [:]
    private var starting: UUID?
    private var vault: PCodeBitwardenSession.Vault? { slots.values.compactMap { $0.session?.vault }.first }
    var hasProtectedTabs: Bool { !slots.isEmpty }
    private var loginID: UUID? { login?.sourceID }
    var loginSession: PCodeBitwardenSession? { loginID.flatMap { slots[$0]?.session } }

    func inlineStore(for tab: PCodeBrowserTab) -> PCodeInspectorBrowserStore? {
        guard !tab.isClosed, let slot = slots[tab.id], slot.source === tab else { return nil }
        return slot.session?.store ?? (loginID == tab.id ? reviewBrowser : nil)
    }

    func session(for store: PCodeInspectorBrowserStore) -> PCodeBitwardenSession? {
        slots.values.first { $0.session?.store === store }?.session
    }

    @Published private(set) var login: PCodeBrowserAuthHandoff?

    @Published private(set) var reviewBrowser: PCodeInspectorBrowserStore?

    func openLogin(_ boundary: PCodeBrowserAuthHandoff, share: Bool = false) {
        pruneClosedSlots()
        guard boundary.current, !boundary.acting, login == nil || login === boundary, allowed, !busy, starting == nil,
              loginSession == nil, reviewBrowser == nil,
              let profileID, let source = boundary.source else { return }
        let running = vault
        let asked = share && !boundary.scoped
        if asked {
            let alert = NSAlert()
            alert.messageText = "Use this profile with Bitwarden?"
            alert.informativeText = "Use this profile’s cookies and sign-ins. The shared Bitwarden extension can read protected pages and use the clipboard. Agent control stays on, but every page will require approval, even if you remove Bitwarden."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Use This Profile")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        guard boundary.current, !boundary.acting, login == nil || login === boundary, allowed, !busy, starting == nil,
              inlineStore(for: source) == nil else { return }
        let sites = share ? PCodeBitwardenSession.Sites(sharing: source) : nil
        guard !share || sites != nil else {
            error = "Wait for other browser actions to finish, then try again or sign in separately."
            return
        }
        if let sites, let running {
            guard authorize(sites, in: running, confirmed: asked), boundary.current, allowed, !busy,
                  login == nil || login === boundary, inlineStore(for: source) == nil else { return }
        }
        bind(boundary)
        open(from: source, pairDesktop: paired, profile: profileID, sites: sites, rememberSites: share)
    }

    private func authorize(_ sites: PCodeBitwardenSession.Sites, in running: PCodeBitwardenSession.Vault, confirmed: Bool) -> Bool {
        let granted = running.authorize(sites) {
            if confirmed { return true }
            let alert = NSAlert()
            alert.messageText = "Use Bitwarden with “\(sites.name)”?"
            alert.informativeText = "The shared Bitwarden extension can read protected pages in this profile, use its website sessions and access the shared clipboard."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Use This Profile")
            return alert.runModal() == .alertSecondButtonReturn
        }
        return granted && vault === running
    }

    private func bind(_ boundary: PCodeBrowserAuthHandoff) {
        guard let source = boundary.source else { return }
        if slots[source.id] == nil { slots[source.id] = Slot(source, manual: false) }
        let id = source.id
        login = boundary
        boundary.onStop = { [weak self, weak boundary] in
            if let self, let boundary, self.login === boundary { self.end(sourceID: id) }
        }
    }

    /// Detach this tab from the extension controller before creating a fresh, unrelated
    /// WebView. Only website data crosses this transition, never DOM or tab history.
    func openReview(_ boundary: PCodeBrowserAuthHandoff, url: URL) {
        pruneClosedSlots()
        guard allowed, !busy, boundary.current, login == nil || login === boundary, reviewBrowser == nil,
              let source = boundary.source, source.settings.requiresPageApproval(source.historyProfileID),
              loginSession == nil || (login === boundary && loginSession?.sites?.scoped == true),
              let clean = boundary.makeReviewBrowser(at: url) else { return }
        if loginSession?.store.activeTab === pendingPopup { pendingPopup = nil }
        loginSession?.close()
        slots[source.id]?.session = nil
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

    // A split shares one key window. Only the latest shield may auto-present.
    private(set) weak var pendingPopup: PCodeBrowserTab?
    func cancelPendingPopup() { pendingPopup = nil }

    /// The shield was clicked before the profile was on screen. Present the real
    /// action only once its original tab has a window to anchor the popup to.
    func presentRequestedPopup(in store: PCodeInspectorBrowserStore) async {
        guard let tab = pendingPopup, tab === store.activeTab,
              let slot = slots.values.first(where: { $0.session?.store === store }) else { return }
        defer { if pendingPopup === tab { pendingPopup = nil } }
        // Give the initial site a chance to commit for matching logins, but
        // still open the vault when a slow or failed navigation hasn't committed.
        for attempt in 0...40 {
            guard !Task.isCancelled, pendingPopup === tab, store === slot.session?.store, store.activeTab === tab, allowed else { return }
            if tab.webView.window?.isKeyWindow == true, !tab.extensionActions.isEmpty,
               (slot.session?.sites?.start == nil && slot.manual) || tab.committedURL != nil || attempt == 40 {
                PCodeBitwardenToolbar.showPopup(for: tab)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
    @Published private(set) var profileID = UserDefaults.standard.string(forKey: "BitwardenProfileID").flatMap(UUID.init(uuidString:))
    @Published var paired = UserDefaults.standard.bool(forKey: "BitwardenProfileDesktop") {
        didSet {
            UserDefaults.standard.set(paired, forKey: "BitwardenProfileDesktop")
            if !paired, let profileID {
                if hasProtectedTabs || preparing?.profile != nil { end() }
                UserDefaults.standard.removePersistentDomain(forName: PCodeBitwardenSession.domain(profileID))
            }
        }
    }
    private static var cache: URL {
        PCodeBrowserExtensions.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("bitwarden-\(PCodeBitwardenSession.version).zip")
    }

    private static let sitesKey = "BitwardenWebsiteProfile"
    @Published private(set) var websiteChoice = UserDefaults.standard.string(forKey: sitesKey)

    func resetWebsiteChoice() {
        guard !busy else { return }
        if hasProtectedTabs { end() }
        UserDefaults.standard.removeObject(forKey: Self.sitesKey)
        websiteChoice = nil
    }

    func openProfile(from tab: PCodeBrowserTab) {
        pruneClosedSlots()
        guard !busy, inlineStore(for: tab) == nil, !tab.isClosed, !tab.settings.isBitwardenIsolated,
              let source = tab.settings.profile(id: tab.historyProfileID) else { return }
        if let boundary = tab.settings.loginBoundary, boundary.source === tab {
            openLogin(boundary, share: true)
            return
        }
        // A legacy separate-session preference is not consent to share cookies.
        let ask = source.id.uuidString != websiteChoice || (source.allowAgent && !tab.settings.requiresPageApproval(source.id))
        let running = vault
        let asked = !allowed || profileID == nil || error != nil || ask
        if asked {
            let alert = NSAlert()
            alert.messageText = allowed ? "Use Bitwarden with “\(source.name)”?" : "Bitwarden requires Model Access off"
            guard allowed else {
                alert.informativeText = "Turn off Settings → General → Model access to Pcode and close any debug socket before opening Bitwarden."
                alert.runModal()
                return
            }
            var detail = "Sign in here using the “\(source.name)” profile. Website logins stay in this profile. The same Bitwarden extension can read protected pages across profiles and use the shared clipboard."
            if source.allowAgent {
                detail += " Agents pause during sign-in and will need your approval for each page in this profile from now on, even after removing Bitwarden."
            }
            alert.informativeText = [error, detail].compactMap { $0 }.joined(separator: "\n\n")
            let checkbox = NSButton(checkboxWithTitle: "Allow Bitwarden Desktop pairing for Touch ID", target: nil, action: nil)
            checkbox.state = paired ? .on : .off
            checkbox.sizeToFit()
            if !hasProtectedTabs { alert.accessoryView = checkbox }
            alert.addButton(withTitle: "Use This Profile")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            if !hasProtectedTabs, paired != (checkbox.state == .on) { paired = checkbox.state == .on }
        }
        guard allowed, !busy, inlineStore(for: tab) == nil, tab.historyProfileID == source.id,
              tab.settings.profile(id: source.id)?.allowAgent == source.allowAgent,
              let sites = source.allowAgent ? PCodeBitwardenSession.Sites(sharing: tab) : PCodeBitwardenSession.Sites(tab) else {
            let alert = NSAlert()
            alert.messageText = PCodeBitwardenSession.Failure.access.localizedDescription
            alert.runModal()
            return
        }
        if let running, !authorize(sites, in: running, confirmed: asked) { return }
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
        pruneClosedSlots()
        guard !busy, starting == nil, !tab.isClosed, !tab.settings.isBitwardenIsolated,
              tab.settings.loginBoundary?.acting != true else { return false }
        if login?.source !== tab {
            guard slots[tab.id] == nil, PCodeBitwardenSession.Sites.eligible(tab) else { return false }
            slots[tab.id] = Slot(tab, manual: true)
            tab.settings.setManualSignIn(true, source: tab.id)
        } else if login?.current != true { return false }
        starting = tab.id
        return true
    }

    func mount(_ trial: PCodeBitwardenSession) throws {
        guard let id = starting, let slot = slots[id], let source = slot.source,
              !source.isClosed, source.documentSerial == slot.serial, source.settings.loginPaused,
              trial.profile != nil, inlineStore(for: source) == nil, vault == nil || vault === trial.vault,
              slot.manual || login?.current == true else { throw PCodeBitwardenSession.Failure.access }
        if let sites = trial.sites {
            guard sites.valid, sites.settings === source.settings, sites.id == source.historyProfileID,
                  sites.data === source.dataStore else { throw PCodeBitwardenSession.Failure.access }
        } else if slot.manual {
            throw PCodeBitwardenSession.Failure.access
        }
        if !slot.manual { login?.destination = trial.store }
        // A manual sign-in reopens the user's own page. An agent pause starts at the
        // requested origin, so an agent never picks the exact URL the vault view loads.
        let url = slot.manual ? trial.sites?.start : login?.origin
        if let url { trial.store.activeTab.open(url) }
        pendingPopup = trial.store.activeTab
        slot.session = trial
        starting = nil
        objectWillChange.send()
    }

    private func remember(_ sites: PCodeBitwardenSession.Sites?) {
        websiteChoice = sites?.id.uuidString ?? "separate"
        UserDefaults.standard.set(websiteChoice, forKey: Self.sitesKey)
    }

    private func open(from tab: PCodeBrowserTab, pairDesktop: Bool, profile: UUID,
                      sites: PCodeBitwardenSession.Sites?, rememberSites: Bool) {
        guard allowed, beginSignIn(from: tab) else { return }
        error = nil
        let id = tab.id
        if let vault {
            do {
                let trial = try PCodeBitwardenSession(profile: profile, sites: sites, sharing: vault)
                trial.onAccessRevoked = { [weak self] in self?.end(sourceID: id) }
                defer { if slots[id]?.session !== trial { trial.close() } }
                try mount(trial)
                if rememberSites { remember(sites) }
            } catch {
                self.error = PCodeBitwardenSession.Failure.access.localizedDescription
                end(sourceID: id)
            }
            return
        }
        busy = true
        startTask = Task {
            defer {
                busy = false
                startTask = nil
                if slots[id]?.session == nil { end(sourceID: id) }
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
                trial.onAccessRevoked = { [weak browser = self] in browser?.end(sourceID: id) }
                defer {
                    preparing = nil
                    if slots[id]?.session !== trial { trial.close() }
                }
                try await trial.load(data, desktop: pairDesktop ? PCodeBitwardenDesktopLink() : nil) { [weak self, weak runtime = trial.vault] in
                    let registered = await Task.detached { PCodeBitwardenDesktop.isRegistered() }.value
                    guard let self, let runtime, self.vault === runtime, self.allowed, runtime.host.isActive else { return nil }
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
                if rememberSites { remember(sites) }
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

    /// Only an explicit Done navigates the original tab, which an agent may reach. A manual
    /// sign-in returns to the page the user ended on in the protected view, but only on the
    /// starting site and without its query or fragment, where callbacks carry tokens. An agent
    /// pause returns to the requested origin.
    func finish(in store: PCodeInspectorBrowserStore) {
        pruneClosedSlots()
        guard let (id, slot) = slots.first(where: { $0.value.session?.store === store || (!$0.value.manual && reviewBrowser === store) }) else { return }
        let tab = slot.source
        let sites = slot.session?.sites
        // The first tab is the site's own; later ones are popups such as an SSO window.
        let ended = slot.manual ? Self.returnPage(store.tabs.first?.committedURL, start: sites?.start) : nil
        let root = ended ?? (slot.manual ? nil : login?.origin) ?? sites?.start
        let shared = sites?.valid == true || reviewBrowser === store
        if !slot.manual { login?.stop(declined: true) }
        end(sourceID: id)
        guard shared, let tab, !tab.isClosed, tab.documentSerial == slot.serial, let root else { return }
        tab.open(root)
    }

    static func returnPage(_ url: URL?, start: URL?) -> URL? {
        guard let url = PCodeBitwardenSession.Sites.startPage(url), let start,
              PCodeBrowserAuthHandoff.root(url) == PCodeBrowserAuthHandoff.root(start),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    private func pruneClosedSlots() {
        let stale = slots.compactMap { id, slot in
            (slot.source == nil || slot.source?.isClosed == true) ? id : nil
        }
        for id in stale { end(sourceID: id) }
    }

    func end(sourceID id: UUID) {
        guard let slot = slots.removeValue(forKey: id) else { return }
        if starting == id {
            starting = nil
            startTask?.cancel()
            preparing?.cancel()
        }
        if !slot.manual {
            let boundary = login
            login = nil
            reviewBrowser?.teardown()
            reviewBrowser = nil
            boundary?.stop()
        }
        if slot.session?.store.activeTab === pendingPopup { pendingPopup = nil }
        slot.session?.close()
        slot.session = nil
        if slot.manual { slot.settings.setManualSignIn(false, source: id) }
    }

    func end() {
        for id in Array(slots.keys) { end(sourceID: id) }
    }
}
