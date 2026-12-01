import Combine
import Foundation
import SwiftUI

/// Workspace-level registry of pinned browser tabs shared across all sessions.
///
/// Pinned tabs appear at the front of every session's browser tab strip and stay alive
/// across session switches and individual session closes, without duplicating the browser
/// into separate global vs. per-session windows.
@MainActor
final class PCodePinnedBrowserHub: ObservableObject {
    @Published private(set) var tabs: [PCodeBrowserTab] = []

    /// Weak references to all stores attached to this hub so security callbacks
    /// (trusted-sites gate, document-committed invalidation) reach whichever store
    /// is driving or displaying a pinned tab.
    private var storeEntries: [WeakStore] = []
    private var tabSubs: [UUID: AnyCancellable] = [:]
    private var profileDeletionSub: AnyCancellable?

    private struct WeakStore {
        weak var store: PCodeInspectorBrowserStore?
    }

    init(settings: PCodeBrowserSettingsStore = .shared) {
        profileDeletionSub = NotificationCenter.default
            .publisher(for: PCodeBrowserSettingsStore.profileWillBeDeletedNotification, object: settings)
            .sink { [weak self] note in
                guard let id = note.userInfo?["profileID"] as? UUID else { return }
                MainActor.assumeIsolated { self?.closeTabs(inProfile: id) }
            }
    }

    func register(_ store: PCodeInspectorBrowserStore) {
        pruneStores()
        guard !storeEntries.contains(where: { $0.store === store }) else { return }
        storeEntries.append(WeakStore(store: store))
    }

    func unregister(_ store: PCodeInspectorBrowserStore) {
        storeEntries.removeAll { $0.store == nil || $0.store === store }
    }

    var liveStores: [PCodeInspectorBrowserStore] {
        storeEntries.compactMap(\.store)
    }

    private func pruneStores() {
        storeEntries.removeAll { $0.store == nil }
    }

    func contains(_ id: UUID) -> Bool {
        tabs.contains { $0.id == id }
    }

    func tab(withID id: UUID) -> PCodeBrowserTab? {
        tabs.first { $0.id == id }
    }

    func pin(_ tab: PCodeBrowserTab) {
        guard !tab.isClosed, !contains(tab.id) else { return }
        tab.isPinned = true
        adoptPinned(tab)
        tabs.append(tab)
        tabSubs[tab.id] = tab.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    @discardableResult
    func unpin(_ id: UUID) -> PCodeBrowserTab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs.remove(at: index)
        tabSubs.removeValue(forKey: id)
        tab.isPinned = false
        return tab
    }

    @discardableResult
    func remove(_ id: UUID) -> PCodeBrowserTab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs.remove(at: index)
        tabSubs.removeValue(forKey: id)
        tab.isPinned = false
        return tab
    }

    func teardown() {
        let all = tabs
        tabs.removeAll()
        tabSubs.removeAll()
        for tab in all {
            tab.isPinned = false
            tab.teardown()
            for store in liveStores {
                store.notePinnedTabClosed(tab.id)
            }
        }
        for store in liveStores {
            store.reconcileActiveTabAfterPinnedChange()
        }
    }

    func cancelOwnedHandoffs(ownerID: UUID) {
        for tab in tabs {
            tab.cancelOwnedHandoffs(ownerID: ownerID)
        }
    }

    private func closeTabs(inProfile profileID: UUID) {
        let matching = tabs.filter { $0.profileID == profileID }
        guard !matching.isEmpty else { return }
        for tab in matching {
            _ = remove(tab.id)
            for store in liveStores {
                store.notePinnedTabClosed(tab.id)
            }
            tab.teardown()
        }
    }

    /// Binds a pinned tab's security and lifecycle callbacks through the hub so any store
    /// currently running an agent action on this tab enforces its trusted-sites gate even if
    /// the user switches to another session in the UI.
    private func adoptPinned(_ tab: PCodeBrowserTab) {
        let tabID = tab.id
        tab.detectsLoginForms = { [weak self] in
            self?.liveStores.contains { !$0.credentialProviders.isEmpty } ?? false
        }
        tab.isInAgentScope = { [weak self] in
            self?.liveStores.contains { $0.hasActiveAgentScope(for: tabID) } ?? false
        }
        tab.agentNavigationGate = { [weak self] url, initiatorOrigin in
            guard let self else { return nil }
            let tasks = self.liveStores
                .filter { $0.hasActiveAgentScope(for: tabID) }
                .compactMap { $0.agentNavigationCheck(for: url, initiatorOrigin: initiatorOrigin, tabID: tabID) }
            guard !tasks.isEmpty else { return nil }
            if tasks.count == 1 { return tasks[0] }
            return Task { @MainActor in
                var allAllowed = true
                for task in tasks {
                    if !(await task.value) {
                        allAllowed = false
                    }
                }
                return allAllowed
            }
        }
        tab.onDocumentCommitted = { [weak self] url in
            guard let self else { return }
            for store in self.liveStores {
                store.handleDocumentCommitted(tabID: tabID, url: url)
            }
        }
    }
}

