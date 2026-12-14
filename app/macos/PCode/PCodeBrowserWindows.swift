import AppKit
import Combine
import SwiftUI

// MARK: - Extra Browser windows

/// File > New Browser Window: a plain browser window with its own tabs, so several can sit
/// on different displays at once. The main Browser (and its single pop-out) keeps the shared
/// tab sidebar; these windows stay out of it, so a tab is only ever mounted in one place.
/// Closing a window hands its tabs back to the main Browser rather than dropping them.
@MainActor
final class PCodeBrowserWindowController: NSWindowController, NSWindowDelegate {
    let store: PCodeInspectorBrowserStore
    private let onClose: (PCodeBrowserWindowController) -> Void
    private var titleSub: AnyCancellable?
    private var keyMonitor: Any?
    private var didClose = false

    init(
        store: PCodeInspectorBrowserStore,
        ghostty: Ghostty.App,
        onClose: @escaping (PCodeBrowserWindowController) -> Void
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
        window.minSize = NSSize(width: 520, height: 320)
        window.isReleasedWhenClosed = false
        window.title = Self.title(for: store)
        let hosting = NSHostingController(rootView: PCodeBrowserWindowView(store: store).environmentObject(ghostty))
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1100, height: 760))

        super.init(window: window)
        window.delegate = self
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return MainActor.assumeIsolated { self.handleShortcut(event) } ? nil : event
        }
        // Read after the change lands: `objectWillChange` fires before it.
        titleSub = store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let window = self.window else { return }
                let next = Self.title(for: self.store)
                if window.title != next { window.title = next }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    static func title(for store: PCodeInspectorBrowserStore) -> String {
        let title = store.activeTab.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Browser" : title
    }

    /// Opens offset from the key window, so a second window doesn't land exactly on the first.
    func present(cascadingFrom anchor: NSWindow?) {
        if let window, let anchor, anchor !== window {
            window.setFrameTopLeftPoint(anchor.cascadeTopLeft(from: NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)))
        } else {
            window?.center()
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Tab shortcuts act on this window's own tabs, not the main Browser's.
    func handleShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "t" {
            store.newTab()
            return true
        }
        if flags == .command, key == "w" {
            if store.tabs.count > 1 {
                store.closeTab(store.activeTabID)
            } else {
                window?.performClose(nil)
            }
            return true
        }
        guard let shortcut = PCodeBrowserShortcut.match(event) else { return false }
        let tab = store.activeTab
        switch shortcut {
        case .selectTab(let digit):
            guard let index = Self.tabIndex(forDigit: digit, count: store.tabs.count) else {
                NSSound.beep()
                return true
            }
            store.selectTab(store.tabs[index].id)
        case .find:
            tab.find.show(in: tab.pdfDocument == nil ? tab.loadedWebView : nil)
        case .zoom(let action):
            tab.zoom(action)
        case .copyURL:
            PCodeWorkspaceController.existing?.workspace.copyBrowserURL(of: tab)
        case .print:
            if !tab.printPage() { NSSound.beep() }
        case .reopenClosedTab:
            // Closed tabs reopen in the main Browser, which owns the closed-tab list.
            return false
        }
        return true
    }

    /// ⌘1–⌘8 pick that tab and ⌘9 the last, as in Safari.
    nonisolated static func tabIndex(forDigit digit: Int, count: Int) -> Int? {
        let index = digit == 9 ? count - 1 : digit - 1
        return (0..<count).contains(index) ? index : nil
    }

    /// Closes without handing tabs anywhere (the caller already has).
    func closeProgrammatically() {
        didClose = true
        tearDown()
        window?.delegate = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        tearDown()
        onClose(self)
    }

    private func tearDown() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        titleSub = nil
    }
}

private struct PCodeBrowserWindowView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(store.tabs) { tab in
                            PCodeBrowserWindowTabPill(
                                tab: tab,
                                isActive: tab.id == store.activeTabID,
                                select: { store.selectTab(tab.id) },
                                close: { store.closeTab(tab.id) }
                            )
                        }
                    }
                }
                Button { store.newTab() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("New Tab (⌘T)")
                .accessibilityLabel("New Tab")
            }
            .padding(.horizontal, 6)
            .frame(height: 30)
            .background(Color.primary.opacity(0.025))
            Divider()
            PCodeInspectorBrowserView(store: store)
        }
        .frame(minWidth: 520, minHeight: 320)
        .background(ghostty.config.backgroundColor)
        .environment(\.colorScheme, NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark)
    }
}

