import AppKit
import WebKit

/// Selected page text the user can hand to the agent ("Ask Agent About Selection").
enum PCodeBrowserSelection {
    /// Longest selection sent to the agent; longer text is cut and marked.
    static let maxCharacters = 20_000

    /// Content world for the user's own page tools (selection, link peek). Kept
    /// apart from the agent bridge's world so these never touch agent refs or state.
    @MainActor static let world = WKContentWorld.world(name: "pcode.user.browser")

    /// Trimmed selection with runs of blank lines collapsed, capped at `maxCharacters`; nil when empty.
    static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: #"\n(?:[ \t]*\n)+[ \t]*"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.count > maxCharacters {
            text = String(text.prefix(maxCharacters)) + "…"
        }
        return text
    }

    /// Runs a function `body` (it may `await`) in `world` on `view`'s main frame; nil on error.
    @MainActor
    static func run(_ body: String, in view: WKWebView, arguments: [String: Any] = [:]) async -> Any? {
        try? await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: world)
    }

    /// The main frame's selected text, including a selection inside a plain text field
    /// (never a password field).
    static let selectedTextJS = """
        return (() => {
          const s = window.getSelection();
          let t = s ? s.toString() : '';
          if (!t) {
            const a = document.activeElement;
            const textual = a && (a.tagName === 'TEXTAREA'
              || (a.tagName === 'INPUT' && /^(text|search|url|email|tel)$/i.test(a.type || 'text')));
            if (textual && typeof a.selectionStart === 'number') t = a.value.substring(a.selectionStart, a.selectionEnd);
          }
          return t || '';
        })()
        """

    /// Records the link under the pointer when a context menu opens, for "Peek Link".
    static let contextLinkTrackerJS = """
        document.addEventListener('contextmenu', (e) => {
          const el = e.target && e.target.closest ? e.target.closest('a[href]') : null;
          window.__pcodeContextLink = el ? el.href : '';
        }, true);
        """

    static let contextLinkJS = "return window.__pcodeContextLink || '';"

    // WebKit's (unpublished but long-stable) context-menu item identifiers.
    private static let selectionMenuIDs: Set<String> = [
        "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierSearchWeb",
    ]
    static let openLinkInNewWindowID = "WKMenuItemIdentifierOpenLinkInNewWindow"
    private static let linkMenuIDs: Set<String> = [
        "WKMenuItemIdentifierOpenLink", openLinkInNewWindowID, "WKMenuItemIdentifierCopyLink",
    ]

    /// Whether WebKit built this context menu for a text selection.
    static func menuHasSelection(_ identifiers: [String]) -> Bool {
        identifiers.contains(where: selectionMenuIDs.contains)
    }

    /// Whether WebKit built this context menu for a link.
    static func menuHasLink(_ identifiers: [String]) -> Bool {
        identifiers.contains(where: linkMenuIDs.contains)
    }
}

/// The browser's web view: WebKit's own context menu plus "Ask Agent About Selection" for a text
/// selection, "Peek Link" for a link, `NSTextContent` opt-in for macOS one-time-code AutoFill,
/// and focus-guard forwarding so Edit-menu / Cmd-key actions never leak into an agent-driven field.
final class PCodeBrowserWebView: WKWebView, NSTextContent {
    weak var browserTab: PCodeBrowserTab?

    /// Opts browser pages into macOS's Messages/Mail Security Code AutoFill while
    /// `Ghostty-Info.plist`'s `NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac`
    /// keeps those suggestions off the terminal and composer views.
    var contentType: NSTextContentType? = .oneTimeCode

    private static let redirectedEditActions: Set<Selector> = [
        Selector(("paste:")),
        Selector(("pasteAsPlainText:")),
        #selector(selectAll(_:)),
        Selector(("undo:")),
        Selector(("redo:")),
        Selector(("cut:")),
        Selector(("copy:")),
        Selector(("delete:")),
    ]

