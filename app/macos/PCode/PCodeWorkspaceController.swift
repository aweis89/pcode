import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// The one workspace window.
final class PCodeWorkspaceController: NSWindowController, NSWindowDelegate {
    private static var instance: PCodeWorkspaceController?
    let workspace: PCodeWorkspace

    /// The controller, if the window was ever made.
    static var existing: PCodeWorkspaceController? { instance }

    static func shared(_ ghostty: Ghostty.App) -> PCodeWorkspaceController {
        if let instance { return instance }
        let controller = PCodeWorkspaceController(ghostty: ghostty)
        instance = controller
        return controller
    }

    /// Show the window, restoring sessions once on first open.
    static func show(_ ghostty: Ghostty.App) {
        PCodeStartupTrace.mark("show workspace", once: true)
        // First show: start the login shell now, beside building the window.
        if instance == nil { PCodeWorkspaceMode.warmLoginShellCache() }
        let controller = shared(ghostty)
        MainActor.assumeIsolated {
            PCodeMemoryPressure.shared.start()
            controller.workspace.browserRegistry.start(workspace: controller.workspace)
        }
        if !controller.workspace.hasRestored {
            controller.workspace.restore()
        } else if controller.workspace.panes.isEmpty && !controller.workspace.showingDirectoryPicker {
            controller.workspace.reloadHistory()
            controller.workspace.launcherFocusTrigger += 1
        }
        // A harness launch (scripts/gdbg.py) is driven over the debug socket and
        // must never pull focus from, or cover, the app the user is working in.
        // If the user activates the app themselves later, show it normally.
        if ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil && !NSApp.isActive {
            controller.window?.orderBack(nil)
        } else {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        PCodeStartupTrace.mark("window shown", once: true)
    }

    private init(ghostty: Ghostty.App) {
        workspace = PCodeWorkspace(ghostty: ghostty)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "pcode"
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        // Opaque, in the terminal's own color, as Ghostty's windows are: the
        // window server then never blends anything under the terminal.
        window.titlebarAppearsTransparent = true
        window.isOpaque = true
        window.backgroundColor = NSColor(ghostty.config.backgroundColor).withAlphaComponent(1)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        // Keep mouseMoved events flowing even when no terminal SurfaceView is open so auto-hide reveal still works.
        window.acceptsMouseMovedEvents = true
        let hosting = NSHostingController(
            rootView: PCodeWindowVisibilityReader(
                visibility: workspace.windowVisibility,
                content: PCodeWorkspaceView(workspace: workspace, sidebar: workspace.sidebar)
                    .frame(minWidth: 700, minHeight: 400)
                    .environmentObject(ghostty)))
        // The window keeps its own size; by default the controller shrinks it
        // to SwiftUI's ideal size, which for a split view is tiny.
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.setFrameAutosaveName("PCodeWorkspace")
        if !window.setFrameUsingName("PCodeWorkspace") || window.frame.width < 700 {
            window.setContentSize(NSSize(width: 1200, height: 800))
            window.center()
        }
        super.init(window: window)
        window.delegate = self
        workspace.window = window
        PCodeInspectorState.workspaceWindow = window
        lastWindowWasCompact = PCodeInspectorState.isCompactWindow(width: window.frame.width)
        syncTitlebarMetrics(for: window)
        workspace.followAppearance()
        workspace.windowVisible = { [weak window] in
            window?.occlusionState.contains(.visible) ?? false
        }
        let activityMonitor = PCodeWindowActivityMonitor.forWindow(window)
        windowActivityMonitor = activityMonitor
        windowActivityToken = activityMonitor.addObserver(owner: self) { [weak self] _ in
            self?.workspace.syncOcclusion()
        }
        // A light/dark switch (`theme = light:…,dark:…`) reloads the config;
        // the titlebar and any gap must take the new background too.
        configSubscription = ghostty.$config
            .receive(on: DispatchQueue.main)
            .sink { [weak window] config in
                window?.backgroundColor = NSColor(config.backgroundColor).withAlphaComponent(1)
            }
        // Intercept ⌘+/⌘=/⌘-/⌘0 at window level before any focused Ghostty SurfaceView
        // can handle it as a single-surface terminal binding, so transcript, diff view,
        // editor, and shell drawer always scale together regardless of focus.
        fontSizeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // Route New Tab before the workspace's New Task equivalent or a web
            // content responder can consume it. Leave ⇧⌘T and other windows alone.
            if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "t",
               !self.workspace.showingQuickAddTask, !self.workspace.showingDirectoryPicker,
               self.window?.attachedSheet == nil {
                let handled = MainActor.assumeIsolated {
                    // In a split the page can own the keyboard before workspace
                    // focus catches up. Never send its ⌘T to a session inspector.
                    if self.workspace.handleBrowserShortcut(event) { return true }
                    if self.workspace.isGlobalBrowserFullWidth {
                        self.workspace.showBrowserPalette()
                        return true
                    }
                    guard self.workspace.spaceLayout.focused == .sessions, let pane = self.workspace.selectedPane,
                          pane.inspectorState.isOpen, pane.inspectorState.activeTab == .browser else { return false }
                    self.workspace.newContextualBrowserTab(beside: pane)
                    return true
                }
                if handled { return nil }
            }
            // Bare Escape closes the topmost popup wherever the keyboard is, unless
            // what has the keyboard handles Escape itself.
            if event.keyCode == 53,
               event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
               (self.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
                let dismissed = MainActor.assumeIsolated {
                    !self.workspace.escapeHandledByFocusedPopup(in: self.window)
                        && self.workspace.dismissTopmostPopup()
                }
                if dismissed { return nil }
            }
            // While the Browser has the keyboard, ⌘+/⌘-/⌘0 zoom the page and the Browser's
            // own shortcuts (⇧⌘T, ⇧⌘C, ⌘1–9, ⌘F) act; anywhere else they pass on.
            if MainActor.assumeIsolated({ self.workspace.handleBrowserShortcut(event) }) { return nil }
            guard let action = PCodeFontSizeShortcut.match(event) else { return event }
            switch action {
            case .increase: self.increaseFontSize(self)
            case .decrease: self.decreaseFontSize(self)
            case .reset: self.resetFontSize(self)
            }
            return nil
        }
    }