private struct PCodeBrowserWindowTabPill: View {
    @ObservedObject var tab: PCodeBrowserTab
    let isActive: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Text(tab.displayTitle)
                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if isHovered || isActive {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Close Tab (⌘W)")
            } else if tab.isLoading {
                ProgressView().controlSize(.mini).frame(width: 14, height: 14)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 22)
        .frame(minWidth: 80, maxWidth: 200, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isActive ? Color.primary.opacity(0.11) : (isHovered ? Color.primary.opacity(0.05) : .clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Workspace

@MainActor
extension PCodeWorkspace {
    /// Opens a new Browser window: blank, or holding `tabID` moved out of the main Browser.
    @discardableResult
    func openBrowserWindow(movingTab tabID: UUID? = nil) -> PCodeBrowserWindowController? {
        let anchor = NSApp.keyWindow
        let store = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false)
        if let tabID {
            guard canMoveBrowserTabToNewWindow(tabID),
                  let entry = browserRegistry.entries.first(where: { $0.id == tabID })
            else {
                store.teardown()
                NSSound.beep()
                return nil
            }
            // A split can't show a tab that has left the registry.
            if globalBrowserSplitState.tabIDs.contains(tabID) { clearGlobalBrowserSplit() }
            entry.store.transferTab(tabID, to: store)
        } else {
            store.newTab(profileID: emptySpaceProfileID)
        }
        let controller = PCodeBrowserWindowController(store: store, ghostty: ghostty) { [weak self] closed in
            self?.browserWindowDidClose(closed)
        }
        browserWindowControllers.append(controller)
        installBrowserWindowTerminateObserver()
        controller.present(cascadingFrom: anchor)
        return controller
    }

    /// Only the main Browser's own tabs move: a session's tabs stay with its agent.
    func canMoveBrowserTabToNewWindow(_ tabID: UUID) -> Bool {
        guard let entry = browserRegistry.entries.first(where: { $0.id == tabID }) else { return false }
        return browserRegistry.isGlobal(entry.store) && entry.store.canTransferTab(tabID)
    }

    /// Hands every Browser window's tabs back to the main Browser and closes the windows,
    /// so quitting or closing the workspace keeps (and saves) them.
    func closeBrowserWindows() {
        let controllers = browserWindowControllers
        browserWindowControllers.removeAll()
        for controller in controllers {
            controller.store.retireTabs(to: globalBrowserStore)
            controller.closeProgrammatically()
        }
    }

    private func browserWindowDidClose(_ controller: PCodeBrowserWindowController) {
        browserWindowControllers.removeAll { $0 === controller }
        controller.store.retireTabs(to: globalBrowserStore)
    }

    private func installBrowserWindowTerminateObserver() {
        guard browserWindowTerminateObserver == nil else { return }
        browserWindowTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.browserWindowControllers.isEmpty else { return }
                self.closeBrowserWindows()
                self.browserRegistry.flush()
            }
        }
    }
}

// MARK: - Menu

/// Installs `New Browser Window` (`⌥⇧⌘N`) in the File menu, after the session items.
final class PCodeBrowserWindowMenu: NSObject {
    static let shared = PCodeBrowserWindowMenu()
    static let title = "New Browser Window"

    func installInFileMenu(_ fileMenu: NSMenu) {
        let action = #selector(newBrowserWindow(_:))
        guard !fileMenu.items.contains(where: { $0.action == action }) else { return }
        let item = NSMenuItem(title: Self.title, action: action, keyEquivalent: "n")
        item.keyEquivalentModifierMask = [.command, .option, .shift]
        item.target = self
        // Install after the session menus; the last of these present is the anchor.
        let anchors = ["forkSession:", "findSession:", "quickAddTask:", "newWindow:"].map(NSSelectorFromString)
        let anchor = anchors.lazy.compactMap { selector in
            fileMenu.items.firstIndex { $0.action == selector }
        }.first
        fileMenu.insertItem(item, at: anchor.map { $0 + 1 } ?? 0)
    }

    @objc private func newBrowserWindow(_ sender: Any?) {
        MainActor.assumeIsolated {
            _ = PCodeWorkspaceController.existing?.workspace.openBrowserWindow()
        }
    }
}