    /// The page the user last focused, in any window. Settings opens Bitwarden for this
    /// tab, not whichever tab the main Browser happens to show.
    static weak var lastFocused: PCodeBrowserWebView?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { Self.lastFocused = self }
        return became
    }

    /// Gives up keyboard focus before leaving a window (tab switch or close, agent staging).
    /// WebKit turns on macOS Secure Input while a password field has focus and releases it in
    /// `resignFirstResponder`, which AppKit doesn't send to a view removed while focused. The
    /// hold then outlives even an app switch, hiding every keystroke from Hammerspoon and
    /// other event taps until the tab closes.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window, window !== newWindow,
           let focused = window.firstResponder as? NSView, focused.isDescendant(of: self)
        {
            window.makeFirstResponder(nil)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, #available(macOS 15.4, *), let tab = browserTab {
            (tab.extensionWindow as? PCodeBrowserExtensionWindow)?.dismissPopup(for: tab)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if PCodeBrowserFocusGuard.shared.isGuarding(self) {
            if PCodeBrowserFocusGuard.shared.isFirstResponderGuarded(in: window) {
                let restored = PCodeBrowserFocusGuard.shared.restoreFirstResponder(from: self)
                guard restored else { return true }
            }
            // Return false without calling super (so WebKit never consumes the shortcut) and
            // without calling savedView.performKeyEquivalent (which would recurse if savedView
            // is an ancestor view like NSHostingView/NSSplitView/contentView).
            return false
        }
        return super.performKeyEquivalent(with: event)
    }

    override var undoManager: UndoManager? {
        if PCodeBrowserFocusGuard.shared.isGuarding(self) {
            return PCodeBrowserFocusGuard.shared.savedResponder(for: self)?.undoManager
        }
        return super.undoManager
    }

    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        if PCodeBrowserFocusGuard.shared.isGuarding(self), Self.redirectedEditActions.contains(action) {
            return PCodeBrowserFocusGuard.shared.actionTarget(for: action, sender: sender, from: self, restoreFocus: false)
        }
        return super.supplementalTarget(forAction: action, sender: sender)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if PCodeBrowserFocusGuard.shared.isGuarding(self),
           let action = item.action,
           Self.redirectedEditActions.contains(action)
        {
            guard let target = PCodeBrowserFocusGuard.shared.actionTarget(for: action, sender: item, from: self, restoreFocus: false) else {
                return false
            }
            if let validator = target as? NSUserInterfaceValidations {
                return validator.validateUserInterfaceItem(item)
            }
            if let menuItem = item as? NSMenuItem,
               let validator = target as? NSMenuItemValidation
            {
                return validator.validateMenuItem(menuItem)
            }
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    @objc func paste(_ sender: Any?) {
        handleEditAction(Selector(("paste:")), sender: sender)
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        handleEditAction(Selector(("pasteAsPlainText:")), sender: sender)
    }

    override func selectAll(_ sender: Any?) {
        if PCodeBrowserFocusGuard.shared.isGuarding(self) {
            forwardOrSwallowEditAction(#selector(selectAll(_:)), sender: sender)
            return
        }
        super.selectAll(sender)
    }

    @objc func cut(_ sender: Any?) {
        handleEditAction(Selector(("cut:")), sender: sender)
    }

    @objc func copy(_ sender: Any?) {
        handleEditAction(Selector(("copy:")), sender: sender)
    }

    @objc func delete(_ sender: Any?) {
        handleEditAction(Selector(("delete:")), sender: sender)
    }

    private func handleEditAction(_ selector: Selector, sender: Any?) {
        if PCodeBrowserFocusGuard.shared.isGuarding(self) {
            forwardOrSwallowEditAction(selector, sender: sender)
            return
        }
        invokeSuperEditAction(selector, sender: sender)
    }

    private func forwardOrSwallowEditAction(_ selector: Selector, sender: Any?) {
        guard let target = PCodeBrowserFocusGuard.shared.actionTarget(for: selector, sender: sender, from: self) else {
            return
        }
        NSApp.sendAction(selector, to: target, from: sender)
    }

    private func invokeSuperEditAction(_ selector: Selector, sender: Any?) {
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        let imp = method_getImplementation(method)
        typealias Fn = @convention(c) (AnyObject, Selector, Any?) -> Void
        unsafeBitCast(imp, to: Fn.self)(self, selector, sender)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let tab = browserTab, !tab.isClosed else { return }
        let ids = menu.items.compactMap { $0.identifier?.rawValue }
        var added = loginMenuItems()
        if tab.canAskAgent, PCodeBrowserSelection.menuHasSelection(ids) {
            added.append(Self.item("Ask Agent About Selection", #selector(askAgentAboutSelection(_:)), self))
        }
        if PCodeBrowserSelection.menuHasLink(ids) {
            if tab.openInNewTab != nil, !tab.agentIsActing, !tab.settings.isReviewBrowser {
                menu.items.first { $0.identifier?.rawValue == PCodeBrowserSelection.openLinkInNewWindowID }?.title = "Open in Tab"
            }
            let peek = Self.item("Peek Link", #selector(peekLink(_:)), self)
            peek.representedObject = NSValue(point: convert(event.locationInWindow, from: nil))
            added.append(peek)
        }
        guard !added.isEmpty else { return }
        added.append(.separator())
        for (index, item) in added.enumerated() { menu.insertItem(item, at: index) }
    }

    // Native context menu only. The page gets no icon, account names, message handler
    // or callable unlock action. Bind the click to the document the user saw.
    private struct FillRequest {
        let provider: PCodeCredentialProviderKind
        let document: Int
        let url: URL
    }

    func loginMenuItems() -> [NSMenuItem] {
        guard let tab = browserTab, !tab.isClosed, tab.pageHasLoginForm, !isLoading,
              tab.webView === self, let url, let store = tab.extensionPane,
              store.activeTab === tab, store.canFill else { return [] }
        return store.credentialProviders.map { provider in
            let item = Self.item("Fill from \(provider.displayName)", #selector(fillLogin(_:)), self)
            item.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil)
            item.representedObject = FillRequest(provider: provider, document: tab.documentSerial, url: url)
            return item
        }
    }

    @objc private func fillLogin(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? FillRequest,
              let tab = browserTab, !tab.isClosed, tab.webView === self, !isLoading,
              request.document == tab.documentSerial, request.url == url,
              let store = tab.extensionPane, store.activeTab === tab else { return }
        store.beginFill(from: request.provider)
    }

    // A sidebar tab dragged onto the page's left or right edge opens a split
    // (`PCodeBrowserEdgeDrop`); any other drag is WebKit's.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let target = edgeDropTarget(sender) else {
            showEdgeHighlight(nil)
            return draggedTab(sender) == nil ? super.draggingEntered(sender) : []
        }
        showEdgeHighlight(target.preview)
        return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let target = edgeDropTarget(sender) else {
            showEdgeHighlight(nil)
            return draggedTab(sender) == nil ? super.draggingUpdated(sender) : []
        }
        showEdgeHighlight(target.preview)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        showEdgeHighlight(nil)
        if sender.flatMap(draggedTab) == nil { super.draggingExited(sender) }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        showEdgeHighlight(nil)
        guard let page = browserTab?.id, let id = draggedTab(sender) else { return super.performDragOperation(sender) }
        guard let target = edgeDropTarget(sender) else { return false }
        return PCodeBrowserEdgeDrop.drop(id, page: page, side: target.side)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        showEdgeHighlight(nil)
        if sender.flatMap(draggedTab) == nil { super.concludeDragOperation(sender) }
    }

    private static func item(_ title: String, _ action: Selector, _ target: AnyObject) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        return item
    }

    @objc private func askAgentAboutSelection(_ sender: Any?) {
        guard let tab = browserTab else { return }
        Task { @MainActor in
            if !(await tab.askAgentAboutSelection()) { NSSound.beep() }
        }
    }

    @objc private func peekLink(_ sender: NSMenuItem) {
        let point = (sender.representedObject as? NSValue)?.pointValue
            ?? convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        Task { @MainActor [weak self] in
            guard let self, let tab = self.browserTab else { return }
            let raw = await PCodeBrowserSelection.run(PCodeBrowserSelection.contextLinkJS, in: self)
            guard let string = raw as? String, let url = URL(string: string),
                  PCodeBrowserLinkTarget.isWebLink(url)
            else {
                NSSound.beep()
                return
            }
            PCodeBrowserLinkPeek.show(url, from: self, at: point, tab: tab)
        }
    }
}

/// "Peek Link": a transient popover previewing a link in the tab's profile, with Open.
/// The preview is the user's own look at the page: no agent access, no popups, no history.
@MainActor
final class PCodeBrowserLinkPeek: NSViewController, NSPopoverDelegate, WKNavigationDelegate {
    private static var current: NSPopover?

    private let url: URL
    private weak var tab: PCodeBrowserTab?
    private let titleField = NSTextField(labelWithString: "")
    private var preview: WKWebView?
    private var titleObservation: NSKeyValueObservation?

    static func show(_ url: URL, from view: NSView, at point: NSPoint, tab: PCodeBrowserTab) {
        current?.close()
        let popover = NSPopover()
        let controller = PCodeBrowserLinkPeek(url: url, tab: tab)
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.delegate = controller
        popover.contentSize = NSSize(width: 520, height: 400)
        current = popover
        popover.show(relativeTo: NSRect(origin: point, size: NSSize(width: 1, height: 1)), of: view, preferredEdge: .maxY)
    }

    private init(url: URL, tab: PCodeBrowserTab) {
        self.url = url
        self.tab = tab
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = tab?.dataStore ?? .nonPersistent()
        config.applicationNameForUserAgent = PCodeBrowserTab.safariUserAgentSuffix
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // No uiDelegate: `window.open`, alerts and file pickers do nothing in a preview.
        let preview = WKWebView(frame: .zero, configuration: config)
        preview.navigationDelegate = self
        preview.translatesAutoresizingMaskIntoConstraints = false
        self.preview = preview

        titleField.stringValue = url.host ?? url.absoluteString
        titleField.lineBreakMode = .byTruncatingTail
        titleField.font = .systemFont(ofSize: 12, weight: .semibold)
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleObservation = preview.observe(\.title, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in
                guard let self, let title = view.title, !title.isEmpty else { return }
                self.titleField.stringValue = title
            }
        }

        let open = NSButton(title: "Open", target: self, action: #selector(openInTab))
        open.bezelStyle = .rounded
        open.controlSize = .small
        open.keyEquivalent = "\r"
        let header = NSStackView(views: [titleField, open])
        header.orientation = .horizontal
        header.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        header.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(header)
        root.addSubview(preview)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            preview.topAnchor.constraint(equalTo: header.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        preview.load(URLRequest(url: url))
    }

    @objc private func openInTab() {
        let target = preview?.url.flatMap { PCodeBrowserLinkTarget.isWebLink($0) ? $0 : nil } ?? url
        Self.current?.close()
        tab?.open(target)
    }

    func popoverDidClose(_ notification: Notification) {
        titleObservation?.invalidate()
        titleObservation = nil
        preview?.stopLoading()
        preview?.navigationDelegate = nil
        preview = nil
        if Self.current?.contentViewController === self { Self.current = nil }
    }

    /// Stay on the web; anything else (app schemes, downloads) is not for a preview.
    nonisolated func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            let url = navigationAction.request.url
            let allowed = url.map { PCodeBrowserLinkTarget.isWebLink($0) || $0.scheme == "about" } ?? false
            decisionHandler(allowed && !navigationAction.shouldPerformDownload ? .allow : .cancel)
        }
    }

    nonisolated func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            decisionHandler(PCodeBrowserDownloads.policy(for: navigationResponse) == .allow ? .allow : .cancel)
        }
    }
}
