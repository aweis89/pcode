import AppKit
import Combine
import Foundation
import WebKit

/// `WKWebExtension` support for the browser (macOS 15.4+).
///
/// Off unless turned on in Settings > Browser > Extensions (the spike's hidden
/// `PCodeBrowserExtensionsEnabled` default still counts until the toggle is used). When on,
/// each browser profile gets one `WKWebExtensionController` bound to that profile's website
/// data store, and every unpacked extension (a folder or ZIP with a `manifest.json`) under
/// `~/Library/Application Support/<bundle id>/browser-extensions/<profile id>/` loads into it.
/// Settings installs copies there, unpacking a `.zip`, `.xpi` or `.crx` into a folder
/// (`PCodeBrowserExtensionArchive`); ZIPs left there by older installs still load in place.
/// Catalog downloads require an explicit user action and a pinned digest.
///
/// Permissions: nothing is granted until the user approves it (`PCodeBrowserExtensionDecisions`).
/// An extension asks once, on install or first load, for everything its manifest requires;
/// optional permissions and site access requested later go through the same prompt.
///
/// Agent isolation: a tab with a controller turns on the bridge's private-values mode
/// (`privateValuesJS`), so an editable value the agent didn't type itself, such as a login an
/// extension filled without firing events, never reaches a snapshot or an unmasked screenshot.
/// The controller is never reachable from the agent's tools. Extension popups and background
/// pages are WebKit-owned web views built from the controller's own `webViewConfiguration`,
/// which has none of the tab's script message handlers, so they can't post to the agent bridge;
/// content scripts run in WebKit's per-extension world, never in `agentWorld`. A script an
/// extension injects into the page's main world can reach what any page script can (the
/// console handler, which only feeds diagnostics), nothing more.
///
/// Extension UI injected as ordinary or open-shadow page DOM (say, an inline username
/// menu) is read like page content; extension iframes and closed shadow roots are not.
enum PCodeBrowserExtensions {
    /// The spike's hidden opt-in. Read only while `enabledKey` has never been set.
    static let legacyEnabledKey = "PCodeBrowserExtensionsEnabled"
    static let enabledKey = "PCodeBrowserExtensions.enabled"

    /// How long a restored tab waits for its profile's extensions before loading its page
    /// anyway, so a broken extension can't hold up browsing.
    static let hydrationTimeout: TimeInterval = 3

    /// Extension documents use matchMedia for “System”. Browser chrome follows
    /// the terminal theme instead, and can intentionally disagree with macOS.
    @MainActor
    static func followAppearance(_ view: WKWebView, changes: some Publisher<NSAppearance, Never>) -> AnyCancellable {
        changes.sink { [weak view] appearance in view?.appearance = appearance }
    }

    static func isEnabled(defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: enabledKey) as? Bool) ?? defaults.bool(forKey: legacyEnabledKey)
    }

    nonisolated static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.pcode.terminal")
            .appendingPathComponent("browser-extensions")
    }

    /// Runs in the agent world before `agentBridgeJS`, in every frame. Page scripts can't see or
    /// set it, and the bridge reads it once per document.
    static let privateValuesJS = "Object.defineProperty(window, '__pcodePrivateValues', { value: true });"

    /// User-agent suffix for extension backgrounds, popups, and extension pages (not ordinary
    /// web tabs). Includes `Chrome/` alongside Safari so cross-browser extensions don't assume
    /// Safari.app's native macOS app-extension host is attached (e.g. Bitwarden's `checkSafari()`
    /// enters an infinite `sendNativeMessage("sleep")` loop when it sees a Safari-only UA).
    static var runtimeUserAgentSuffix: String {
        "Chrome/134.0.0.0 \(PCodeBrowserTab.safariUserAgentSuffix)"
    }

    /// Deletes a deleted profile's installed extensions.
    nonisolated static func removeInstalled(in directory: URL?, profileID: UUID) {
        guard let folder = directory?.appendingPathComponent(profileID.uuidString),
              FileManager.default.fileExists(atPath: folder.path) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// The host for a settings store whose defaults opt in, or nil.
    @MainActor
    static func makeHost(defaults: UserDefaults) -> AnyObject? {
        guard isEnabled(defaults: defaults) else { return nil }
        if #available(macOS 15.4, *) {
            return PCodeBrowserExtensionHost(
                directory: defaultDirectory, persistent: true,
                decisions: PCodeBrowserExtensionDecisions(defaults: defaults),
                prompter: PCodeBrowserExtensionPrompt.ask
            )
        }
        return nil
    }
}

/// An extension in a profile's managed folder, as Settings lists it.
struct PCodeBrowserInstalledExtension: Identifiable {
    enum Status { case waiting, allowed, refused, failed(String) }
    /// Its folder or ZIP name, which is also its `WKWebExtensionContext.uniqueIdentifier`.
    let id: String
    let url: URL
    let name: String
    let version: String?
    let icon: NSImage?
    let enabled: Bool
    let status: Status
}

/// One `WKWebExtensionController` per browser profile. Private (non-persistent) tabs get none.
@available(macOS 15.4, *)
@MainActor
final class PCodeBrowserExtensionHost: NSObject, WKWebExtensionControllerDelegate {
    /// Where per-profile extension folders live; nil loads nothing automatically (tests).
    let directory: URL?
    private let persistent: Bool
    private let isolatedStore: WKWebsiteDataStore?
    // Only registered human-only settings may attach a website view to the vault.
    // A normal tab can have the same website store, so data identity alone is insufficient.
    var protectedStores: [ObjectIdentifier: WKWebsiteDataStore] = [:]
    let sites: PCodeBitwardenSession.Sites?
    private(set) var desktopLink: PCodeBitwardenDesktopLink?
    var requestPairing: (@MainActor (WKWebExtensionContext) async -> PCodeBitwardenSession.Pairing?)?
    private var requestingPairing = false
    let decisions: PCodeBrowserExtensionDecisions
    /// Asks the user about permissions. Tests answer without UI.
    var prompter: PCodeBrowserExtensionPrompter
    /// See `PCodeBrowserExtensions.hydrationTimeout`.
    var loadTimeout = PCodeBrowserExtensions.hydrationTimeout
    /// False while Settings has extensions off: contexts are unloaded and new tabs get no
    /// controller. Controllers are kept so turning them back on reuses them.
    private(set) var isActive = true
    private var controllers: [UUID: WKWebExtensionController] = [:]
    /// Profiles whose installed extensions are still loading, with a token per load pass.
    private var loading: [UUID: UUID] = [:]
    private var lastPrompt: Task<Bool, Never>?
    private var consents: [String: Task<PCodeBrowserExtensionDecisions.Record?, Never>] = [:]
    /// Bumped when a profile or one of its extensions is removed, so an answer to a prompt
    /// that was already up isn't written back.
    private var epochs: [UUID: Int] = [:]
    let windows = NSHashTable<PCodeBrowserExtensionWindow>.weakObjects()
    private var errorObservers: [ObjectIdentifier: AnyCancellable] = [:]

