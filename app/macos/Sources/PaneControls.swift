import AppKit
import SwiftUI

/// One pane of a split: a whole surface, or one of several sessions side by side.
enum WorkspacePane: Equatable {
    case surface(WorkspaceSurface)
    case session(UUID)

    var surface: WorkspaceSurface {
        switch self {
        case .surface(let surface): surface
        case .session: .sessions
        }
    }

    /// What closing it leaves alone, so × never reads as "end this".
    var closeHelp: String {
        switch self {
        case .session, .surface(.sessions): "Close pane; the session keeps running"
        case .surface(.browser): "Close pane; its tabs stay open"
        case .surface(.terminal): "Close pane; its shells keep running"
        case .surface(.board): "Close pane"
        }
    }
}

@MainActor
extension Workspace {
    /// The pane commands act on.
    var focusedPane: WorkspacePane {
        if spaceLayout.focused == .sessions { return sessionsPane(selected) }
        return .surface(spaceLayout.focused)
    }

    /// The pane showing session `id`: its own column, or all of Sessions when it is alone there.
    func sessionsPane(_ id: UUID?) -> WorkspacePane {
        if sessionSplit.isSplit, let id, sessionSplit.contains(id) { return .session(id) }
        return .surface(.sessions)
    }

    /// Whether `pane` shares the window with another, including one hidden while it is maximized.
    func isSplit(_ pane: WorkspacePane) -> Bool {
        if case .session = pane, sessionSplit.isSplit { return true }
        return spaceLayout.right != nil
    }

    func isMaximized(_ pane: WorkspacePane) -> Bool {
        if case .session = pane, sessionSplit.zoomed { return true }
        return spaceLayout.maximized
    }

    func focus(_ pane: WorkspacePane) {
        spaceLayout.activate(pane.surface)
        if case .session(let id) = pane, let session = panes.first(where: { $0.id == id }) {
            focusSessionColumn(session)
        }
    }

    /// Give `pane` the whole area, past any neighbour of either kind, or bring them all back.
    func toggleMaximize(_ pane: WorkspacePane) {
        guard isSplit(pane) else { return }
        let maximized = !isMaximized(pane)
        focus(pane)
        if case .session = pane, sessionSplit.zoomed != maximized { sessionSplit.toggleZoom() }
        if spaceLayout.right != nil, spaceLayout.maximized != maximized { spaceLayout.maximize() }
        sessionColumnsChanged()
    }

    /// Take `pane` off the screen. What it showed keeps running.
    func close(_ pane: WorkspacePane) {
        switch pane {
        case .session(let id):
            if let session = panes.first(where: { $0.id == id }) { closeSessionColumn(session) }
            return
        case .surface(.terminal):
            closeTerminalSpace()
            if spaceLayout.focused == .sessions { return }  // It handed the keyboard over itself.
        case .surface(.board): closeBoard()
        case .surface(let surface): spaceLayout.remove(surface)
        }
        focusSurfaceInput()
    }

    /// ⌘W on a pane. False when the focused one is a lone session: only then does ⌘W end it.
    func closeFocusedPane() -> Bool {
        let pane = focusedPane
        if pane == .surface(.browser), browser.closeFocusedSplitPage() { return true }
        guard isSplit(pane) || pane != .surface(.sessions) else { return false }
        close(pane)
        return true
    }

    /// Leave the focused pane alone in the window.
    func closeOtherPanes() {
        if case .session = focusedPane {
            splitPanes.filter { $0 !== selectedPane }.forEach(closeSessionColumn)
        }
        if spaceLayout.right != nil { closeOtherSpace() }
    }
}

/// Maximize and close, the same in the top right corner of every pane. Nothing without a split.
struct PaneControls: View {
    static let width = 2 * PaneControlButton.width
    @ObservedObject var workspace: Workspace
    let pane: WorkspacePane
    @State private var hovered = false

