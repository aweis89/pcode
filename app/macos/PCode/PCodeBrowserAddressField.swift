import AppKit
import SwiftUI
import WebKit

// MARK: - Suggestions model

/// The address bar's dropdown for typed text: up to `historyLimit` history matches, then one
/// row that opens the text as a URL or searches for it. Pure, so selection and Return are
/// testable without a window.
struct PCodeBrowserAddressSuggestions: Equatable {
    static let historyLimit = 8

    enum Row: Equatable {
        case history(PCodeBrowserHistoryEntry)
        /// The typed text names a URL.
        case open(URL)
        /// Search the configured engine for the typed text.
        case search(query: String, engineName: String, url: URL)

        var url: URL? {
            switch self {
            case .history(let entry): return URL(string: entry.url)
            case .open(let url): return url
            case .search(_, _, let url): return url
            }
        }

        /// The row's main line.
        var title: String {
            switch self {
            case .history(let entry):
                return entry.title.isEmpty ? PCodeBrowserHistory.displayURL(entry.url) : entry.title
            case .open(let url):
                return "Open \(url.absoluteString)"
            case .search(let query, let engineName, _):
                return "Search \(engineName) for \u{201C}\(query)\u{201D}"
            }
        }

        /// A history row's host (`www.` aside), shown on its own ahead of the page title so a
        /// misleading title can't pass for another site.
        var host: String? {
            guard case .history(let entry) = self, let host = URL(string: entry.url)?.host, !host.isEmpty else {
                return nil
            }
            return PCodeBrowserHistory.displayURL(host)
        }

        /// A history row's page title, if it has one.
        var pageTitle: String? {
            guard case .history(let entry) = self, !entry.title.isEmpty else { return nil }
            return entry.title
        }

        /// The row's secondary line (history rows only).
        var subtitle: String? {
            if case .history(let entry) = self { return PCodeBrowserHistory.displayURL(entry.url) }
            return nil
        }
    }

    let query: String
    let rows: [Row]
    /// The highlighted row; nil means Return submits the typed text as-is.
    private(set) var selection: Int?

    /// Whether the dropdown shows for the field's `text`: only once the user has typed
    /// something other than the page's own URL.
    static func shows(text: String, currentURL: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != currentURL
    }

    init(query: String, history: [PCodeBrowserHistoryEntry], engine: PCodeBrowserSearchEngine) {
        self.query = query
        var rows = history.prefix(Self.historyLimit).map(Row.history)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = PCodeBrowserAddressBar.url(for: trimmed) {
            rows.append(.open(url))
        } else if let url = engine.searchURL(for: trimmed) {
            rows.append(.search(query: trimmed, engineName: engine.displayName, url: url))
        }
        self.rows = rows
    }

    var selectedRow: Row? { selection.map { rows[$0] } }

    /// ↓: the first row from none, else the next; stays on the last row.
    mutating func moveDown() {
        guard !rows.isEmpty else { return }
        selection = min((selection ?? -1) + 1, rows.count - 1)
    }

    /// ↑: the previous row; from the first row back to none (the typed text); from none, the last.
    mutating func moveUp() {
        guard !rows.isEmpty else { return }
        switch selection {
        case nil: selection = rows.count - 1
        case 0?: selection = nil
        case let index?: selection = index - 1
        }
    }

    mutating func select(_ index: Int?) {
        guard let index else { selection = nil; return }
        if rows.indices.contains(index) { selection = index }
    }

    /// The pointer entered (`inside`) or left row `index`. Leaving clears only that row's
    /// highlight, so an exit arriving after the next row's enter doesn't undo it.
    mutating func hover(_ index: Int, inside: Bool) {
        if inside {
            select(index)
        } else if selection == index {
            selection = nil
        }
    }

    /// What Return opens: the selected row, or nil to submit the typed text as before.
    var returnURL: URL? { selectedRow?.url }