    private var configSubscription: AnyCancellable?
    private var fontSizeKeyMonitor: Any?
    private weak var windowActivityMonitor: PCodeWindowActivityMonitor?
    private var windowActivityToken: UUID?
    /// The inspector size class at the last resize (`windowDidResize`).
    private var lastWindowWasCompact: Bool?

    deinit {
        if let fontSizeKeyMonitor {
            NSEvent.removeMonitor(fontSizeKeyMonitor)
        }
        let m = windowActivityMonitor
        let t = windowActivityToken
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let m, let t { m.removeObserver(t) }
            }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        workspace.syncOcclusion()
        if workspace.windowVisible() {
            workspace.selectedMaybeSeen()
        } else {
            workspace.windowStoppedViewing()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        workspace.selectedMaybeSeen()
    }

    /// Resizing across `PCodeInspectorState.openByDefaultMinWindowWidth` opens or closes
    /// every session's inspector by the same rule a new session starts with.
    /// A drag waits for `windowDidEndLiveResize`, so wobbling across the threshold
    /// doesn't flap the panel and reflow the transcript mid-drag.
    func windowDidResize(_ notification: Notification) {
        guard window?.inLiveResize != true else { return }
        applyInspectorSizeClass()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        applyInspectorSizeClass()
    }

    private func applyInspectorSizeClass() {
        guard let width = window?.frame.width else { return }
        let compact = PCodeInspectorState.isCompactWindow(width: width)
        defer { lastWindowWasCompact = compact }
        guard let last = lastWindowWasCompact, last != compact else { return }
        for pane in workspace.panes {
            pane.inspectorState.windowSizeClassChanged(windowWidth: width)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        workspace.windowStoppedViewing()
        workspace.peek.windowDidResignKey()
        workspace.sidebar.windowDidResignKey()
    }

    func windowWillClose(_ notification: Notification) {
        if workspace.usagePopoverShown {
            workspace.usagePopoverShown = false
        }
        if workspace.showingDirectoryPicker {
            workspace.showingDirectoryPicker = false
        }
        workspace.peek.dismiss(restoreFocus: false)
        MainActor.assumeIsolated {
            // Before `stop()` saves the registry, so their tabs are kept.
            workspace.closeBrowserWindows()
            workspace.browserRegistry.stop()
            workspace.browserFocusStore = nil
            // The controller can reopen with these same panes. Their RPC handlers
            // live until pane retirement; teardown clears tab grants and waiters.
            for pane in workspace.panes {
                pane.browserStore.teardown()
            }
            workspace.teardownGlobalBrowser()
            workspace.browserAssistant.shutdown()
            workspace.teardownConductor()
        }
        workspace.sidebar.windowWillClose()
    }

    private func syncTitlebarMetrics(for window: NSWindow) {
        let barHeight = window.frame.height - window.contentLayoutRect.height
        if barHeight > 0 {
            workspace.titlebarHeight = barHeight
        }
        if let zoom = window.standardWindowButton(.zoomButton) {
            let maxX = zoom.convert(zoom.bounds, to: nil).maxX
            if maxX > 0 {
                workspace.trafficLightClearance = max(78, ceil(maxX) + 14)
            }
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        workspace.isFullScreen = true
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        workspace.isFullScreen = false
        syncTitlebarMetrics(for: window)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        workspace.isFullScreen = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        workspace.isFullScreen = false
        if let window {
            syncTitlebarMetrics(for: window)
        }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        workspace.isFullScreen = true
    }

    required init?(coder: NSCoder) { fatalError("not restorable from a coder") }

    // MARK: First Responder

    /// ⌘W: a picker or popup with the keyboard closes itself; otherwise the
    /// focused shell, or the session (the docked editor stands for its session).
    @IBAction func close(_ sender: Any) {
        if PCodeWorkspacePreview.dismissActive(in: window) { return }
        if let picker = PCode.keyboardPicker(in: window) {
            picker.cancel()
            return
        }
        if let overlay = PCode.keyboardOverlay(in: window)?.surface {
            workspace.ghostty.requestClose(surface: overlay)
            return
        }
        if MainActor.assumeIsolated({ PCodeFloatingCardController.dismissActive(in: window) }) {
            return
        }
        if MainActor.assumeIsolated({ workspace.dismissTopmostPopup() }) {
            return
        }
        if workspace.showingGlobalBrowser && !workspace.isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated {
                workspace.dismissGlobalBrowser()
            }
            return
        }
        if workspace.spaceLayout.focused == .terminal {
            if let surface = workspace.terminalPane?.shell?.surface {
                workspace.ghostty.requestClose(surface: surface)
            } else {
                workspace.spaceLayout.remove(.terminal)
            }
            return
        }
        let side = workspace.alongsidePane
        let closingSplit = side?.ownsFocus(window?.firstResponder) == true
        guard let pane = closingSplit ? side : workspace.selectedPane else { return }
        if pane.shellVisible, let shell = pane.shell, let surface = shell.surface,
           let responder = window?.firstResponder as? NSView,
           responder === shell || responder.isDescendant(of: shell) {
            workspace.ghostty.requestClose(surface: surface)
            return
        }
        if closingSplit {
            workspace.dismissAlongside()
        } else {
            workspace.requestClose(pane)
        }
    }

    @IBAction func closeWindow(_ sender: Any) {
        window?.performClose(sender)
    }

    @IBAction func increaseFontSize(_ sender: Any) {
        workspace.increaseFontSize()
    }

    @IBAction func decreaseFontSize(_ sender: Any) {
        workspace.decreaseFontSize()
    }

    @IBAction func resetFontSize(_ sender: Any) {
        workspace.resetFontSize()
    }
}