/// Compact clickable globe icon shown on a session sidebar row when the session's browser
/// is active, driving, waiting for human input, or enabled for agent control.
struct PCodeSidebarBrowserIndicator: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    var action: () -> Void

    init(
        pane: PCodeSessionPane,
        action: @escaping () -> Void
    ) {
        self.pane = pane
        self.inspectorState = pane.inspectorState
        self.browserStore = pane.browserStore
        self.action = action
    }

    var body: some View {
        if let composer = pane.composer {
            PCodeSidebarBrowserIndicatorWithComposer(
                inspectorState: inspectorState,
                browserStore: browserStore,
                composer: composer,
                action: action
            )
        } else {
            PCodeSidebarBrowserIndicatorButton(
                inspectorState: inspectorState,
                browserStore: browserStore,
                agentEnabled: false,
                action: action
            )
        }
    }
}

private struct PCodeSidebarBrowserIndicatorWithComposer: View {
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    @ObservedObject var composer: PCodeComposerSession
    var action: () -> Void

    var body: some View {
        PCodeSidebarBrowserIndicatorButton(
            inspectorState: inspectorState,
            browserStore: browserStore,
            agentEnabled: composer.state.browserPaneEnabled,
            action: action
        )
    }
}

private struct PCodeSidebarBrowserIndicatorButton: View {
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    var agentEnabled: Bool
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
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(
                        waitingOrPaused
                            ? Color.orange
                            : ((driving || agentEnabled) ? Color.accentColor : Color.secondary)
                    )
                    .frame(width: 16, height: 15)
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

/// Full-width unified Browser view shown when no session is open on the project launcher
/// and the user clicks the sidebar globe button.
struct PCodeStandaloneBrowserView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore

    private var colorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    var body: some View {
        VStack(spacing: 0) {
            PCodeInspectorBrowserView(
                store: store,
                agentEnabled: false,
                canToggleAgent: false,
                onSetAgentEnabled: nil
            ) {
                Button {
                    workspace.dismissStandaloneBrowser()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close browser (Esc)")
            }
        }
        .background(ghostty.config.backgroundColor)
        .background(
            PCodeInspectorEscapeMonitor(enabled: true) {
                workspace.dismissStandaloneBrowser()
            }
        )
        .environment(\.colorScheme, colorScheme)
    }
}

/// Title bar content shown when viewing the unified browser full-width with no open session.
struct PCodeStandaloneBrowserTitleContent: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    var leadingClearance: CGFloat

    private var title: String {
        let pageTitle = store.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pageTitle.isEmpty { return pageTitle }
        if let host = URL(string: store.currentURLString)?.host, !host.isEmpty { return host }
        return "Browser"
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
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}
