import SwiftUI

/// One of the title bar's icon buttons.
struct TitleBarIconButton: View {
    let systemName: String
    let active: Bool
    let help: String
    let action: () -> Void

    init(_ systemName: String, active: Bool = false, help: String, action: @escaping () -> Void) {
        self.systemName = systemName
        self.active = active
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(ChromeStyle.titleBarIconFont)
                .frame(width: WindowTitleBarMetrics.toggleWidth, height: ChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(TitleBarButtonStyle(active: active))
        .help(help)
        .accessibilityLabel(WorkspaceView.accessibilityLabel(fromHelp: help))
    }
}

/// Extensions and Conductor, at the title bar's end over an open sidebar.
struct SidebarTitleBarTools: View {
    @ObservedObject var workspace: Workspace
    /// Redraw the hint that names a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = ShortcutStore.shared
    let showsExtensions: Bool

    init(workspace: Workspace, showsExtensions: Bool) {
        self.workspace = workspace
        self.showsExtensions = showsExtensions
    }

    var body: some View {
        HStack(spacing: WindowTitleBarMetrics.toggleSpacing) {
            if showsExtensions { ExtensionButton(workspace: workspace) }
            if workspace.spaceLayout.visible.contains(.sessions) { conductorButton }
        }
    }

    private var conductorButton: some View {
        TitleBarIconButton(
            Conductor.systemImage,
            active: workspace.conductor.isShowing || workspace.conductor.isPoppedOut,
            help: ShortcutAction.toggleConductor.help("Conductor")
        ) { workspace.toggleConductor() }
            .overlay(alignment: .topTrailing) {
                if workspace.isConductorRunning {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                        .offset(x: -1, y: 1)
                        .allowsHitTesting(false)
                }
            }
            .quickCornerBadge(.app(.toggleConductor), in: workspace, rise: -2)
            .accessibilityLabel("Conductor")
            .accessibilityValue(workspace.isConductorRunning ? "Running" : "")
    }
}