    init(directory: URL?, persistent: Bool, decisions: PCodeBrowserExtensionDecisions,
         isolatedStore: WKWebsiteDataStore? = nil, sites: PCodeBitwardenSession.Sites? = nil,
         prompter: @escaping PCodeBrowserExtensionPrompter) {
        self.sites = sites
        self.isolatedStore = isolatedStore
        self.directory = directory
        self.persistent = persistent
        self.decisions = decisions
        self.prompter = prompter
        super.init()
    }

    /// The profile's controller, created (and its installed extensions loaded) on first use.
    func controller(for profileID: UUID, dataStore: WKWebsiteDataStore, owner: PCodeBrowserSettingsStore? = nil) -> WKWebExtensionController? {
        guard isActive else { return nil }
        if let isolatedStore {
            // The dedicated controller is never installed in registered tabs.
            guard let owner, owner.bitwardenStore === isolatedStore, protectedStores[ObjectIdentifier(owner)] === dataStore,
                  dataStore.isPersistent == persistent, directory == nil,
                  !persistent || (isolatedStore.identifier != nil && isolatedStore.identifier != profileID),
                  profileID == PCodeBrowserProfile.defaultID else { return nil }
        } else if !dataStore.isPersistent { return nil }
        if let existing = controllers[profileID] { return existing }
        let config: WKWebExtensionController.Configuration = persistent
            ? .init(identifier: isolatedStore?.identifier ?? profileID)
            : .nonPersistent()
        config.defaultWebsiteDataStore = isolatedStore ?? dataStore
        // Background pages and popups need the same browser identification as the tab.
        // A fresh configuration: none of the tab's message handlers or agent scripts.
        let viewConfig = WKWebViewConfiguration()
        viewConfig.websiteDataStore = isolatedStore ?? dataStore
        viewConfig.applicationNameForUserAgent = PCodeBrowserExtensions.runtimeUserAgentSuffix
        config.webViewConfiguration = viewConfig
        let controller = WKWebExtensionController(configuration: config)
        controller.delegate = self
        controllers[profileID] = controller
        loadInstalled(profileID: profileID, into: controller)
        return controller
    }

    /// Unloads a deleted profile's extensions and lets go of its controller, which holds the
    /// profile's data store. Releasing a controller alone doesn't clear its saved
    /// extension data. The dedicated Bitwarden profile clears that on removal.
    func removeController(for profileID: UUID, forgetPermissions: Bool = true) {
        if controllers[profileID] != nil { stopDesktopLink() }
        epochs[profileID, default: 0] += 1
        if forgetPermissions { decisions.forgetProfile(profileID) }
        loading[profileID] = nil
        guard let controller = controllers.removeValue(forKey: profileID) else { return }
        dismissPopups(for: controller)
        controller.delegate = nil
        for context in controller.extensionContexts {
            errorObservers[ObjectIdentifier(context)] = nil
            try? controller.unload(context)
        }
    }

    // MARK: Load state

    /// Whether the profile's installed extensions are still loading. A restored tab holds its
    /// first page load until they finish, so content scripts see it.
    func isLoading(_ profileID: UUID) -> Bool { loading[profileID] != nil }

