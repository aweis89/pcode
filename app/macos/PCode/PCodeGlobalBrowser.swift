import AppKit
import Combine
import Foundation
import SwiftUI

/// The pane describes where a tab is being viewed, not who may drive it.
struct PCodeBrowserScopeMode {
    let browser: PCodeWindowBrowser
    let pane: PCodeSessionPane?
}

struct PCodeBrowserSidebar: View {
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        PCodeBrowserNavigator(browser: browser, registry: browser.registry, selectedID: store.activeTabID)
    }
}

@MainActor
extension PCodeWindowBrowser {
    func usesSidebarAddress(_ settings: PCodeBrowserSettingsStore, sidebarVisible: Bool) -> Bool {
        settings.settings.addressPlacement.usesSidebar(
            sidebarVisible: sidebarVisible && !sessionSearch.isActive,
            workspaceSplit: layout.isSplit, browserSplit: !presentation.splitTabIDs.isEmpty,
            toolbarFits: presentation.toolbarFitsAddress)
    }

    var addressShortcutEnabled: Bool {
        isFullWidth && !peek.isShowing && !host.conductorHasKeyboard() && palette == nil
    }
}

/// Keep the site and page actions in the sidebar, but edit above the page so long URLs
/// and the suggestion panel aren't constrained to the width of the tab list.
struct PCodeBrowserSidebarAddress: View {
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        PCodeObserved(store.settings) { settings in
            if browser.usesSidebarAddress(settings, sidebarVisible: true) {
                PCodeBrowserProfileSurface(source: store.activeTab) {
                    ordinaryAddress
                } vault: { protectedStore in
                    PCodeBrowserAddressField(tab: protectedStore.activeTab, compactAtRest: true,
                                             commandLEnabled: { [weak browser = browser] in
                                                 browser?.addressShortcutEnabled == true
                                             })
                        .frame(minHeight: 28).padding(.horizontal, 9)
                }
            }
        }
    }

    private var ordinaryAddress: some View {
        PCodeObserved(store.activeTab) { tab in
            let displayedURL = tab.displayedURLString
            HStack(spacing: 3) {
                Button {
                    NotificationCenter.default.post(name: BrowserOmnibox.open, object: browser)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        Text(displayedURL.isEmpty ? "Search or enter URL" : PCodeBrowserAddressDisplay.compact(displayedURL))
                            .lineLimit(1).truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(displayedURL.isEmpty ? "Search or enter URL (⌘L)" : "\(displayedURL) (⌘L)")
                PCodeBrowserPictureInPictureButton(tab: tab)
                if PCodeBrowserFill.showsInline(store) {
                    PCodeBrowserFillButton(store: store, embedded: true)
                }
                Button(action: tab.reloadOrStop) {
                    Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(PCodeAddressAccessoryButtonStyle())
                .help(tab.isLoading ? "Stop loading" : "Reload")
            }
            .font(.system(size: 12))
            .padding(.leading, 9).padding(.trailing, 4)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .floatingCard(isPresented: Binding(
                get: { !store.credentialChoices.isEmpty },
                set: { if !$0 { store.dismissCredentialChoices() } }
            ), edge: .below) { PCodeBrowserCredentialPicker(store: store) }
        }
    }
}

private struct BrowserOmnibox: View {
    static let open = Notification.Name("PCodeBrowserOpenOmnibox")
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var tab: PCodeBrowserTab
    @State private var editing = false
    @State private var monitor: Any?
    @State private var sheetObserver: NSObjectProtocol?

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .overlay(alignment: .top) {
                if editing {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        PCodeBrowserAddressField(
                            tab: tab, browser: browser,
                            askAgent: { tab, prompt in browser.askAgent(tabIDs: [tab.id], prompt: prompt) },
                            onFocusChange: { if !$0 { editing = false } },
                            commandLEnabled: { [weak browser] in browser?.addressShortcutEnabled == true },
                            focusOnAppear: true)
                    }
                    .padding(14)
                    .frame(maxWidth: 600)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
                    .padding(24)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Self.open)) { note in
                if note.object as AnyObject? === browser { editing = true }
            }
            .onChange(of: tab.id) { _, _ in openIfFocusRequested() }
            .onChange(of: tab.addressFocusRequest) { _, _ in openIfFocusRequested() }
            .onChange(of: browser.addressShortcutEnabled) { _, enabled in
                if enabled { openIfFocusRequested() }
            }
            .onAppear {
                openIfFocusRequested()
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    let handled = MainActor.assumeIsolated {
                        guard !editing, PCodeBrowserAddressField.Coordinator.isCommandL(event),
                              let window = browser.window, event.windowNumber == window.windowNumber,
                              window.attachedSheet == nil, browser.addressShortcutEnabled else { return false }
                        editing = true
                        return true
                    }
                    return handled ? nil : event
                }
            }
            .onDisappear {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                stopSheetObserver()
                editing = false
            }
    }

    private func openIfFocusRequested() {
        guard let token = tab.pendingAddressFocusToken else {
            stopSheetObserver()
            return
        }
        // When the omnibox is already open, its mounted `PCodeBrowserAddressField` handles
        // switching to the new tab and consumes the token without tearing down editing.
        guard !editing else {
            stopSheetObserver()
            return
        }
        guard browser.addressShortcutEnabled else { return }
        if let window = browser.window, window.attachedSheet != nil {
            observeSheetEnd(on: window)
            return
        }
        stopSheetObserver()
        editing = true
        tab.consumeAddressFocusRequest(token)
    }

    private func observeSheetEnd(on window: NSWindow) {
        stopSheetObserver()
        sheetObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification,
            object: window,
            queue: .main
        ) { _ in
            Task { @MainActor in
                stopSheetObserver()
                openIfFocusRequested()
            }
        }
    }

    private func stopSheetObserver() {
        if let sheetObserver { NotificationCenter.default.removeObserver(sheetObserver) }
        sheetObserver = nil
    }
}

