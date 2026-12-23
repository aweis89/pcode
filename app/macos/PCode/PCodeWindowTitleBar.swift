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
struct PCodeWindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                PCodeWindowDragArea.performDoubleClickAction(on: window)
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
enum PCodeWindowTitleBarMetrics {
    static let toggleWidth = PCodeDestinationLayout.toggleWidth
    static let toggleSpacing: CGFloat = 2
    static let trailingInset: CGFloat = 12
    static let dividerWidth = PCodeDestinationLayout.dividerWidth

    static func trailingClearance(
        sessionVisible: Bool,
        showingBrowserToolbar: Bool,
        hasSplit: Bool = false,
        hasQuickKeys: Bool = false
    ) -> CGFloat {
        let toggles = CGFloat(2 + (hasQuickKeys ? 1 : 0) + (sessionVisible ? 2 : 0) + (hasSplit ? 1 : 0)) * toggleWidth
        let leadingGap = showingBrowserToolbar ? dividerWidth : 4
        return (trailingInset - 4) + toggles + leadingGap
    }

    /// Where content may start: past the traffic lights, the space switcher when the sidebar
    /// is hidden, and the sidebar, Back and Forward buttons.
    static func leadingClearance(windowInset: CGFloat, sidebarVisible: Bool, boardEnabled: Bool) -> CGFloat {
        windowInset + PCodeDestinationLayout.compactWidth(sidebarVisible: sidebarVisible, boardEnabled: boardEnabled)
            + 3 * toggleWidth + 2 * toggleSpacing + 8
    }

    /// The least the focused session's controls need: four icons, two gaps and the compact
    /// model and effort pair.
    static func minControlsWidth(modelInTitleBar: Bool) -> CGFloat {
        4 * toggleWidth + 6 + (modelInTitleBar ? 116 : 0)
    }
}

