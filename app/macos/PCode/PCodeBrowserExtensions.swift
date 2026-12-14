import AppKit
import Combine
import Foundation
import WebKit

/// Opt-in `WKWebExtension` support for the browser (spike; macOS 15.4+).
///
/// Off unless `defaults write <bundle id> PCodeBrowserExtensionsEnabled -bool YES`. When on, each
/// browser profile gets one `WKWebExtensionController` bound to that profile's website data
/// store, and every unpacked extension (a folder or ZIP with a `manifest.json`) under
/// `~/Library/Application Support/<bundle id>/browser-extensions/<profile id>/` loads into it.
/// Nothing is bundled or downloaded.
///
/// Agent isolation: a tab with a controller turns on the bridge's private-values mode
/// (`privateValuesJS`), so an editable value the agent didn't type itself, such as a login an
/// extension filled without firing events, never reaches a snapshot or an unmasked screenshot.
/// The controller is never reachable from the agent's tools.
///
/// Extension UI injected as ordinary or open-shadow page DOM (say, an inline username
/// menu) is read like page content; extension iframes and closed shadow roots are not.
enum PCodeBrowserExtensions {
    static let enabledKey = "PCodeBrowserExtensionsEnabled"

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

    /// The host for a settings store whose defaults opt in, or nil.
    @MainActor
    static func makeHost(defaults: UserDefaults) -> AnyObject? {
        guard defaults.bool(forKey: enabledKey) else { return nil }
        if #available(macOS 15.4, *) {
            return PCodeBrowserExtensionHost(directory: defaultDirectory, persistent: true)
        }
        return nil
    }
}

/// One `WKWebExtensionController` per browser profile. Private (non-persistent) tabs get none.
@available(macOS 15.4, *)
@MainActor
final class PCodeBrowserExtensionHost: NSObject, WKWebExtensionControllerDelegate {
    /// Where per-profile extension folders live; nil loads nothing automatically (tests).
    let directory: URL?
    private let persistent: Bool
    private var controllers: [UUID: WKWebExtensionController] = [:]
    private let windows = NSHashTable<PCodeBrowserExtensionWindow>.weakObjects()

    init(directory: URL?, persistent: Bool) {
        self.directory = directory
        self.persistent = persistent
        super.init()
    }

    /// The profile's controller, created (and its installed extensions loaded) on first use.
    func controller(for profileID: UUID, dataStore: WKWebsiteDataStore) -> WKWebExtensionController? {
        guard dataStore.isPersistent else { return nil }
        if let existing = controllers[profileID] { return existing }
        let config: WKWebExtensionController.Configuration = persistent
            ? .init(identifier: profileID)
            : .nonPersistent()
        config.defaultWebsiteDataStore = dataStore
        // Background pages and popups need the same browser identification as the tab.
        let viewConfig = WKWebViewConfiguration()
        viewConfig.websiteDataStore = dataStore
        viewConfig.applicationNameForUserAgent = PCodeBrowserTab.safariUserAgentSuffix
        config.webViewConfiguration = viewConfig
        let controller = WKWebExtensionController(configuration: config)
        controller.delegate = self
        controllers[profileID] = controller
        loadInstalled(profileID: profileID, into: controller)
        return controller
    }

    /// Unloads a deleted profile's extensions and lets go of its controller, which holds the
    /// profile's data store (WebKit can't remove a store that is still in use). WebKit has no
    /// API to wipe a persistent controller's extension storage, so that is left on disk.
    func removeController(for profileID: UUID) {
        guard let controller = controllers.removeValue(forKey: profileID) else { return }
        controller.delegate = nil
        for context in controller.extensionContexts {
            try? controller.unload(context)
        }
    }

