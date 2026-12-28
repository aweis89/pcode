import SwiftUI

/// The session's side panel in the title bar: Files, Activity, Apps and Browser, one of them
/// lit while the panel shows it. A click opens one, and a click on the lit one closes the
/// panel. This is the panel's only list of tabs, so each says here what is happening in it.
struct PanelSwitcher: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var pane: SessionPane
    @ObservedObject private var inspector: InspectorState
    @ObservedObject private var drawer: Drawer

    init(workspace: Workspace, pane: SessionPane) {
        self.workspace = workspace
        self.pane = pane
        inspector = pane.inspectorState
        drawer = pane.composer.btwDrawer
    }

    static let padding: CGFloat = 2
    /// Files, Activity and Browser as icons: the least the switcher takes. Apps isn't counted,
    /// so one opening never moves the names of a split; where it's tight the gauge gives way.
    static let compactWidth = 3 * PanelSegmentLabel.compactWidth + 2 * padding

    var body: some View {
        HStack(spacing: 0) {
            FilesSegment(changes: pane.changesStore, files: pane.filesStore) { segment(.files, $0) }
            ActivitySegment(agents: pane.agentsStore, commands: pane.commandsStore) { segment(.activity, $0) }
            GUISandboxTabButton(paneKey: pane.guiSandboxKey) { apps, agentActive in
                segment(.gui, PanelTabStatus(count: apps, running: agentActive))
            }
            if let browser = pane.liveBrowser {
                BrowserSegment(browser: browser) { segment(.live, $0) }
            } else {
                segment(.live, PanelTabStatus())
            }
        }
        .padding(Self.padding)
        .background {
            RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius + Self.padding, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Side panel")
    }

    private func segment(_ tab: InspectorTab, _ status: PanelTabStatus) -> some View {
        let shown = workspace.isShowingPanel(tab, of: pane)
        return Button { workspace.togglePanel(tab) } label: {
            PanelSegmentLabel(tab: tab, status: status)
        }
        .buttonStyle(TitleBarButtonStyle(active: shown))
        .quickCornerBadge(.app(Self.shortcut(tab)), in: workspace)
        .help(Self.help(tab, shown: shown))
        .accessibilityLabel(status.accessibilityLabel(for: tab))
        .accessibilityHint(shown ? "Closes the panel" : "Opens the panel")
        .accessibilityAddTraits(shown ? [.isSelected] : [])
    }

    static func help(_ tab: InspectorTab, shown: Bool) -> String {
        let name = tab == .gui ? "Apps the agent opened" : tab.title
        return shortcut(tab).help(shown ? "Hide \(tab.title)" : name)
    }

    /// Shows the tab, or closes the panel when it is already showing.
    static func shortcut(_ tab: InspectorTab) -> ShortcutAction {
        switch tab {
        case .files: .inspectorFiles
        case .activity: .inspectorActivity
        case .live: .toggleLiveBrowser
        case .gui: .inspectorApps
        }
    }

    // Each watches only its own stores, so a streaming edit or command redraws one segment.

    private struct FilesSegment<Content: View>: View {
        @ObservedObject var changes: SessionChangesStore
        @ObservedObject var files: InspectorFilesStore
        @ViewBuilder let content: (PanelTabStatus) -> Content

        var body: some View {
            content(PanelTabStatus(
                count: changes.files(for: .session).count,
                running: changes.sessionFiles.contains(where: \.isStreaming) || files.dirtyBufferCount > 0))
        }
    }

    private struct ActivitySegment<Content: View>: View {
        @ObservedObject var agents: InspectorAgentsStore
        @ObservedObject var commands: InspectorCommandsStore
        @ViewBuilder let content: (PanelTabStatus) -> Content

        var body: some View { content(.activity(agents: agents.agents, commands: commands.commands)) }
    }

    private struct BrowserSegment<Content: View>: View {
        @ObservedObject var browser: LiveBrowser
        @ViewBuilder let content: (PanelTabStatus) -> Content

        var body: some View {
            content(PanelTabStatus(
                running: browser.agentActive || browser.action != nil, needsYou: browser.isAsking))
        }
    }
}

/// What a panel tab has to say for itself while it isn't on screen.
struct PanelTabStatus: Equatable {
    var count = 0
    var running = false
    var needsYou = false