    /// What Shift+Return hands the browser agent: the typed text as a prompt, or nil when
    /// there is nothing typed beyond the page's own URL. Never navigates or sends anything
    /// itself; the caller prefills the assistant prompt for the user to review.
    static func agentPrompt(text: String, currentURL: String) -> String? {
        guard shows(text: text, currentURL: currentURL) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension PCodeBrowserSearchEngine {
    /// The engine's name in "Search … for": the preset's name, or a custom template's host.
    var displayName: String {
        guard preset == .custom else { return preset.label }
        return URLComponents(string: effectiveTemplate.replacingOccurrences(of: Self.placeholder, with: "q"))?
            .host.map(PCodeBrowserHistory.displayURL) ?? preset.label
    }
}

// MARK: - Idle display

/// The toolbar shows the full URL. Compact sidebar fields show the site until focused.
enum PCodeBrowserAddressDisplay {
    /// The full host and port for web pages (`localhost:3000` and `localhost:5173` must stay
    /// apart, as must `docs.example.com` and `www.example.com`), the file name for local
    /// files, else the address itself.
    static func compact(_ urlString: String) -> String {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased() else { return urlString }
        switch scheme {
        case "http", "https":
            guard let host = url.host(percentEncoded: false), !host.isEmpty else { return urlString }
            let shown = host.contains(":") ? "[\(host)]" : host // IPv6 literal
            return url.port.map { "\(shown):\($0)" } ?? shown
        case "file":
            let name = url.lastPathComponent
            return name.isEmpty || name == "/" ? urlString : name
        default:
            return urlString
        }
    }

    /// The idle text: the compact site only while the field holds the page's own URL. Text the
    /// user typed and left (or an empty new tab) is shown as is.
    static func idleText(addressBarText: String, currentURL: String, compact: Bool) -> String {
        guard compact, !currentURL.isEmpty, addressBarText == currentURL else { return addressBarText }
        return Self.compact(currentURL)
    }
}

// MARK: - Address field

/// The browser toolbar's address field: an `NSTextField` (so it can catch ↑/↓/Return/Esc and
/// select all on focus) whose suggestions float in a child panel above the web view.
///
/// One field serves whichever tab is active. When the tab changes (the user or the agent
/// switched tabs) any edit in progress is dropped, the old tab's text reverts to its URL,
/// and the field shows the new tab's URL, so typed text and Return never reach a tab the
/// user didn't type into.
struct PCodeBrowserAddressField: NSViewRepresentable {
    @ObservedObject var tab: PCodeBrowserTab
    var workspace: PCodeWorkspace? = nil
    /// Shift+Return: prefill the browser assistant's prompt with the typed text for this
    /// tab (for example `workspace.askBrowserAgent(tabIDs: [tab.id], prompt:)`). Nil leaves
    /// Shift+Return behaving like Return.
    var askAgent: ((PCodeBrowserTab, String) -> Void)? = nil
    /// Idle, show only the site (see `PCodeBrowserAddressDisplay`); focus shows the full URL.
    var compactAtRest = false
    /// Called (outside the SwiftUI update) when the field gains or loses editing focus.
    var onFocusChange: ((Bool) -> Void)? = nil
    /// When set, ⌘L in the field's window focuses the field whenever this returns true. A
    /// local monitor, so it runs before menu and SwiftUI shortcuts that also use ⌘L.
    var commandLEnabled: (() -> Bool)? = nil
    var focusOnAppear = false

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = AddressTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 11.5)
        field.placeholderString = "Search or enter URL"
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        // Idle, a long URL ends in "…"; while editing it scrolls (see `AddressTextField`).
        field.lineBreakMode = .byTruncatingTail
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.askAgent = askAgent
        context.coordinator.compactAtRest = compactAtRest
        context.coordinator.onFocusChange = onFocusChange
        context.coordinator.commandLEnabled = commandLEnabled
        context.coordinator.workspace = workspace
        context.coordinator.attach(field, tab: tab)
        if focusOnAppear {
            field.font = .systemFont(ofSize: 15)
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.workspace = workspace
        context.coordinator.askAgent = askAgent
        context.coordinator.compactAtRest = compactAtRest
        context.coordinator.onFocusChange = onFocusChange
        context.coordinator.commandLEnabled = commandLEnabled
        let hint = askAgent == nil ? nil : "Return opens · Shift-Return asks the browser assistant"
        let displayedURL = tab.displayedURLString
        if !displayedURL.isEmpty {
            // The full address stays one hover away even when a long URL is truncated.
            field.toolTip = [displayedURL, hint].compactMap { $0 }.joined(separator: "\n")
            field.setAccessibilityValueDescription(compactAtRest ? displayedURL : nil)
        } else {
            field.toolTip = hint
            field.setAccessibilityValueDescription(nil)
        }
        context.coordinator.show(tab)
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.detach()
    }

    /// Selects all its text when a click focuses it (a keyboard focus already does), scrolls
    /// only while editing, and tells the coordinator when it leaves its window.
    final class AddressTextField: NSTextField {
        var willLeaveWindow: (() -> Void)?
        var didMoveToWindow: (() -> Void)?
        /// Editing focus arrived (`true`, before the field editor reads the text) or left.
        var focusChanged: ((Bool) -> Void)?

        override class var cellClass: AnyClass? {
            get { AddressFieldCell.self }
            set {}
        }

        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
        }

        /// Set while focus has just arrived: a click's `NSWindow.sendEvent` focuses the field
        /// before calling `mouseDown`, in the same pass. Cleared on the next turn of the run
        /// loop, so a later click (after a keyboard focus) places the caret as usual.
        private var justFocused = false

        override func becomeFirstResponder() -> Bool {
            // Before the field editor is set up, which reads it: the caret can scroll a long
            // URL while editing, where idle it ends in "…".
            cell?.isScrollable = true
            // Swap a compact idle site for the full URL first, so selection, editing and
            // copying all act on the real address.
            focusChanged?(true)
            let became = super.becomeFirstResponder()
            if !became { focusChanged?(false) }
            if became {
                justFocused = true
                DispatchQueue.main.async { [weak self] in self?.justFocused = false }
            }
            return became
        }

        override func textDidEndEditing(_ notification: Notification) {
            super.textDidEndEditing(notification)
            drawIdle()
        }

        override func abortEditing() -> Bool {
            let aborted = super.abortEditing()
            drawIdle()
            return aborted
        }

        /// Idle, a long URL ends in "…" rather than showing wherever the caret last scrolled.
        private func drawIdle() {
            cell?.isScrollable = false
            lineBreakMode = .byTruncatingTail
            focusChanged?(false)
        }

        override func mouseDown(with event: NSEvent) {
            // The click that focuses the field selects everything, like a browser's address
            // bar, without `super` placing a caret (and tracking the mouse) only for the
            // selection to be replaced.
            if currentEditor() == nil, let window {
                _ = window.makeFirstResponder(self)
            } else if !justFocused {
                super.mouseDown(with: event)
                return
            }
            justFocused = false
            currentEditor()?.selectAll(nil)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { willLeaveWindow?() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { didMoveToWindow?() }
        }
    }

    /// Gives the field its own field editor, so Return's command can see the key event that
    /// produced it (see `AddressFieldEditor`).
    final class AddressFieldCell: NSTextFieldCell {
        private lazy var editor: AddressFieldEditor = {
            let editor = AddressFieldEditor(frame: .zero)
            editor.isFieldEditor = true
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
    }

    /// Remembers the key event it is interpreting. `NSApp.currentEvent` is the event the
    /// app last dequeued, which need not be the key being handled (an event delivered
    /// straight to the window or responder leaves it stale), so it can't say whether Shift
    /// was down for this Return.
    final class AddressFieldEditor: NSTextView {
        private(set) var keyEvent: NSEvent?

        override func keyDown(with event: NSEvent) {
            let outer = keyEvent
            keyEvent = event
            defer { keyEvent = outer }
            super.keyDown(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        private(set) weak var tab: PCodeBrowserTab?
        weak var workspace: PCodeWorkspace?
        private weak var field: NSTextField?
        private var suggestions: PCodeBrowserAddressSuggestions?
        private var panel: SuggestionPanel?
        /// While the dropdown is open: window and view-geometry observers, and a local
        /// mouse-down monitor that closes it on clicks elsewhere.
        private var observers: [NSObjectProtocol] = []
        private var mouseMonitor: Any?
        /// See `PCodeBrowserAddressField.askAgent`.
        var askAgent: ((PCodeBrowserTab, String) -> Void)?
        /// See `PCodeBrowserAddressField.compactAtRest`.
        var compactAtRest = false
        /// See `PCodeBrowserAddressField.onFocusChange`.
        var onFocusChange: ((Bool) -> Void)?
        /// Whether the field is being edited (as last reported by the field).
        private(set) var isEditing = false
        /// See `PCodeBrowserAddressField.commandLEnabled`.
        var commandLEnabled: (() -> Bool)? {
            didSet { updateCommandLMonitor() }
        }
        private var commandLMonitor: Any?

        /// Whether the suggestion dropdown is showing.
        var isDropdownOpen: Bool { suggestions != nil }
        /// The open dropdown's frame in screen coordinates.
        var dropdownFrame: NSRect? { isDropdownOpen ? panel?.frame : nil }

        /// A tab whose edit a tab switch abandoned, until its text is reverted.
        private weak var abandonedTab: PCodeBrowserTab?
        /// Observes `NSWindow.didEndSheetNotification` while waiting for a sheet to close before focusing.
        private var sheetEndObserver: NSObjectProtocol?
        private weak var sheetObservedWindow: NSWindow?
        /// Ancestors made to post frame changes while the dropdown is open, with their
        /// earlier setting.
        private var framePosters: [(view: NSView, posted: Bool)] = []

        deinit {
            // `dismantleNSView` normally gets here first; if it was skipped, don't leave the
            // child panel attached to the window or the monitor installed.
            nonisolated(unsafe) let panel = panel
            nonisolated(unsafe) let monitor = mouseMonitor
            nonisolated(unsafe) let keyMonitor = commandLMonitor
            nonisolated(unsafe) let observers = observers
            nonisolated(unsafe) let sheetEndObserver = sheetEndObserver
            let cleanUp: @Sendable () -> Void = {
                MainActor.assumeIsolated {
                    panel?.dismiss()
                    if let monitor { NSEvent.removeMonitor(monitor) }
                    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                    for observer in observers { NotificationCenter.default.removeObserver(observer) }
                    if let sheetEndObserver { NotificationCenter.default.removeObserver(sheetEndObserver) }
                }
            }
            if Thread.isMainThread { cleanUp() } else { DispatchQueue.main.async(execute: cleanUp) }
        }

        func attach(_ field: NSTextField, tab: PCodeBrowserTab) {
            self.field = field
            self.tab = tab
            field.delegate = self
            field.stringValue = idleText(tab)
            (field as? AddressTextField)?.willLeaveWindow = { [weak self] in
                self?.closeDropdown()
                self?.stopFocusRetryObservers()
            }
            (field as? AddressTextField)?.didMoveToWindow = { [weak self] in
                self?.retryPendingFocus()
            }
            (field as? AddressTextField)?.focusChanged = { [weak self] focused in self?.focusChanged(focused) }
            focusIfRequested(for: tab)
        }

        func detach() {
            closeDropdown()
            stopFocusRetryObservers()
            (field as? AddressTextField)?.willLeaveWindow = nil
            (field as? AddressTextField)?.didMoveToWindow = nil
            (field as? AddressTextField)?.focusChanged = nil
            commandLEnabled = nil
        }

        private func updateCommandLMonitor() {
            if commandLEnabled == nil {
                if let commandLMonitor { NSEvent.removeMonitor(commandLMonitor) }
                commandLMonitor = nil
            } else if commandLMonitor == nil {
                commandLMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self else { return event }
                    let handled = MainActor.assumeIsolated { self.handleCommandL(event) == nil }
                    return handled ? nil : event
                }
            }
        }

        /// ⌘L focuses (and selects) the address, like any browser.
        func handleCommandL(_ event: NSEvent) -> NSEvent? {
            guard Self.isCommandL(event), let field, let window = field.window,
                  event.windowNumber == window.windowNumber,
                  window.attachedSheet == nil, !field.isHiddenOrHasHiddenAncestor,
                  commandLEnabled?() == true
            else { return event }
            if field.currentEditor() == nil {
                window.makeFirstResponder(field)
            }
            field.currentEditor()?.selectAll(nil)
            return nil
        }

        static func isCommandL(_ event: NSEvent) -> Bool {
            event.type == .keyDown
                && event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == .command
                && event.charactersIgnoringModifiers?.lowercased() == "l"
        }

        /// Focus shows the tab's full address-bar text; leaving goes back to the idle text.
        func focusChanged(_ focused: Bool) {
            guard focused != isEditing else { return }
            isEditing = focused
            if compactAtRest, let field, let tab {
                let text = focused ? (tab === abandonedTab ? tab.displayedURLString : tab.addressBarText) : idleText(tab)
                if field.stringValue != text { field.stringValue = text }
            }
            guard let onFocusChange else { return }
            // Reported from AppKit focus changes that can happen inside a SwiftUI update.
            DispatchQueue.main.async { onFocusChange(focused) }
        }

        /// Points the field at `tab` (the active one) and shows its address.
        func show(_ tab: PCodeBrowserTab) {
            guard let field else { return }
            if self.tab !== tab {
                let previous = self.tab
                self.tab = tab
                closeDropdown()
                stopFocusRetryObservers()
                if let editor = field.currentEditor() {
                    let keepEditing = tab.hasPendingAddressFocus
                        && field.window != nil
                        && field.window?.attachedSheet == nil
                        && !field.isHiddenOrHasHiddenAncestor
                    if keepEditing {
                        // Switching directly to a new blank tab while already editing (e.g.
                        // clicking `+` while `BrowserOmnibox` is open): keep editing alive so
                        // `onFocusChange(false)` does not tear down the omnibox.
                        if let previous { revertAbandonedText(of: previous) }
                        let nextText = tab === abandonedTab ? tab.displayedURLString : tab.addressBarText
                        field.stringValue = nextText
                        editor.string = nextText
                        editor.selectAll(nil)
                    } else {
                        // Drop the edit without the end-editing path writing it anywhere, then
                        // take focus off the detached field editor, which abortEditing leaves as
                        // the window's first responder (keys would vanish into it).
                        field.abortEditing()
                        if let window = field.window, window.firstResponder === editor {
                            window.makeFirstResponder(nil)
                        }
                        if let previous { revertAbandonedText(of: previous) }
                        field.stringValue = idleText(tab)
                    }
                } else {
                    field.stringValue = idleText(tab)
                }
            } else if field.currentEditor() == nil, field.stringValue != idleText(tab) {
                // Don't overwrite what the user is typing; navigation updates land once they leave.
                field.stringValue = idleText(tab)
            }
            focusIfRequested(for: tab)
        }

        /// Focuses the field for `tab`'s pending focus request once the field is mounted, visible,
        /// and unobstructed by a sheet, consuming the request on the tab only after focus succeeds.
        func focusIfRequested(for tab: PCodeBrowserTab) {
            guard let token = tab.pendingAddressFocusToken else {
                stopFocusRetryObservers()
                return
            }
            DispatchQueue.main.async { [weak self, weak tab] in
                guard let self, let tab, self.tab === tab,
                      tab.pendingAddressFocusToken == token,
                      let field = self.field
                else { return }
                guard let window = field.window else { return }
                if window.attachedSheet != nil {
                    self.observeSheetEnd(on: window)
                    return
                }
                guard !field.isHiddenOrHasHiddenAncestor else { return }
                let focused: Bool
                if field.currentEditor() != nil {
                    focused = true
                } else {
                    focused = window.makeFirstResponder(field) || field.currentEditor() != nil
                }
                guard focused else { return }
                tab.consumeAddressFocusRequest(token)
                self.stopFocusRetryObservers()
                field.currentEditor()?.selectAll(nil)
            }
        }

        private func retryPendingFocus() {
            guard let tab, tab.hasPendingAddressFocus else { return }
            focusIfRequested(for: tab)
        }

        private func observeSheetEnd(on window: NSWindow) {
            if sheetObservedWindow === window, sheetEndObserver != nil { return }
            stopFocusRetryObservers()
            sheetObservedWindow = window
            sheetEndObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didEndSheetNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stopFocusRetryObservers()
                    self?.retryPendingFocus()
                }
            }
        }

        private func stopFocusRetryObservers() {
            if let sheetEndObserver { NotificationCenter.default.removeObserver(sheetEndObserver) }
            sheetEndObserver = nil
            sheetObservedWindow = nil
        }

        /// What the idle field shows for `tab`: its address-bar text, or its displayed URL while an
        /// abandoned edit is still waiting to be reverted.
        private func idleText(_ tab: PCodeBrowserTab) -> String {
            let displayed = tab.displayedURLString
            let text = tab === abandonedTab ? displayed : tab.addressBarText
            return PCodeBrowserAddressDisplay.idleText(
                addressBarText: text, currentURL: displayed, compact: compactAtRest)
        }

        /// The tab forgets the text typed into it before a tab switch. Deferred: this runs
        /// inside a SwiftUI update, which mustn't publish changes.
        private func revertAbandonedText(of tab: PCodeBrowserTab) {
            abandonedTab = tab
            Task { @MainActor [weak self, weak tab] in
                guard let tab else { return }
                if !tab.isClosed { tab.addressBarText = tab.displayedURLString }
                if self?.abandonedTab === tab { self?.abandonedTab = nil }
            }
        }

        // MARK: Delegate

        func controlTextDidChange(_ obj: Notification) {
            guard let field, let tab else { return }
            tab.addressBarText = field.stringValue
            refreshSuggestions()
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            closeDropdown()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)):
                if suggestions == nil {
                    // ↓ after Esc reopens the dropdown (if there is anything to show).
                    refreshSuggestions()
                    return suggestions != nil
                }
                suggestions?.moveDown()
                renderDropdown()
                return true
            case #selector(NSResponder.moveUp(_:)):
                guard suggestions != nil else { return false }
                suggestions?.moveUp()
                renderDropdown()
                return true
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                if askAgent != nil, Self.shiftIsDown(for: textView) {
                    // Never navigates, even with nothing typed to ask about.
                    askAssistant()
                } else if selector == #selector(NSResponder.insertNewline(_:)) {
                    submit(suggestions?.returnURL)
                }
                // Other newline commands (Option/Control-Return) neither navigate nor put a
                // line break in the address.
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if suggestions != nil {
                    closeDropdown()
                } else {
                    leaveField(revert: true)
                }
                return true
            default:
                return false
            }
        }

        /// Whether Shift was held for the key behind this newline command: the key event the
        /// field editor is interpreting, else the app's current event if it is that Return.
        static func shiftIsDown(for textView: NSTextView) -> Bool {
            let event = (textView as? AddressFieldEditor)?.keyEvent
                ?? NSApp.currentEvent.flatMap { event in
                    event.type == .keyDown && [36, 76].contains(event.keyCode) ? event : nil
                }
            return event?.modifierFlags.contains(.shift) == true
        }

        // MARK: Actions

        private func submit(_ picked: URL?) {
            guard let tab else { return }
            closeDropdown()
            if let picked {
                tab.open(picked)
            } else if tab.loadAddressBar(field?.stringValue ?? tab.addressBarText) == nil {
                return
            }
            leaveField(revert: false)
        }

        /// Shift+Return: the typed text becomes the browser assistant's prompt (prefilled,
        /// not sent) and the field goes back to the page's URL. Nothing typed: nothing happens.
        private func askAssistant() {
            guard let tab, let askAgent,
                  let prompt = PCodeBrowserAddressSuggestions.agentPrompt(
                      text: field?.stringValue ?? tab.addressBarText,
                      currentURL: tab.displayedURLString
                  )
            else { return }
            closeDropdown()
            let displayed = tab.displayedURLString
            tab.addressBarText = displayed
            field?.stringValue = displayed
            // Leave the field before handing over, so focus can move to the assistant's prompt.
            field?.window?.makeFirstResponder(nil)
            askAgent(tab, prompt)
        }

        /// Hands focus to the page. `revert` restores the current URL first (Esc).
        private func leaveField(revert: Bool) {
            guard let field, let tab else { return }
            if revert {
                let displayed = tab.displayedURLString
                tab.addressBarText = displayed
                field.stringValue = displayed
            }
            let target: NSResponder? = tab.isClosed ? nil : tab.webView
            field.window?.makeFirstResponder(target)
        }

        private func pick(_ index: Int) {
            guard let url = suggestions?.rows[safe: index]?.url else { return }
            submit(url)
        }

        // MARK: Dropdown

        private func refreshSuggestions() {
            guard let field, let tab, field.currentEditor() != nil else {
                closeDropdown()
                return
            }
            let text = field.stringValue
            guard PCodeBrowserAddressSuggestions.shows(text: text, currentURL: tab.displayedURLString) else {
                closeDropdown()
                return
            }
            let boosts: [String: Double] = workspace.map { workspace in
                let project = workspace.browserRegistry.entries.first { $0.id == tab.id }?.projectPath
                    ?? workspace.browserBookmarkProject
                return workspace.browserRegistry.suggestionBoosts(profileID: tab.historyProfileID, project: project)
            } ?? [:]
            let next = tab.addressSuggestions(for: text, boosts: boosts)
            guard !next.rows.isEmpty else {
                closeDropdown()
                return
            }
            suggestions = next
            renderDropdown()
        }

        private func renderDropdown() {
            guard let suggestions, let field, let window = field.window else {
                closeDropdown()
                return
            }
            let panel = self.panel ?? SuggestionPanel()
            if self.panel == nil {
                self.panel = panel
            }
            panel.show(
                suggestions,
                below: field,
                in: window,
                pick: { [weak self] index in self?.pick(index) },
                hover: { [weak self] index, inside in
                    guard let self, self.suggestions != nil else { return }
                    let before = self.suggestions?.selection
                    self.suggestions?.hover(index, inside: inside)
                    if self.suggestions?.selection != before { self.renderDropdown() }
                }
            )
            if observers.isEmpty { startTracking(field, in: window) }
        }

        func closeDropdown() {
            suggestions = nil
            panel?.dismiss()
            stopTracking()
        }

        /// Keeps the open dropdown under the field: follows any frame change of the field or
        /// an ancestor (inspector divider drag, overlay/docked switch, sidebar collapse) and
        /// window resizes; closes when the window loses key or on a click elsewhere.
        private func startTracking(_ field: NSTextField, in window: NSWindow) {
            let center = NotificationCenter.default
            let reposition: @Sendable (Notification) -> Void = { [weak self] _ in
                MainActor.assumeIsolated { self?.renderDropdown() }
            }
            var views: [NSView] = []
            var view: NSView? = field
            while let current = view {
                views.append(current)
                view = current.superview
            }
            framePosters = views.map { ($0, $0.postsFrameChangedNotifications) }
            observers = views.map { view in
                view.postsFrameChangedNotifications = true
                return center.addObserver(
                    forName: NSView.frameDidChangeNotification, object: view, queue: .main, using: reposition)
            }
            observers.append(center.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main, using: reposition))
            observers.append(center.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.closeDropdown() } })
            mouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                MainActor.assumeIsolated { self?.mouseDown(event) ?? event }
            }
        }

        private func stopTracking() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            for (view, posted) in framePosters { view.postsFrameChangedNotifications = posted }
            framePosters.removeAll()
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
        }

        /// A click outside the field and the dropdown card (Back, a sidebar tab, the page)
        /// closes it. A click caught by the dropdown's transparent shadow rim is forwarded
        /// to the parent window so neighboring controls still work in one click.
        private func mouseDown(_ event: NSEvent) -> NSEvent? {
            guard let field, suggestions != nil else { return event }
            if let panel, panel.owns(event.window) {
                if panel.containsCard(event) { return event }
                let screenPoint = panel.convertPointToScreen(event.locationInWindow)
                let parentWindow = field.window
                closeDropdown()
                if let parentWindow, parentWindow.frame.contains(screenPoint),
                   let forwarded = PCodeFloatingCardController.retargetMouseEvent(
                       event, to: parentWindow, screenPoint: screenPoint)
                {
                    NSApp.postEvent(forwarded, atStart: true)
                    return nil
                }
                return nil
            }
            if event.window === field.window,
               field.bounds.contains(field.convert(event.locationInWindow, from: nil)) {
                return event
            }
            closeDropdown()
            return event
        }
    }
}

