import AppKit
import Combine
import PDFKit
import SwiftUI
import WebKit

// Small Browser interactions: keyboard shortcuts, reopening closed tabs, find in page,
// per-site zoom, dragging a tab to a page edge to split, the copy toast and the downloads
// popover. Each acts only while the Browser is what the user is in
// (`PCodeWorkspace.browserKeyTab`), so the composer and terminals keep their keys.

// MARK: - Shortcuts

/// Keys the Browser claims while it has the keyboard. Everything else passes through.
enum PCodeBrowserShortcut: Equatable {
    case reopenClosedTab
    case copyURL
    /// 1–8 pick that row of the sidebar; 9 is always the last row, as in Safari.
    case selectTab(Int)
    case find
    case print
    case zoom(PCodeFontSizeShortcut)

    static func match(charactersIgnoringModifiers chars: String?, modifierFlags: NSEvent.ModifierFlags) -> Self? {
        guard let chars = chars?.lowercased(), !chars.isEmpty else { return nil }
        let mods = modifierFlags.intersection([.command, .shift, .option, .control])
        if let zoom = PCodeFontSizeShortcut.match(charactersIgnoringModifiers: chars, modifierFlags: modifierFlags) {
            return .zoom(zoom)
        }
        if mods == [.command, .shift] {
            if chars == "t" { return .reopenClosedTab }
            if chars == "c" { return .copyURL }
        }
        guard mods == .command else { return nil }
        if chars == "f" { return .find }
        if chars == "p" { return .print }
        if chars.count == 1, let digit = Int(chars), (1...9).contains(digit) { return .selectTab(digit) }
        return nil
    }

    static func match(_ event: NSEvent) -> Self? {
        match(charactersIgnoringModifiers: event.charactersIgnoringModifiers, modifierFlags: event.modifierFlags)
    }

    /// The tab ⌘`digit` picks from the sidebar's rows, top to bottom.
    static func tab(forDigit digit: Int, in rows: [UUID]) -> UUID? {
        guard !rows.isEmpty, (1...9).contains(digit) else { return nil }
        if digit == 9 { return rows.last }
        return digit <= rows.count ? rows[digit - 1] : nil
    }
}

/// Whether a window's first responder leaves the keyboard to the Browser. Text inputs keep
/// their keys (the composer, terminals, the agent panel, the sidebar search) unless they are
/// the page itself or Browser chrome: the address field and the find bar.
enum PCodeBrowserKeyFocus {
    @MainActor
    static func allows(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return true }
        var ancestor: NSView? = view
        while let current = ancestor {
            if current is WKWebView || current is PDFView { return true }
            if current is Ghostty.SurfaceView { return false }
            ancestor = current.superview
        }
        if let editor = view as? NSTextView {
            // AppKit makes the field being edited its field editor's delegate.
            let field = editor.delegate as AnyObject?
            return editor.isFieldEditor
                && (field is PCodeBrowserAddressField.AddressTextField || field is PCodeBrowserFindField)
        }
        // Buttons, sidebar rows and SwiftUI hosting views leave the keyboard to the Browser.
        return true
    }

    /// Returns the open browser tab whose page (`WKWebView` or `PDFView`) directly owns `responder`,
    /// or `nil` when focus is outside a browser page (e.g. terminal, composer, sidebar).
    @MainActor
    static func focusedBrowserTab(for responder: NSResponder?) -> PCodeBrowserTab? {
        var ancestor = responder as? NSView
        while let current = ancestor {
            if let webView = current as? PCodeBrowserWebView {
                guard let tab = webView.browserTab, !tab.isClosed else { return nil }
                return tab
            }
            if let pdfView = current as? PCodeBrowserPDFKitView {
                guard let tab = pdfView.browserTab, !tab.isClosed else { return nil }
                return tab
            }
            if current is Ghostty.SurfaceView { return nil }
            ancestor = current.superview
        }
        return nil
    }
}