/// Compact clickable globe icon shown on a session sidebar row when the session's browser
/// is active, driving, waiting for human input, or enabled for agent control.
struct PCodeSidebarBrowserIndicator: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    var compact: Bool = false
    var action: () -> Void

    init(
        pane: PCodeSessionPane,
        compact: Bool = false,
        action: @escaping () -> Void
    ) {
        self.pane = pane
        self.inspectorState = pane.inspectorState
        self.browserStore = pane.browserStore
        self.compact = compact
        self.action = action
    }

    var body: some View {
        PCodeSidebarBrowserIndicatorWithComposer(
            inspectorState: inspectorState,
            browserStore: browserStore,
            composer: pane.composer,
            compact: compact,
            action: action
        )
    }
}

private struct PCodeSidebarBrowserIndicatorWithComposer: View {
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    @ObservedObject var composer: PCodeComposerSession
    var compact: Bool
    var action: () -> Void

    var body: some View {
        PCodeSidebarBrowserIndicatorButton(
            inspectorState: inspectorState,
            browserStore: browserStore,
            agentEnabled: composer.state.browserPaneEnabled,
            compact: compact,
            action: action
        )
    }
}

private struct PCodeSidebarBrowserIndicatorButton: View {
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    var agentEnabled: Bool
    var compact: Bool
    var action: () -> Void

    var body: some View {
        let waitingOrPaused = browserStore.hasAnyTabPaused
        let driving = browserStore.hasAnyTabAgentDriving
        if driving
            || waitingOrPaused
            || agentEnabled
            || (inspectorState.isOpen && inspectorState.activeTab == .browser)
        {
            Button(action: action) {
                Image(systemName: "globe")
                    .font(.system(size: compact ? 8.5 : 9.5, weight: .medium))
                    .foregroundStyle(
                        waitingOrPaused
                            ? Color.orange
                            : ((driving || agentEnabled) ? Color.accentColor : Color.secondary)
                    )
                    .frame(width: compact ? 13 : 14, height: compact ? 13 : 15)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                waitingOrPaused
                    ? "Browser waiting for you"
                    : (agentEnabled ? "Open browser (agent enabled)" : "Open session browser")
            )
        }
    }
}

/// The full workspace and pop-out share the same tab selection and navigation.
struct PCodeGlobalBrowserView: View {
    static let inlineSidebarWidth: CGFloat = 224
    @State private var paneWidth: CGFloat = 0
    @State private var inlineSpaceSwipe: CGFloat = 0

    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var sidebar: PCodeSidebarAutoHide
    @ObservedObject var store: PCodeInspectorBrowserStore
    /// Swiping over the inline tab list switches the window's spaces.
    let swipe: PCodeSwipeMarker

