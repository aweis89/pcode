import AppKit
import Foundation
import WebKit

/// What extensions can do to tabs and windows beyond reading them: open tabs and "windows"
/// (`tabs.create`, `windows.create`, `runtime.openOptionsPage`), and navigate, reload,
/// select or close the tabs they can see.
///
/// Pcode has no browser windows of its own, so a pane stands in for one: a new "window" is
/// new tabs in the focused pane. A tab an extension opens belongs to the extension's own
/// profile (its controller's), never a private tab, and while any tab shows an extension's
/// own page (a pop-out vault, onboarding, options) the agent is gated off it exactly as for
/// the action popup (`.extensionPopover`).
extension PCodeBrowserExtensions {
    /// The schemes extension pages load under. WebKit uses `webkit-extension`.
    static let pageSchemes: Set<String> = ["webkit-extension", "safari-web-extension", "chrome-extension"]

    /// Schemes an extension may load into a tab. Excludes `javascript:`, `file:`, `data:`, etc.
    static let allowedTabSchemes: Set<String> = pageSchemes.union(["http", "https", "about"])

    static func isExtensionPage(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return pageSchemes.contains(scheme)
    }

    static func isAllowedTabURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return allowedTabSchemes.contains(scheme)
    }

    static func urlsMatchIgnoringFragment(_ lhs: URL, _ rhs: URL) -> Bool {
        var a = URLComponents(url: lhs, resolvingAgainstBaseURL: true)
        var b = URLComponents(url: rhs, resolvingAgainstBaseURL: true)
        a?.fragment = nil
        b?.fragment = nil
        return a?.url == b?.url
    }

    /// Chrome's wording when a native messaging host isn't installed, which extensions
    /// already handle as "no desktop app; carry on standalone".
    static let nativeHostMissing = "Specified native messaging host not found."

    static func error(_ message: String) -> NSError {
        NSError(domain: "PCodeBrowserExtensions", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

extension PCodeBrowserTab {
    /// Gates the agent off this tab while its page is an extension's own (it can show vault
    /// contents), and lifts the gate once the tab moves on to an ordinary page.
    func syncExtensionPageBlock(for url: URL?) {
        if isExtensionPageWebView || PCodeBrowserExtensions.isExtensionPage(url) {
            let active = extensionPageBlock.map(hasAgentBlock) ?? false
            if !active, !isClosed { extensionPageBlock = beginAgentBlock(.extensionPopover) }
        } else if let token = extensionPageBlock {
            extensionPageBlock = nil
            endAgentBlock(token)
        }
    }

    /// True while the agent, a user handoff/permission prompt, or a credential fill owns this tab.
    var isBusyForExtensionMutation: Bool {
        isAgentDriving
            || agentActionLockHeld
            || (extensionPane?.hasActiveAgentScope(for: id) ?? false)
            || !activeAgentBlockReasons.isSubset(of: [.extensionPopover])
            || extensionPane?.pendingFill?.tabID == id
            || (extensionPane?.isFetchingCredentials == true && extensionPane?.activeTabID == id)
    }

    /// Loads a page an extension asked for, as a user load (no agent trust prompt). An
    /// extension page is gated before it starts loading, not only once it commits.
    func openForExtension(_ url: URL) throws {
        guard !isClosed else { throw PCodeBrowserExtensions.error("The tab is closed.") }
        guard PCodeBrowserExtensions.isAllowedTabURL(url) else {
            throw PCodeBrowserExtensions.error("Can't load a \(url.scheme ?? "this") URL in a tab.")
        }
        if PCodeBrowserExtensions.isExtensionPage(url) { syncExtensionPageBlock(for: url) }
        open(url)
    }
}

// MARK: - Opening tabs and windows

@available(macOS 15.4, *)
extension PCodeBrowserExtensionHost {
    func webExtensionController(
        _ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for context: WKWebExtensionContext
    ) async throws -> (any WKWebExtensionTab)? {
        let requested = configuration.window as? PCodeBrowserExtensionWindow
        return try openTab(
            configuration.url, controller, context,
            in: requested?.controller === controller ? requested : nil,
            activate: configuration.shouldBeActive || configuration.shouldAddToSelection
        )
    }

    /// No separate browser windows: the URLs open as tabs in the focused pane, which is the
    /// window handed back. Existing tabs stay where they are.
    func webExtensionController(
        _ controller: WKWebExtensionController, openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
        for context: WKWebExtensionContext
    ) async throws -> (any WKWebExtensionWindow)? {
        guard !configuration.shouldBePrivate else {
            throw PCodeBrowserExtensions.error("Private windows aren't available to extensions.")
        }
        // Asked only to move existing tabs: they stay put, in the window they're already in.
        if configuration.tabURLs.isEmpty, let tab = configuration.tabs.first {
            return tab.window?(for: context)
        }
        let urls = configuration.tabURLs.isEmpty ? [nil] : configuration.tabURLs.map(Optional.some)
        for url in configuration.tabURLs {
            try validateExtensionURL(url, in: controller)
        }
        var window: PCodeBrowserExtensionWindow?
        for (index, url) in urls.enumerated() {
            let tab = try openTab(url, controller, context, in: window, activate: index == 0 && configuration.shouldBeFocused)
            window = tab.window(for: context) as? PCodeBrowserExtensionWindow
        }
        return window
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, openOptionsPageFor context: WKWebExtensionContext
    ) async throws {
        guard controller === context.webExtensionController, controller.delegate === self, isActive else {
            throw PCodeBrowserExtensions.error("Extensions are turned off.")
        }
        guard let url = context.optionsPageURL else {
            throw PCodeBrowserExtensions.error("The extension has no options page.")
        }
        // Reuse a tab already showing it in any window for this profile, matching ignoring fragments.
        let openWindows = webExtensionController(controller, openWindowsFor: context)
            .compactMap { $0 as? PCodeBrowserExtensionWindow }
        for window in openWindows {
            if let existing = window.tabs(for: context).compactMap({ $0 as? PCodeBrowserTab })
                .first(where: { current in
                    guard let currentURL = current.extensionView?.url ?? current.committedURL else { return false }
                    return PCodeBrowserExtensions.urlsMatchIgnoringFragment(currentURL, url)
                }) {
                existing.selectForExtension(context)
                return
            }
        }
        _ = try openTab(url, controller, context, in: focusedWindow(controller), activate: true)
    }

    /// Extensions may switch tabs when no agent is driving, no fill is pending, and the
    /// active tab isn't held by a non-extension block (like a user handoff or permission
    /// prompt). An `.extensionPopover` block on the active tab is expected when the user
    /// clicks a link inside a popup or extension onboarding page.
    static func canSwitchTabs(in pane: PCodeInspectorBrowserStore) -> Bool {
        !pane.hasAnyTabAgentDriving
            && !pane.isFetchingCredentials
            && pane.pendingFill == nil
            && pane.activeTab.activeAgentBlockReasons.isSubset(of: [.extensionPopover])
    }

    private func validateExtensionURL(_ url: URL, in controller: WKWebExtensionController) throws {
        guard PCodeBrowserExtensions.isAllowedTabURL(url) else {
            throw PCodeBrowserExtensions.error("Can't load a \(url.scheme ?? "this") URL in a tab.")
        }
        if PCodeBrowserExtensions.isExtensionPage(url),
           controller.extensionContext(for: url) == nil {
            throw PCodeBrowserExtensions.error("Unknown extension URL.")
        }
    }

    /// Opens a tab in the extension's profile, in `window`'s pane or the focused one. Only
    /// switches to it when the pane isn't busy with the agent, a handoff, or a fill, since
    /// untargeted agent actions land on the active tab.
    private func openTab(
        _ url: URL?, _ controller: WKWebExtensionController, _ context: WKWebExtensionContext,
        in window: PCodeBrowserExtensionWindow?, activate: Bool
    ) throws -> PCodeBrowserTab {
        guard controller === context.webExtensionController, controller.delegate === self, isActive,
              let profileID = profileID(for: controller) else {
            throw PCodeBrowserExtensions.error("Extensions are turned off.")
        }
        if let url { try validateExtensionURL(url, in: controller) }
        let target = window ?? focusedWindow(controller)
            ?? windows.allObjects.first { $0.controller === controller && $0.pane != nil }
        guard let pane = target?.pane, !pane.retired else {
            throw PCodeBrowserExtensions.error("Open a browser tab in this profile first.")
        }
        // A missing (deleted) profile would fall back to another profile's data store.
        guard pane.profileForNewTab(profileID).id == profileID else {
            throw PCodeBrowserExtensions.error("The extension's browser profile is gone.")
        }
        let shouldActivate = activate && Self.canSwitchTabs(in: pane)
        // Create inactive until the tab's webView exists and validates, so we never flap
        // didFocusWindow(nil) or lose the previously active tab if validation fails.
        let tab = pane.newTab(profileID: profileID, activate: false)
        // Build the right web view (ordinary vs extension-page configuration) before validating
        // the controller and loading.
        if let url { tab.prepareWebView(for: url) }
        guard tab.webView.configuration.webExtensionController === controller else {
            pane.closeTab(tab.id)
            throw PCodeBrowserExtensions.error("The new tab can't run this extension.")
        }
        if let url {
            do { try tab.openForExtension(url) } catch {
                pane.closeTab(tab.id)
                throw error
            }
        }
        if shouldActivate {
            pane.selectTab(tab.id)
            (tab.window(for: context) as? PCodeBrowserExtensionWindow)?.focus()
        }
        return tab
    }
}

// MARK: - Native messaging

@available(macOS 15.4, *)
extension PCodeBrowserExtensionHost {
    /// No one-shot messaging. The opted-in Bitwarden trial uses a dedicated port.
    func webExtensionController(
        _ controller: WKWebExtensionController, sendMessage message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?, for context: WKWebExtensionContext
    ) async throws -> Any? {
        throw PCodeBrowserExtensions.error(PCodeBrowserExtensions.nativeHostMissing)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, connectUsing port: WKWebExtension.MessagePort,
        for context: WKWebExtensionContext
    ) async throws {
        guard isActive, controller.delegate === self, context.webExtensionController === controller,
              let desktopLink else { throw PCodeBrowserExtensions.error(PCodeBrowserExtensions.nativeHostMissing) }
        try await desktopLink.connect(port, from: context)
    }
}

// MARK: - Tab hooks

@available(macOS 15.4, *)
extension PCodeBrowserTab {
    private func checkedWindow(_ context: WKWebExtensionContext) throws -> PCodeBrowserExtensionWindow {
        guard let window = window(for: context) as? PCodeBrowserExtensionWindow else {
            throw PCodeBrowserExtensions.error("The tab is no longer available.")
        }
        return window
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let window = window(for: context) as? PCodeBrowserExtensionWindow else { return NSNotFound }
        return window.tabs(for: context).firstIndex { ($0 as AnyObject) === self } ?? NSNotFound
    }

    func title(for context: WKWebExtensionContext) -> String? {
        guard window(for: context) != nil else { return nil }
        if let title = extensionView?.title, !title.isEmpty { return title }
        return pageTitle.isEmpty ? nil : pageTitle
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        guard window(for: context) != nil else { return nil }
        return committedURL ?? extensionView?.url ?? deferredURL ?? URL(string: currentURLString)
    }

    func pendingURL(for context: WKWebExtensionContext) -> URL? {
        guard window(for: context) != nil else { return nil }
        if let view = extensionView, view.isLoading, let provisional = view.url, provisional != committedURL {
            return provisional
        }
        return isLoading ? deferredURL : nil
    }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
        guard window(for: context) != nil else { return true }
        return !(extensionView?.isLoading ?? isLoading)
    }

    func zoomFactor(for context: WKWebExtensionContext) -> Double {
        Double(extensionView?.pageZoom ?? 1.0)
    }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext) async throws {
        _ = try checkedWindow(context)
        guard let view = extensionView, zoomFactor.isFinite else { return }
        let normalized = zoomFactor == 0 ? 1.0 : min(max(zoomFactor, 0.25), 5.0)
        setPageZoom(CGFloat(normalized), on: view)
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        (window(for: context) as? PCodeBrowserExtensionWindow)?.active === self
    }

    func setSelected(_ selected: Bool, for context: WKWebExtensionContext) async throws {
        // A pane selects one tab at a time; deselecting the active tab has nothing to fall back to.
        guard selected else { return }
        _ = try checkedWindow(context)
        selectForExtension(context)
    }

    func activate(for context: WKWebExtensionContext) async throws {
        _ = try checkedWindow(context)
        selectForExtension(context)
    }

    /// Selects this tab in its pane, unless the agent, a handoff, or a fill is using the pane.
    func selectForExtension(_ context: WKWebExtensionContext) {
        guard let pane = extensionPane, PCodeBrowserExtensionHost.canSwitchTabs(in: pane) else { return }
        pane.selectTab(id)
        (window(for: context) as? PCodeBrowserExtensionWindow)?.focus()
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext) async throws {
        let window = try checkedWindow(context)
        guard !isBusyForExtensionMutation else {
            throw PCodeBrowserExtensions.error("This tab is currently busy.")
        }
        if PCodeBrowserExtensions.isExtensionPage(url),
           window.controller.extensionContext(for: url) == nil {
            throw PCodeBrowserExtensions.error("Unknown extension URL.")
        }
        try openForExtension(url)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext) async throws {
        _ = try checkedWindow(context)
        guard !isBusyForExtensionMutation else {
            throw PCodeBrowserExtensions.error("This tab is currently busy.")
        }
        guard let view = extensionView else { return }
        pendingUserLoad = .reload
        if fromOrigin { view.reloadFromOrigin() } else { view.reload() }
    }

    func goBack(for context: WKWebExtensionContext) async throws {
        _ = try checkedWindow(context)
        guard !isBusyForExtensionMutation else {
            throw PCodeBrowserExtensions.error("This tab is currently busy.")
        }
        goBack()
    }

    func goForward(for context: WKWebExtensionContext) async throws {
        _ = try checkedWindow(context)
        guard !isBusyForExtensionMutation else {
            throw PCodeBrowserExtensions.error("This tab is currently busy.")
        }
        goForward()
    }

    func close(for context: WKWebExtensionContext) async throws {
        _ = try checkedWindow(context)
        guard !isBusyForExtensionMutation else {
            throw PCodeBrowserExtensions.error("This tab is currently busy.")
        }
        guard let pane = extensionPane, pane.tab(withID: id) === self else {
            throw PCodeBrowserExtensions.error("The tab is no longer available.")
        }
        pane.closeTab(id)
    }
}

// MARK: - Window hooks

@available(macOS 15.4, *)
extension PCodeBrowserExtensionWindow {
    private var nsWindow: NSWindow? {
        active?.extensionView?.window ?? pane?.activeTab.extensionView?.window
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType {
        .normal
    }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = nsWindow else { return .normal }
        if window.isMiniaturized { return .minimized }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        return window.isZoomed ? .maximized : .normal
    }

    func frame(for context: WKWebExtensionContext) -> CGRect {
        nsWindow?.frame ?? .null
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        nsWindow?.screen?.frame ?? NSScreen.main?.frame ?? .null
    }

    func focus(for context: WKWebExtensionContext) async throws {
        guard controller === context.webExtensionController, active != nil else {
            throw PCodeBrowserExtensions.error("The window is no longer available.")
        }
        // Never pulls Pcode in front of another app; only orders the pane's window within it.
        if NSApp.isActive { nsWindow?.makeKeyAndOrderFront(nil) }
        focus()
    }

    func close(for context: WKWebExtensionContext) async throws {
        throw PCodeBrowserExtensions.error("Browser panes can't be closed by an extension.")
    }
}