@MainActor
extension PCodeWorkspace {
    /// The tab the Browser's shortcuts act on, or nil when the Browser isn't what `window`
    /// shows with the keyboard: a sheet, the board, Peek, the Conductor or a text input
    /// outside the page keeps the key.
    func browserKeyTab(in window: NSWindow?) -> PCodeBrowserTab? {
        // The ⌘T palette has the keyboard while it's open, in either window.
        guard let window, window.attachedSheet == nil, browserPalette == nil else { return nil }
        if window === self.window {
            guard isGlobalBrowserFullWidth, !showingBoard, !peek.isShowing, !showingQuickAddTask,
                  !showingDirectoryPicker, editingTask == nil,
                  !isConductorFocused, !isConductorSplitOverlay else { return nil }
        } else if !isGlobalBrowserPoppedOut || !(window.windowController is PCodeGlobalBrowserWindowController) {
            return nil
        }
        guard PCodeBrowserKeyFocus.allows(window.firstResponder) else { return nil }
        if #available(macOS 15.4, *), let vault = PCodeBitwardenBrowser.shared.inlineStore(for: displayedBrowserStore.activeTab) {
            return vault.activeTab.isClosed ? nil : vault.activeTab
        }
        let tab = displayedBrowserStore.activeTab
        return tab.isClosed ? nil : tab
    }

    /// The tab that `⌘P` / `File > Print Page…` should print, or `nil` when a browser tab does
    /// not have focus (so `⌘P` continues to open the Quick File Picker in workspaces).
    func printableBrowserTab(in window: NSWindow?) -> PCodeBrowserTab? {
        guard let window, window.attachedSheet == nil, browserPalette == nil else { return nil }
        if window === self.window {
            guard !showingBoard, !peek.isShowing, !showingQuickAddTask,
                  !showingDirectoryPicker, editingTask == nil,
                  !isConductorFocused, !isConductorSplitOverlay else { return nil }
            if let focused = PCodeBrowserKeyFocus.focusedBrowserTab(for: window.firstResponder) {
                return focused
            }
            return browserKeyTab(in: window)
        }
        if isGlobalBrowserPoppedOut, window.windowController is PCodeGlobalBrowserWindowController {
            if let focused = PCodeBrowserKeyFocus.focusedBrowserTab(for: window.firstResponder) {
                return focused
            }
            return browserKeyTab(in: window)
        }
        return nil
    }

    /// Handles a Browser shortcut; false leaves the event to the rest of the app.
    func handleBrowserShortcut(_ event: NSEvent) -> Bool {
        if #available(macOS 15.4, *), event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           let vault = PCodeBitwardenBrowser.shared.inlineStore(for: displayedBrowserStore.activeTab), let window = event.window, window.attachedSheet == nil,
           PCodeBrowserKeyFocus.focusedBrowserTab(for: window.firstResponder) === vault.activeTab
            || browserKeyTab(in: window) === vault.activeTab {
            if event.charactersIgnoringModifiers == "t" {
                vault.newTab().requestAddressFocus()
                return true
            }
            if event.charactersIgnoringModifiers == "w" {
                if vault.tabs.count == 1 { PCodeBitwardenBrowser.shared.end(sourceID: displayedBrowserStore.activeTab.id) }
                else { vault.closeTab(vault.activeTabID) }
                return true
            }
        }
        guard let shortcut = PCodeBrowserShortcut.match(event) else { return false }
        if shortcut == .print {
            guard let tab = printableBrowserTab(in: event.window) else { return false }
            // Outside full-width/popped-out Browser, let ⌘P fall through to Quick File Picker
            // when the inspector browser tab is blank.
            let isDedicatedBrowser = isGlobalBrowserFullWidth
                || (isGlobalBrowserPoppedOut && event.window?.windowController is PCodeGlobalBrowserWindowController)
            if !tab.canPrint, !isDedicatedBrowser { return false }
            guard !tab.settings.isBitwardenIsolated else { return true }
            if !tab.printPage() { NSSound.beep() }
            return true
        }
        guard let tab = browserKeyTab(in: event.window) else { return false }
        switch shortcut {
        case .reopenClosedTab:
            guard !tab.settings.isBitwardenIsolated else { return true }
            if !reopenClosedBrowserTab() { NSSound.beep() }
        case .copyURL:
            copyBrowserURL(of: tab)
        case .selectTab(let digit):
            if #available(macOS 15.4, *), let vault = PCodeBitwardenBrowser.shared.inlineStore(for: displayedBrowserStore.activeTab) {
                if let index = PCodeBrowserWindowController.tabIndex(forDigit: digit, count: vault.tabs.count) {
                    vault.selectTab(vault.tabs[index].id)
                }
                return true
            }
            guard let id = PCodeBrowserShortcut.tab(forDigit: digit, in: browserRegistry.sidebarRows(in: activeSpace)) else {
                NSSound.beep()
                return true
            }
            showBrowserTab(id)
        case .find:
            tab.showFind()
        case .print:
            break
        case .zoom(let action):
            tab.zoom(action)
        }
        return true
    }

    /// Reopens the most recently closed tab in its profile and folder.
    @discardableResult
    func reopenClosedBrowserTab(id: UUID? = nil, in space: UUID? = nil) -> Bool {
        let settings = globalBrowserStore.settings
        let target = space.flatMap { id in browserRegistry.spaces.first { $0.id == id }?.id } ?? activeSpaceID
        while let closed = browserRegistry.popClosedTab(id: id, in: target) {
            guard let url = URL(string: closed.url),
                  let profile = settings.profile(id: closed.profileID)?.id else { continue }
            let destination = browserRegistry.globalStore(for: closed.spaceID ?? target)
            let tab = destination.newTab(url: url, profileID: profile)
            browserRegistry.move(tab.id, toFolder: closed.folder)
            if let customTitle = closed.customTitle { browserRegistry.rename(tab.id, to: customTitle) }
            if closed.pinned { browserRegistry.setPinned([tab.id], true) }
            showRestoredBrowserTab(tab)
            return true
        }
        return false
    }

    /// URL copied by `⇧⌘C` for `tab`, or nil when isolated/blank.
    static func copyableBrowserURL(of tab: PCodeBrowserTab) -> String? {
        guard !tab.settings.isBitwardenIsolated else { return nil }
        let string: String
        if tab.navigationError != nil {
            string = tab.displayedURLString
        } else {
            string = tab.loadedWebView?.url?.absoluteString ?? tab.committedURL?.absoluteString
                ?? tab.deferredURL?.absoluteString ?? ""
        }
        guard !string.isEmpty, string != "about:blank" else { return nil }
        return string
    }

    func copyBrowserURL(of tab: PCodeBrowserTab) {
        guard let string = Self.copyableBrowserURL(of: tab) else {
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        PCodeBrowserToast.shared.show("Copied page URL")
    }
}