/// Custom opaque top title bar that sits in the window's traffic-light strip
/// (`.fullSizeContentView` + hidden system title, no NSToolbar / no glass).
/// Uses a three-zone layout: project/worktree pill on the left, centered active
/// session title + activity indicator, and model + telemetry pills on the right.
struct PCodeWindowTitleBar: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var sidebar: PCodeSidebarAutoHide
    /// Set while the window is split and each session's name fits above it.
    let titles: PCodeSessionTitles?
    let titleSpan: PCodeSessionTitles.Span?
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared
    @ObservedObject private var quickKeys = PCodeQuickKeysStore.shared
    @Environment(\.controlActiveState) private var controlActiveState
    @AppStorage(PCodeNotificationSettings.badgeKey) private var showBadge = true
    @AppStorage(PCodeSurface.orderKey) private var surfaceOrder = ""
    @State private var titleBarWidth: CGFloat = 0
    /// Width of the focused session's controls while `titles` is set.
    @State private var controlsWidth: CGFloat = 0

    private var spaces: [PCodeSurface] {
        PCodeSurface.available(boardEnabled: taskBoard.enabled, order: surfaceOrder)
    }

    private var windowInset: CGFloat {
        Self.windowInset(for: workspace)
    }

    static func windowInset(for workspace: PCodeWorkspace) -> CGFloat {
        (workspace.isFullScreen ? 16 : workspace.trafficLightClearance) - 4
    }

    private var leadingClearance: CGFloat {
        windowInset + PCodeDestinationLayout.compactWidth(sidebarVisible: sidebar.visible, boardEnabled: taskBoard.enabled)
    }

    private var titlebarColorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }

    private static let toggleWidth: CGFloat = PCodeWindowTitleBarMetrics.toggleWidth
    private static let toggleSpacing: CGFloat = PCodeWindowTitleBarMetrics.toggleSpacing
    private static let trailingInset: CGFloat = PCodeWindowTitleBarMetrics.trailingInset

    /// The alongside pane also has a workspace. Only the selected detail pane owns
    /// this window's controls; Peek and snapshot callers keep their local controls.
    static func hasSessionControls(pane: PCodeSessionPane, workspace: PCodeWorkspace?) -> Bool {
        guard let workspace, workspace.spaceLayout.visible.contains(.sessions),
              workspace.selectedPane === pane else { return false }
        return !pane.composer.isConductor
    }

    private var sessionVisible: Bool {
        workspace.spaceLayout.visible.contains(.sessions)
    }

    /// Where the trailing titlebar content ends before the window-level controls.
    private var trailingClearance: CGFloat {
        PCodeWindowTitleBarMetrics.trailingClearance(
            sessionVisible: sessionVisible,
            showingBrowserToolbar: showingBrowserToolbar,
            hasSplit: workspace.spaceLayout.right != nil,
            hasQuickKeys: quickKeys.showsHints
        )
    }

    private var showingGlobalBrowserTitle: Bool {
        !workspace.spaceLayout.isSplit && workspace.spaceLayout.focused == .browser
    }

    private var showingBrowserToolbar: Bool {
        showingGlobalBrowserTitle && workspace.browser.presentation.splitTabIDs.isEmpty
    }

    private var browserLeadingClearance: CGFloat {
        let baseLeading = leadingClearance + Self.toggleWidth + 8
        let effectiveSidebar = titleBarWidth > 0
            ? workspace.effectiveSidebarWidth(in: titleBarWidth)
            : workspace.sidebarWidth
        return PCodeBrowserTitleBarLayout.browserLeadingClearance(
            baseLeading: baseLeading,
            sidebarVisible: sidebar.visible,
            sidebarWidth: effectiveSidebar
        )
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            PCodeChromeStyle.frameBackground(for: NSColor(surfaceColors.background))
                .allowsHitTesting(false)
            // Clicks that no title-bar control claims land here and move the window.
            PCodeWindowDragArea()

            Group {
                let leading = PCodeWindowTitleBarMetrics.leadingClearance(
                    windowInset: windowInset, sidebarVisible: sidebar.visible, boardEnabled: taskBoard.enabled)
                let trailing = trailingClearance
                if showingBrowserToolbar {
                    PCodeBrowserTitleBarChrome(
                        browser: workspace.browser,
                        store: workspace.browser.displayedStore,
                        leadingClearance: browserLeadingClearance,
                        trailingClearance: trailing,
                        sidebarVisible: sidebar.visible
                    )
                    .onChange(of: PCodeBrowserTitleBarLayout.fitsAddress(
                        width: titleBarWidth - browserLeadingClearance - trailing
                    ), initial: true) { _, fits in
                        if workspace.browser.presentation.toolbarFitsAddress != fits {
                            workspace.browser.presentation.toolbarFitsAddress = fits
                        }
                    }
                } else if showingGlobalBrowserTitle {
                    PCodeGlobalBrowserTitleContent(
                        store: workspace.browser.displayedStore,
                        leadingClearance: leading,
                        trailingClearance: trailing
                    )
                } else if sessionVisible, let pane = workspace.selectedPane {
                    if let titles, let titleSpan {
                        PCodeSessionTitleStrip(
                            workspace: workspace, titles: titles, span: titleSpan, controlsWidth: controlsWidth)
                    }
                    PCodeActiveSessionTitleContent(
                        pane: pane,
                        workspace: workspace,
                        usageStore: workspace.usageStore,
                        leadingClearance: leading,
                        trailingClearance: trailing,
                        maxControlsWidth: titleSpan.flatMap { titles?.maxControlsWidth(in: $0) },
                        controlsWidth: $controlsWidth
                    )
                    .id(pane.id)
                } else {
                    PCodeEmptyTitleContent(
                        workspace: workspace,
                        usageStore: workspace.usageStore,
                        leadingClearance: leading,
                        trailingClearance: trailing
                    )
                }
            }
            .opacity(controlActiveState == .inactive ? 0.55 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 0) {
                if !sidebar.visible {
                    PCodeSpaceSwitcher(workspace: workspace, spaces: spaces, compact: true)
                    PCodeTitleBarDivider()
                }
                HStack(spacing: Self.toggleSpacing) {
                    titleBarToggle(
                        "sidebar.left",
                        active: sidebar.autoHide,
                        help: PCodeShortcutAction.toggleSidebarAutoHide.help(
                            sidebar.autoHide ? "Keep sidebar visible" : "Auto-hide sidebar")
                    ) { sidebar.toggleAutoHide() }
                    // Browser supplies page history here; avoid two indistinguishable arrow pairs.
                    if !showingBrowserToolbar {
                        titleBarToggle("chevron.left", help: PCodeShortcutAction.navigateBack.help("Back"), action: { workspace.navigateBack() })
                            .disabled(!workspace.canNavigateBack)
                        titleBarToggle("chevron.right", help: PCodeShortcutAction.navigateForward.help("Forward"), action: { workspace.navigateForward() })
                            .disabled(!workspace.canNavigateForward)
                    }
                }

                Spacer(minLength: 0)
                if showingBrowserToolbar {
                    PCodeTitleBarDivider()
                }
                // Session-only toggles sit leftmost so the layout menu and bell stay put
                // when leaving Sessions removes them.
                if sessionVisible {
                    if let pane = workspace.selectedPane {
                        PaneToggles(
                            pane: pane,
                            inspector: pane.inspectorState,
                            drawer: pane.composer.btwDrawer,
                            content: trailingToggles
                        )
                    } else {
                        trailingToggles(false, false)
                    }
                }
                let layout = workspace.spaceLayout
                if layout.right != nil {
                    titleBarToggle(
                        layout.maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                        help: layout.maximized ? "Restore Split" : "Maximize \(layout.focused.rawValue.capitalized)"
                    ) { workspace.toggleSpaceMaximize() }
                }
                if quickKeys.showsHints { PCodeQuickKeysButton(workspace: workspace) }
                PCodeSpaceLayoutMenu(workspace: workspace, spaces: spaces)
                // Keep Bell outside `if let pane` so its popover identity survives 0 <-> 1+ pane transitions.
                PCodeNotificationBell(watcher: workspace.resources.attention.notificationWatcher, workspace: workspace)
                    .onChange(of: showBadge, initial: true) { workspace.updateDockBadge() }
            }
            .padding(.leading, windowInset)
            .padding(.trailing, Self.trailingInset - 4)
            .opacity(controlActiveState == .inactive ? 0.55 : 1)
            .frame(maxHeight: .infinity)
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
    }

    // These changes are published by the pane and its panels, not by the workspace.
    private struct PaneToggles<Content: View>: View {
        @ObservedObject var pane: PCodeSessionPane
        @ObservedObject var inspector: PCodeInspectorState
        @ObservedObject var drawer: PCodeDrawer
        let content: (Bool, Bool) -> Content

        var body: some View {
            content(pane.shellVisible, inspector.isOpen && !drawer.isOpen)
        }
    }

    /// Shell and Inspector act on the visible session, so they only appear with one.
    @ViewBuilder
    private func trailingToggles(_ shellOpen: Bool, _ inspectorOpen: Bool) -> some View {
        let conductorDocked = workspace.conductor.isDockedVisible
        titleBarToggle("terminal", active: shellOpen, help: PCodeShortcutAction.toggleShell.help("Toggle the shell under this session")) {
            workspace.toggleShell()
        }
        .disabled(workspace.selectedPane == nil)
        titleBarToggle("sidebar.right", active: inspectorOpen && !conductorDocked,
                       help: PCodeShortcutAction.toggleInspector.help("Toggle Session Inspector")) {
            workspace.toggleInspector()
        }
        .disabled(workspace.selectedPane == nil)
    }

    private func titleBarToggle(
        _ systemName: String,
        active: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(PCodeChromeStyle.titleBarIconFont)
                .frame(width: Self.toggleWidth, height: PCodeChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(PCodeTitleBarButtonStyle(active: active))
        .help(help)
        .accessibilityLabel(PCodeWorkspaceView.accessibilityLabel(fromHelp: help))
    }
}

