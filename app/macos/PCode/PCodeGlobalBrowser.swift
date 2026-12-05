import AppKit
import Combine
import Foundation
import SwiftUI

/// One open session that a Global Browser tab (or all global tabs) can be attached to.
struct PCodeBrowserSessionTarget: Identifiable, Equatable {
    let id: UUID
    let label: String
    let isSelected: Bool
}

/// Scope-specific chrome and transfer actions for `PCodeInspectorBrowserView`.
enum PCodeBrowserScopeMode {
    /// Browser docked inside a session's Inspector; tabs can be detached to Global or popped out.
    case session(
        onDetachTab: (UUID) -> Void,
        onDetachAll: () -> Void,
        onPopOutToWindow: () -> Void
    )
    /// Detached Global Browser (full-width or pop-out window); tabs can be attached to any open session.
    case global(
        sessions: [PCodeBrowserSessionTarget],
        onAttachTab: (UUID, UUID) -> Void,
        onAttachAll: (UUID) -> Void
    )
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
        if let composer = pane.composer {
            PCodeSidebarBrowserIndicatorWithComposer(
                inspectorState: inspectorState,
                browserStore: browserStore,
                composer: composer,
                compact: compact,
                action: action
            )
        } else {
            PCodeSidebarBrowserIndicatorButton(
                inspectorState: inspectorState,
                browserStore: browserStore,
                agentEnabled: false,
                compact: compact,
                action: action
            )
        }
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

/// Full-width Global Browser shown inside the main workspace window, independent of any project
/// or session. Can pop out into its own macOS window or attach tabs directly into any open session.
struct PCodeGlobalBrowserView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore

    private var colorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    private var escapeEnabled: Bool {
        !workspace.peek.isShowing
            && !workspace.usagePopoverShown
            && !workspace.showingQuickAddTask
            && workspace.editingTask == nil
            && !workspace.showingDirectoryPicker
    }

    var body: some View {
        VStack(spacing: 0) {
            PCodeInspectorBrowserView(
                store: store,
                scopeMode: .global(
                    sessions: workspace.browserSessionTargets(),
                    onAttachTab: { tabID, paneID in
                        workspace.attachGlobalBrowserTab(tabID, toPaneID: paneID)
                    },
                    onAttachAll: { paneID in
                        workspace.attachAllGlobalBrowserTabs(toPaneID: paneID)
                    }
                )
            ) {
                HStack(spacing: 4) {
                    Button {
                        workspace.popOutGlobalBrowser()
                    } label: {
                        Image(systemName: "macwindow")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Pop out into separate window")
                    .accessibilityLabel("Pop out Global Browser")

                    Button {
                        workspace.dismissGlobalBrowser()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Close Global Browser (Esc)")
                    .accessibilityLabel("Close Global Browser")
                }
            }
        }
        .background(ghostty.config.backgroundColor)
        .background(
            PCodeInspectorEscapeMonitor(enabled: escapeEnabled, allowInWebView: false) {
                workspace.dismissGlobalBrowser()
            }
        )
        .environment(\.colorScheme, colorScheme)
    }
}

/// Title bar content shown when viewing the Global Browser full-width in the main window.
struct PCodeGlobalBrowserTitleContent: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat

    private var title: String {
        let pageTitle = store.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pageTitle.isEmpty { return pageTitle }
        if let host = URL(string: store.currentURLString)?.host, !host.isEmpty { return host }
        return "Global Browser"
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

/// Root SwiftUI view hosted inside the popped-out Global Browser `NSWindow`.
private struct PCodeGlobalBrowserWindowView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore

    private var colorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    var body: some View {
        PCodeInspectorBrowserView(
            store: store,
            scopeMode: .global(
                sessions: workspace.browserSessionTargets(),
                onAttachTab: { tabID, paneID in
                    workspace.attachGlobalBrowserTab(tabID, toPaneID: paneID)
                },
                onAttachAll: { paneID in
                    workspace.attachAllGlobalBrowserTabs(toPaneID: paneID)
                }
            )
        ) {
            Button {
                workspace.dockGlobalBrowser()
            } label: {
                Image(systemName: "dock.rectangle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dock in main window")
            .accessibilityLabel("Dock in main window")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ghostty.config.backgroundColor)
        .environment(\.colorScheme, colorScheme)
    }
}

/// Detached macOS window hosting `workspace.globalBrowserStore` so the user can browse beside
/// Pcode or on another display without tying the browser to any project or session.
@MainActor
final class PCodeGlobalBrowserWindowController: NSWindowController, NSWindowDelegate {
    private let store: PCodeInspectorBrowserStore
    private let onClose: () -> Void
    private var titleSub: AnyCancellable?
    private var configSub: AnyCancellable?
    private var didNotifyClose = false

    init(
        workspace: PCodeWorkspace,
        store: PCodeInspectorBrowserStore,
        ghostty: Ghostty.App,
        onClose: @escaping () -> Void
    ) {
        self.store = store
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
        window.minSize = NSSize(width: 480, height: 360)
        window.isReleasedWhenClosed = false
        window.title = Self.windowTitle(for: store)

        let rootView = PCodeGlobalBrowserWindowView(workspace: workspace, store: store)
            .frame(minWidth: 480, minHeight: 360)
            .environmentObject(ghostty)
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

        titleSub = store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let window = self.window else { return }
                let nextTitle = Self.windowTitle(for: self.store)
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

    func closeProgrammatically() {
        titleSub = nil
        configSub = nil
        didNotifyClose = true
        window?.delegate = nil
        window?.contentViewController = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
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
        let pageTitle = store.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pageTitle.isEmpty { return "\(pageTitle) — Browser" }
        if let host = URL(string: store.currentURLString)?.host, !host.isEmpty {
            return "\(host) — Browser"
        }
        return "Global Browser"
    }
}

// MARK: - App Menu Integration

/// Installs `Global Browser` (`⌥⌘G`) in the `View` menu.
final class PCodeGlobalBrowserMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeGlobalBrowserMenu()

    static let title = "Global Browser"

    func installInViewMenu(_ viewMenu: NSMenu) {
        guard !viewMenu.items.contains(where: { $0.action == #selector(toggleGlobalBrowser(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(toggleGlobalBrowser(_:)), keyEquivalent: "g")
        item.keyEquivalentModifierMask = [.command, .option]
        item.target = self
        if let boardIndex = viewMenu.items.firstIndex(where: { $0.title == PCodeBoardMenu.boardTitle }) {
            viewMenu.insertItem(item, at: boardIndex + 1)
        } else {
            viewMenu.insertItem(item, at: 0)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainActor.assumeIsolated {
            guard let workspace = PCodeWorkspaceController.existing?.workspace else {
                menuItem.state = .off
                return false
            }
            menuItem.state = (workspace.showingGlobalBrowser || workspace.isGlobalBrowserPoppedOut) ? .on : .off
            return true
        }
    }

    @objc private func toggleGlobalBrowser(_ sender: Any?) {
        MainActor.assumeIsolated {
            PCodeWorkspaceController.existing?.workspace.toggleGlobalBrowser()
        }
    }
}