// MARK: - Recently closed tabs

/// A closed tab, enough to open it again. The URL is the scrubbed history key: no
/// fragments, credentials or token parameters.
struct PCodeBrowserClosedTab: Equatable {
    let id = UUID()
    let pageTitle: String?
    let url: String
    let profileID: UUID
    let folder: String?
    let pinned: Bool
    var spaceID: UUID?
    let customTitle: String?

    /// Bounded, in memory only.
    static let limit = 25

    @MainActor init?(entry: PCodeBrowserEntry, profileID: UUID) {
        pageTitle = PCodeBrowserArchivedTab.sanitizedTitle(entry.tab.pageTitle)
        guard let url = URL(string: entry.url), let host = url.host, !host.isEmpty,
              let key = PCodeBrowserHistory.key(for: url) else { return nil }
        self.url = key
        self.profileID = profileID
        folder = entry.folder
        pinned = entry.pinned
        spaceID = entry.spaceID
        customTitle = entry.customTitle
    }
}

// MARK: - Find in page

/// The find bar over a web page. PDFs have their own find field, which `show(in: nil)` focuses.
@MainActor
final class PCodeBrowserFindModel: ObservableObject {
    @Published var isVisible = false
    @Published var query = ""
    @Published private(set) var noMatch = false
    /// Bumped to move the keyboard into the find field (web or PDF).
    @Published private(set) var focusRequest = 0
    weak var webView: WKWebView?

    /// Opens the bar over `webView`, or with nil just focuses the PDF's own find field.
    func show(in webView: WKWebView?) {
        if let webView {
            self.webView = webView
            isVisible = true
        }
        focusRequest += 1
    }

    func hide(restoreFocus: Bool = true) {
        isVisible = false
        noMatch = false
        if let webView {
            // An empty search clears WebKit's highlight.
            webView.find("", configuration: WKFindConfiguration()) { _ in }
            if restoreFocus {
                webView.window?.makeFirstResponder(webView)
            }
        }
    }

    func find(backwards: Bool = false) {
        let text = query
        guard let webView, !text.isEmpty else {
            noMatch = false
            return
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        webView.find(text, configuration: configuration) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.query == text else { return }
                self.noMatch = !result.matchFound
            }
        }
    }
}

/// The find bar's text field; `PCodeBrowserKeyFocus` recognizes it as Browser chrome.
final class PCodeBrowserFindField: NSSearchField {}

private struct PCodeBrowserFindFieldView: NSViewRepresentable {
    @ObservedObject var model: PCodeBrowserFindModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> PCodeBrowserFindField {
        let field = PCodeBrowserFindField()
        field.placeholderString = "Find on page"
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.focusRingType = .none
        field.controlSize = .small
        field.font = .systemFont(ofSize: 12)
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Find on page")
        return field
    }