    /// Waits until `isLoading` is false or `timeout` passes. Returns whether loading finished.
    @discardableResult
    func waitUntilLoaded(_ profileID: UUID, timeout: TimeInterval? = nil) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout ?? loadTimeout)
        while isLoading(profileID) {
            if Task.isCancelled { return false }
            if Date() >= deadline {
                // Later tabs needn't wait out the same stuck load again.
                loading[profileID] = nil
                return false
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    /// Marks a profile as loading (or done) by hand. For tests of a stuck load.
    func setLoading(_ isLoading: Bool, for profileID: UUID) {
        loading[profileID] = isLoading ? UUID() : nil
    }

    // MARK: Loading

    /// Loads one unpacked extension into a controller, asking the user first if they've never
    /// answered for it, and granting only what they approved. Throws `userCancelled` when the
    /// extension isn't allowed or is turned off.
    @discardableResult
    func load(
        _ url: URL, into controller: WKWebExtensionController, identifier: String? = nil,
        pairing: PCodeBitwardenSession.Pairing? = nil
    ) async throws -> WKWebExtensionContext {
        if let pairing {
            guard isolatedStore != nil, pairing.root == url, identifier == "bitwarden-trial", desktopLink == nil else {
                throw PCodeBitwardenSession.Failure.unavailable
            }
        }
        if isolatedStore != nil {
            try PCodeBrowserExtensionCompat.patch(url, bitwardenTrial: true)
        } else {
            PCodeBrowserExtensionCompat.prepare(url)
        }
        let extensionValue = try await WKWebExtension(resourceBaseURL: url)
        if isolatedStore != nil { try Task.checkCancellation() }
        guard isActive, controller.delegate === self, let profileID = profileID(for: controller) else { throw CancellationError() }
        // A stable identifier keeps the extension's storage (and the user's answers) across launches.
        let id = identifier ?? url.lastPathComponent
        let record = await consent(to: extensionValue, id: id, profileID: profileID, window: nil, pairDesktop: pairing != nil)
        if isolatedStore != nil { try Task.checkCancellation() }
        guard let record, record.allowed, record.enabled else { throw CocoaError(.userCancelled) }
        // Removed, turned off or its profile deleted while the prompt was up.
        guard controller.delegate === self, isActive, controllers[profileID] === controller,
              FileManager.default.fileExists(atPath: url.path) else { throw CancellationError() }
        if let existing = controller.extensionContexts.first(where: { $0.uniqueIdentifier == id }) {
            return existing
        }
        let context = WKWebExtensionContext(for: extensionValue)
        context.uniqueIdentifier = id
        // WebKit generates a fresh origin for each context. The stable controller
        // ID covers browser.storage, but not origin-keyed IndexedDB/localStorage.
        if let identifier = isolatedStore?.identifier,
           let origin = URL(string: "webkit-extension://\(identifier.uuidString.lowercased())/") {
            context.baseURL = origin
        }
        context.isInspectable = isolatedStore == nil
        if isolatedStore != nil && !persistent { context.hasAccessToPrivateData = true }
        Self.apply(record, to: context)
        if let pairing {
            guard context.hasPermission(.nativeMessaging) else { throw PCodeBitwardenSession.Failure.unavailable }
            desktopLink = pairing.link
            pairing.link.bind(context)
        }
        // Subscribe first: manifest and background-load errors are posted during load.
        if persistent && isolatedStore == nil { logErrors(of: context) }
        do {
            try controller.load(context)
        } catch {
            if pairing != nil { stopDesktopLink() }
            errorObservers[ObjectIdentifier(context)] = nil
            throw error
        }
        refreshWindows(for: controller)
        return context
    }

    /// Appends an extension's WebKit-reported errors (manifest, load, unsupported-API, and
    /// `console.error` messages — including Error metadata folded in by `PCodeBrowserExtensionCompat`)
    /// to ~/Library/Logs/<bundle id>/browser-extensions.log, so a blank or stuck popup can be
    /// diagnosed without the system log. Each distinct message is logged once per load.
    private func logErrors(of context: WKWebExtensionContext) {
        let id = context.uniqueIdentifier
        var seen = Set<String>()
        errorObservers[ObjectIdentifier(context)] = NotificationCenter.default
            .publisher(for: WKWebExtensionContext.errorsDidUpdateNotification, object: context)
            .receive(on: DispatchQueue.main)
            .sink { [weak context] _ in
                guard let context else { return }
                let fresh = context.errors.map(\.localizedDescription).filter { seen.insert($0).inserted }
                guard !fresh.isEmpty else { return }
                Self.appendLog(fresh.map { "\(id): \($0)" })
            }
    }

    /// Past this size the log is moved to browser-extensions.log.1 (replacing the old one).
    nonisolated static let logLimit = 1_000_000

    nonisolated static func appendLog(_ lines: [String]) {
        guard let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/\(Bundle.main.bundleIdentifier ?? "Pcode")", isDirectory: true)
        else { return }
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent("browser-extensions.log")
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > logLimit {
            let old = logs.appendingPathComponent("browser-extensions.log.1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: file, to: old)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = lines.map { "\(stamp) \($0.prefix(300))\n" }.joined()
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: file)
        }
    }

    /// What the user was shown when they answered: a different extension under the same
    /// folder name, or an update asking for more, must ask again.
    static func fingerprint(_ extensionValue: WKWebExtension) -> String {
        let permissions = extensionValue.requestedPermissions.map(\.rawValue).sorted()
        let patterns = extensionValue.allRequestedMatchPatterns.map(\.string).sorted()
        let name = extensionValue.displayName ?? ""
        return ([name] + permissions + ["|"] + patterns).joined(separator: "\n")
    }

    private func consentFingerprint(_ extensionValue: WKWebExtension, pairDesktop: Bool) -> String {
        Self.fingerprint(extensionValue) + (pairDesktop ? "|bitwarden-desktop" : "")
            + (isolatedStore != nil && persistent ? "|verified-\(PCodeBitwardenSession.version)" : "")
            + (sites.map { "|sites-\($0.id.uuidString)" } ?? "")
    }

    /// The user's answer for an extension, asking now if there is none yet (or the extension
    /// changed since). Nil if nothing was decided: extensions were turned off, or the extension
    /// or its profile was removed while the prompt was up.
    private func consent(
        to extensionValue: WKWebExtension, id: String, profileID: UUID, window: NSWindow?, pairDesktop: Bool = false,
        staging: Bool = false
    ) async -> PCodeBrowserExtensionDecisions.Record? {
        let fingerprint = consentFingerprint(extensionValue, pairDesktop: pairDesktop)
        if !staging, let record = decisions.record(id, profileID: profileID), record.consented,
           record.fingerprint == fingerprint, isolatedStore == nil || record.allowed {
            return record
        }
        // Several paths can reach the same undecided extension at once; ask once.
        let key = staging ? UUID().uuidString : profileID.uuidString + "/" + id
        if let pending = consents[key] { return await pending.value }
        guard isActive else { return nil }
        let epoch = epochs[profileID, default: 0]
        var permissions = extensionValue.requestedPermissions
        let patterns = extensionValue.allRequestedMatchPatterns
        var items = PCodeBrowserExtensionPermissionText.describe(permissions: permissions, patterns: patterns)
        if pairDesktop {
            guard extensionValue.optionalPermissions.contains(.nativeMessaging) else { return nil }
            permissions.insert(.nativeMessaging)
            items.insert("Exchange unlock data with the signed Bitwarden Desktop connector for this \(persistent ? "profile" : "trial")", at: 0)
        }
        if let sites {
            items.insert("Use website sessions from “\(sites.name)” in the protected view. The extension can read pages and use the shared clipboard.", at: 0)
        } else if isolatedStore != nil {
            items.insert(persistent
                ? "Access the Bitwarden profile’s tabs, cookies and site data. This approval persists until revoked."
                : "Access the private tabs, cookies and site data in this temporary trial window only", at: 0)
        }
        let request = PCodeBrowserExtensionPermissionRequest(
            kind: .install,
            extensionName: extensionValue.displayName ?? id,
            items: items,
            window: window
        )
        let task = Task { @MainActor () -> PCodeBrowserExtensionDecisions.Record? in
            let allowed = await self.ask(request)
            guard self.isActive, self.epochs[profileID, default: 0] == epoch else { return nil }
            var record = PCodeBrowserExtensionDecisions.Record()
            record.consented = true
            record.allowed = allowed
            record.enabled = allowed
            record.fingerprint = fingerprint
            if allowed {
                for permission in permissions { record.permissions[permission.rawValue] = true }
                for pattern in patterns { record.patterns[pattern.string] = true }
            }
            if !staging { self.decisions.update(id, profileID: profileID) { $0 = record } }
            return record
        }
        consents[key] = task
        let result = await task.value
        consents[key] = nil
        return result
    }

    /// Restores exactly what the user decided; WebKit keeps no grants between launches.
    static func apply(_ record: PCodeBrowserExtensionDecisions.Record, to context: WKWebExtensionContext) {
        var granted: [WKWebExtension.Permission: Date] = [:]
        var denied: [WKWebExtension.Permission: Date] = [:]
        for (raw, allowed) in record.permissions {
            let permission = WKWebExtension.Permission(rawValue: raw)
            if allowed { granted[permission] = .distantFuture } else { denied[permission] = .distantFuture }
        }
        var grantedPatterns: [WKWebExtension.MatchPattern: Date] = [:]
        var deniedPatterns: [WKWebExtension.MatchPattern: Date] = [:]
        for (raw, allowed) in record.patterns {
            guard let pattern = try? WKWebExtension.MatchPattern(string: raw) else { continue }
            if allowed { grantedPatterns[pattern] = .distantFuture } else { deniedPatterns[pattern] = .distantFuture }
        }
        context.grantedPermissions = granted
        context.deniedPermissions = denied
        context.grantedPermissionMatchPatterns = grantedPatterns
        context.deniedPermissionMatchPatterns = deniedPatterns
    }

    private func loadInstalled(profileID: UUID, into controller: WKWebExtensionController) {
        let urls = installedURLs(profileID: profileID)
        guard !urls.isEmpty else { return }
        let token = UUID()
        loading[profileID] = token
        Task { @MainActor in
            // Approved ones first, in name order; tabs in this profile wait for these.
            var undecided: [URL] = []
            for url in urls {
                guard self.isActive, controller.delegate === self else { break }
                let record = self.decisions.record(url.lastPathComponent, profileID: profileID)
                if record?.enabled == false { continue }
                guard let record, record.consented else {
                    undecided.append(url)
                    continue
                }
                guard record.allowed else { continue }
                do {
                    try await self.load(url, into: controller)
                } catch {
                    NSLog("PCodeBrowserExtensionHost: loading %@ failed: %@", url.path, "\(error)")
                }
            }
            if self.loading[profileID] == token { self.loading[profileID] = nil }
            // New arrivals ask afterwards, so a prompt never holds up browsing.
            for url in undecided {
                guard self.isActive, controller.delegate === self else { break }
                do {
                    try await self.load(url, into: controller)
                } catch {
                    NSLog("PCodeBrowserExtensionHost: %@ not loaded: %@", url.lastPathComponent, "\(error)")
                }
            }
        }
    }

    /// One prompt at a time: an extension asking repeatedly queues behind the open question.
    func ask(_ request: PCodeBrowserExtensionPermissionRequest) async -> Bool {
        let previous = lastPrompt
        let next = Task { @MainActor in
            _ = await previous?.value
            return await self.prompter(request)
        }
        lastPrompt = next
        return await next.value
    }

    func profileID(for controller: WKWebExtensionController) -> UUID? {
        controllers.first { $0.value === controller }?.key
    }

    private func refreshWindows(for controller: WKWebExtensionController) {
        for window in windows.allObjects where window.controller === controller {
            window.active?.objectWillChange.send()
        }
    }
}

// MARK: - Runtime permission requests

@available(macOS 15.4, *)
extension PCodeBrowserExtensionHost {
    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext
    ) async -> (Set<WKWebExtension.Permission>, Date?) {
        if isolatedStore != nil, permissions.contains(.nativeMessaging) {
            guard persistent, permissions == [.nativeMessaging], !requestingPairing,
                  let requestPairing, desktopLink == nil,
                  extensionContext.webExtension.optionalPermissions.contains(.nativeMessaging) else { return ([], nil) }
            requestingPairing = true
            defer { requestingPairing = false }
            guard await askRuntime(extensionContext, controller, tab, items: [
                "Enable Touch ID and shared unlock through the signed Bitwarden Desktop connector",
                "Remember pairing until you turn it off in Passwords & Login. Bitwarden will lock and reload."
            ]), isActive, controller.delegate === self, extensionContext.webExtensionController === controller,
                  let pairing = await requestPairing(extensionContext), isActive, controller.delegate === self,
                  extensionContext.webExtensionController === controller else { return ([], nil) }
            pairing.link.bind(extensionContext)
            desktopLink = pairing.link
            remember(extensionContext, controller) { record in
                record.fingerprint = consentFingerprint(extensionContext.webExtension, pairDesktop: true)
                record.permissions[WKWebExtension.Permission.nativeMessaging.rawValue] = true
            }
            refreshWindows(for: controller)
            return (permissions, nil)
        }
        let allowed = await askRuntime(
            extensionContext, controller, tab,
            items: Array(Set(permissions.map(PCodeBrowserExtensionPermissionText.describe))).sorted()
        )
        if allowed {
            remember(extensionContext, controller) { record in
                for permission in permissions { record.permissions[permission.rawValue] = true }
            }
        }
        return (allowed ? permissions : [], nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext
    ) async -> (Set<WKWebExtension.MatchPattern>, Date?) {
        let allowed = await askRuntime(
            extensionContext, controller, tab,
            items: PCodeBrowserExtensionPermissionText.describe(permissions: [], patterns: matchPatterns)
        )
        if allowed {
            remember(extensionContext, controller) { record in
                for pattern in matchPatterns { record.patterns[pattern.string] = true }
            }
        }
        return (allowed ? matchPatterns : [], nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext
    ) async -> (Set<URL>, Date?) {
        // Remembered per site, which is how the prompt words it.
        let patterns = Set(urls.compactMap { url -> WKWebExtension.MatchPattern? in
            guard let scheme = url.scheme, let host = url.host, !host.isEmpty else { return nil }
            return try? WKWebExtension.MatchPattern(scheme: scheme, host: host, path: "/*")
        })
        guard !patterns.isEmpty else { return ([], nil) }
        let allowed = await askRuntime(
            extensionContext, controller, tab,
            items: PCodeBrowserExtensionPermissionText.describe(permissions: [], patterns: patterns)
        )
        if allowed {
            remember(extensionContext, controller) { record in
                for pattern in patterns { record.patterns[pattern.string] = true }
            }
        }
        return (allowed ? urls : [], nil)
    }

    /// Asks over the requesting tab (which the agent can't drive meanwhile), or the key window.
    private func askRuntime(
        _ context: WKWebExtensionContext, _ controller: WKWebExtensionController,
        _ tab: (any WKWebExtensionTab)?, items: [String]
    ) async -> Bool {
        guard controller === context.webExtensionController, controller.delegate === self, isActive,
              let profile = profileID(for: controller) else { return false }
        let epoch = epochs[profile, default: 0]
        let browserTab = tab as? PCodeBrowserTab
        let block = browserTab?.beginAgentBlock(.permissionPrompt)
        defer { if let browserTab, let block { browserTab.endAgentBlock(block) } }
        let allowed = await ask(PCodeBrowserExtensionPermissionRequest(
            kind: .runtime,
            extensionName: context.webExtension.displayName ?? context.uniqueIdentifier,
            items: items,
            window: browserTab?.extensionView?.window
        ))
        // Updates reuse the storage ID. Never return or persist a grant from
        // the old context after a prompt queued behind an install or removal.
        return allowed && isActive && epochs[profile, default: 0] == epoch &&
            controller.delegate === self && context.webExtensionController === controller &&
            controller.extensionContexts.contains(where: { $0 === context })
    }

    private func remember(
        _ context: WKWebExtensionContext, _ controller: WKWebExtensionController,
        _ change: (inout PCodeBrowserExtensionDecisions.Record) -> Void
    ) {
        // Only for an extension still installed and approved (not one removed mid-prompt).
        guard let profileID = profileID(for: controller),
              decisions.record(context.uniqueIdentifier, profileID: profileID)?.allowed == true else { return }
        decisions.update(context.uniqueIdentifier, profileID: profileID, change)
    }
}

// MARK: - Managing installs (Settings)

@available(macOS 15.4, *)
extension PCodeBrowserExtensionHost {
    func profileFolder(_ profileID: UUID) -> URL? {
        directory?.appendingPathComponent(profileID.uuidString)
    }

    func removeInstalled(profileID: UUID) {
        PCodeBrowserExtensions.removeInstalled(in: directory, profileID: profileID)
    }

    func installedURLs(profileID: UUID) -> [URL] {
        guard let folder = profileFolder(profileID) else { return [] }
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func installed(profileID: UUID) async -> [PCodeBrowserInstalledExtension] {
        var result: [PCodeBrowserInstalledExtension] = []
        for url in installedURLs(profileID: profileID) {
            let id = url.lastPathComponent
            let record = decisions.record(id, profileID: profileID)
            let status: PCodeBrowserInstalledExtension.Status = switch record {
            case .some(let record) where record.consented: record.allowed ? .allowed : .refused
            default: .waiting
            }
            do {
                let value = try await WKWebExtension(resourceBaseURL: url)
                result.append(PCodeBrowserInstalledExtension(
                    id: id, url: url, name: value.displayName ?? id, version: value.displayVersion ?? value.version,
                    icon: value.icon(for: CGSize(width: 32, height: 32)),
                    enabled: record.map { $0.consented && $0.allowed && $0.enabled } ?? false, status: status
                ))
            } catch {
                result.append(PCodeBrowserInstalledExtension(
                    id: id, url: url, name: id, version: nil, icon: nil, enabled: false,
                    status: .failed(error.localizedDescription)
                ))
            }
        }
        return result
    }

    /// Copies a folder, or unpacks a `.zip`, `.xpi` or `.crx` into a new folder, in the profile's managed
    /// folder after asking for its permissions. Archives are unpacked so `PCodeBrowserExtensionCompat`
    /// can patch them; ZIPs installed before this still load in place. Returns the new
    /// extension's id, or nil if the user refused (nothing is kept).
    @discardableResult
    func install(from source: URL, profileID: UUID, window: NSWindow?) async throws -> String? {
        guard let folder = profileFolder(profileID) else { throw CocoaError(.fileNoSuchFile) }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let extensionValue: WKWebExtension
        let destination: URL
        if PCodeBrowserExtensionArchive.isArchive(source) {
            // Unpack into scratch space so a half-extracted or unreadable archive never shows up
            // in the managed folder.
            let work = try fileManager.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true
            )
            defer { try? fileManager.removeItem(at: work) }
            let root = try await Task.detached { try PCodeBrowserExtensionArchive.unpack(source, in: work) }.value
            extensionValue = try await WKWebExtension(resourceBaseURL: root)
            destination = Self.uniqueDestination(in: folder, for: source.deletingPathExtension().lastPathComponent)
            try fileManager.moveItem(at: root, to: destination)
        } else {
            // Reject anything WebKit can't read before copying it.
            extensionValue = try await WKWebExtension(resourceBaseURL: source)
            destination = Self.uniqueDestination(in: folder, for: source.lastPathComponent)
            try fileManager.copyItem(at: source, to: destination)
        }
        let id = destination.lastPathComponent
        decisions.forget(id, profileID: profileID)
        let record = await consent(to: extensionValue, id: id, profileID: profileID, window: window)
        guard record?.allowed == true else {
            try? fileManager.removeItem(at: destination)
            decisions.forget(id, profileID: profileID)
            return nil
        }
        if isActive, let controller = controllers[profileID] {
            try await load(destination, into: controller)
        }
        return id
    }

    /// A catalog update keeps the existing WebKit storage ID, never its grants. Keep the old
    /// files and answers intact until the exact replacement has passed validation and consent.
    @discardableResult
    func install(
        _ package: PCodeBrowserExtensionPackage, profileID: UUID, window: NSWindow?,
        download: (URL) async throws -> (Data, URLResponse) = PCodeBrowserExtensionPackage.download
    ) async throws -> String? {
        guard isActive, isolatedStore == nil, let folder = profileFolder(profileID) else { throw CancellationError() }
        let epoch = epochs[profileID, default: 0]
        let id = package.id
        let destination = folder.appendingPathComponent(id)
        let fm = FileManager.default
        let previous = decisions.record(id, profileID: profileID)
        let replacing = fm.fileExists(atPath: destination.path)
        guard !replacing || previous?.catalogDigest != nil else { throw PCodeBrowserExtensionPackage.Failure.conflict }
        if replacing, previous?.catalogDigest == package.sha256 { return id }
        let (bytes, response) = try await download(package.url)
        let verified = try package.verified(bytes, response: response)
        guard isActive, epochs[profileID, default: 0] == epoch else { throw CancellationError() }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        var cleanup = true
        defer { if cleanup { try? fm.removeItem(at: work) } }
        let root = try await Task.detached { try PCodeBrowserExtensionArchive.unpackZIP(verified, in: work) }.value
        let value = try await WKWebExtension(resourceBaseURL: root)
        guard value.version == package.version else { throw PCodeBrowserExtensionPackage.Failure.version }
        guard isActive, epochs[profileID, default: 0] == epoch else { throw CancellationError() }
        guard var approval = await consent(to: value, id: id, profileID: profileID, window: window, staging: true),
              approval.allowed else { return nil }
        try Task.checkCancellation()
        guard isActive, epochs[profileID, default: 0] == epoch,
              previous == decisions.record(id, profileID: profileID), replacing == fm.fileExists(atPath: destination.path)
        else { throw PCodeBrowserExtensionPackage.Failure.conflict }
        approval.catalogDigest = package.sha256
        if replacing { approval.enabled = previous?.enabled == true }

        // The replacement directory is on the same volume. A failed swap never removes the
        // working installation; after success the old tree stays in scratch for rollback.
        func swap() throws {
            guard renamex_np(root.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if replacing {
            try swap()
            unload(id, profileID: profileID)
            if controllers[profileID]?.extensionContexts.contains(where: { $0.uniqueIdentifier == id }) == true {
                cleanup = false
                try swap()
                cleanup = true
                throw PCodeBrowserExtensionPackage.Failure.conflict
            }
        } else {
            try fm.moveItem(at: root, to: destination)
        }
        decisions.update(id, profileID: profileID) { $0 = approval }
        if approval.enabled, let controller = controllers[profileID] {
            do {
                try await load(destination, into: controller)
            } catch {
                guard epochs[profileID, default: 0] == epoch else { throw error }
                if replacing, let previous {
                    cleanup = false
                    try swap()
                    cleanup = true
                    decisions.update(id, profileID: profileID) { $0 = previous }
                    if isActive, previous.enabled { _ = try? await load(destination, into: controller) }
                } else {
                    decisions.forget(id, profileID: profileID)
                    try fm.removeItem(at: destination)
                }
                throw error
            }
        }
        return id
    }

    /// Unloads the extension, moves its files to the Trash and forgets the user's answers.
    func remove(_ id: String, profileID: UUID) throws {
        epochs[profileID, default: 0] += 1
        unload(id, profileID: profileID)
        decisions.forget(id, profileID: profileID)
        guard let url = profileFolder(profileID)?.appendingPathComponent(id),
              FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Turns one extension on or off. Turning on one the user refused asks again.
    func setEnabled(_ enabled: Bool, id: String, profileID: UUID, window: NSWindow?) async {
        guard enabled else {
            decisions.update(id, profileID: profileID) { $0.enabled = false }
            unload(id, profileID: profileID)
            return
        }
        guard let url = profileFolder(profileID)?.appendingPathComponent(id),
              let extensionValue = try? await WKWebExtension(resourceBaseURL: url) else { return }
        decisions.update(id, profileID: profileID) { record in
            record.enabled = true
            if !record.allowed { record.consented = false }
        }
        guard await consent(to: extensionValue, id: id, profileID: profileID, window: window)?.allowed == true else { return }
        if isActive, let controller = controllers[profileID] {
            do {
                try await load(url, into: controller)
            } catch {
                NSLog("PCodeBrowserExtensionHost: enabling %@ failed: %@", id, "\(error)")
            }
        }
    }

    private func stopDesktopLink() {
        requestPairing = nil
        desktopLink?.stop()
        desktopLink = nil
    }

    /// Settings turned extensions off: unload everything, and give new tabs no controller.
    func deactivate() {
        isActive = false
        stopDesktopLink()
        loading.removeAll()
        for controller in controllers.values {
            dismissPopups(for: controller)
            for context in controller.extensionContexts {
                errorObservers[ObjectIdentifier(context)] = nil
                try? controller.unload(context)
            }
            refreshWindows(for: controller)
        }
    }

    /// Settings turned extensions back on: reload every profile's installed extensions.
    func activate() {
        guard !isActive else { return }
        isActive = true
        for (profileID, controller) in controllers {
            loadInstalled(profileID: profileID, into: controller)
        }
    }

    private func unload(_ id: String, profileID: UUID) {
        guard let controller = controllers[profileID] else { return }
        for context in controller.extensionContexts where context.uniqueIdentifier == id {
            dismissPopups(for: controller, matching: context)
            errorObservers[ObjectIdentifier(context)] = nil
            try? controller.unload(context)
        }
        refreshWindows(for: controller)
    }

    private func dismissPopups(for controller: WKWebExtensionController, matching context: WKWebExtensionContext? = nil) {
        for window in windows.allObjects where window.controller === controller {
            window.dismissPopup(matching: context)
        }
    }

    static func uniqueDestination(in folder: URL, for name: String) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            candidate = folder.appendingPathComponent(next)
            index += 1
        }
        return candidate
    }
}

@available(macOS 15.4, *)
extension PCodeBrowserTab: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let window = extensionWindow as? PCodeBrowserExtensionWindow,
              window.controller === context.webExtensionController, !isClosed else { return nil }
        return window
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        window(for: context) == nil ? nil : extensionView
    }

    func performExtensionAction(_ context: WKWebExtensionContext) {
        guard let window = window(for: context) as? PCodeBrowserExtensionWindow, window.active === self else { return }
        // A different pane may have become active since this tab was selected.
        if settings.isBitwardenIsolated, let host = settings.extensionHost as? PCodeBrowserExtensionHost {
            host.dismissOtherVaultPopups(keeping: window)
        }
        window.focus()
        guard let action = context.action(for: self), action.isEnabled else { return }
        if window.isPresentingPopup {
            let sameExtension = window.isPresentingPopup(for: context)
            window.dismissPopup(for: self)
            if sameExtension { return }
        }
        // Let WebKit drive both popup and non-popup actions: for popups it preloads the
        // popup web view, waits for its intrinsic size to stabilize (up to WebKit's short
        // timeout), and invokes `presentActionPopup` asynchronously on the main queue —
        // which also avoids racing with SwiftUI Menu dismissal.
        if action.presentsPopup {
            window.markPendingPopup(for: context, tab: self)
        }
        context.performAction(for: self)
    }

    var extensionActions: [WKWebExtensionContext] {
        guard let window = extensionWindow as? PCodeBrowserExtensionWindow, window.active === self else { return [] }
        return window.controller.extensionContexts.filter { $0.action(for: self) != nil }
            .sorted { $0.uniqueIdentifier < $1.uniqueIdentifier }
    }
}

/// A pane can mix profiles. Each controller must see only its own slice of the pane.
@available(macOS 15.4, *)
@MainActor
final class PCodeBrowserExtensionWindow: NSObject, WKWebExtensionWindow {
    let controller: WKWebExtensionController
    private var members: [PCodeBrowserTab] = []
    private(set) var active: PCodeBrowserTab?
    private(set) var lastFocus = Date.distantPast
    private var movedActiveTab = false
    private var observations: [UUID: Set<AnyCancellable>] = [:]
    private var popup: NSPopover?
    private weak var popupTab: PCodeBrowserTab?
    private weak var popupContext: WKWebExtensionContext?
    private weak var pendingPopupContext: WKWebExtensionContext?
    private weak var pendingPopupTab: PCodeBrowserTab?
    private var closeObservation: AnyCancellable?
    private var popupAppearance: AnyCancellable?
    private var block: PCodeBrowserTab.AgentBlockToken?
    /// The context's default action when the popup opened. `chrome.runtime.reload()` keeps the
    /// context but replaces every action, orphaning the open popup page from its reloaded
    /// background; Chrome closes the popup then, and so do we (see `dismissIfReloaded`).
    private var popupDefaultAction: WKWebExtension.Action?
    private var reloadCheck: Timer?

    /// Whether to note popup closes in the extension log (persistent profiles only).
    private let logsEvents: Bool

    init(controller: WKWebExtensionController, logsEvents: Bool = false) {
        self.controller = controller
        self.logsEvents = logsEvents
    }

    /// The browser pane this window is a slice of.
    var pane: PCodeInspectorBrowserStore? { (active ?? members.first)?.extensionPane }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        controller === context.webExtensionController ? members : []
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        controller === context.webExtensionController ? active : nil
    }

    func focus() {
        lastFocus = Date()
        controller.didFocusWindow(self)
    }

    func update(_ tabs: [PCodeBrowserTab], activeID: UUID) {
        let old = members
        let previous = active
        let next = tabs.first { $0.id == activeID }
        if previous !== next, let previous { dismissPopup(for: previous) }
        members = tabs
        active = next
        if old.isEmpty && !tabs.isEmpty { controller.didOpenWindow(self) }
        for tab in old where !tabs.contains(tab) {
            observations[tab.id] = nil
            if tab.extensionWindow === self {
                controller.didCloseTab(tab, windowIsClosing: tabs.isEmpty)
                tab.extensionWindow = nil
            }
        }
        for tab in tabs where !old.contains(tab) {
            let source = tab.extensionWindow as? PCodeBrowserExtensionWindow
            source?.dismissPopup(for: tab)
            tab.extensionWindow = self
            if let source, let index = source.members.firstIndex(of: tab) {
                source.members.remove(at: index)
                source.observations[tab.id] = nil
                if source.active === tab {
                    source.active = nil
                    source.movedActiveTab = true
                }
                controller.didMoveTab(tab, from: index, in: source)
            } else {
                controller.didOpenTab(tab)
            }
            if let view = tab.extensionView {
                observe(view, \.url, .URL, tab)
                observe(view, \.title, .title, tab)
                observe(view, \.isLoading, .loading, tab)
            }
        }
        if previous !== next {
            if let next {
                // Moving the active tab already focused the destination. Selecting a
                // replacement in the source must not take that focus back.
                if !movedActiveTab { focus() }
                controller.didActivateTab(next, previousActiveTab: previous.flatMap { tabs.contains($0) ? $0 : nil })
            }
        }
        movedActiveTab = false
        if tabs.isEmpty { controller.didCloseWindow(self) }
    }

    private func observe<T>(_ view: WKWebView, _ key: KeyPath<WKWebView, T>,
                            _ property: WKWebExtension.TabChangedProperties, _ tab: PCodeBrowserTab) {
        view.publisher(for: key, options: [.new]).sink { [weak self, weak tab] _ in
            guard let self, let tab, !tab.isClosed, tab.extensionWindow === self else { return }
            self.controller.didChangeTabProperties(property, for: tab)
        }.store(in: &observations[tab.id, default: []])
    }

    /// Re-attaches KVO listeners after a tab swaps its web view (e.g. crossing into or out of
    /// an extension's own pages).
    func reobserve(_ tab: PCodeBrowserTab) {
        guard members.contains(tab) else { return }
        observations[tab.id] = nil
        if let view = tab.extensionView {
            observe(view, \.url, .URL, tab)
            observe(view, \.title, .title, tab)
            observe(view, \.isLoading, .loading, tab)
        }
        controller.didChangeTabProperties([.URL, .title, .loading], for: tab)
    }

    /// Whether a popup popover is currently open in this window.
    var isPresentingPopup: Bool { popup != nil }

    func isPresentingPopup(for context: WKWebExtensionContext) -> Bool {
        popup != nil && popupContext === context
    }

    /// Records the latest user-initiated popup request so an earlier preload finishing late
    /// can't steal or cancel a newer click.
    func markPendingPopup(for context: WKWebExtensionContext, tab: PCodeBrowserTab) {
        pendingPopupContext = context
        pendingPopupTab = tab
    }

    func present(_ popover: NSPopover, for tab: PCodeBrowserTab, context: WKWebExtensionContext? = nil,
                 webView: WKWebView? = nil) -> Bool {
        if let pending = pendingPopupContext, let context, pending !== context {
            return false
        }
        if let pendingTab = pendingPopupTab, pendingTab !== tab {
            return false
        }
        pendingPopupContext = nil
        pendingPopupTab = nil
        guard active === tab, !tab.isClosed,
              let view = tab.extensionView, view.window != nil, !view.visibleRect.isEmpty else { return false }
        if popup != nil { dismissPopup() }
        // A titled window can report a visibleRect extending into its title bar.
        let bounds = view.visibleRect.intersection(view.bounds)
        guard !bounds.isEmpty else { return false }
        // Match WebKit's default (.semitransient): clicking elsewhere in Pcode closes the popup,
        // while switching to another app (e.g. an authenticator for a 2FA code) keeps it open.
        popover.behavior = .semitransient
        popover.animates = false
        // WebKit initializes its popup popover to a 50×50 minimum before the document reports
        // an intrinsic size; fall back only when an axis is unset or both axes remain at/below
        // that floor, so compact popups (e.g. 300×48) keep their measured dimensions.
        let vcSize = popover.contentViewController?.preferredContentSize ?? .zero
        let measured = NSSize(width: max(vcSize.width, popover.contentSize.width),
                              height: max(vcSize.height, popover.contentSize.height))
        if measured.width <= 0 || measured.height <= 0 || (measured.width <= 60 && measured.height <= 60) {
            let fallback = NSSize(width: 380, height: 540)
            popover.contentViewController?.preferredContentSize = fallback
            popover.contentSize = fallback
        }
        let anchorX = min(max(bounds.maxX - min(20, bounds.width / 2), bounds.minX), max(bounds.minX, bounds.maxX - 1))
        let rawY = view.isFlipped ? bounds.minY + 1 : bounds.maxY - 2
        let anchorY = min(max(rawY, bounds.minY), max(bounds.minY, bounds.maxY - 1))
        let anchor = NSRect(x: anchorX, y: anchorY, width: 1, height: 1)
        // On a flipped view (like WKWebView), .maxY opens downward into the pane; .minY opens upward.
        let edge: NSRectEdge = view.isFlipped ? .maxY : .minY
        block = tab.beginAgentBlock(.extensionPopover)
        popup = popover
        popupTab = tab
        popupContext = context
        popupDefaultAction = context?.action(for: nil)
        if let webView {
            popupAppearance = PCodeBrowserExtensions.followAppearance(webView, changes: NSApp.publisher(for: \.effectiveAppearance))
        }
        popover.show(relativeTo: anchor, of: view, preferredEdge: edge)
        guard popover.isShown else {
            dismissPopup()
            return false
        }
        // WebKit reports no reload, so check while the popup is up (and on action updates).
        reloadCheck = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                self.dismissIfReloaded()
            }
        }
        closeObservation = NotificationCenter.default.publisher(for: NSPopover.didCloseNotification, object: popover)
            .sink { [weak self, weak tab] _ in
                if let tab { self?.dismissPopup(for: tab) }
            }
        return true
    }

    /// Closes the popup if its extension reloaded (or unloaded) since it opened: the page left
    /// on screen is cut off from the new background and would sit blank with the agent locked out.
    func dismissIfReloaded() {
        guard popup != nil, let opened = popupDefaultAction else { return }
        guard let context = popupContext, context.isLoaded, context.action(for: nil) === opened else {
            if logsEvents {
                PCodeBrowserExtensionHost.appendLog(["\(popupContext?.uniqueIdentifier ?? "?"): popup closed, extension reloaded or unloaded"])
            }
            dismissPopup()
            return
        }
    }

    func dismissPopup(for tab: PCodeBrowserTab) {
        if pendingPopupTab === tab {
            pendingPopupContext = nil
            pendingPopupTab = nil
        }
        guard popupTab === tab else { return }
        dismissPopup()
    }

    func dismissPopup(matching context: WKWebExtensionContext? = nil) {
        if context == nil || pendingPopupContext === context {
            pendingPopupContext = nil
            pendingPopupTab = nil
        }
        guard popup != nil || block != nil else { return }
        if let context, let activeContext = popupContext, activeContext !== context { return }
        let existingBlock = block
        let existingTab = popupTab
        let existingPopup = popup
        block = nil
        closeObservation = nil
        popupAppearance = nil
        reloadCheck?.invalidate()
        reloadCheck = nil
        popupDefaultAction = nil
        popup = nil
        popupTab = nil
        popupContext = nil
        existingPopup?.close()
        if let existingBlock { existingTab?.endAgentBlock(existingBlock) }
    }
}