    private var colorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }

    private var escapeEnabled: Bool {
        !browser.peek.isShowing && !browser.host.hasSheet()
    }

    var body: some View {
        HStack(spacing: 0) {
            if (!sidebar.visible || browser.layout.visible.contains(.sessions))
                && (!browser.layout.isSplit || paneWidth > 700) {
                let offset = reduceMotion ? 0 : -inlineSpaceSwipe * 10
                PCodeBrowserSidebar(browser: browser, store: store)
                    .offset(x: offset)
                    .clipped()
                    .animation(
                        reduceMotion || inlineSpaceSwipe != 0 ? nil : .spring(response: 0.24, dampingFraction: 0.85),
                        value: offset)
                    .frame(width: Self.inlineSidebarWidth)
                    .background(swipe.trackingSpaceSwipe { inlineSpaceSwipe = $0 })
                Divider()
            }
            // Unsplit, the toolbar lives in the window's title bar (`PCodeBrowserTitleBarChrome`);
            // these controls serve the split header.
            PCodeGlobalBrowserContent(browser: browser, store: store, toolbarInTitleBar: !browser.layout.isSplit) {
                HStack(spacing: 4) {
                    Button {
                        browser.popOut()
                    } label: {
                        Image(systemName: "macwindow")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Pop out into separate window")
                    .accessibilityLabel("Pop out Browser")

                    Button {
                        browser.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Close Browser (Esc)")
                    .accessibilityLabel("Close Browser")
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
        .overlay {
            PCodeObserved(store.settings) { settings in
                if browser.usesSidebarAddress(settings, sidebarVisible: sidebar.visible) {
                    PCodeBrowserProfileSurface(source: store.activeTab) {
                        BrowserOmnibox(browser: browser, tab: store.activeTab)
                    } vault: { _ in EmptyView() }
                }
            }
        }
        .background(surfaceColors.background)
        .background(
            PCodeInspectorEscapeMonitor(enabled: escapeEnabled, allowInWebView: false) {
                browser.dismiss()
            }
        )
        .environment(\.colorScheme, colorScheme)
    }
}

/// Title bar content shown over a split Browser in the main window (unsplit, the title bar
/// holds the toolbar instead).
struct PCodeGlobalBrowserTitleContent: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat

    static func title(for store: PCodeInspectorBrowserStore) -> String {
        if store.activeTab.navigationError != nil {
            return store.activeTab.navigationErrorTitle ?? "Browser"
        }
        let pageTitle = store.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pageTitle.isEmpty { return pageTitle }
        if !store.activeTab.displayHost.isEmpty { return store.activeTab.displayHost }
        return "Browser"
    }

    private var title: String {
        Self.title(for: store)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, leadingClearance)
        .padding(.trailing, trailingClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

/// Root SwiftUI view hosted inside the popped-out Browser `NSWindow`.
private struct PCodeGlobalBrowserWindowView: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var browser: PCodeWindowBrowser
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @AppStorage("browser.followActiveSession") private var followsSession =
        UserDefaults.standard.bool(forKey: "browser.followActiveProject")

    private var colorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }

    var body: some View {
        let store = browser.displayedStore
        HStack(spacing: 0) {
            PCodeBrowserSidebar(browser: browser, store: store).frame(width: 224)
            Divider()
            PCodeGlobalBrowserContent(browser: browser, store: store) {
                Toggle(isOn: $followsSession) {
                    Label("Follow active session", systemImage: "scope").labelStyle(.iconOnly)
                }
                .toggleStyle(.button)
                .help("Follow active session")
                Button { browser.dock() } label: {
                    Image(systemName: "dock.rectangle").frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Dock in main window")
                .accessibilityLabel("Dock in main window")
            }
        }
        .onChange(of: followsSession ? browser.selectedPane?.id : nil) { _, id in
            if let id, browser.presentation.isPoppedOut { browser.revealSession(id) }
        }
        .background(Button("") { browser.showPalette(.tabs) }
            .pcodeShortcut(.findBrowserTab, store: shortcuts).hidden())
        .sheet(item: Binding(
            get: { browser.palette.flatMap { $0.poppedOut ? $0 : nil } },
            set: { if $0 == nil { browser.palette = nil } }
        )) { request in
            PCodeBrowserPaletteView(browser: browser, registry: browser.registry, pane: nil,
                                    mode: request.mode) { browser.palette = nil }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceColors.background)
        .environment(\.colorScheme, colorScheme)
    }
}

/// Detached macOS window hosting `browser.globalStore` so the user can browse beside
/// Pcode or on another display without tying the browser to any project or session.
@MainActor
final class PCodeGlobalBrowserWindowController: NSWindowController, NSWindowDelegate {
    private let onClose: () -> Void
    private var titleSub: AnyCancellable?
    private var configSub: AnyCancellable?
    private var keyMonitor: Any?
    private var didNotifyClose = false

    init(
        browser: PCodeWindowBrowser,
        store: PCodeInspectorBrowserStore,
        ghostty: Ghostty.App,
        onClose: @escaping () -> Void
    ) {
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        let bg = NSColor(ghostty.config.backgroundColor).withAlphaComponent(1)
        window.backgroundColor = bg
        window.appearance = NSAppearance(named: bg.isLightColor ? .aqua : .darkAqua)
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 680, height: 360)
        window.isReleasedWhenClosed = false
        window.title = Self.windowTitle(for: store)

        let rootView = PCodeGlobalBrowserWindowView(browser: browser)
            .frame(minWidth: 680, minHeight: 360)
            .pcodeGhostty(ghostty)
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1100, height: 760))
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            window.setFrameAutosaveName("PCodeGlobalBrowserWindow")
            if !window.setFrameUsingName("PCodeGlobalBrowserWindow") || window.frame.width < 480 {
                window.setContentSize(NSSize(width: 1100, height: 760))
                window.center()
            }
        } else {
            window.center()
        }

        super.init(window: window)
        window.delegate = self
        // The Browser's shortcuts (⇧⌘T, ⇧⌘C, ⌘1–9, ⌘F, page zoom), as in the main window.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak browser] event in
            guard let self, let browser, event.window === self.window else { return event }
            return MainActor.assumeIsolated { browser.handleShortcut(event) } ? nil : event
        }

        titleSub = browser.registry.$entries
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak browser] _ in
                guard let self, let browser, let window = self.window else { return }
                let nextTitle = Self.windowTitle(for: browser.displayedStore)
                if window.title != nextTitle {
                    window.title = nextTitle
                }
            }
        configSub = ghostty.$config
            .receive(on: DispatchQueue.main)
            .sink { [weak window] config in
                guard let window else { return }
                let nextBG = NSColor(config.backgroundColor).withAlphaComponent(1)
                window.backgroundColor = nextBG
                window.appearance = NSAppearance(named: nextBG.isLightColor ? .aqua : .darkAqua)
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func closeProgrammatically() {
        removeKeyMonitor()
        titleSub = nil
        configSub = nil
        didNotifyClose = true
        window?.delegate = nil
        window?.contentViewController = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        removeKeyMonitor()
        titleSub = nil
        configSub = nil
        window?.contentViewController = nil
        guard !didNotifyClose else { return }
        didNotifyClose = true
        onClose()
    }

    @IBAction func close(_ sender: Any) {
        window?.performClose(sender)
    }

    @IBAction func closeWindow(_ sender: Any) {
        window?.performClose(sender)
    }

    static func windowTitle(for store: PCodeInspectorBrowserStore) -> String {
        if store.activeTab.navigationError != nil {
            if let errorTitle = store.activeTab.navigationErrorTitle {
                return "\(errorTitle) — Browser"
            }
            return "Browser"
        }
        let pageTitle = store.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pageTitle.isEmpty { return "\(pageTitle) — Browser" }
        if !store.activeTab.displayHost.isEmpty {
            return "\(store.activeTab.displayHost) — Browser"
        }
        return "Browser"
    }
}