    func updateNSView(_ field: PCodeBrowserFindField, context: Context) {
        context.coordinator.model = model
        if field.stringValue != model.query { field.stringValue = model.query }
        field.textColor = model.noMatch ? .systemRed : .labelColor
        if context.coordinator.focusRequest != model.focusRequest {
            context.coordinator.focusRequest = model.focusRequest
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var model: PCodeBrowserFindModel
        var focusRequest = 0

        init(model: PCodeBrowserFindModel) { self.model = model }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSSearchField else { return }
            MainActor.assumeIsolated {
                model.query = field.stringValue
                model.find()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            MainActor.assumeIsolated {
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    model.find(backwards: NSEvent.modifierFlags.contains(.shift))
                    return true
                case #selector(NSResponder.cancelOperation(_:)):
                    model.hide()
                    return true
                default:
                    return false
                }
            }
        }
    }
}

/// The compact find bar shown at the top trailing corner of a web page.
struct PCodeBrowserFindBar: View {
    @ObservedObject var model: PCodeBrowserFindModel

    var body: some View {
        if model.isVisible {
            HStack(spacing: 4) {
                PCodeBrowserFindFieldView(model: model)
                    .frame(width: 180)
                button("chevron.up", help: "Previous match (⇧↩)") { model.find(backwards: true) }
                button("chevron.down", help: "Next match (↩)") { model.find() }
                button("xmark", help: "Close find bar (Esc)") { model.hide() }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
            .padding(8)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Find on page")
        }
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.query.isEmpty && symbol != "xmark")
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Page zoom

/// Page zoom remembered per site (host and port) per profile, in user defaults.
@MainActor
final class PCodeBrowserZoomStore {
    static let shared = PCodeBrowserZoomStore()
    /// Safari's steps.
    static let levels: [Double] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]
    static let defaultsKey = "browser.pageZoom"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// `host[:port]`, lowercased; nil for pages without a host (blank, files, data).
    static func siteKey(for url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    static func next(_ zoom: Double, _ action: PCodeFontSizeShortcut) -> Double {
        switch action {
        case .increase: return levels.first { $0 > zoom + 0.001 } ?? levels.last!
        case .decrease: return levels.last { $0 < zoom - 0.001 } ?? levels.first!
        case .reset: return 1
        }
    }

    private var all: [String: [String: Double]] {
        defaults.dictionary(forKey: Self.defaultsKey) as? [String: [String: Double]] ?? [:]
    }

    func zoom(site: String, profile: UUID) -> Double {
        all[profile.uuidString]?[site] ?? 1
    }

    func setZoom(_ zoom: Double, site: String, profile: UUID) {
        var all = self.all
        var sites = all[profile.uuidString] ?? [:]
        sites[site] = abs(zoom - 1) < 0.001 ? nil : zoom
        all[profile.uuidString] = sites.isEmpty ? nil : sites
        defaults.set(all, forKey: Self.defaultsKey)
    }
}

@MainActor
extension PCodeBrowserTab {
    /// The web view if this open tab has built one; never builds one just to look.
    var loadedWebView: WKWebView? {
        hasWebView && !isClosed ? webView : nil
    }

    /// Opens web find or focuses PDF find unless a navigation error overlay is active.
    func showFind() {
        guard !isClosed, navigationError == nil else { return }
        find.show(in: pdfDocument == nil ? loadedWebView : nil)
    }

    /// ⌘+ / ⌘- / ⌘0 on the page: the PDF's own zoom, or the page zoom saved for this site.
    func zoom(_ action: PCodeFontSizeShortcut) {
        if let pdf = pdfView {
            switch action {
            case .increase: pdf.zoomIn(nil)
            case .decrease: pdf.zoomOut(nil)
            case .reset: pdf.autoScales = true
            }
            return
        }
        guard let view = loadedWebView else { return }
        let next = PCodeBrowserZoomStore.next(Double(view.pageZoom), action)
        setPageZoom(CGFloat(next), on: view)
        if let site = PCodeBrowserZoomStore.siteKey(for: view.url) {
            PCodeBrowserZoomStore.shared.setZoom(next, site: site, profile: historyProfileID)
        }
        PCodeBrowserToast.shared.show("Zoom \(Int((next * 100).rounded()))%")
    }

    /// A new document takes its site's saved zoom (WebKit keeps the old page's otherwise).
    func applySavedZoom(_ view: WKWebView) {
        let zoom = PCodeBrowserZoomStore.siteKey(for: view.url)
            .map { PCodeBrowserZoomStore.shared.zoom(site: $0, profile: historyProfileID) } ?? 1
        setPageZoom(CGFloat(zoom), on: view)
    }

    /// Sets `view`'s page zoom and mirrors it in `pageZoom` for the viewport frame.
    func setPageZoom(_ zoom: CGFloat, on view: WKWebView) {
        if abs(view.pageZoom - zoom) > 0.001 { view.pageZoom = zoom }
        if abs(pageZoom - view.pageZoom) > 0.001 { pageZoom = view.pageZoom }
        // A windowless view has no SwiftUI frame to follow the zoom: resize it here.
        if view.window == nil, let viewport {
            let size = Self.viewportFrameSize(viewport, pageZoom: view.pageZoom)
            if view.frame.size != size { view.setFrameSize(size) }
        }
    }
}

// MARK: - Toast

/// A brief confirmation over the Browser ("Copied page URL", "Zoom 125%").
@MainActor
final class PCodeBrowserToast: ObservableObject {
    static let shared = PCodeBrowserToast()
    @Published private(set) var message: String?
    private var hide: DispatchWorkItem?

    func show(_ text: String, for duration: TimeInterval = 1.4) {
        hide?.cancel()
        message = text
        let work = DispatchWorkItem { [weak self] in self?.message = nil }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}

struct PCodeBrowserToastView: View {
    @ObservedObject var toast = PCodeBrowserToast.shared

    var body: some View {
        ZStack {
            if let message = toast.message {
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
                    .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
                    .padding(.top, 12)
                    .transition(.opacity)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .animation(.easeOut(duration: 0.15), value: toast.message)
        .allowsHitTesting(false)
    }
}

// MARK: - Drag a tab to a page edge to split

/// Routes a sidebar tab dropped on a page's left or right edge to the Browser that shows
/// the page. The view owning the split registers while mounted.
@MainActor
enum PCodeBrowserEdgeDrop {
    /// How much of the page width, from each edge, takes a drop.
    static let edgeFraction: CGFloat = 0.3

    enum Preview: Equatable {
        /// Open beside the page on that side.
        case half(PCodeBrowserSplit.Side)
        /// Replace the page (a pane of an existing split).
        case whole
    }

    struct Handler {
        let preview: (_ page: UUID, _ side: PCodeBrowserSplit.Side) -> Preview?
        let perform: (_ dropped: UUID, _ page: UUID, _ side: PCodeBrowserSplit.Side) -> Bool
    }

    private static var handlers: [UUID: Handler] = [:]

    static func register(owner: UUID, _ handler: Handler) { handlers[owner] = handler }
    static func unregister(owner: UUID) { handlers[owner] = nil }

    static func side(x: CGFloat, width: CGFloat) -> PCodeBrowserSplit.Side? {
        guard width > 0 else { return nil }
        if x <= width * edgeFraction { return .leading }
        if x >= width * (1 - edgeFraction) { return .trailing }
        return nil
    }

    static func preview(page: UUID, side: PCodeBrowserSplit.Side) -> Preview? {
        handlers.values.lazy.compactMap { $0.preview(page, side) }.first
    }

    static func drop(_ id: UUID, page: UUID, side: PCodeBrowserSplit.Side) -> Bool {
        handlers.values.contains { $0.preview(page, side) != nil && $0.perform(id, page, side) }
    }
}

extension PCodeBrowserWebView {
    private static let highlightID = NSUserInterfaceItemIdentifier("pcode.browser.edgeDropHighlight")

    /// The sidebar tab being dragged over this page, if any.
    func draggedTab(_ info: NSDraggingInfo) -> UUID? {
        guard let string = info.draggingPasteboard.string(forType: .string) else { return nil }
        return PCodeBrowserTabDrag.ids(from: string).first
    }

    /// Where a tab dropped at this point would go, or nil to leave the drag to WebKit.
    func edgeDropTarget(_ info: NSDraggingInfo) -> (side: PCodeBrowserSplit.Side, preview: PCodeBrowserEdgeDrop.Preview)? {
        guard let page = browserTab?.id, draggedTab(info) != nil else { return nil }
        let point = convert(info.draggingLocation, from: nil)
        guard let side = PCodeBrowserEdgeDrop.side(x: point.x, width: bounds.width),
              let preview = PCodeBrowserEdgeDrop.preview(page: page, side: side) else { return nil }
        return (side, preview)
    }

    func showEdgeHighlight(_ preview: PCodeBrowserEdgeDrop.Preview?) {
        let existing = subviews.first { $0.identifier == Self.highlightID }
        guard let preview else {
            existing?.removeFromSuperview()
            return
        }
        let highlight = existing ?? {
            let view = PCodeBrowserEdgeHighlightView()
            view.identifier = Self.highlightID
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
            view.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
            view.layer?.borderWidth = 2
            addSubview(view)
            return view
        }()
        var frame = bounds
        if case .half(let side) = preview {
            frame.size.width = bounds.width / 2
            if side == .trailing { frame.origin.x = bounds.width / 2 }
        }
        highlight.frame = frame
    }
}

private final class PCodeBrowserEdgeHighlightView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Downloads

/// Every Browser download across runs, for the toolbar's downloads popover. Persisted to
/// `browser-downloads.json` in Application Support alongside other browser state; the per-tab
/// agent ledger (`PCodeBrowserDownloads.status`) keeps no names or paths.
@MainActor
final class PCodeBrowserDownloadList: ObservableObject {
    static let shared = PCodeBrowserDownloadList(file: PCodeBrowserDownloadList.defaultFile)
    static let limit = 100

    nonisolated static var defaultFile: URL? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
        return PCodeBrowserHistory.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("browser-downloads.json")
    }

    enum State: String, Codable, Equatable, Sendable {
        case waiting, downloading, completed, cancelled, failed, interrupted

        var isActive: Bool { self == .waiting || self == .downloading }
    }

    struct Item: Identifiable, Equatable {
        let id: String
        var name: String
        var state: State
        var fraction: Double?
        var destination: URL?
        var byteCount: Int64?
        var date: Date
        var errorMessage: String?

        init(
            id: String,
            name: String,
            state: State,
            fraction: Double? = nil,
            destination: URL? = nil,
            byteCount: Int64? = nil,
            date: Date = Date(),
            errorMessage: String? = nil
        ) {
            self.id = id
            self.name = name
            self.state = state
            self.fraction = fraction
            self.destination = destination
            self.byteCount = byteCount
            self.date = date
            self.errorMessage = errorMessage
        }
    }

    private struct SavedFile: Codable {
        var version = 1
        var items: [SavedItem]
    }

    private struct LossySavedFile: Decodable {
        var items: [Lossy<SavedItem>] = []

        private enum CodingKeys: String, CodingKey { case items }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            items = (try? container.decodeIfPresent([Lossy<SavedItem>].self, forKey: .items)) ?? []
        }

        struct Lossy<Value: Decodable>: Decodable {
            let value: Value?
            init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
        }
    }

    private struct SavedItem: Codable {
        let id: String
        let name: String
        let destinationPath: String?
        let byteCount: Int64?
        let date: Date
        let state: State
        let errorMessage: String?

        init?(item: Item) {
            // Skip unanswered save-panel prompts so quitting mid-sheet doesn't leave a ghost row.
            if item.state == .waiting && item.destination == nil && item.name == "Download" {
                return nil
            }
            self.id = item.id
            self.name = item.name
            self.destinationPath = item.state == .completed ? item.destination?.path : nil
            self.byteCount = item.byteCount
            self.date = item.date
            self.state = item.state
            self.errorMessage = item.state == .failed ? item.errorMessage : nil
        }
    }

    @Published private(set) var items: [Item] = []
    /// Completed item IDs whose destination file was not found on disk.
    @Published private(set) var missingFileIDs: Set<String> = []
    private var progress: [String: Progress] = [:]
    private var cancel: [String: () -> Void] = [:]
    private var timer: Timer?
    private let file: URL?
    private let now: () -> Date
    private var terminateObserver: NSObjectProtocol?

    /// Test hooks for Reveal in Finder and existence checks.
    var fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    var revealURLs: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }

    init(file: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.file = file
        self.now = now
        if file != nil {
            load()
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.save() }
            }
        }
    }