extension PCodeDestinationLayout {
    static let sidebarSegmentGap: CGFloat = 4

    /// Hide all labels together before the longest one truncates in its equal-width slot.
    static func showsSidebarLabels(width: CGFloat, count: Int) -> Bool {
        width >= CGFloat(count) * 52 + CGFloat(count - 1) * sidebarSegmentGap
    }
}

struct PCodeSpaceSwitcher: View {
    @ObservedObject var workspace: PCodeWorkspace
    let spaces: [PCodeSurface]
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var swipe: PCodeSpaceSwipeProgress
    @AppStorage(PCodeSurface.orderKey) private var order = ""
    @State private var switcherID = UUID()

    init(workspace: PCodeWorkspace, spaces: [PCodeSurface], compact: Bool) {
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
                segments(showLabels: PCodeDestinationLayout.showsSidebarLabels(
                    width: geometry.size.width, count: spaces.count))
            }
            .frame(height: 48)
        }
    }

    private func segments(showLabels: Bool) -> some View {
        let gap: CGFloat = compact ? 0 : PCodeDestinationLayout.sidebarSegmentGap
        return HStack(spacing: gap) {
            ForEach(spaces, id: \.rawValue) { space in
                segment(space, showLabel: showLabels)
            }
        }
        .background {
            if compact { PCodeSwipeMarker.surfaces(workspace) }
            if let index = spaces.firstIndex(of: workspace.spaceLayout.focused) {
                GeometryReader { geometry in
                    let stride = (geometry.size.width + gap) / CGFloat(spaces.count)
                    let position = CGFloat(index) + (reduceMotion ? swipe.amount.rounded() : swipe.amount)
                    RoundedRectangle(cornerRadius: compact ? PCodeChromeStyle.titleBarCornerRadius : 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: max(0, stride - gap))
                        .offset(x: stride * position)
                        .animation(reduceMotion || swipe.amount != 0 ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: position)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func segment(_ space: PCodeSurface, showLabel: Bool) -> some View {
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
                    .font(compact ? PCodeChromeStyle.titleBarIconFont : .system(size: 16, weight: .medium))
                    .frame(height: 18)
                if showLabel {
                    Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.85)
                }
            }
            .frame(maxWidth: compact ? nil : .infinity)
            .frame(width: compact ? PCodeDestinationLayout.toggleWidth : nil,
                   height: compact ? PCodeChromeStyle.titleBarControlHeight : nil)
            .frame(maxHeight: compact ? nil : .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(PCodeTitleBarButtonStyle(accented: visible,
                                             cornerRadius: compact ? PCodeChromeStyle.titleBarCornerRadius : 8))
        .overlay(alignment: .topTrailing) {
            PCodeQuickBadge(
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
        .onDrop(of: [PCodeSurface.dragType], delegate: PCodeSpaceReorderDrop(
            target: space, switcherID: switcherID, order: $order, animated: !reduceMotion))
        .onDrag {
            PCodeSpaceReorderDrop.active = (space, switcherID)
            let provider = NSItemProvider()
            let data = Data(space.rawValue.utf8)
            provider.registerDataRepresentation(forTypeIdentifier: PCodeSurface.dragType, visibility: .ownProcess) { completion in
                completion(data, nil)
                return nil
            }
            return provider
        }
    }
}

/// Live reorder while a tab icon is dragged across its neighbours. Every tab drag records
/// its source here when it starts, and drag sessions never overlap, so a stale value is
/// always replaced before the next tab drag arrives: a drag from another window's switcher
/// (or one that ended in a split or was cancelled) never reorders this switcher.
private struct PCodeSpaceReorderDrop: DropDelegate {
    @MainActor static var active: (space: PCodeSurface, switcher: UUID)?

    let target: PCodeSurface
    let switcherID: UUID
    @Binding var order: String
    let animated: Bool

    private var dragging: PCodeSurface? {
        MainActor.assumeIsolated {
            Self.active.flatMap { $0.switcher == switcherID ? $0.space : nil }
        }
    }

    func validateDrop(info: DropInfo) -> Bool { dragging != nil }

    func dropEntered(info: DropInfo) {
        guard let dragging else { return }
        let next = PCodeSurface.encode(PCodeSurface.reordered(PCodeSurface.ordered(order), moving: dragging, onto: target))
        guard next != order else { return }
        withAnimation(animated ? .easeOut(duration: 0.15) : nil) { order = next }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { Self.active = nil }
        return true
    }
}

private struct PCodeSpaceLayoutMenu: View {
    @ObservedObject var workspace: PCodeWorkspace
    let spaces: [PCodeSurface]

    private func command(_ action: PCodeShortcutAction) -> some View {
        Button(PCodeShortcutStore.shared.help(action.title, action)) { workspace.performShortcut(action) }
            .disabled(!workspace.canPerform(action))
    }

    var body: some View {
        let layout = workspace.spaceLayout
        return Menu {
            if workspace.sessionSplit.isSplit {
                Section("Sessions") {
                    command(.rotateSplits)
                    command(.moveSplitLeft)
                    command(.moveSplitRight)
                    command(.zoomSplit)
                    Button("Remove Focused Session from Split") { workspace.closeFocusedColumn() }
                }
                Divider()
            }
            ForEach(spaces.filter { $0 != layout.focused }, id: \.rawValue) { space in
                Button("Split with \(space.rawValue.capitalized)") { workspace.splitWith(space) }
            }
            Divider()
            Group {
                Button("Swap Sides") { workspace.swapSpaces() }
                Button("Equal Widths") { workspace.equalizeSpaces() }
            }
            .disabled(!layout.isSplit)
            Button(layout.maximized ? "Restore Split" : "Maximize Focused Pane") {
                workspace.toggleSpaceMaximize()
            }
            .disabled(!layout.isSplit && !layout.maximized)
            if layout.isSplit {
                Button("Close \(layout.focused.rawValue.capitalized) Pane") {
                    workspace.spaceLayout.remove(layout.focused)
                }
            }
            Button("Close Other Pane") { workspace.closeOtherSpace() }
                .disabled(!layout.isSplit && !layout.maximized)
            Divider()
            Button("Pop Out Browser") { workspace.browser.popOut() }
                .disabled(workspace.browser.presentation.isPoppedOut)
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .font(PCodeChromeStyle.titleBarIconFont)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: PCodeWindowTitleBarMetrics.toggleWidth, height: PCodeChromeStyle.titleBarControlHeight)
        .accessibilityLabel("Pane Layout")
        .help("Pane Layout")
    }
}

/// Pure horizontal layout math for the three-zone window title bar:
/// places leading and trailing pill clusters at the outer edges, centers the
/// session title over the full window when there is room, and smoothly shifts
/// it into the available gap when the window narrows.
enum PCodeTitleBarGeometry {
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
        spacing: CGFloat = 12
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

        // True geometric center of the full window expressed in content-bounds coordinates.
        let totalWindowWidth = avail + leadingInset + trailingInset
        let idealCenterX = (totalWindowWidth / 2) - leadingInset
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

/// A title-bar control's glyph, with its name beside it when the bar has room.
struct PCodeTitleBarPillLabel: View {
    let symbol: String
    let title: String
    @Environment(\.pcodeTitleBarShowsLabels) private var showsLabel

    private static let glyphWidth: CGFloat = 15
    private static let spacing: CGFloat = 4
    private static let padding: CGFloat = 7
    /// Between neighbouring pills; bare icons sit flush.
    private static let gap: CGFloat = 3

    /// What the name adds to the bare icon. Rounded up, so labels that just fit stay put.
    static func labelWidth(_ title: String) -> CGFloat {
        let text = PCodeComposerToolbarLayout.textWidth(title, size: PCodeChromeStyle.titleBarPillFontSize)
        return glyphWidth + spacing + text + 1 + 2 * padding + gap - PCodeChromeStyle.titleBarIconWidth
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            Image(systemName: symbol)
                .font(showsLabel ? .system(size: 11.5, weight: .medium) : PCodeChromeStyle.titleBarIconFont)
                .frame(width: showsLabel ? Self.glyphWidth : PCodeChromeStyle.titleBarIconWidth)
            if showsLabel {
                Text(title).font(PCodeChromeStyle.titleBarPillFont).lineLimit(1).fixedSize()
            }
        }
        .padding(.horizontal, showsLabel ? Self.padding : 0)
        .frame(height: showsLabel ? 22 : PCodeChromeStyle.titleBarControlHeight)
        .background {
            RoundedRectangle(cornerRadius: PCodeChromeStyle.titleBarCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(showsLabel ? 0.05 : 0))
        }
        .contentShape(Rectangle())
        .preference(key: PCodeTitleBarLabelWidthKey.self, value: Self.labelWidth(title))
    }

    static func rowSpacing(showsLabels: Bool) -> CGFloat { showsLabels ? gap : 0 }
}

/// What the trailing controls' names add up to, reported whether or not they are showing.
private struct PCodeTitleBarLabelWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

private struct PCodeTitleBarShowsLabelsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var pcodeTitleBarShowsLabels: Bool {
        get { self[PCodeTitleBarShowsLabelsKey.self] }
        set { self[PCodeTitleBarShowsLabelsKey.self] = newValue }
    }
}

/// Three-zone horizontal SwiftUI Layout backed by `PCodeTitleBarGeometry`.
///
/// An optional fourth subview is a probe: it gets a width of 1 when the trailing controls
/// have room for their labels and 0 when they don't. Layout can't write state, but the
/// probe's geometry can, which avoids a second, hidden copy of the controls.
private struct PCodeTitleBarLayout: Layout {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    var trailingReserve: CGFloat = 0
    /// Room the leading zone keeps when the title and controls press on it: enough for the
    /// change counts and their mark.
    var leadingKeeps: CGFloat = 120
    var spacing: CGFloat = 12
    var showsLabels = false
    var labelWidth: CGFloat = 0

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

        let p = PCodeTitleBarGeometry.resolve(
            availableWidth: bounds.width,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            leadingIdeal: leadingSize.width,
            centerIdeal: centerSize.width,
            trailingIdeal: trailingSize.width,
            leadingMin: leadingMinWidth,
            trailingMin: trailingMinWidth,
            trailingReserve: trailingReserve,
            leadingKeeps: leadingKeeps,
            spacing: spacing
        )

        leading.place(
            at: CGPoint(x: bounds.minX + p.leadingX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: p.leadingWidth, height: bounds.height)
        )
        center.place(
            at: CGPoint(x: bounds.minX + p.centerX + p.centerWidth / 2, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: p.centerWidth, height: bounds.height)
        )
        trailing.place(
            at: CGPoint(x: bounds.minX + p.trailingX + p.trailingWidth, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: p.trailingWidth, height: bounds.height)
        )

        guard subviews.count > 3 else { return }
        let fits = PCodeTitleBarGeometry.fitsLabels(
            availableWidth: bounds.width,
            leadingIdeal: leadingSize.width,
            centerIdeal: centerSize.width,
            trailingIdeal: trailingSize.width - (showsLabels ? labelWidth : 0),
            labelWidth: labelWidth,
            spacing: spacing
        )
        subviews[3].place(at: bounds.origin, proposal: ProposedViewSize(width: fits ? 1 : 0, height: 1))
    }
}

/// The three zones, with the trailing controls named (`PCodeTitleBarPillLabel`) while there
/// is room. The controls are drawn once and keep their identity when the names come and go,
/// so a card open on one stays open.
struct PCodeLabellingTitleBar<Zones: View>: View {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    var trailingReserve: CGFloat = 0
    /// Exactly three views: leading, center, trailing.
    @ViewBuilder let zones: () -> Zones
    @State private var showsLabels = false
    @State private var labelWidth: CGFloat = 0

    var body: some View {
        PCodeTitleBarLayout(
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            trailingReserve: trailingReserve,
            showsLabels: showsLabels,
            labelWidth: labelWidth
        ) {
            zones()
            Color.clear
                .onGeometryChange(for: Bool.self) { $0.size.width > 0.5 } action: { showsLabels = $0 }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .environment(\.pcodeTitleBarShowsLabels, showsLabels)
        .onPreferenceChange(PCodeTitleBarLabelWidthKey.self) { labelWidth = $0 }
    }
}

/// Overlay the drawer without changing transcript width or interfering with Peek.
struct PCodeUsageCardHost: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var peek: PCodePeekController
    @ObservedObject private var typography = PCodeTypography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pane: PCodeSessionPane?
    let detailSize: CGSize
    let conductorVisible: Bool

    init(
        workspace: PCodeWorkspace,
        pane: PCodeSessionPane?,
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
                        PCodeActivePaneUsageCard(
                            workspace: workspace,
                            pane: pane,
                            detailSize: detailSize,
                            conductorVisible: conductorVisible,
                            showingFullWidthOverlay: showingFullWidthOverlay
                        )
                    } else if !(conductorVisible || showingFullWidthOverlay) {
                        // No transcript here, but the panel keeps the size it has beside one.
                        let trailingInset = PCodeChromeStyle.panelOuterInset + PCodeUsagePanelLayout.edgeInset
                        let placement = PCodeUsagePanelLayout.resolve(
                            detailSize: detailSize,
                            margin: PCodeUsagePanelLayout.margin(
                                columnWidth: detailSize.width - PCodeChromeStyle.panelOuterInset,
                                proseWidth: PCodeTranscriptDocumentView.readingMeasures(for: typography.snapshot).prose),
                            trailingInset: trailingInset + PCodeUsagePanelLayout.edgeInset)
                        PCodeUsageCard(
                            usageStore: workspace.usageStore,
                            activeModel: "",
                            directory: NSHomeDirectory(),
                            placement: placement,
                            dismiss: { workspace.usagePopoverShown = false })
                            .padding(.top, PCodeUsagePanelLayout.edgeInset)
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
            PCodeMotion.panel(reduceMotion: reduceMotion),
            value: visible
        )
    }

    static func transition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion
            ? .opacity
            : .scale(scale: 0.96, anchor: .topTrailing).combined(with: .opacity)
    }
}