    var body: some View {
        if workspace.isSplit(pane) {
            let maximized = workspace.isMaximized(pane)
            HStack(spacing: 0) {
                PaneControlButton(
                    symbol: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    label: maximized ? "Restore split" : "Maximize pane",
                    help: ShortcutStore.shared.help(maximized ? "Restore split" : "Maximize pane", .zoomSplit)
                ) { workspace.toggleMaximize(pane) }
                PaneControlButton(symbol: "xmark", label: "Close pane", help: pane.closeHelp) { workspace.close(pane) }
            }
            .fixedSize()
            .opacity(hovered || workspace.focusedPane == pane ? 1 : 0.5)
            .onHover { hovered = $0 }
        }
    }
}

/// What a pane's header offers on a right click.
struct PaneMenuItems: View {
    @ObservedObject var workspace: Workspace
    let pane: WorkspacePane

    var body: some View {
        if workspace.isSplit(pane) {
            Button(workspace.isMaximized(pane) ? "Restore Split" : "Maximize Pane") { workspace.toggleMaximize(pane) }
            if case .session = pane {
                Divider()
                command("Move Session Left", .moveSplitLeft)
                command("Move Session Right", .moveSplitRight)
                command("Rotate Sessions", .rotateSplits)
            }
            if workspace.spaceLayout.isSplit {
                Divider()
                Button("Swap Sides") { workspace.swapSpaces() }
                Button("Equal Widths") { workspace.equalizeSpaces() }
            }
            Divider()
            Button("Close Pane") { workspace.close(pane) }
        }
    }

    private func command(_ title: String, _ action: ShortcutAction) -> some View {
        Button(title) {
            workspace.focus(pane)
            workspace.performShortcut(action)
        }
    }
}

/// Makes a header the handle of its surface's pane: drag it to the other side,
/// double-click to maximize, right-click for the rest.
struct PaneHandle: ViewModifier {
    let workspace: Workspace
    let surface: WorkspaceSurface

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { workspace.toggleMaximize(.surface(surface)) }
            .onDrag { surface.dragProvider() }
            .contextMenu { PaneMenuItems(workspace: workspace, pane: .surface(surface)) }
    }
}

/// Browser's toolbar has no empty space to take hold of, so its pane gets a grip to drag.
struct BrowserPaneControls: View {
    let workspace: Workspace

    var body: some View {
        HStack(spacing: 0) {
            grip
            PaneControls(workspace: workspace, pane: .surface(.browser))
        }
    }

    private var grip: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.tertiary)
            .frame(width: 20, height: 22)
            .modifier(PaneHandle(workspace: workspace, surface: .browser))
            .help("Drag to the other side; double-click to maximize")
            .accessibilityLabel("Browser pane handle")
    }
}

extension View {
    /// The pane's controls in the corner beside a header that can take more than one row.
    func paneControlsCorner(_ workspace: Workspace, _ surface: WorkspaceSurface) -> some View {
        padding(.trailing, workspace.spaceLayout.right != nil ? PaneControls.width : 0)
            .overlay(alignment: .topTrailing) {
                PaneControls(workspace: workspace, pane: .surface(surface)).offset(x: 8)
            }
    }

    /// Empty space in a surface's header acts as its handle; the controls over it keep their clicks.
    func paneHandleBackground(_ workspace: Workspace, _ surface: WorkspaceSurface) -> some View {
        background {
            if workspace.spaceLayout.right != nil {
                Color.clear.modifier(PaneHandle(workspace: workspace, surface: surface))
            }
        }
    }
}

extension WorkspaceSurface {
    /// Drops on either half of the window to split there. `switcher` is the tab strip the
    /// drag came from, whose tabs it also reorders.
    @MainActor func dragProvider(from switcher: UUID? = nil) -> NSItemProvider {
        SpaceReorderDrop.active = switcher.map { (self, $0) }
        let provider = NSItemProvider()
        let data = Data(rawValue.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: Self.dragType, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }
}