    deinit {
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
    }

    var hasActive: Bool { items.contains { $0.state.isActive } }

    func started(id: String, progress: Progress, cancel: @escaping () -> Void) {
        items.insert(Item(id: id, name: "Download", state: .waiting, date: now()), at: 0)
        trimToLimit()
        self.progress[id] = progress
        self.cancel[id] = cancel
        startPolling()
    }

    func destinationChosen(id: String, destination: URL) {
        update(id) {
            $0.name = destination.lastPathComponent
            $0.destination = destination
            $0.state = .downloading
        }
        missingFileIDs.remove(id)
        save()
    }

    func finished(
        id: String,
        state: State,
        destination: URL? = nil,
        byteCount: Int64? = nil,
        suggestedName: String? = nil,
        errorMessage: String? = nil
    ) {
        let trackedProgress = progress.removeValue(forKey: id)
        cancel[id] = nil
        let wasWaiting = items.first { $0.id == id }?.state == .waiting
        update(id) {
            $0.state = state
            $0.date = now()
            $0.errorMessage = state == .failed ? errorMessage : nil
            if $0.name == "Download", let suggestedName, !suggestedName.isEmpty {
                $0.name = suggestedName
            }
            if state == .completed {
                $0.fraction = 1
                if let destination {
                    $0.destination = destination
                    $0.name = destination.lastPathComponent
                }
                if let byteCount {
                    $0.byteCount = byteCount
                } else if let path = $0.destination?.path,
                          let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value {
                    $0.byteCount = size
                } else if let trackedProgress {
                    let count = trackedProgress.completedUnitCount > 0
                        ? trackedProgress.completedUnitCount
                        : trackedProgress.totalUnitCount
                    if count > 0 { $0.byteCount = count }
                }
            } else {
                $0.fraction = nil
                $0.destination = nil
                if let byteCount {
                    $0.byteCount = byteCount
                } else if let trackedProgress, trackedProgress.totalUnitCount > 0 {
                    $0.byteCount = trackedProgress.totalUnitCount
                }
            }
        }
        // A save panel the user cancelled leaves nothing worth listing.
        if state == .cancelled && wasWaiting {
            items.removeAll { $0.id == id }
        }
        missingFileIDs.remove(id)
        trimToLimit()
        save()
    }

