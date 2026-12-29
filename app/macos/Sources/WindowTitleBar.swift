import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Makes empty title-bar space behave like a native title bar: drag moves the
/// window and double-click follows the system "double-click a window's title bar"
/// setting. SwiftUI's hosting view never reports `mouseDownCanMoveWindow`, so
/// without this only the strip AppKit still owns beside the traffic lights drags.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                WindowDragArea.performDoubleClickAction(on: window)
            } else {
                window.performDrag(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}

    /// `AppleActionOnDoubleClick` is "Maximize" (zoom, the default), "Fill",
    /// "Minimize" or "None".
    static func doubleClickAction(_ setting: String?) -> DoubleClickAction {
        switch setting {
        case "Minimize": return .minimize
        case "None": return .ignore
        default: return .zoom
        }
    }

    enum DoubleClickAction: Equatable { case zoom, minimize, ignore }

    static func performDoubleClickAction(on window: NSWindow) {
        // A native title bar ignores double-clicks in full screen.
        guard !window.styleMask.contains(.fullScreen) else { return }
        switch doubleClickAction(UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")) {
        case .zoom: window.zoom(nil)
        case .minimize: window.miniaturize(nil)
        case .ignore: break
        }
    }
}

/// Pure layout metrics for the window title bar's trailing window zone.
enum WindowTitleBarMetrics {
    static let toggleWidth = DestinationLayout.toggleWidth
    static let toggleSpacing: CGFloat = 2
    static let trailingInset: CGFloat = 12
    static let dividerWidth = DestinationLayout.dividerWidth

    static func trailingClearance(
        sessionVisible: Bool,
        restoresSplit: Bool = false,
        hasQuickKeys: Bool = false,
        hasMemoryRequests: Bool = false
    ) -> CGFloat {
        let toggles = CGFloat(1 + (hasQuickKeys ? 1 : 0) + (hasMemoryRequests ? 1 : 0) + (sessionVisible ? 1 : 0) + (restoresSplit ? 1 : 0)) * toggleWidth
        return trailingInset + toggles
    }

    /// Where content may start: past the traffic lights, the space switcher when the sidebar
    /// is hidden, and the sidebar, Back and Forward buttons.
    static func leadingClearance(windowInset: CGFloat, sidebarVisible: Bool, tabCount: Int) -> CGFloat {
        windowInset + DestinationLayout.compactWidth(sidebarVisible: sidebarVisible, tabCount: tabCount)
            + 3 * toggleWidth + 2 * toggleSpacing + 8
    }

    /// Lines the last icon over the sidebar up with the one under it in the sidebar's header.
    static let sidebarToolsInset: CGFloat = 8

    /// Whether Extensions fits beside Conductor over a sidebar this wide, clear of Forward.
    static func showsExtensions(leadingClearance: CGFloat, sidebarWidth: CGFloat) -> Bool {
        leadingClearance + 2 * toggleWidth + toggleSpacing + sidebarToolsInset <= sidebarWidth
    }

    /// The space after the last icon over the sidebar. At the narrowest it gives way before
    /// Conductor lies over Forward, which ends 8 pt short of `leadingClearance`.
    static func sidebarToolsTrailing(leadingClearance: CGFloat, sidebarWidth: CGFloat) -> CGFloat {
        min(sidebarToolsInset, max(0, sidebarWidth - (leadingClearance - 8) - toggleWidth))
    }

    /// The least the focused session's controls need: four icons, the panel switcher's, two
    /// gaps and the compact model and effort pair, which brings Side with it.
    static func minControlsWidth(modelInTitleBar: Bool) -> CGFloat {
        4 * toggleWidth + PanelSwitcher.compactWidth + 12 + (modelInTitleBar ? 116 + toggleWidth + 6 : 0)
    }

    /// The same with the icons folded into one button beside the usage gauge.
    static func foldedControlsWidth(modelInTitleBar: Bool) -> CGFloat {
        2 * toggleWidth + PanelSwitcher.compactWidth + 12 + (modelInTitleBar ? 116 + 6 : 0)
    }
}