// MARK: - Suggestion panel

/// A borderless child window under the address field. A `WKWebView` is a native view that
/// SwiftUI overlays draw beneath, so the dropdown lives in its own window that never becomes
/// key (the field keeps typing focus while rows take clicks).
@MainActor
private final class SuggestionPanel {
    private static let minWidth: CGFloat = 300

    private let window: NSPanel
    private let host: FirstMouseHostingView<PCodeBrowserSuggestionList>
    private weak var parent: NSWindow?

    init() {
        window = NonKeyPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = true
        window.becomesKeyOnlyIfNeeded = true
        host = FirstMouseHostingView(rootView: PCodeBrowserSuggestionList(model: nil, pick: { _ in }, hover: { _, _ in }))
        window.contentView = host
    }

    func show(
        _ model: PCodeBrowserAddressSuggestions,
        below field: NSView,
        in parent: NSWindow,
        pick: @escaping (Int) -> Void,
        hover: @escaping (Int, Bool) -> Void
    ) {
        let style = PCodeCardStyle.appOrDefault
        window.appearance = NSAppearance(named: style.palette.isLight ? .aqua : .darkAqua)
        window.ignoresMouseEvents = false
        host.rootView = PCodeBrowserSuggestionList(model: model, pick: pick, hover: hover)
        let fieldRect = parent.convertToScreen(field.convert(field.bounds, to: nil))
        let margin = PCodeFloatingCard.shadowMargin
        let width = min(max(fieldRect.width + 16, Self.minWidth), parent.frame.width - 8)
        host.frame.size.width = width + 2 * margin
        let height = host.fittingSize.height - 2 * margin
        // Under the field's rounded background, kept inside the window horizontally.
        let placed = PCodeFloatingPlacement.place(
            size: CGSize(width: width, height: height),
            anchor: fieldRect.insetBy(dx: -8, dy: 0),
            preferred: .below, alignment: .leading,
            bounds: parent.frame.insetBy(dx: 4, dy: 0))
        window.setFrame(placed.frame.insetBy(dx: -margin, dy: -margin), display: true)
        if self.parent !== parent {
            self.parent?.removeChildWindow(window)
            parent.addChildWindow(window, ordered: .above)
            self.parent = parent
        }
        window.orderFront(nil)
    }