    func cancelDownload(_ id: String) { cancel[id]?() }

    func remove(_ id: String) {
        if let cancelAction = cancel[id] {
            cancelAction()
        }
        progress[id] = nil
        cancel[id] = nil
        missingFileIDs.remove(id)
        let before = items.count
        items.removeAll { $0.id == id }
        if items.count != before { save() }
    }

    func clearFinished() {
        let before = items.count
        items.removeAll { !$0.state.isActive }
        missingFileIDs.formIntersection(Set(items.map(\.id)))
        if items.count != before { save() }
    }

    /// Refreshes which completed downloads are missing from disk (called when the popover opens).
    func refreshMissingFiles() {
        var missing = Set<String>()
        for item in items where item.state == .completed {
            if let path = item.destination?.path {
                if !fileExists(path) { missing.insert(item.id) }
            } else {
                missing.insert(item.id)
            }
        }
        if missing != missingFileIDs { missingFileIDs = missing }
    }

    /// Reveals a completed download in Finder if its file still exists; otherwise marks it missing.
    @discardableResult
    func revealInFinder(_ id: String) -> Bool {
        guard let item = items.first(where: { $0.id == id }),
              item.state == .completed,
              let destination = item.destination else {
            missingFileIDs.insert(id)
            return false
        }
        guard fileExists(destination.path) else {
            missingFileIDs.insert(id)
            return false
        }
        missingFileIDs.remove(id)
        revealURLs([destination])
        return true
    }