// MARK: - App Menu Integration

/// Installs `Browser` (`⌥⌘G`) in the `View` menu.
final class PCodeGlobalBrowserMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeGlobalBrowserMenu()

    static let title = "Browser"

    func installInViewMenu(_ viewMenu: NSMenu) {
        guard !viewMenu.items.contains(where: { $0.action == #selector(toggleGlobalBrowser(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(toggleGlobalBrowser(_:)), keyEquivalent: "")
        PCodeShortcutStore.shared.bind(item, to: .toggleGlobalBrowser)
        item.target = self
        if let boardIndex = viewMenu.items.firstIndex(where: { $0.title == PCodeBoardMenu.boardTitle }) {
            viewMenu.insertItem(item, at: boardIndex + 1)
        } else {
            viewMenu.insertItem(item, at: 0)
        }
        let find = NSMenuItem(title: "Find Browser Tab…", action: #selector(findBrowserTab(_:)), keyEquivalent: "")
        PCodeShortcutStore.shared.bind(find, to: .findBrowserTab)
        find.target = self
        viewMenu.insertItem(find, at: viewMenu.index(of: item) + 1)
        let history = NSMenuItem(title: "Browser History", action: #selector(showBrowserHistory(_:)), keyEquivalent: "")
        PCodeShortcutStore.shared.bind(history, to: .browserHistory)
        history.target = self
        viewMenu.insertItem(history, at: viewMenu.index(of: find) + 1)
    }

    @objc private func showBrowserHistory(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let browser = PCodeWorkspaceController.existing?.workspace.browser else { return }
            PCodeBrowserHistoryWindow.show(browser: browser)
        }
    }

    @objc private func findBrowserTab(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let browser = PCodeWorkspaceController.existing?.workspace.browser else { return }
            browser.window?.makeKeyAndOrderFront(nil)
            browser.showPalette(.tabs)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainActor.assumeIsolated {
            guard let browser = PCodeWorkspaceController.existing?.workspace.browser else {
                menuItem.state = .off
                return false
            }
            if menuItem.action == #selector(findBrowserTab(_:)) || menuItem.action == #selector(showBrowserHistory(_:)) {
                return true
            }
            menuItem.state = (browser.isFocused || browser.presentation.isPoppedOut) ? .on : .off
            return true
        }
    }

    @objc private func toggleGlobalBrowser(_ sender: Any?) {
        MainActor.assumeIsolated {
            PCodeWorkspaceController.existing?.workspace.browser.toggle()
        }
    }
}