private struct PCodeActivePaneUsageCard: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var btwDrawer: PCodeDrawer
    @ObservedObject private var typography = PCodeTypography.shared
    let detailSize: CGSize
    let conductorVisible: Bool
    let showingFullWidthOverlay: Bool

    init(
        workspace: PCodeWorkspace,
        pane: PCodeSessionPane,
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
        let sessionsWidth = detailSize.width - PCodeChromeStyle.panelOuterInset
        let reserve = PCodeInspectorSplit<EmptyView>.reservedSplitWidth(
            state: inspectorState, in: sessionsWidth, suppressInspector: conductorVisible)
        return reserve > 0 ? reserve + PCodeChromeStyle.panelOuterInset : 0
    }

    /// The empty space beside the transcript the panel hangs over: the rightmost session's.
    private func margin(inspectorReserve: CGFloat) -> CGFloat {
        // Beside another Space the panel may hang over that one, which has no margin to fill.
        guard !workspace.spaceLayout.isSplit else { return 0 }
        let outerInset = PCodeChromeStyle.panelOuterInset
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
        return PCodeUsagePanelLayout.margin(
            columnWidth: columnWidth,
            proseWidth: PCodeTranscriptDocumentView.readingMeasures(for: typography.snapshot).prose)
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
        let trailingInset = max(reserve, PCodeChromeStyle.panelOuterInset) + PCodeUsagePanelLayout.edgeInset
        let covered = covered(inspectorReserve: reserve)
        ZStack(alignment: .topTrailing) {
            if !covered {
                let placement = PCodeUsagePanelLayout.resolve(
                    detailSize: detailSize,
                    margin: margin(inspectorReserve: reserve),
                    trailingInset: trailingInset + PCodeUsagePanelLayout.edgeInset)
                PCodeUsageCard(
                    usageStore: workspace.usageStore,
                    activeModel: pane.modelName,
                    directory: pane.projectPath,
                    placement: placement,
                    dismiss: { workspace.usagePopoverShown = false })
                    .padding(.top, PCodeUsagePanelLayout.edgeInset)
                    .padding(.trailing, trailingInset)
                    .transition(PCodeUsageCardHost.transition(reduceMotion: reduceMotion))
            }
        }
        .animation(PCodeMotion.panel(reduceMotion: reduceMotion), value: covered)
        // Slide across when the Inspector opens or closes, but track its divider while resizing.
        .animation(PCodeMotion.panel(reduceMotion: reduceMotion), value: reserve > 0)
    }
}