    private func trimToLimit() {
        while items.count > Self.limit,
              let oldest = items.lastIndex(where: { !$0.state.isActive }) {
            let removed = items.remove(at: oldest)
            missingFileIDs.remove(removed.id)
        }
    }

    private func load() {
        guard let file, let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode(LossySavedFile.self, from: data) else { return }
        var loaded: [Item] = []
        var needsRewrite = false
        for saved in decoded.items.compactMap(\.value) {
            if saved.state.isActive {
                needsRewrite = true
                if saved.state == .waiting && saved.destinationPath == nil && saved.name == "Download" {
                    continue
                }
                loaded.append(Item(
                    id: saved.id,
                    name: saved.name,
                    state: .interrupted,
                    fraction: nil,
                    destination: nil,
                    byteCount: saved.byteCount,
                    date: saved.date
                ))
            } else {
                let destination: URL? = saved.state == .completed
                    ? saved.destinationPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                    : nil
                loaded.append(Item(
                    id: saved.id,
                    name: saved.name,
                    state: saved.state,
                    fraction: saved.state == .completed ? 1 : nil,
                    destination: destination,
                    byteCount: saved.byteCount,
                    date: saved.date,
                    errorMessage: saved.state == .failed ? saved.errorMessage : nil
                ))
            }
        }
        if loaded.count > Self.limit {
            loaded.removeLast(loaded.count - Self.limit)
            needsRewrite = true
        }
        items = loaded
        if needsRewrite { save() }
    }

