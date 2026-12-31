import SwiftUI

/// One way into the existing Activity list, whether the session is in the sidebar or the title bar.
struct TeamActivityButton: View {
    static let symbol = "person.2"
    let workspace: Workspace
    let pane: SessionPane
    @ObservedObject private var store: InspectorAgentsStore
    @ObservedObject private var inspector: InspectorState
    let inTitleBar: Bool

    init(workspace: Workspace, pane: SessionPane, inTitleBar: Bool = false) {
        self.workspace = workspace
        self.pane = pane
        self.inTitleBar = inTitleBar
        store = pane.agentsStore
        inspector = pane.inspectorState
    }

    var body: some View {
        if !pane.composer.isConductor, store.hasRecentTeam {
            let active = store.activeCount
            let shown = workspace.isShowingTeam(of: pane)
            let label = shown ? "Hide sub-agents" : "Show sub-agents in Activity"
            Button { workspace.toggleTeam(of: pane) } label: {
                Image(systemName: Self.symbol)
                    .font(.system(size: inTitleBar ? 12 : 11, weight: .medium))
                    .foregroundStyle(shown ? Color.accentColor : active > 0 ? Color.pcodeRunning : .secondary)
                    .frame(width: inTitleBar ? 26 : 20, height: inTitleBar ? 24 : 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(label)
            .accessibilityLabel(label)
            .accessibilityValue(active == 0 ? "Finished" : "\(active) active")
            .quickCornerBadge(.app(.nextAgent), in: workspace, pane: pane)
        }
    }
}

extension InspectorAgentsStore {
    /// Keep the shortcut after completion, until the reader starts another turn.
    var hasRecentTeam: Bool {
        agents.contains { $0.isActive || ($0.turnIndex ?? 0) >= readerTurnIndex }
    }
}

extension Workspace {
    @MainActor func isShowingTeam(of pane: SessionPane) -> Bool {
        selectedPane === pane && pane.inspectorState.activityFilter == .agents && isShowingPanel(.activity, of: pane)
    }

    @MainActor func toggleTeam(of pane: SessionPane) {
        let state = pane.inspectorState
        if isShowingTeam(of: pane) {
            state.close()
            return
        }
        showPanel(.activity, of: pane)
        pane.flushDeferredInspectorEvents()
        state.activityFilter = .agents
        // Clear any command or agent the inspector was previously revealing.
        state.openAgent()
    }
}