@available(macOS 15.4, *)
extension PCodeBrowserExtensionHost {
    /// Register only materialized views: asking a lazy tab for its webView here would break window.open.
    func sync(_ owned: inout [ObjectIdentifier: AnyObject], tabs: [PCodeBrowserTab], activeID: UUID) {
        var groups: [ObjectIdentifier: [PCodeBrowserTab]] = [:]
        for tab in tabs {
            guard let controller = tab.extensionView?.configuration.webExtensionController else { continue }
            let key = ObjectIdentifier(controller)
            if owned[key] == nil {
                let window = PCodeBrowserExtensionWindow(controller: controller, logsEvents: persistent && isolatedStore == nil)
                windows.add(window)
                owned[key] = window
            }
            groups[key, default: []].append(tab)
        }
        for (key, value) in owned {
            guard let window = value as? PCodeBrowserExtensionWindow else { continue }
            let controller = window.controller
            let hadFocus = controller.extensionContexts.contains { $0.focusedWindow === window }
            window.update(groups[key] ?? [], activeID: activeID)
            if groups[key] == nil {
                windows.remove(window)
                owned[key] = nil
            }
            if hadFocus && window.active == nil { controller.didFocusWindow(focusedWindow(controller)) }
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        windows.allObjects.filter { $0.controller === controller && !$0.tabs(for: context).isEmpty }
            .sorted {
                if ($0.active == nil) != ($1.active == nil) { return $0.active != nil }
                return $0.lastFocus > $1.lastFocus
            }
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        focusedWindow(controller)
    }

    func dismissOtherVaultPopups(keeping active: PCodeBrowserExtensionWindow) {
        guard isolatedStore != nil else { return }
        for window in windows.allObjects where window !== active && window.controller === active.controller {
            if let tab = window.active { window.dismissPopup(for: tab) }
        }
    }

    func focusedWindow(_ controller: WKWebExtensionController) -> PCodeBrowserExtensionWindow? {
        windows.allObjects.filter { $0.controller === controller && $0.active != nil }.max { $0.lastFocus < $1.lastFocus }
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext) async throws {
        guard controller === context.webExtensionController, action.webExtensionContext === context, action.presentsPopup,
              let tab = (action.associatedTab ?? context.focusedWindow?.activeTab?(for: context)) as? PCodeBrowserTab,
              let window = tab.window(for: context) as? PCodeBrowserExtensionWindow,
              isolatedStore == nil || window === focusedWindow(controller),
              let popup = action.popupPopover, window.present(popup, for: tab, context: context, webView: action.popupWebView) else {
            throw CocoaError(.userCancelled)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action,
                                forExtensionContext context: WKWebExtensionContext) {
        for window in windows.allObjects where window.controller === controller {
            window.dismissIfReloaded()
            window.active?.objectWillChange.send()
        }
    }
}