    private func save() {
        guard let file else { return }
        let saved = items.compactMap(SavedItem.init(item:))
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(SavedFile(items: saved)).write(to: file, options: .atomic)
        } catch {
            NSLog("Could not save browser downloads: %@", error.localizedDescription)
        }
    }

    private func update(_ id: String, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private func startPolling() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        for (id, progress) in progress {
            let fraction = progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
            let total = progress.totalUnitCount > 0 ? progress.totalUnitCount : nil
            update(id) {
                if $0.fraction != fraction { $0.fraction = fraction }
                if let total, $0.byteCount != total { $0.byteCount = total }
            }
        }
        if progress.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// Toolbar icon for the downloads popover. Hidden when the downloads list is empty.
struct PCodeBrowserDownloadsButton: View {
    @ObservedObject var list = PCodeBrowserDownloadList.shared
    /// Use full window title-bar metrics (`28×26`, `13pt`) when hosted in the main title bar.
    var titleBarSized: Bool = false
    @State private var showing = false

    var body: some View {
        if !list.items.isEmpty {
            Button { showing.toggle() } label: {
                Image(systemName: list.hasActive ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .font(titleBarSized ? PCodeChromeStyle.titleBarIconFont : .system(size: 11.5, weight: .medium))
                    .frame(
                        width: titleBarSized ? PCodeChromeStyle.titleBarIconWidth : 24,
                        height: titleBarSized ? PCodeChromeStyle.titleBarControlHeight : 22
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(
                PCodeTitleBarButtonStyle(
                    active: showing,
                    accented: list.hasActive,
                    cornerRadius: titleBarSized ? PCodeChromeStyle.titleBarCornerRadius : 5
                )
            )
            .help("Downloads")
            .accessibilityLabel(list.hasActive ? "Downloads (in progress)" : "Downloads")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                PCodeBrowserDownloadsPopover(list: list)
            }
        }
    }
}

private struct PCodeBrowserDownloadsPopover: View {
    @ObservedObject var list: PCodeBrowserDownloadList

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Downloads").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Clear") { list.clearFinished() }
                    .controlSize(.small)
                    .disabled(!list.items.contains { !$0.state.isActive })
            }
            if list.items.count > 7 {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(list.items) { item in row(item) }
                    }
                }
                .frame(height: 300)
            } else {
                ForEach(list.items) { item in row(item) }
            }
        }
        .padding(12)
        .frame(width: 320)
        .onAppear { list.refreshMissingFiles() }
    }

    private func row(_ item: PCodeBrowserDownloadList.Item) -> some View {
        let isMissing = item.state == .completed && list.missingFileIDs.contains(item.id)
        return HStack(spacing: 8) {
            Image(systemName: icon(item.state, missing: isMissing))
                .foregroundStyle(item.state == .failed || item.state == .interrupted ? Color.red : Color.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                switch item.state {
                case .downloading:
                    if let fraction = item.fraction {
                        ProgressView(value: fraction).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                default:
                    Text(subtitle(item, missing: isMissing))
                        .font(.system(size: 10.5))
                        .foregroundStyle(item.state == .failed ? Color.red : Color.secondary)
                        .lineLimit(item.state == .failed ? 2 : 1)
                        .help(item.errorMessage ?? "")
                }
            }
            Spacer(minLength: 0)
            if item.state.isActive {
                Button { list.cancelDownload(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Cancel download")
            } else {
                if item.state == .completed, item.destination != nil, !isMissing {
                    Button { list.revealInFinder(item.id) } label: {
                        Image(systemName: "magnifyingglass.circle")
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Show in Finder")
                }
                Button { list.remove(item.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove from list")
            }
        }
    }

    private func icon(_ state: PCodeBrowserDownloadList.State, missing: Bool) -> String {
        switch state {
        case .waiting, .downloading: return "arrow.down.circle"
        case .completed: return missing ? "questionmark.circle" : "checkmark.circle"
        case .cancelled: return "minus.circle"
        case .failed: return "exclamationmark.triangle"
        case .interrupted: return "exclamationmark.circle"
        }
    }

    private func subtitle(_ item: PCodeBrowserDownloadList.Item, missing: Bool) -> String {
        var parts: [String] = []
        switch item.state {
        case .waiting:
            return "Choosing where to save…"
        case .downloading:
            return "Downloading"
        case .completed:
            if missing { parts.append("File not found") }
            if let byteCount = item.byteCount {
                parts.append(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))
            } else if !missing {
                parts.append("Done")
            }
        case .cancelled:
            parts.append("Cancelled")
        case .failed:
            if let message = item.errorMessage, !message.isEmpty {
                parts.append(message)
            } else {
                parts.append("Failed")
            }
        case .interrupted:
            parts.append("Interrupted")
        }
        parts.append(Self.relativeDate(item.date))
        return parts.joined(separator: " · ")
    }

    private static func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