/// Custom opaque top title bar that sits in the window's traffic-light strip
/// (`.fullSizeContentView` + hidden system title, no NSToolbar / no glass).
/// Uses a three-zone layout: project/worktree pill over the content card's left edge, centered active
/// session title + activity indicator, and session controls and the panel switcher on the right.
struct WindowTitleBar: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: Workspace
    @ObservedObject var sidebar: SidebarAutoHide
    /// Set while the window is split and each session's name fits above it.
    let titles: SessionTitles?
    let titleSpan: SessionTitles.Span?
    /// The content card's left edge, which the project lines up with.
    let cardMinX: CGFloat
    /// Whether the sidebar is on screen or sliding in, so the bar moves along with it.
    let sidebarOpen: Bool
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @ObservedObject private var extensions = ExtensionStore.shared
    @ObservedObject private var quickKeys = QuickKeysStore.shared
    @ObservedObject private var memory = MemoryCenter.shared
    @Environment(\.controlActiveState) private var controlActiveState
    @AppStorage(NotificationSettings.badgeKey) private var showBadge = true
    @AppStorage(WorkspaceSurface.orderKey) private var surfaceOrder = ""
    @State private var titleBarWidth: CGFloat = 0
    @AppStorage(ModelPlacement.key) private var modelPlacement = ModelPlacement.aboveEditor

    private var spaces: [WorkspaceSurface] {
        workspace.tabs(order: surfaceOrder)
    }

    private var windowInset: CGFloat {
        Self.windowInset(for: workspace)
    }

    static func windowInset(for workspace: Workspace) -> CGFloat {
        (workspace.isFullScreen ? 16 : workspace.trafficLightClearance) - 4
    }

    private var controlsClearance: CGFloat {
        WindowTitleBarMetrics.leadingClearance(
            windowInset: windowInset, sidebarVisible: sidebarOpen, tabCount: spaces.count)
    }

    private var titlebarColorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }

    private static let toggleWidth: CGFloat = WindowTitleBarMetrics.toggleWidth
    private static let toggleSpacing: CGFloat = WindowTitleBarMetrics.toggleSpacing
    private static let trailingInset: CGFloat = WindowTitleBarMetrics.trailingInset

    /// The alongside pane also has a workspace. Only the selected detail pane owns
    /// this window's controls; Peek and snapshot callers keep their local controls.
    static func hasSessionControls(pane: SessionPane, workspace: Workspace?) -> Bool {
        guard let workspace, workspace.spaceLayout.visible.contains(.sessions),
              workspace.selectedPane === pane else { return false }
        return !pane.composer.isConductor
    }

    private var sessionVisible: Bool {
        workspace.spaceLayout.visible.contains(.sessions)
    }

    /// Where the trailing titlebar content ends before the window-level controls.
    private var trailingClearance: CGFloat {
        WindowTitleBarMetrics.trailingClearance(
            sessionVisible: sessionVisible,
            restoresSplit: restoresSplit,
            hasQuickKeys: quickKeys.showsHints,
            hasMemoryRequests: memory.showsButton(in: workspace)
        )
    }

    /// A maximized pane keeps its own Restore button, unless this bar is its only header.
    private var restoresSplit: Bool {
        workspace.spaceLayout.maximized
            && (workspace.spaceLayout.focused == .sessions && !workspace.sessionSplit.isSplit)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            surfaceColors.frame
                .allowsHitTesting(false)
            // Clicks that no title-bar control claims land here and move the window.
            WindowDragArea()

            Group {
                // Conductor and Extensions fill the bar up to an open sidebar's edge.
                let leading = max(controlsClearance, sidebarOpen ? cardMinX : 0)
                let trailing = trailingClearance
                if sessionVisible, let pane = workspace.selectedPane {
                    if let titles, let titleSpan {
                        SessionTitleStrip(
                            workspace: workspace, titles: titles, span: titleSpan,
                            minControlsWidth: WindowTitleBarMetrics.foldedControlsWidth(
                                modelInTitleBar: modelPlacement == .titleBar)
                        ) {
                            ActiveSessionTitleContent(
                                pane: pane, workspace: workspace, usageStore: workspace.usageStore,
                                leadingClearance: 0, trailingClearance: 0, controlsOnly: true)
                                .id(pane.id)
                        }
                    } else {
                        ActiveSessionTitleContent(
                            pane: pane, workspace: workspace, usageStore: workspace.usageStore,
                            leadingClearance: leading, trailingClearance: trailing,
                            leadingAlignment: max(0, cardMinX - leading),
                            canvasLeadingInset: cardMinX,
                            canvasTrailingInset: ChromeStyle.panelOuterInset)
                            .id(pane.id)
                    }
                } else {
                    EmptyTitleContent(
                        workspace: workspace,
                        usageStore: workspace.usageStore,
                        leadingClearance: leading,
                        trailingClearance: trailing,
                        canvasLeadingInset: cardMinX,
                        canvasTrailingInset: ChromeStyle.panelOuterInset
                    )
                }
            }
            .opacity(controlActiveState == .inactive ? 0.55 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 0) {
                if !sidebarOpen, spaces.count > 1 {
                    SpaceSwitcher(workspace: workspace, spaces: spaces, compact: true)
                    TitleBarDivider()
                }
                HStack(spacing: Self.toggleSpacing) {
                    TitleBarIconButton(
                        "sidebar.left",
                        active: sidebar.autoHide,
                        help: ShortcutAction.toggleSidebarAutoHide.help(
                            sidebar.autoHide ? "Keep sidebar visible" : "Auto-hide sidebar")
                    ) { sidebar.toggleAutoHide() }
                        .quickCornerBadge(.app(.toggleSidebarAutoHide), in: workspace, rise: -2)
                    TitleBarIconButton("chevron.left", help: ShortcutAction.navigateBack.help("Back"), action: { workspace.navigateBack() })
                        .disabled(!workspace.canNavigateBack)
                        .quickCornerBadge(.app(.navigateBack), in: workspace.canNavigateBack ? workspace : nil, rise: -2)
                    TitleBarIconButton("chevron.right", help: ShortcutAction.navigateForward.help("Forward"), action: { workspace.navigateForward() })
                        .disabled(!workspace.canNavigateForward)
                        .quickCornerBadge(.app(.navigateForward), in: workspace.canNavigateForward ? workspace : nil, rise: -2)
                }

                Spacer(minLength: 0)
                // Leftmost, so the bell stays put when leaving Sessions removes it.
                if sessionVisible {
                    TitleBarIconButton(
                        "terminal", active: workspace.isTerminalDrawerMounted,
                        help: ShortcutAction.toggleShell.help("Toggle terminal drawer")
                    ) { workspace.toggleShell() }
                        .quickCornerBadge(.app(.toggleShell), in: workspace, rise: -2)
                }
                if restoresSplit {
                    TitleBarIconButton(
                        "arrow.down.right.and.arrow.up.left", help: ShortcutAction.zoomSplit.help("Restore split")
                    ) { workspace.toggleMaximize(workspace.focusedPane) }
                }
                if quickKeys.showsHints { QuickKeysButton(workspace: workspace) }
                if memory.showsButton(in: workspace) { MemoryButton(workspace: workspace) }
                // Keep Bell outside `if let pane` so its popover identity survives 0 <-> 1+ pane transitions.
                NotificationBell(watcher: workspace.resources.attention.notificationWatcher, workspace: workspace)
                    .onChange(of: showBadge, initial: true) { workspace.updateDockBadge() }
            }
            .padding(.leading, windowInset)
            .padding(.trailing, Self.trailingInset - 4)
            .opacity(controlActiveState == .inactive ? 0.55 : 1)
            .frame(maxHeight: .infinity)

            if sidebarOpen {
                SidebarTitleBarTools(
                    workspace: workspace,
                    showsExtensions: WindowTitleBarMetrics.showsExtensions(
                        leadingClearance: controlsClearance, sidebarWidth: cardMinX))
                    .padding(.trailing, WindowTitleBarMetrics.sidebarToolsTrailing(
                        leadingClearance: controlsClearance, sidebarWidth: cardMinX))
                    .frame(width: cardMinX, alignment: .trailing)
                    // Fade in at the edge the sidebar will have, not slide there over Back and Forward.
                    .animation(nil, value: cardMinX)
                    .opacity(controlActiveState == .inactive ? 0.55 : 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { next in
            guard next.isFinite, abs(next - titleBarWidth) >= 1 else { return }
            titleBarWidth = next
        }
        // The active session observes its own renames below. On every other
        // surface, Mission Control and the Window menu identify the Space.
        .onChange(of: sessionVisible && workspace.selectedPane != nil ? nil : workspace.activeSpace.name,
                  initial: true) { _, name in
            if let name { workspace.window?.title = name }
        }
        .environment(\.colorScheme, titlebarColorScheme)
        .frame(height: workspace.titlebarHeight)
        // Nothing else sees the pointer leave a revealed sidebar through the top of the window.
        .onHover { if !$0 { sidebar.scheduleHideIfPointerOutside() } }
    }
}

extension DestinationLayout {
    static let sidebarSegmentGap: CGFloat = 4

    /// Hide all labels together before the longest one truncates in its equal-width slot.
    static func showsSidebarLabels(width: CGFloat, count: Int) -> Bool {
        width >= CGFloat(count) * 52 + CGFloat(count - 1) * sidebarSegmentGap
    }
}

struct SpaceSwitcher: View {
    @ObservedObject var workspace: Workspace
    let spaces: [WorkspaceSurface]
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var swipe: SpaceSwipeProgress
    @ObservedObject private var extensions = ExtensionStore.shared
    @AppStorage(WorkspaceSurface.orderKey) private var order = ""
    @State private var switcherID = UUID()

    init(workspace: Workspace, spaces: [WorkspaceSurface], compact: Bool) {
        self.workspace = workspace
        self.spaces = spaces
        self.compact = compact
        self.swipe = workspace.spaceSwipe
    }

    var body: some View {
        if compact {
            segments(showLabels: false)
        } else {
            GeometryReader { geometry in
                segments(showLabels: DestinationLayout.showsSidebarLabels(
                    width: geometry.size.width, count: spaces.count))
            }
            .frame(height: 48)
        }
    }

    private func segments(showLabels: Bool) -> some View {
        let gap: CGFloat = compact ? 0 : DestinationLayout.sidebarSegmentGap
        return HStack(spacing: gap) {
            ForEach(spaces, id: \.rawValue) { space in
                segment(space, showLabel: showLabels)
            }
        }
        .background {
            if compact { SwipeMarker.surfaces(workspace) }
            if let index = spaces.firstIndex(of: workspace.spaceLayout.focused) {
                GeometryReader { geometry in
                    let stride = (geometry.size.width + gap) / CGFloat(spaces.count)
                    let position = CGFloat(index) + (reduceMotion ? swipe.amount.rounded() : swipe.amount)
                    RoundedRectangle(cornerRadius: compact ? ChromeStyle.titleBarCornerRadius : 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: max(0, stride - gap))
                        .offset(x: stride * position)
                        .animation(reduceMotion || swipe.amount != 0 ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: position)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func segment(_ space: WorkspaceSurface, showLabel: Bool) -> some View {
        let focused = workspace.spaceLayout.focused == space
        let visible = workspace.spaceLayout.visible.contains(space)
        let name = space.rawValue.capitalized
        return Button {
            let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
            if !focused && modifiers.contains(.option) {
                workspace.splitWith(space)
            } else {
                workspace.activateSurface(space)
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: space.symbol)
                    .font(compact ? ChromeStyle.titleBarIconFont : .system(size: 16, weight: .medium))
                    .frame(height: 18)
                if showLabel {
                    Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.85)
                }
            }
            .frame(maxWidth: compact ? nil : .infinity)
            .frame(width: compact ? DestinationLayout.toggleWidth : nil,
                   height: compact ? ChromeStyle.titleBarControlHeight : nil)
            .frame(maxHeight: compact ? nil : .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(TitleBarButtonStyle(accented: visible,
                                             cornerRadius: compact ? ChromeStyle.titleBarCornerRadius : 8))
        .overlay(alignment: .topTrailing) {
            QuickBadge(
                workspace: workspace, command: .app(space.showAction),
                // A surface can't open beside itself.
                alongside: focused ? nil : .app(space.splitAction))
                .offset(x: compact ? 3 : -3, y: compact ? -3 : 3)
        }
        .overlay(alignment: .bottom) {
            if visible && !focused {
                Capsule().fill(Color.accentColor).frame(width: 12, height: 2).padding(.bottom, 2)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel(name)
        .accessibilityValue(focused ? "Focused" : visible ? "Visible" : "Hidden")
        .accessibilityAddTraits(focused ? .isSelected : [])
        .help(focused ? name : "\(name) · Option-click or drag to split; drag along the tabs to reorder")
        .contextMenu { menu(space) }
        .onDrop(of: [WorkspaceSurface.dragType], delegate: SpaceReorderDrop(
            target: space, switcherID: switcherID, order: $order, animated: !reduceMotion))
        .onDrag { space.dragProvider(from: switcherID) }
    }

    @ViewBuilder private func menu(_ space: WorkspaceSurface) -> some View {
        let layout = workspace.spaceLayout
        Button("Open") { workspace.activateSurface(space) }.disabled(layout.focused == space)
        if layout.right != nil, layout.visible.contains(space) {
            Divider()
            PaneMenuItems(workspace: workspace, pane: .surface(space))
        } else {
            Button("Open in Split") { workspace.splitWith(space) }.disabled(layout.focused == space)
        }
        if let item = AppExtension(space) {
            Divider()
            if extensions.isAdded(item) {
                Button("Remove \(item.title)") { extensions.set(item, added: false) }
            } else {
                Button("Keep in Sidebar") { extensions.set(item, added: true) }
            }
        }
    }
}

/// Live reorder while a tab icon is dragged across its neighbours. Every tab drag records
/// its source here when it starts, and drag sessions never overlap, so a stale value is
/// always replaced before the next tab drag arrives: a drag from another window's switcher
/// (or one that ended in a split or was cancelled) never reorders this switcher.
struct SpaceReorderDrop: DropDelegate {
    @MainActor static var active: (space: WorkspaceSurface, switcher: UUID)?

    let target: WorkspaceSurface
    let switcherID: UUID
    @Binding var order: String
    let animated: Bool

    private var dragging: WorkspaceSurface? {
        MainActor.assumeIsolated {
            Self.active.flatMap { $0.switcher == switcherID ? $0.space : nil }
        }
    }

    func validateDrop(info: DropInfo) -> Bool { dragging != nil }

    func dropEntered(info: DropInfo) {
        guard let dragging else { return }
        let next = WorkspaceSurface.encode(WorkspaceSurface.reordered(WorkspaceSurface.ordered(order), moving: dragging, onto: target))
        guard next != order else { return }
        withAnimation(animated ? .easeOut(duration: 0.15) : nil) { order = next }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { Self.active = nil }
        return true
    }
}

/// Pure horizontal layout math for the three-zone window title bar:
/// places leading and trailing pill clusters at the outer edges, centers the
/// session title over the content canvas (or full window when no canvas bounds
/// are given) when there is room, and smoothly shifts it into the available gap
/// when the window narrows.
enum TitleBarGeometry {
    struct Placement: Equatable {
        let leadingX: CGFloat
        let leadingWidth: CGFloat
        let centerX: CGFloat
        let centerWidth: CGFloat
        let trailingX: CGFloat
        let trailingWidth: CGFloat
    }

    static func resolve(
        availableWidth: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        leadingIdeal: CGFloat,
        centerIdeal: CGFloat,
        trailingIdeal: CGFloat,
        leadingMin: CGFloat = 0,
        trailingMin: CGFloat = 0,
        trailingReserve: CGFloat = 0,
        leadingKeeps: CGFloat = 0,
        spacing: CGFloat = 12,
        canvasLeadingInset: CGFloat? = nil,
        canvasTrailingInset: CGFloat = 0
    ) -> Placement {
        let avail = max(0, availableWidth)
        let hasLeading = leadingIdeal > 0
        let hasCenter = centerIdeal > 0
        let hasTrailing = trailingIdeal > 0

        let minCenter = hasCenter ? min(centerIdeal, 180) : 0
        let effectiveLeadingMin = hasLeading ? min(leadingIdeal, max(0, leadingMin)) : 0
        let effectiveTrailingMin = hasTrailing ? min(trailingIdeal, max(0, trailingMin)) : 0
        let reservedLeading = hasLeading ? max(effectiveLeadingMin, min(leadingIdeal, max(80, leadingKeeps))) : 0

        let gapForLeading: CGFloat = (hasLeading && hasCenter) ? spacing : 0
        let gapForTrailing: CGFloat = (hasTrailing && (hasCenter || hasLeading)) ? spacing : 0

        // Interactive session controls take precedence over the project and title
        // on narrow windows. Read-only clusters retain the original allocation.
        let trailingBudget = max(min(avail, trailingReserve), avail - minCenter - reservedLeading - gapForLeading - gapForTrailing)
        let trailingWidth: CGFloat
        if !hasTrailing || (effectiveTrailingMin > 0 && trailingBudget < effectiveTrailingMin) {
            trailingWidth = 0
        } else {
            trailingWidth = min(trailingIdeal, trailingBudget)
        }

        let gapAfterTrailing: CGFloat = (trailingWidth > 0 && (hasCenter || hasLeading)) ? spacing : 0
        // What the leading zone keeps comes out of the title before it is cut short.
        let leadingRoom = max(0, avail - trailingWidth - gapForLeading - gapAfterTrailing)
        let leadingBudget = max(max(0, leadingRoom - minCenter), min(leadingKeeps, leadingRoom))
        let leadingWidth: CGFloat
        if !hasLeading || (effectiveLeadingMin > 0 && leadingBudget < effectiveLeadingMin) {
            leadingWidth = 0
        } else {
            leadingWidth = min(leadingIdeal, leadingBudget)
        }

        let leftEdge = leadingWidth + (leadingWidth > 0 && hasCenter ? spacing : 0)
        let rightEdge = avail - trailingWidth - (trailingWidth > 0 && hasCenter ? spacing : 0)
        let centerSlotWidth = max(0, rightEdge - leftEdge)
        let centerWidth = min(centerIdeal, centerSlotWidth)

        // Geometric center of the content canvas when provided, else of the full window,
        // expressed in content-bounds coordinates.
        let totalWindowWidth = avail + leadingInset + trailingInset
        let targetCenterX: CGFloat
        if let canvasLeadingInset {
            targetCenterX = (canvasLeadingInset + (totalWindowWidth - canvasTrailingInset)) / 2
        } else {
            targetCenterX = totalWindowWidth / 2
        }
        let idealCenterX = targetCenterX - leadingInset
        let centeredX = idealCenterX - (centerWidth / 2)
        let centerX = min(max(centeredX, leftEdge), max(leftEdge, rightEdge - centerWidth))

        return Placement(
            leadingX: 0,
            leadingWidth: leadingWidth,
            centerX: centerX,
            centerWidth: centerWidth,
            trailingX: avail - trailingWidth,
            trailingWidth: trailingWidth
        )
    }

    /// A longer title truncates rather than costing the controls their labels.
    static let labelledTitleCap: CGFloat = 300

    /// How far in the leading zone starts: `wanted`, less whatever the zones need of it. A very
    /// long title counts only up to its cap, so that renaming a session doesn't move the
    /// project, and the panel tabs become icons sooner for it.
    static func leadingOffset(
        wanted: CGFloat, availableWidth: CGFloat, leadingIdeal: CGFloat, centerIdeal: CGFloat,
        trailingIdeal: CGFloat, spacing: CGFloat = 12
    ) -> CGFloat {
        let zones = [leadingIdeal, min(centerIdeal, labelledTitleCap), trailingIdeal].filter { $0 > 0 }
        let needed = zones.reduce(0, +) + CGFloat(max(0, zones.count - 1)) * spacing
        return max(0, min(wanted, availableWidth - needed))
    }

    /// Whether the trailing controls can spell themselves out: only with room to spare, so
    /// labels never shorten the project or title. `trailingIdeal` is the width without
    /// labels and `labelWidth` what they add, so the answer doesn't depend on whether
    /// labels are showing now.
    static func fitsLabels(
        availableWidth: CGFloat, leadingIdeal: CGFloat, centerIdeal: CGFloat,
        trailingIdeal: CGFloat, labelWidth: CGFloat, spacing: CGFloat = 12
    ) -> Bool {
        guard labelWidth > 0 else { return false }
        let zones = [leadingIdeal, min(centerIdeal, labelledTitleCap), trailingIdeal + labelWidth].filter { $0 > 0 }
        return zones.reduce(0, +) + CGFloat(zones.count - 1) * spacing <= availableWidth
    }
}

/// A title-bar control's glyph, with its name beside it in the row under the folded button.
struct TitleBarPillLabel: View {
    let symbol: String
    let title: String
    var showsLabel = false

    private static let glyphWidth: CGFloat = 15
    private static let spacing: CGFloat = 4
    private static let padding: CGFloat = 7
    /// Between neighbouring pills; bare icons sit flush.
    static let gap: CGFloat = 3

    var body: some View {
        HStack(spacing: Self.spacing) {
            Image(systemName: symbol)
                .font(showsLabel ? .system(size: 11.5, weight: .medium) : ChromeStyle.titleBarIconFont)
                .frame(width: showsLabel ? Self.glyphWidth : ChromeStyle.titleBarIconWidth)
            if showsLabel {
                Text(title).font(ChromeStyle.titleBarPillFont).lineLimit(1).fixedSize()
            }
        }
        .padding(.horizontal, showsLabel ? Self.padding : 0)
        .frame(height: showsLabel ? 22 : ChromeStyle.titleBarControlHeight)
        .background {
            RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(showsLabel ? 0.05 : 0))
        }
        .contentShape(Rectangle())
    }
}

/// What the panel switcher's names add up to, reported whether or not they are showing.
struct TitleBarLabelWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

private struct TitleBarShowsLabelsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var pcodeTitleBarShowsLabels: Bool {
        get { self[TitleBarShowsLabelsKey.self] }
        set { self[TitleBarShowsLabelsKey.self] = newValue }
    }
}

/// Three-zone horizontal SwiftUI Layout backed by `TitleBarGeometry`.
///
/// An optional fourth subview is a probe: it gets a width of 1 when the trailing controls
/// have room for their labels and 0 when they don't. Layout can't write state, but the
/// probe's geometry can, which avoids a second, hidden copy of the controls.
private struct TitleBarLayout: Layout {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    var trailingReserve: CGFloat = 0
    /// Room the leading zone keeps when the title and controls press on it.
    var leadingKeeps: CGFloat = 120
    var spacing: CGFloat = 12
    var showsLabels = false
    var labelWidth: CGFloat = 0
    /// How far in the leading zone would like to start, where there is room.
    var leadingAlignment: CGFloat = 0
    /// Content canvas bounds in window coordinates so the title centers over the transcript.
    var canvasLeadingInset: CGFloat? = nil
    var canvasTrailingInset: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.prefix(3).map { $0.sizeThatFits(.unspecified) }
        let height = sizes.map(\.height).max() ?? 0
        if let proposedWidth = proposal.width {
            return CGSize(width: proposedWidth, height: height)
        }
        let nonEmptyWidths = sizes.map(\.width).filter { $0 > 0 }
        let gaps = CGFloat(max(0, nonEmptyWidths.count - 1)) * spacing
        return CGSize(width: nonEmptyWidths.reduce(0, +) + gaps, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 3 else { return }
        let leading = subviews[0]
        let center = subviews[1]
        let trailing = subviews[2]

        let leadingSize = leading.sizeThatFits(.unspecified)
        let centerSize = center.sizeThatFits(.unspecified)
        let trailingSize = trailing.sizeThatFits(.unspecified)
        let leadingMinWidth = leading.sizeThatFits(.zero).width
        let trailingMinWidth = trailing.sizeThatFits(.zero).width

        // Judged without the labels, so their coming and going never moves the project.
        let unlabelledTrailing = trailingSize.width - (showsLabels ? labelWidth : 0)
        let offset = TitleBarGeometry.leadingOffset(
            wanted: leadingAlignment, availableWidth: bounds.width, leadingIdeal: leadingSize.width,
            centerIdeal: centerSize.width, trailingIdeal: unlabelledTrailing, spacing: spacing)
        let minX = bounds.minX + offset
        let width = bounds.width - offset

        let p = TitleBarGeometry.resolve(
            availableWidth: width,
            leadingInset: leadingInset + offset,
            trailingInset: trailingInset,
            leadingIdeal: leadingSize.width,
            centerIdeal: centerSize.width,
            trailingIdeal: trailingSize.width,
            leadingMin: leadingMinWidth,
            trailingMin: trailingMinWidth,
            trailingReserve: trailingReserve,
            leadingKeeps: leadingKeeps,
            spacing: spacing,
            canvasLeadingInset: canvasLeadingInset,
            canvasTrailingInset: canvasTrailingInset
        )

        leading.place(
            at: CGPoint(x: minX + p.leadingX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: p.leadingWidth, height: bounds.height)
        )
        center.place(
            at: CGPoint(x: minX + p.centerX + p.centerWidth / 2, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: p.centerWidth, height: bounds.height)
        )
        trailing.place(
            at: CGPoint(x: minX + p.trailingX + p.trailingWidth, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: p.trailingWidth, height: bounds.height)
        )

        guard subviews.count > 3 else { return }
        let fits = TitleBarGeometry.fitsLabels(
            availableWidth: width,
            leadingIdeal: leadingSize.width,
            centerIdeal: centerSize.width,
            trailingIdeal: unlabelledTrailing,
            labelWidth: labelWidth,
            spacing: spacing
        )
        subviews[3].place(at: bounds.origin, proposal: ProposedViewSize(width: fits ? 1 : 0, height: 1))
    }
}

/// The three zones, with the panel switcher's tabs named (`PanelSegmentLabel`) while there
/// is room. The controls are drawn once and keep their identity when the names come and go,
/// so a card open on one stays open.
struct LabellingTitleBar<Zones: View>: View {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    var trailingReserve: CGFloat = 0
    var leadingKeeps: CGFloat = 120
    var leadingAlignment: CGFloat = 0
    var canvasLeadingInset: CGFloat? = nil
    var canvasTrailingInset: CGFloat = 0
    /// Exactly three views: leading, center, trailing.
    @ViewBuilder let zones: () -> Zones
    @State private var showsLabels = false
    @State private var labelWidth: CGFloat = 0

    var body: some View {
        TitleBarLayout(
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            trailingReserve: trailingReserve,
            leadingKeeps: leadingKeeps,
            showsLabels: showsLabels,
            labelWidth: labelWidth,
            leadingAlignment: leadingAlignment,
            canvasLeadingInset: canvasLeadingInset,
            canvasTrailingInset: canvasTrailingInset
        ) {
            zones()
            Color.clear
                .onGeometryChange(for: Bool.self) { $0.size.width > 0.5 } action: { showsLabels = $0 }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .environment(\.pcodeTitleBarShowsLabels, showsLabels)
        .onPreferenceChange(TitleBarLabelWidthKey.self) { labelWidth = $0 }
    }
}

/// Overlay the drawer without changing transcript width or interfering with Peek.
struct UsageCardHost: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var peek: PeekController
    @ObservedObject private var typography = Typography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pane: SessionPane?
    let detailSize: CGSize
    let conductorVisible: Bool

    init(
        workspace: Workspace,
        pane: SessionPane?,
        detailSize: CGSize,
        conductorVisible: Bool
    ) {
        self.workspace = workspace
        self.peek = workspace.peek
        self.pane = pane
        self.detailSize = detailSize
        self.conductorVisible = conductorVisible
    }

    private var showingFullWidthOverlay: Bool {
        !workspace.spaceLayout.visible.contains(.sessions)
    }

    /// Yield temporarily while Peek is showing so Peek's header controls and hover tracking
    /// stay unobstructed, without closing the user's pinned Usage panel.
    private var visible: Bool {
        workspace.usagePopoverShown && !peek.isShowing
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if visible {
                Group {
                    if let pane {
                        ActivePaneUsageCard(
                            workspace: workspace,
                            pane: pane,
                            detailSize: detailSize,
                            conductorVisible: conductorVisible,
                            showingFullWidthOverlay: showingFullWidthOverlay
                        )
                    } else if !(conductorVisible || showingFullWidthOverlay) {
                        // No transcript here, but the panel keeps the size it has beside one.
                        let trailingInset = ChromeStyle.panelOuterInset + UsagePanelLayout.edgeInset
                        let placement = UsagePanelLayout.resolve(
                            detailSize: detailSize,
                            margin: UsagePanelLayout.margin(
                                columnWidth: detailSize.width - ChromeStyle.panelOuterInset,
                                proseWidth: TranscriptDocumentView.readingMeasures(for: typography.snapshot).prose),
                            trailingInset: trailingInset + UsagePanelLayout.edgeInset)
                        UsageCard(
                            usageStore: workspace.usageStore,
                            activeModel: "",
                            directory: NSHomeDirectory(),
                            placement: placement,
                            dismiss: { workspace.usagePopoverShown = false })
                            .padding(.top, UsagePanelLayout.edgeInset)
                            .padding(.trailing, trailingInset)
                            .transition(Self.transition(reduceMotion: reduceMotion))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .clipped()
        .allowsHitTesting(visible)
        .animation(
            Motion.panel(reduceMotion: reduceMotion),
            value: visible
        )
    }

    static func transition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion
            ? .opacity
            : .scale(scale: 0.96, anchor: .topTrailing).combined(with: .opacity)
    }
}

private struct ActivePaneUsageCard: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var pane: SessionPane
    @ObservedObject var inspectorState: InspectorState
    @ObservedObject var btwDrawer: Drawer
    @ObservedObject private var typography = Typography.shared
    let detailSize: CGSize
    let conductorVisible: Bool
    let showingFullWidthOverlay: Bool

    init(
        workspace: Workspace,
        pane: SessionPane,
        detailSize: CGSize,
        conductorVisible: Bool,
        showingFullWidthOverlay: Bool
    ) {
        self.workspace = workspace
        self.pane = pane
        self.inspectorState = pane.inspectorState
        self.btwDrawer = pane.composer.btwDrawer
        self.detailSize = detailSize
        self.conductorVisible = conductorVisible
        self.showingFullWidthOverlay = showingFullWidthOverlay
    }

    /// Width of the split Inspector column at the trailing edge, when the session fills the
    /// detail area: the panel moves to the session's own corner, left of that column.
    private var inspectorReserve: CGFloat {
        guard !workspace.spaceLayout.isSplit, !workspace.sessionSplit.isSplit else { return 0 }
        // The detail area includes the window's trailing margin; the sessions pane doesn't.
        let sessionsWidth = detailSize.width - ChromeStyle.panelOuterInset
        let reserve = InspectorSplit<EmptyView>.reservedSplitWidth(
            state: inspectorState, in: sessionsWidth, suppressInspector: conductorVisible)
        return reserve > 0 ? reserve + ChromeStyle.panelOuterInset : 0
    }

    /// The empty space beside the transcript the panel hangs over: the rightmost session's.
    private func margin(inspectorReserve: CGFloat) -> CGFloat {
        // Beside another Space the panel may hang over that one, which has no margin to fill.
        guard !workspace.spaceLayout.isSplit else { return 0 }
        let outerInset = ChromeStyle.panelOuterInset
        let available = detailSize.width - max(inspectorReserve, outerInset)
        var columnWidth = available
        if workspace.sessionSplit.isSplit {
            let columns = workspace.sessionColumnLayout(in: available)
            // That column's own side panel takes its margin. Opening one selects its pane,
            // so the selection change that brings us back here re-reads this.
            if let last = workspace.panes.first(where: { $0.id == columns.shown.last?.paneID }),
               last.inspectorState.isOpen || last.composer.btwDrawer.isOpen { return 0 }
            columnWidth = columns.width
        }
        return UsagePanelLayout.margin(
            columnWidth: columnWidth,
            proseWidth: TranscriptDocumentView.readingMeasures(for: typography.snapshot).prose)
    }

    /// A right-side panel over the panel's spot (an overlaid or expanded Inspector, `/btw`,
    /// Conductor, or a full-width Browser or Board): the panel steps aside rather than block
    /// its header, and comes back when that panel closes, without being turned off.
    private func covered(inspectorReserve: CGFloat) -> Bool {
        let btwOpen = btwDrawer.isOpen
        let inspectorCovers = inspectorState.isOpen && inspectorReserve == 0
        // `/btw` takes over a split Inspector's column, so it only covers without one.
        let btwCovers = btwOpen && inspectorReserve == 0
        return conductorVisible || showingFullWidthOverlay || inspectorCovers || btwCovers
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let reserve = inspectorReserve
        let trailingInset = max(reserve, ChromeStyle.panelOuterInset) + UsagePanelLayout.edgeInset
        let covered = covered(inspectorReserve: reserve)
        ZStack(alignment: .topTrailing) {
            if !covered {
                let placement = UsagePanelLayout.resolve(
                    detailSize: detailSize,
                    margin: margin(inspectorReserve: reserve),
                    trailingInset: trailingInset + UsagePanelLayout.edgeInset)
                UsageCard(
                    usageStore: workspace.usageStore,
                    activeModel: pane.modelName,
                    directory: pane.projectPath,
                    placement: placement,
                    dismiss: { workspace.usagePopoverShown = false })
                    .padding(.top, UsagePanelLayout.edgeInset)
                    .padding(.trailing, trailingInset)
                    .transition(UsageCardHost.transition(reduceMotion: reduceMotion))
            }
        }
        .animation(Motion.panel(reduceMotion: reduceMotion), value: covered)
        // Slide across when the Inspector opens or closes, but track its divider while resizing.
        .animation(Motion.panel(reduceMotion: reduceMotion), value: reserve > 0)
    }
}

/// Title bar content when no session pane is selected: keeps the Space name geometrically
/// centered while still showing and refreshing recent providers' usage on the right.
private struct EmptyTitleContent: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var usageStore: UsageStore
    @Environment(\.controlActiveState) private var controlActiveState
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat
    var canvasLeadingInset: CGFloat? = nil
    var canvasTrailingInset: CGFloat = 0

    @State private var usageClock = Date()
    private static let usageRefreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        TitleBarLayout(
            leadingInset: leadingClearance,
            trailingInset: trailingClearance,
            spacing: 12,
            canvasLeadingInset: canvasLeadingInset,
            canvasTrailingInset: canvasTrailingInset
        ) {
            Color.clear.frame(width: 0, height: 1)
                .allowsHitTesting(false)
            Text(workspace.activeSpace.name)
                .lineLimit(1)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            TitleBarUsageButton(
                usageStore: usageStore,
                activeModel: "",
                clock: usageClock,
                isPopoverPresented: $workspace.usagePopoverShown)
            .quickCornerBadge(.app(.usage), in: workspace, rise: -2)
        }
        .padding(.leading, leadingClearance)
        .padding(.trailing, trailingClearance)
        .onAppear {
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: "", directory: NSHomeDirectory())
        }
        .onChange(of: controlActiveState) { state in
            if state != .inactive {
                usageClock = Date()
                usageStore.refreshRecentIfNeeded(activeModel: "", directory: NSHomeDirectory())
            }
        }
        .onReceive(usageStore.$usageByProvider) { _ in
            usageClock = Date()
        }
        .onReceive(Self.usageRefreshTimer) { _ in
            guard workspace.windowVisible() else { return }
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: "", directory: NSHomeDirectory())
        }
    }
}

/// Keep frequent session and side-thread updates local to the controls.
private struct SessionTitleControls: View {
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    @ObservedObject var drawer: Drawer
    /// Side is above the editor, except where the model is up here and that row comes and goes.
    let showsSide: Bool
    @State private var sandboxShown = false
    @State private var mcpShown = false
    /// The row under the folded button.
    private enum Row { case closed, hovering, pinned }
    @State private var row = Row.closed
    @State private var hoverOpen: Task<Void, Never>?
    /// When the row, or a card hanging from the same button, last closed.
    @State private var rowClosedAt = Date.distantPast

    private var access: String { session.sandboxState.label }
    private var shield: String {
        if session.sandboxState.locked { return "lock.shield.fill" }
        return session.sandboxState.enabled ? "checkmark.shield" : "shield.slash"
    }
    private var thinking: String { pane.showsThinking ? "Hide thinking" : "Show thinking" }
    private var side: String { drawer.isOpen ? "Hide side thread" : "Open side thread" }
    private var mcp: MCPState { session.mcpState }

    private func accessButton(named: Bool = false) -> some View {
        Button { sandboxShown.toggle() } label: {
            TitleBarPillLabel(symbol: shield, title: access, showsLabel: named)
        }
            .buttonStyle(TitleBarButtonStyle(accented: session.sandboxState.enabled, tint: .green))
            .help("\(access) — change session access (/sandbox)")
            .accessibilityLabel("Access")
            .accessibilityValue(access)
    }

    private func thinkingButton(named: Bool = false) -> some View {
        Button { session.toggleThinking() } label: {
            TitleBarPillLabel(symbol: pane.showsThinking ? "eye" : "eye.slash", title: "Thinking", showsLabel: named)
        }
            .buttonStyle(TitleBarButtonStyle(active: pane.showsThinking))
            .help("\(thinking) (/show-thinking)")
            .accessibilityLabel(thinking)
    }

    private func sideButton(named: Bool = false) -> some View {
        let status = session.composerStatus
        let sideStatus = BtwStripPill.label(
            running: status.btwRunning, ready: status.btwReady, threadCount: session.btwThreadCount)
        return Button {
            row = .closed
            session.toggleBtw()
        } label: {
            TitleBarPillLabel(symbol: "arrow.turn.down.right", title: "Side", showsLabel: named)
        }
            .buttonStyle(TitleBarButtonStyle(active: drawer.isOpen, accented: sideNeedsNotice, tint: .pcodeSideThread))
            .help("\(side) (⌃Q) · \(sideStatus)")
            .accessibilityLabel(side)
            .accessibilityValue(sideStatus)
            .quickCornerBadge(.quick(.sideChat), in: pane.commandWorkspace, pane: pane, rise: -2)
    }

    private func mcpButton(named: Bool = false) -> some View {
        Button { mcpShown.toggle() } label: {
            TitleBarPillLabel(symbol: "server.rack", title: mcp.pillLabel, showsLabel: named)
        }
            .buttonStyle(TitleBarButtonStyle(
                active: mcpShown, accented: mcpAlert != nil, tint: mcpAlert ?? .accentColor))
            .help(mcp.tooltipText)
            .accessibilityLabel(mcp.accessibilityLabel)
    }

    private var sideNeedsNotice: Bool {
        showsSide && (session.composerStatus.btwRunning > 0 || session.composerStatus.btwReady > 0)
    }

    private var mcpAlert: Color? {
        guard mcp.shouldShowIndicator else { return nil }
        return switch mcp.tone {
        case .error: .red
        case .warning: .orange
        default: nil
        }
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            accessButton()
                .floatingCard(isPresented: $sandboxShown, edge: .below, alignment: .trailing) {
                    SandboxPopover(session: session)
                }
            thinkingButton()
            if showsSide { sideButton() }
            if mcp.shouldShowIndicator {
                mcpButton()
                    .floatingCard(isPresented: $mcpShown, edge: .below, alignment: .trailing) {
                        MCPPopover(session: session)
                    }
            }
        }
    }

    /// One button for all of them. Resting on it slides them out, named, in a row just below;
    /// a click keeps the row open. It takes the color of whatever inside wants attention.
    private var overflow: some View {
        let alert = mcpAlert ?? (sideNeedsNotice ? .pcodeSideThread : nil)
        return Button { row = row == .pinned ? .closed : .pinned } label: {
            Image(systemName: "ellipsis")
                .font(ChromeStyle.titleBarIconFont)
                .frame(width: ChromeStyle.titleBarIconWidth, height: ChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(TitleBarButtonStyle(
            active: row != .closed, accented: alert != nil, tint: alert ?? .accentColor))
        .accessibilityLabel("Session controls")
        .accessibilityHint("Shows access, thinking and MCP")
        .onHover { hovering in
            hoverOpen?.cancel()
            // A closing card uncovers the button, which reads as the pointer arriving on it.
            guard hovering, row == .closed, Date().timeIntervalSince(rowClosedAt) > 0.4 else { return }
            hoverOpen = Task { @MainActor in
                // Not for a pointer on its way past, and never over a card already open.
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, row == .closed, !FloatingCardController.isAnyOpen else { return }
                row = .hovering
            }
        }
        .onDisappear {
            hoverOpen?.cancel()
            row = .closed
        }
        .floatingCard(
            isPresented: Binding(get: { row != .closed }, set: { if !$0 { row = .closed } }),
            edge: .below, alignment: .trailing, hover: row == .hovering, onPin: { row = .pinned }
        ) {
            HStack(spacing: TitleBarPillLabel.gap) {
                accessButton(named: true)
                thinkingButton(named: true)
                if showsSide { sideButton(named: true) }
                if mcp.shouldShowIndicator { mcpButton(named: true) }
            }
            .padding(FloatingCard.listPadding + 1)
        }
        .onChange(of: sandboxShown || mcpShown) { _, shown in
            // Their cards hang from the same button.
            if shown { row = .closed } else { rowClosedAt = Date() }
        }
        .onChange(of: row) { _, row in
            if row == .closed { rowClosedAt = Date() }
        }
    }

    var body: some View {
        // A card consumes dismissal clicks inside its anchor. Only overflow shares one.
        ViewThatFits(in: .horizontal) {
            buttons
            overflow
                .floatingCard(isPresented: $sandboxShown, edge: .below, alignment: .trailing) {
                    SandboxPopover(session: session)
                }
                .floatingCard(isPresented: $mcpShown, edge: .below, alignment: .trailing) {
                    MCPPopover(session: session)
                }
        }
        .onChange(of: mcp.shouldShowIndicator) { _, visible in
            if !visible { mcpShown = false }
        }
        .onChange(of: session.pendingPopover, initial: true) { _, pending in
            guard pending == .sandbox || pending == .mcp else { return }
            session.pendingPopover = nil
            sandboxShown = pending == .sandbox
            mcpShown = pending == .mcp
        }
    }
}

/// Observes the active pane directly so title (`/rename`, auto-title) and activity
/// changes refresh the title bar without re-rendering the whole workspace.
private struct ActiveSessionTitleContent: View {
    @ObservedObject var pane: SessionPane
    @ObservedObject var workspace: Workspace
    @ObservedObject var usageStore: UsageStore
    @Environment(\.controlActiveState) private var controlActiveState
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat
    /// From `leadingClearance` to the content card's edge.
    var leadingAlignment: CGFloat = 0
    var canvasLeadingInset: CGFloat? = nil
    var canvasTrailingInset: CGFloat = 0
    /// Set when the sessions' names sit above their columns (`SessionTitleStrip`): only the
    /// controls draw here.
    var controlsOnly = false

    @AppStorage(ModelPlacement.key) private var placement = ModelPlacement.aboveEditor
    @State private var wasRunning = false
    @State private var usageClock = Date()
    @StateObject private var checkout = CheckoutWatch()
    @ObservedObject private var watch: WorkWatch

    init(
        pane: SessionPane, workspace: Workspace, usageStore: UsageStore, leadingClearance: CGFloat,
        trailingClearance: CGFloat, leadingAlignment: CGFloat = 0,
        canvasLeadingInset: CGFloat? = nil, canvasTrailingInset: CGFloat = 0,
        controlsOnly: Bool = false
    ) {
        self.pane = pane
        self.workspace = workspace
        self.usageStore = usageStore
        self.leadingClearance = leadingClearance
        self.trailingClearance = trailingClearance
        self.leadingAlignment = leadingAlignment
        self.canvasLeadingInset = canvasLeadingInset
        self.canvasTrailingInset = canvasTrailingInset
        self.controlsOnly = controlsOnly
        watch = pane.workWatch
    }

    private static let usageRefreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private var savedInfo: SessionInfo? {
        workspace.info(for: pane)
    }

    private var title: String {
        workspace.displayTitle(for: pane)
    }

    private var projectName: String {
        workspace.projectName(for: pane)
    }

    private var worktreeName: String? {
        savedInfo?.worktreeName ?? pane.worktreeName
    }

    /// A session in a worktree has its branch to itself. Any other runs in the project's own
    /// checkout, whose branch can be switched. Conductor works on no branch.
    private var ownsWorktree: Bool { !(worktreeName ?? "").isEmpty }
    private var followsCheckout: Bool { !controlsOnly && !ownsWorktree && !pane.composer.isConductor }
    private var branchLabel: String? { ownsWorktree ? worktreeName : followsCheckout ? checkout.branch : nil }
    private var pullRequest: BranchPRs.Entry? { ownsWorktree ? watch.branchPR : checkout.pullRequest }

    private var projectPill: some View {
        HStack(spacing: 5) {
            Text(projectName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.tail)
                .allowsHitTesting(false)
                // The stack would otherwise share its width out evenly, and cut a branch that fits.
                .layoutPriority(1)
            if let branchLabel {
                Text("/")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
                    .layoutPriority(1)
                BranchMenuButton(
                    name: branchLabel, canSwitch: !ownsWorktree, project: workspace.projectPath(for: pane),
                    pullRequest: pullRequest, pane: pane, workspace: workspace)
                    // Pull text close to the slash without letting its highlight pill collide with it.
                    .padding(.leading, -2)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, branchLabel == nil ? 4 : 0)
    }

    /// The project, its branch's pull request, then what came out of the session: its changes and
    /// attachments. Without room for all, the branch's name shortens first, then the status drops
    /// its words, then the link goes: the changes' card has it too.
    private var leadingCluster: some View {
        HStack(spacing: 6) {
            projectPill
                // Give way entirely before the status loses its mark.
                .frame(minWidth: 0, alignment: .leading)
                .clipped()
            // A split's names carry their own, each above its column.
            if !workspace.namesPanes {
                if let entry = pullRequest, let pr = entry.pr {
                    ViewThatFits(in: .horizontal) {
                        BranchPRLink(pr: pr, checkedAt: entry.checkedAt, showsStatus: !ownsWorktree)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .layoutPriority(0.5)
                }
                HStack(spacing: SessionOutputPill.spacing) {
                    SteadyIdealWidth(minIdeal: 184, leaving: namesKeep) {
                        WorkTitleStatus(pane: pane, workspace: workspace, linkedPullRequest: pullRequest?.pr?.number)
                    }
                    SessionAssetsButton(workspace: workspace, pane: pane)
                }
                .layoutPriority(1)
            }
        }
    }

    /// Enough for the change counts and their mark, and for the attachments when there are any.
    private var leadingKeeps: CGFloat {
        guard !workspace.namesPanes else { return 120 }
        return 132 + (pane.sessionAssets.isEmpty ? 0 : 48) + ((watch.glance?.otherPullRequests ?? 0) > 0 ? 16 : 0)
    }

    /// What the project and branch keep before the status drops its words. Short names need
    /// less, and must not cost it the words in a wide window: counting only their text stays
    /// under what they take.
    private var namesKeep: CGFloat {
        let font = NSFont.systemFont(ofSize: 12)
        let text = projectName + (branchLabel ?? "")
        return min(100, (text as NSString).size(withAttributes: [.font: font]).width)
    }

    private var titleCluster: some View {
        let resolution = workspace.statusResolution(for: .pane(pane))
        return HStack(spacing: 7) {
            if resolution.activity != .idle || resolution.runningCommands > 0 {
                ActivityIndicator(
                    activity: resolution.activity,
                    failureHelp: resolution.failureReason,
                    attention: resolution.attention,
                    runningCommands: resolution.runningCommands,
                    quiet: resolution.isQuiet
                )
                .frame(width: 10, height: 10)
            }

            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
                // The name still drags the window.
                .allowsHitTesting(false)
            ForkTreeButton(workspace: workspace, resources: workspace.resources, pane: pane)
                .layoutPriority(1)
        }
    }

    /// For a session with no controls of its own up here.
    private var trailingCluster: some View {
        HStack(spacing: 6) {
            usageButton
            PanelSwitcher(workspace: workspace, pane: pane)
        }
    }

    private var usageButton: some View {
        TitleBarUsageButton(
            usageStore: usageStore,
            activeModel: pane.modelName,
            clock: usageClock,
            isPopoverPresented: $workspace.usagePopoverShown)
            .quickCornerBadge(.app(.usage), in: workspace, rise: -2)
    }

    private var sessionControls: some View {
        let session = pane.composer
        return HStack(spacing: 6) {
            if placement == .titleBar {
                ModelEffortControls(pane: pane, session: session)
                    .quickCornerBadge(.app(.modelPicker), in: workspace)
                    .layoutPriority(1)
                if pane.isBlank, !session.isConductor {
                    CompareModelsControl(session: session).layoutPriority(1)
                }
            }
            SessionTitleControls(pane: pane, session: session, drawer: session.btwDrawer, showsSide: placement.showsSideInTitleBar(hasTitleControls: true))
                .layoutPriority(1)
            ViewThatFits(in: .horizontal) {
                usageButton
                Color.clear.frame(width: 0, height: 0)
            }
            // The icons can fold, so they give way before the gauge disappears.
            .layoutPriority(2)
            PanelSwitcher(workspace: workspace, pane: pane)
                .layoutPriority(3)
        }
    }

    @ViewBuilder private var zones: some View {
        let controls = WindowTitleBar.hasSessionControls(pane: pane, workspace: workspace)
        if controlsOnly {
            if controls { sessionControls } else { trailingCluster }
        } else {
            LabellingTitleBar(
                leadingInset: leadingClearance,
                trailingInset: trailingClearance,
                trailingReserve: controls
                    ? WindowTitleBarMetrics.minControlsWidth(modelInTitleBar: placement == .titleBar) : 0,
                leadingKeeps: leadingKeeps,
                leadingAlignment: leadingAlignment,
                canvasLeadingInset: canvasLeadingInset,
                canvasTrailingInset: canvasTrailingInset
            ) {
                leadingCluster
                    .frame(minWidth: controls ? 0 : nil, maxWidth: controls ? .infinity : nil, alignment: .leading)
                    .clipped()
                Group {
                    // In a split, the row above each session names it, with its status.
                    if workspace.namesPanes {
                        Color.clear.frame(width: 0, height: 0)
                    } else {
                        titleCluster
                            .frame(minWidth: controls ? 0 : nil, maxWidth: controls ? .infinity : nil)
                            .clipped()
                    }
                }
                if controls {
                    sessionControls
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
                        .clipped()
                        .contentShape(Rectangle())
                } else {
                    trailingCluster.clipped()
                }
            }
        }
    }

    var body: some View {
        Group { zones }
        .padding(.leading, leadingClearance)
        .padding(.trailing, trailingClearance)
        .task(id: followsCheckout ? [workspace.projectPath(for: pane), pane.workDirectory] : []) {
            guard followsCheckout else { return }
            await checkout.follow(project: workspace.projectPath(for: pane), directory: pane.workDirectory)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pcodeBranchChanged)) { _ in
            guard followsCheckout else { return }
            Task { await checkout.look(at: pane.workDirectory) }
        }
        .onAppear {
            wasRunning = pane.activity == .running
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: pane.modelName, directory: pane.projectPath)
        }
        .onChange(of: "\(workspace.activeSpace.name) — \(projectName) — \(title)", initial: true) { _, full in
            workspace.window?.title = full
        }
        .onChange(of: pane.modelName) { model in
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: model, directory: pane.projectPath)
        }
        .onChange(of: pane.activity) { activity in
            if wasRunning, activity != .running {
                usageClock = Date()
                usageStore.refreshRecentIfNeeded(
                    activeModel: pane.modelName,
                    directory: pane.projectPath)
            }
            wasRunning = activity == .running
        }
        .onChange(of: controlActiveState) { state in
            if state != .inactive {
                usageClock = Date()
                usageStore.refreshRecentIfNeeded(activeModel: pane.modelName, directory: pane.projectPath)
            }
        }
        .onReceive(usageStore.$usageByProvider) { _ in
            usageClock = Date()
        }
        .onReceive(Self.usageRefreshTimer) { _ in
            guard workspace.windowVisible() else { return }
            usageClock = Date()
            usageStore.refreshRecentIfNeeded(activeModel: pane.modelName, directory: pane.projectPath)
        }
    }
}
