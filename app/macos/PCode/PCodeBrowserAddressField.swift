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
}

extension PCodeBrowserSearchEngine {
    /// The engine's name in "Search … for": the preset's name, or a custom template's host.
    var displayName: String {
        guard preset == .custom else { return preset.label }
        return URLComponents(string: effectiveTemplate.replacingOccurrences(of: Self.placeholder, with: "q"))?
            .host.map(PCodeBrowserHistory.displayURL) ?? preset.label
    }
}

// MARK: - Address field

/// The browser toolbar's address field: an `NSTextField` (so it can catch ↑/↓/Return/Esc and
/// select all on focus) whose suggestions float in a child panel above the web view.
struct PCodeBrowserAddressField: NSViewRepresentable {
    @ObservedObject var tab: PCodeBrowserTab

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = AddressTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 11.5)
        field.placeholderString = "Search or enter URL"
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.stringValue = tab.addressBarText
        context.coordinator.attach(field)
        context.coordinator.tab = tab
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        if coordinator.tab !== tab {
            coordinator.tab = tab
            coordinator.closeDropdown()
        }
        // Don't overwrite what the user is typing; navigation updates land once they leave.
        if field.currentEditor() == nil, field.stringValue != tab.addressBarText {
            field.stringValue = tab.addressBarText
        }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.detach()
    }

    /// Selects all its text when a click focuses it (a keyboard focus already does).
    final class AddressTextField: NSTextField {
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
        }

        override func mouseDown(with event: NSEvent) {
            let wasEditing = currentEditor() != nil
            super.mouseDown(with: event)
            if !wasEditing { currentEditor()?.selectAll(nil) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        weak var tab: PCodeBrowserTab?
        private weak var field: NSTextField?
        private var suggestions: PCodeBrowserAddressSuggestions?
        private var panel: SuggestionPanel?
        private var windowObservers: [NSObjectProtocol] = []

        func attach(_ field: NSTextField) {
            self.field = field
        }

        func detach() {
            closeDropdown()
            removeWindowObservers()
        }

        // MARK: Delegate

        func controlTextDidBeginEditing(_ obj: Notification) {
            observeWindow()
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field, let tab else { return }
            tab.addressBarText = field.stringValue
            refreshSuggestions()
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            closeDropdown()
            removeWindowObservers()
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
            case #selector(NSResponder.insertNewline(_:)):
                submit(suggestions?.returnURL)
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

        /// Hands focus to the page. `revert` restores the current URL first (Esc).
        private func leaveField(revert: Bool) {
            guard let field, let tab else { return }
            if revert {
                tab.addressBarText = tab.currentURLString
                field.stringValue = tab.currentURLString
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
            guard PCodeBrowserAddressSuggestions.shows(text: text, currentURL: tab.currentURLString) else {
                closeDropdown()
                return
            }
            let next = tab.addressSuggestions(for: text)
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
        }

        func closeDropdown() {
            suggestions = nil
            panel?.dismiss()
        }

        private func observeWindow() {
            removeWindowObservers()
            guard let window = field?.window else { return }
            let center = NotificationCenter.default
            windowObservers = [
                center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
                    [weak self] _ in MainActor.assumeIsolated { self?.closeDropdown() }
                },
                center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) {
                    [weak self] _ in MainActor.assumeIsolated { self?.renderDropdown() }
                },
            ]
        }

        private func removeWindowObservers() {
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
            windowObservers.removeAll()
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
        window.hasShadow = true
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
        host.rootView = PCodeBrowserSuggestionList(model: model, pick: pick, hover: hover)
        let fieldRect = parent.convertToScreen(field.convert(field.bounds, to: nil))
        let width = min(max(fieldRect.width + 16, Self.minWidth), parent.frame.width - 8)
        let height = host.fittingSize.height
        // Under the field's rounded background, kept inside the window horizontally.
        var x = fieldRect.minX - 8
        x = min(x, parent.frame.maxX - width - 4)
        x = max(x, parent.frame.minX + 4)
        window.setFrame(NSRect(x: x, y: fieldRect.minY - 6 - height, width: width, height: height), display: true)
        if self.parent !== parent {
            self.parent?.removeChildWindow(window)
            parent.addChildWindow(window, ordered: .above)
            self.parent = parent
        }
        window.orderFront(nil)
    }

    func dismiss() {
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

/// The dropdown's rows: history (title + URL), then the search/open row.
private struct PCodeBrowserSuggestionList: View {
    let model: PCodeBrowserAddressSuggestions?
    let pick: (Int) -> Void
    let hover: (Int, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let model {
                ForEach(Array(model.rows.enumerated()), id: \.offset) { index, row in
                    rowView(row, selected: model.selection == index)
                        .contentShape(Rectangle())
                        .onTapGesture { pick(index) }
                        .onHover { inside in hover(index, inside) }
                }
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func rowView(_ row: PCodeBrowserAddressSuggestions.Row, selected: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon(row))
                .font(.system(size: 10.5))
                .foregroundStyle(selected ? Color.white : Color.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let subtitle = row.subtitle {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(selected ? Color.white : Color.primary)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(selected ? Color.accentColor : Color.clear)
        )
    }

    private func icon(_ row: PCodeBrowserAddressSuggestions.Row) -> String {
        switch row {
        case .history: return "clock"
        case .open: return "globe"
        case .search: return "magnifyingglass"
        }
    }
}