    /// Loads one unpacked extension into a controller. Spike policy: everything the manifest
    /// asks for is granted, since the user put it there on purpose behind an opt-in default.
    /// Real installs need per-permission consent.
    @discardableResult
    func load(
        _ url: URL, into controller: WKWebExtensionController, identifier: String? = nil
    ) async throws -> WKWebExtensionContext {
        let extensionValue = try await WKWebExtension(resourceBaseURL: url)
        let context = WKWebExtensionContext(for: extensionValue)
        // A stable identifier keeps the extension's storage across launches.
        context.uniqueIdentifier = identifier ?? url.lastPathComponent
        for permission in extensionValue.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in extensionValue.allRequestedMatchPatterns {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
        guard controller.delegate === self else { throw CancellationError() }
        try controller.load(context)
        for window in windows.allObjects where window.controller === controller {
            window.active?.objectWillChange.send()
        }
        return context
    }

    private func loadInstalled(profileID: UUID, into controller: WKWebExtensionController) {
        guard let directory else { return }
        let folder = directory.appendingPathComponent(profileID.uuidString)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        let urls = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        // One at a time, in name order. A tab restored at launch may load its page before these
        // finish and miss the first fill: a known spike limitation.
        Task { @MainActor in
            for url in urls {
                do {
                    try await self.load(url, into: controller)
                } catch {
                    NSLog("PCodeBrowserExtensionHost: loading %@ failed: %@", url.path, "\(error)")
                }
            }
        }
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
        window.focus()
        guard let action = context.action(for: self), action.isEnabled else { return }
        guard action.presentsPopup else {
            context.performAction(for: self)
            return
        }
        // Some managers never finish background startup. Don't wait for their scripts
        // to become ready before showing (and gating) the user-requested popup.
        context.userGesturePerformed(in: self)
        guard let popup = action.popupPopover, window.present(popup, for: self) else {
            context.clearUserGesture(in: self)
            return
        }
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
    private var closeObservation: AnyCancellable?
    private var block: PCodeBrowserTab.AgentBlockToken?

    init(controller: WKWebExtensionController) { self.controller = controller }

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

    func present(_ popover: NSPopover, for tab: PCodeBrowserTab) -> Bool {
        guard active === tab, !tab.isClosed, popup == nil,
              let view = tab.extensionView, view.window != nil, !view.visibleRect.isEmpty else { return false }
        block = tab.beginAgentBlock(.extensionPopover)
        popup = popover
        closeObservation = NotificationCenter.default.publisher(for: NSPopover.didCloseNotification, object: popover)
            .sink { [weak self, weak tab] _ in
                if let tab { self?.dismissPopup(for: tab) }
            }
        popover.behavior = .transient
        popover.animates = false
        // WebKit can return a popup before its document has reported an intrinsic size.
        if popover.contentSize.width <= 0 || popover.contentSize.height <= 0 {
            popover.contentSize = NSSize(width: 360, height: 480)
        }
        // A titled window can report a visibleRect extending into its title bar.
        let bounds = view.visibleRect.intersection(view.bounds)
        guard !bounds.isEmpty else { dismissPopup(for: tab); return false }
        let anchor = NSRect(x: bounds.maxX - min(20, bounds.width / 2),
                            y: view.isFlipped ? bounds.minY + 1 : bounds.maxY - 2, width: 1, height: 1)
        popover.show(relativeTo: anchor, of: view, preferredEdge: .minY)
        if !popover.isShown { dismissPopup(for: tab); return false }
        return true
    }

    func dismissPopup(for tab: PCodeBrowserTab) {
        guard active === tab, let block else { return }
        self.block = nil
        closeObservation = nil
        popup?.close()
        popup = nil
        tab.endAgentBlock(block)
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
                let window = PCodeBrowserExtensionWindow(controller: controller)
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

    private func focusedWindow(_ controller: WKWebExtensionController) -> PCodeBrowserExtensionWindow? {
        windows.allObjects.filter { $0.controller === controller && $0.active != nil }.max { $0.lastFocus < $1.lastFocus }
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext) async throws {
        guard controller === context.webExtensionController, action.webExtensionContext === context, action.presentsPopup,
              let tab = (action.associatedTab ?? context.focusedWindow?.activeTab?(for: context)) as? PCodeBrowserTab,
              let window = tab.window(for: context) as? PCodeBrowserExtensionWindow,
              let popup = action.popupPopover, window.present(popup, for: tab) else {
            throw CocoaError(.userCancelled)
        }
    }
}