    var frame: NSRect { window.frame }

    /// Whether `window` is the dropdown's own panel.
    func owns(_ window: NSWindow?) -> Bool { window === self.window }

    /// Whether a mouse event on the panel landed inside the visible card (not its shadow rim).
    func containsCard(_ event: NSEvent) -> Bool {
        guard event.window === window else { return false }
        let card = window.contentView?.bounds.insetBy(
            dx: PCodeFloatingCard.shadowMargin, dy: PCodeFloatingCard.shadowMargin) ?? .zero
        return card.contains(event.locationInWindow)
    }

    func convertPointToScreen(_ point: NSPoint) -> NSPoint {
        window.convertPoint(toScreen: point)
    }

    func dismiss() {
        window.ignoresMouseEvents = true
        parent?.removeChildWindow(window)
        parent = nil
        window.orderOut(nil)
    }

    private final class NonKeyPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
}

/// Rows take the first click even though their window is never key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The dropdown's rows: history (title + URL), then the search/open row, on the
/// shared floating card (its rim leaves room for the card's shadow).
private struct PCodeBrowserSuggestionList: View {
    let model: PCodeBrowserAddressSuggestions?
    let pick: (Int) -> Void
    let hover: (Int, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let model {
                ForEach(Array(model.rows.enumerated()), id: \.offset) { index, row in
                    rowView(row, selected: model.selection == index)
                        .onTapGesture { pick(index) }
                        .onHover { inside in hover(index, inside) }
                }
            }
        }
        .padding(PCodeFloatingCard.listPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pcodeCardSurface(.appOrDefault)
        .padding(PCodeFloatingCard.shadowMargin)
    }

    private func rowView(_ row: PCodeBrowserAddressSuggestions.Row, selected: Bool) -> some View {
        PCodeCardRow(highlighted: selected, verticalPadding: 4) {
            HStack(spacing: 7) {
                Image(systemName: icon(row))
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    if let host = row.host {
                        // The host first and never squeezed out; the page's own title after it.
                        HStack(spacing: 5) {
                            Text(host)
                                .cardFont(.body, weight: .semibold)
                                .lineLimit(1)
                                .layoutPriority(1)
                            if let title = row.pageTitle {
                                Text(title)
                                    .cardFont(.body)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    } else {
                        Text(row.title)
                            .cardFont(.body)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if let subtitle = row.subtitle {
                        Text(subtitle)
                            .cardFont(.detail)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func icon(_ row: PCodeBrowserAddressSuggestions.Row) -> String {
        switch row {
        case .history: return "clock"
        case .open: return "globe"
        case .search: return "magnifyingglass"
        }
    }
}