    /// Workers and background jobs only. An ordinary command is over in a moment, so counting
    /// it would make the title bar twitch, and the panel doesn't follow those while closed.
    static func activity(agents: [InspectorAgentItem], commands: [InspectorCommandItem]) -> Self {
        let active = ActivityEntry.activeCount(agents: agents, commands: commands.filter(\.isBackgroundJob))
        return Self(count: active, running: active > 0, needsYou: agents.contains { $0.status == .waiting })
    }

    func accessibilityLabel(for tab: InspectorTab) -> String {
        switch tab {
        case .files: count > 0 ? "Files, \(count) changed" : "Files"
        case .activity:
            if needsYou { "Activity, a sub-agent is waiting for you" } else { running ? "Activity, \(count) running" : "Activity" }
        case .gui: running ? "Apps, agent working" : "Apps, \(count) open"
        case .live:
            if needsYou { "Browser, the agent needs you" } else { running ? "Browser, agent working" : "Browser" }
        }
    }
}

/// A tab's name and count, or its icon where the bar has no room for names. What is
/// happening is a dot in the corner, which takes no width of its own.
struct PanelSegmentLabel: View {
    let tab: InspectorTab
    var status = PanelTabStatus()
    @Environment(\.pcodeTitleBarShowsLabels) private var showsLabel

    static let compactWidth: CGFloat = 28
    private static let padding: CGFloat = 8
    private static let countSpacing: CGFloat = 4
    private static let countFontSize: CGFloat = 10

    /// What the name and count add to the icon. Rounded up, so names that just fit stay put.
    static func labelWidth(_ tab: InspectorTab, count: Int) -> CGFloat {
        var text = ComposerToolbarLayout.textWidth(tab.title, size: ChromeStyle.titleBarPillFontSize) + 1
        if count > 0 { text += countSpacing + ComposerToolbarLayout.textWidth("\(count)", size: countFontSize) + 2 }
        return text + 2 * padding - compactWidth
    }

    var body: some View {
        HStack(spacing: Self.countSpacing) {
            if showsLabel {
                Text(tab.title).font(ChromeStyle.titleBarPillFont)
                if status.count > 0 {
                    Text("\(status.count)")
                        .font(.system(size: Self.countFontSize, weight: .medium).monospacedDigit())
                        .opacity(0.7)
                }
            } else {
                Image(systemName: tab.systemImage).font(ChromeStyle.titleBarIconFont)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, showsLabel ? Self.padding : 0)
        .frame(width: showsLabel ? nil : Self.compactWidth, height: 22)
        .overlay(alignment: .topTrailing) {
            Group {
                if status.needsYou {
                    Circle().fill(Color.pcodeAttention).frame(width: 6, height: 6)
                } else if status.running {
                    InspectorPulseDot(pulsing: true)
                }
            }
            .padding(2)
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .preference(key: TitleBarLabelWidthKey.self, value: Self.labelWidth(tab, count: status.count))
    }
}

/// Expand and Close, in the same corner whichever tab is showing. They lie over the tab's own
/// toolbar, which leaves room for them (`panelControlsInset`), so the panel has one row on top.
struct PanelControls: View {
    @ObservedObject var state: InspectorState
    let isOverlay: Bool

    /// The panel's top row, shared by every tab's toolbar.
    static let rowHeight: CGFloat = 34
    static let width: CGFloat = 2 * 24 + 2 + 6

    var body: some View {
        HStack(spacing: 2) {
            InspectorIconButton(
                systemImage: state.isExpanded
                    ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: state.isExpanded ? "Restore split" : "Expand to full width",
                help: ShortcutAction.expandInspector.help(state.isExpanded ? "Restore split" : "Expand full width")
            ) { state.toggleExpanded() }
            InspectorIconButton(
                systemImage: "xmark", label: "Close panel",
                help: isOverlay
                    ? "Close panel (" + (["Esc"] + [ShortcutAction.toggleInspector.hint].compactMap { $0 }).joined(separator: " / ") + ")"
                    : ShortcutAction.toggleInspector.help("Close panel")
            ) { state.setOpenByUser(false) }
        }
        .padding(.trailing, 6)
        .frame(width: Self.width, height: Self.rowHeight)
    }
}

extension View {
    /// Keeps a panel tab's top row clear of `PanelControls`.
    func panelControlsInset() -> some View {
        padding(.trailing, PanelControls.width).frame(height: PanelControls.rowHeight)
    }
}