/// Title bar content when no session pane is selected: keeps the Space name geometrically
/// centered while still showing and refreshing recent providers' usage on the right.
private struct PCodeEmptyTitleContent: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var usageStore: PCodeUsageStore
    @Environment(\.controlActiveState) private var controlActiveState
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat

    @State private var usageClock = Date()
    private static let usageRefreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        PCodeTitleBarLayout(
            leadingInset: leadingClearance,
            trailingInset: trailingClearance,
            spacing: 12
        ) {
            Color.clear.frame(width: 0, height: 1)
                .allowsHitTesting(false)
            Text(workspace.activeSpace.name)
                .lineLimit(1)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            PCodeTitleBarUsageButton(
                usageStore: usageStore,
                activeModel: "",
                clock: usageClock,
                isPopoverPresented: $workspace.usagePopoverShown)
                .environment(\.pcodeTitleBarShowsLabels, true)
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
private struct PCodeSessionTitleControls: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var drawer: PCodeDrawer
    @State private var sandboxShown = false
    @State private var mcpShown = false
    @Environment(\.pcodeTitleBarShowsLabels) private var showsLabels

    private var access: String { session.sandboxState.enabled ? "Sandbox" : "Full access" }
    private var shield: String {
        if session.sandboxState.locked { return "lock.shield.fill" }
        return session.sandboxState.enabled ? "checkmark.shield" : "shield.slash"
    }
    private var thinking: String { pane.showsThinking ? "Hide thinking" : "Show thinking" }
    private var side: String { drawer.isOpen ? "Hide side thread" : "Open side thread" }
    private var mcp: PCodeMCPState { session.mcpState }

    private var buttons: some View {
        let status = session.composerStatus
        let sideStatus = PCodeBtwStripPill.label(
            running: status.btwRunning, ready: status.btwReady, threadCount: session.btwThreadCount)
        return HStack(spacing: PCodeTitleBarPillLabel.rowSpacing(showsLabels: showsLabels)) {
            Button { sandboxShown.toggle() } label: {
                PCodeTitleBarPillLabel(symbol: shield, title: access)
            }
                .buttonStyle(PCodeTitleBarButtonStyle(accented: session.sandboxState.enabled, tint: .green))
                .help("\(access) — change session access (/sandbox)")
                .accessibilityLabel("Access")
                .accessibilityValue(access)
                .floatingCard(isPresented: $sandboxShown, edge: .below, alignment: .trailing) {
                    PCodeSandboxPopover(session: session)
                }
            Button { session.toggleThinking() } label: {
                PCodeTitleBarPillLabel(symbol: pane.showsThinking ? "eye" : "eye.slash", title: "Thinking")
            }
                .buttonStyle(PCodeTitleBarButtonStyle(active: pane.showsThinking))
                .help("\(thinking) (/show-thinking)")
                .accessibilityLabel(thinking)
            Button { session.toggleBtw() } label: {
                PCodeTitleBarPillLabel(symbol: "arrow.turn.down.right", title: "Side")
            }
                .buttonStyle(PCodeTitleBarButtonStyle(
                    active: drawer.isOpen, accented: status.btwRunning > 0 || status.btwReady > 0, tint: .pcodeSideThread))
                .help("\(side) (⌃Q) · \(sideStatus)")
                .accessibilityLabel(side)
                .accessibilityValue(sideStatus)
            if mcp.shouldShowIndicator {
                Button { mcpShown.toggle() } label: {
                    PCodeTitleBarPillLabel(symbol: "server.rack", title: mcp.pillLabel)
                }
                    .buttonStyle(PCodeTitleBarButtonStyle(
                        active: mcpShown, accented: mcp.tone == .warning || mcp.tone == .error,
                        tint: mcp.tone == .error ? .red : mcp.tone == .warning ? .orange : .accentColor))
                    .help(mcp.tooltipText)
                    .accessibilityLabel(mcp.accessibilityLabel)
                    .floatingCard(isPresented: $mcpShown, edge: .below, alignment: .trailing) {
                        PCodeMCPPopover(session: session)
                    }
            }
        }
    }

    private var overflow: some View {
        Menu {
            Button(access, systemImage: shield) { sandboxShown = true }
            Button(thinking) { session.toggleThinking() }
            Button(side) { session.toggleBtw() }
            if mcp.shouldShowIndicator {
                Button(mcp.pillLabel) { mcpShown = true }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(PCodeChromeStyle.titleBarIconFont)
                .frame(width: PCodeChromeStyle.titleBarIconWidth, height: PCodeChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: PCodeChromeStyle.titleBarIconWidth, height: PCodeChromeStyle.titleBarControlHeight)
        .accessibilityLabel("Session controls")
        .help("Session controls")
    }

    var body: some View {
        // A card consumes dismissal clicks inside its anchor. Only overflow shares one.
        ViewThatFits(in: .horizontal) {
            buttons
            overflow
                .floatingCard(isPresented: $sandboxShown, edge: .below, alignment: .trailing) {
                    PCodeSandboxPopover(session: session)
                }
                .floatingCard(isPresented: $mcpShown, edge: .below, alignment: .trailing) {
                    PCodeMCPPopover(session: session)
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
private struct PCodeActiveSessionTitleContent: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var usageStore: PCodeUsageStore
    @Environment(\.controlActiveState) private var controlActiveState
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat
    /// Set when the sessions' names sit above their columns: only the controls draw here, up
    /// to this wide, and `controlsWidth` reports what they took.
    let maxControlsWidth: CGFloat?
    @Binding var controlsWidth: CGFloat

    @AppStorage(PCodeModelPlacement.key) private var placement = PCodeModelPlacement.aboveEditor
    @State private var wasRunning = false
    @State private var usageClock = Date()

    private static let usageRefreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private var savedInfo: PCodeSessionInfo? {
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

    private var projectPill: some View {
        HStack(spacing: 4.5) {
            Text(projectName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.tail)
            if let worktreeName, !worktreeName.isEmpty {
                Text("/")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                Text(worktreeName)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 4)
        .allowsHitTesting(false)
    }

    /// The project, then what the session changed in it. Without room for both, the project's
    /// name shortens before the status does.
    private var leadingCluster: some View {
        HStack(spacing: 6) {
            projectPill
                // Give way entirely before the status loses its mark.
                .frame(minWidth: 0, alignment: .leading)
                .clipped()
            // A split's names carry their own, each above its column.
            if !workspace.sessionSplit.isSplit {
                PCodeSteadyIdealWidth(minIdeal: 170) {
                    PCodeWorkTitleStatus(pane: pane, workspace: workspace)
                }
                .layoutPriority(1)
            }
        }
    }

    private var titleCluster: some View {
        let resolution = workspace.statusResolution(for: .pane(pane))
        return HStack(spacing: 7) {
            if resolution.activity != .idle || resolution.runningCommands > 0 {
                PCodeActivityIndicator(
                    activity: resolution.activity,
                    failureHelp: resolution.failureReason,
                    attention: resolution.attention,
                    runningCommands: resolution.runningCommands
                )
                .frame(width: 10, height: 10)
            }

            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .allowsHitTesting(false)
    }

    private var trailingCluster: some View {
        usageButton
    }

    private var usageButton: some View {
        PCodeTitleBarUsageButton(
            usageStore: usageStore,
            activeModel: pane.modelName,
            clock: usageClock,
            isPopoverPresented: $workspace.usagePopoverShown)
    }

    private var sessionControls: some View {
        let session = pane.composer
        return HStack(spacing: 6) {
            if placement == .titleBar {
                PCodeModelEffortControls(pane: pane, session: session)
                    .layoutPriority(1)
            }
            PCodeSessionTitleControls(pane: pane, session: session, drawer: session.btwDrawer)
                .layoutPriority(1)
            ViewThatFits(in: .horizontal) {
                usageButton
                Color.clear.frame(width: 0, height: 0)
            }
        }
    }

    @ViewBuilder private var zones: some View {
        let controls = PCodeWindowTitleBar.hasSessionControls(pane: pane, workspace: workspace)
        if let maxControlsWidth {
            Group {
                if controls { sessionControls } else { trailingCluster }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { controlsWidth = $0 }
            .frame(maxWidth: maxControlsWidth, alignment: .trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            PCodeLabellingTitleBar(
                leadingInset: leadingClearance,
                trailingInset: trailingClearance,
                trailingReserve: controls
                    ? PCodeWindowTitleBarMetrics.minControlsWidth(modelInTitleBar: placement == .titleBar) : 0
            ) {
                leadingCluster
                    .frame(minWidth: controls ? 0 : nil, maxWidth: controls ? .infinity : nil, alignment: .leading)
                    .clipped()
                Group {
                    // The rows above a session split's columns name them, each with its status.
                    if workspace.sessionSplit.isSplit {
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
