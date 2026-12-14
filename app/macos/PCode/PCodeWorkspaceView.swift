import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Pure geometry helpers for the workspace sidebar's width bounds and auto-hide hit zones.
enum PCodeSidebarLayout {
    static let defaultWidth: CGFloat = 250
    static let minWidth: CGFloat = 200
    static let maxWidth: CGFloat = 500
    /// Minimum width reserved for the session pane when resizing the sidebar.
    static let minDetailWidth: CGFloat = 360
    /// Width of the left-edge hot zone that reveals the auto-hidden sidebar.
    static let revealEdgeWidth: CGFloat = 10
    /// Extra margin past the revealed sidebar's right edge so resizing doesn't trigger a hide.
    static let hideGraceMargin: CGFloat = 12
    /// Bounds for user-dragged folder section heights in the sidebar.
    static let minFolderHeight: CGFloat = 44
    /// Sanity ceiling for persisted/unmeasured folder heights (consistent across storage and reload).
    static let maxFolderHeight: CGFloat = 4000
    /// Dragging within this many points of a folder's full content height snaps back to auto-fit.
    static let folderAutoFitSnapTolerance: CGFloat = 4
    /// A session row's horizontal padding, status-dot slot, and gap before the title.
    static let rowPadding: CGFloat = 6
    static let rowStatusSlot: CGFloat = 12
    static let rowStatusGap: CGFloat = 6
    /// Where a row's title starts; "Show more" and the Backlog footer align to it.
    static let rowTitleInset: CGFloat = rowPadding + rowStatusSlot + rowStatusGap

    /// Which edges of a scrolled folder section fade.
    struct EdgeFades: Equatable {
        var top = false
        var bottom = false
    }

    /// Result of dragging a folder section's bottom resize handle to a proposed height.
    enum FolderResizeOutcome: Equatable {
        /// Cap the section at `height` (strictly below the folder's full content height).
        case custom(CGFloat)
        /// Full content fits (dragged to or past content height, or too short to resize).
        case autoFit
    }

    /// Allowed drag directions for a vertical folder resize handle, used to pick the macOS cursor.
    enum FolderResizeCursorDirection: Equatable {
        case both
        /// At full content height: can only drag up to shrink.
        case upOnly
        /// At minimum height: can only drag down to expand.
        case downOnly
    }

    /// The edges of a scrolled folder section with rows past them. `contentFrame` is the
    /// rows' frame in the scroll view's coordinate space. When `contentHeight` is known,
    /// sections whose full content fits never show fades even before scroll geometry updates.
    static func edgeFades(
        contentFrame: CGRect,
        contentHeight: CGFloat = 0,
        viewportHeight: CGFloat
    ) -> EdgeFades {
        if contentHeight > 0 && contentHeight <= viewportHeight + 1 {
            return EdgeFades(top: false, bottom: false)
        }
        if contentHeight > viewportHeight + 1 {
            let effectiveMaxY = contentFrame == .zero
                ? contentHeight
                : max(contentFrame.maxY, contentFrame.minY + contentHeight)
            return EdgeFades(top: contentFrame.minY < -1, bottom: effectiveMaxY > viewportHeight + 1)
        }
        return EdgeFades(top: contentFrame.minY < -1, bottom: contentFrame.maxY > viewportHeight + 1)
    }

    static func clampedFolderHeight(_ proposed: CGFloat, maxHeight: CGFloat? = nil) -> CGFloat {
        let upper: CGFloat
        if let maxHeight, maxHeight.isFinite, maxHeight > 0 {
            upper = min(maxFolderHeight, maxHeight)
        } else {
            upper = maxFolderHeight
        }
        let lower = min(minFolderHeight, upper)
        guard proposed.isFinite, proposed > 0 else { return lower }
        return min(upper, max(lower, proposed))
    }

    /// Whether a folder with the given natural content height has enough room to be resized.
    /// Folders at or near `minFolderHeight` cannot shrink meaningfully and must never expand into empty space.
    static func canResizeFolder(contentHeight: CGFloat) -> Bool {
        contentHeight.isFinite && contentHeight > minFolderHeight + folderAutoFitSnapTolerance
    }

    /// Visible height of a folder section with a user-set height cap.
    /// Once `contentHeight` is measured, never exceeds it, so collapsing subsections or closing
    /// sessions auto-shrinks the section instead of leaving empty space.
    static func effectiveFolderHeight(customHeight: CGFloat, contentHeight: CGFloat) -> CGFloat {
        let candidate = customHeight.isFinite && customHeight > 0 ? customHeight : minFolderHeight
        guard contentHeight.isFinite, contentHeight > 0 else {
            return clampedFolderHeight(candidate)
        }
        let lower = min(minFolderHeight, contentHeight)
        return min(contentHeight, max(lower, candidate))
    }

    /// Resolve a drag target height against a folder's measured natural content height.
    /// Never exceeds `contentHeight`, and snaps back to `.autoFit` when dragged to (within
    /// `folderAutoFitSnapTolerance`) or past the full content height.
    static func resolvedFolderResize(
        proposedHeight: CGFloat,
        contentHeight: CGFloat
    ) -> FolderResizeOutcome {
        guard contentHeight.isFinite, contentHeight > 0 else {
            return .custom(clampedFolderHeight(proposedHeight))
        }
        guard canResizeFolder(contentHeight: contentHeight) else {
            return .autoFit
        }
        guard proposedHeight.isFinite, proposedHeight > 0 else {
            return .custom(minFolderHeight)
        }
        if proposedHeight >= contentHeight - folderAutoFitSnapTolerance {
            return .autoFit
        }
        return .custom(max(minFolderHeight, proposedHeight))
    }

    /// Cursor direction for a resizable folder's bottom handle based on its visible vs full content height.
    static func folderResizeCursorDirection(
        visibleHeight: CGFloat,
        contentHeight: CGFloat
    ) -> FolderResizeCursorDirection {
        guard canResizeFolder(contentHeight: contentHeight) else { return .both }
        let atTop = visibleHeight <= minFolderHeight + 0.5
        let atBottom = visibleHeight >= contentHeight - 0.5
        if atBottom && !atTop { return .upOnly }
        if atTop && !atBottom { return .downOnly }
        return .both
    }

    /// How wide session search draws: room for snippets, never narrower than the sidebar,
    /// and leaving some of the session showing.
    static func searchWidth(_ sidebarWidth: CGFloat, totalWidth: CGFloat) -> CGFloat {
        max(sidebarWidth, min(searchPanelWidth, totalWidth - searchMinDetailWidth))
    }
    static let searchPanelWidth: CGFloat = 480
    static let searchMinDetailWidth: CGFloat = 200

    static func clampedWidth(_ proposed: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let candidate = (proposed.isFinite && proposed > 0) ? proposed : defaultWidth
        let upper: CGFloat = totalWidth > 0
            ? max(minWidth, min(maxWidth, totalWidth - minDetailWidth))
            : maxWidth
        return min(upper, max(minWidth, candidate))
    }

    static func shouldReveal(at point: CGPoint, in contentBounds: CGRect) -> Bool {
        guard contentBounds.width > 0, contentBounds.height > 0 else { return false }
        return point.x >= contentBounds.minX
            && point.x <= contentBounds.minX + revealEdgeWidth
            && point.y >= contentBounds.minY
            && point.y <= contentBounds.maxY
    }

    static func isInsideRevealedZone(at point: CGPoint, in contentBounds: CGRect, sidebarWidth: CGFloat) -> Bool {
        guard contentBounds.width > 0, contentBounds.height > 0 else { return false }
        return point.x >= contentBounds.minX
            && point.x <= contentBounds.minX + sidebarWidth + hideGraceMargin
            && point.y >= contentBounds.minY
            && point.y <= contentBounds.maxY
    }
}

/// The workspace's app-wide shortcuts as hidden buttons, each on its `PCodeShortcutStore`
/// chord. Several also back a menu item, whose key equivalent alone misses the chord once
/// the composer has the keyboard.
private struct PCodeWorkspaceShortcutKeys: View {
    let workspace: PCodeWorkspace
    let boardEnabled: Bool
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared

    var body: some View {
        Group {
            key(.toggleShell) { workspace.toggleShell() }
            key(.openProject) { workspace.openDirectoryPicker() }
            key(.openInEditor) { workspace.openSelectedInEditor() }
            key(.findSession) { workspace.beginSessionSearch() }
            key(.forkSession) { workspace.presentForkSheetForSelectedPane() }
            key(.toggleSidebarAutoHide) { workspace.toggleSidebarAutoHide() }
            key(.toggleInspector) { workspace.toggleInspector() }
            key(.inspectorFiles) { workspace.selectInspectorTab(.files) }
            key(.inspectorActivity) { workspace.selectInspectorTab(.activity) }
            key(.conversationTree) { workspace.showConversationTree() }
            key(.inspectorBrowser) { workspace.selectInspectorTab(.browser) }
            key(.findBrowserTab) { workspace.showBrowserPalette(.tabs) }
            key(.toggleGlobalBrowser) { workspace.toggleGlobalBrowser() }
            key(.toggleConductor) { workspace.toggleConductor() }
            key(.quickOpenFile) { workspace.openQuickFilePicker() }
            key(.expandInspector) { workspace.toggleInspectorExpanded() }
        }
        Group {
            key(.modelPicker) { workspace.openModelPickerForActiveOrPeek() }
            key(.effortUp) { workspace.adjustEffortForActiveOrPeek(1) }
            key(.effortDown) { workspace.adjustEffortForActiveOrPeek(-1) }
            key(.togglePlan) { workspace.togglePlanForActiveOrPeek() }
            key(.usage) { workspace.toggleUsagePopover() }
            key(.toggleUnread) { workspace.toggleSelectedUnread() }
            if boardEnabled {
                key(.toggleBoard) { workspace.toggleBoard() }
                key(.quickAddTask) { workspace.openQuickAddTask() }
            }
        }
    }

    private func key(_ action: PCodeShortcutAction, _ perform: @escaping () -> Void) -> some View {
        Button("", action: perform)
            .pcodeShortcut(action, store: shortcuts)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct PCodeWorkspaceView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// `workspace.sidebarWidth` when the current resize drag began.
    @State private var sidebarDragStart: CGFloat?
    @State private var sidebarHandleHovered = false
    @State private var projectSettingsGroup: PCodeProjectGroup?
    @StateObject private var folderDrag = PCodeSidebarFolderDragState()
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared

    // A plain stack, not NavigationSplitView, and no toolbar: on macOS 26+
    // those lay glass (blur sampled every frame) over the terminal, which is
    // a scroll view, and make the window composite translucent layers.
    var body: some View {
        VStack(spacing: 0) {
            PCodeWindowTitleBar(workspace: workspace)
                .sheet(item: Binding(
                    get: { workspace.browserPalette.flatMap { $0.poppedOut ? nil : $0 } },
                    set: { if $0 == nil { workspace.browserPalette = nil } }
                )) { request in
                    PCodeBrowserPaletteView(
                        workspace: workspace, registry: workspace.browserRegistry, pane: nil, mode: request.mode,
                        newTabProject: workspace.isGlobalBrowserFullWidth || workspace.showingBoard
                            ? nil : workspace.browserCurrentProjectPath
                    ) {
                        workspace.browserPalette = nil
                    }
                }
                .zIndex(10)
            ZStack(alignment: .top) {
                GeometryReader { geometry in
                    let totalWidth = geometry.size.width
                    let sidebarWidth = workspace.effectiveSidebarWidth(in: totalWidth)
                    // Search widens the sidebar over the session (whose inset stays put,
                    // so nothing reflows) to give result snippets room.
                    let panelWidth = workspace.sessionSearchActive
                        ? PCodeSidebarLayout.searchWidth(sidebarWidth, totalWidth: totalWidth)
                        : sidebarWidth
                    let sidebarVisible = workspace.sidebarVisible
                    let detailLeadingInset: CGFloat = sidebarVisible
                        ? sidebarWidth
                        : PCodeChromeStyle.panelOuterInset
                    let frameBackground = PCodeChromeStyle.frameBackground(
                        for: NSColor(ghostty.config.backgroundColor)
                    )
                    ZStack(alignment: .leading) {
                        // Snap detailPane straight to its target width/position so transcript
                        // reflow and terminal resize happen once instead of jumping through
                        // intermediate widths while the sidebar animates.
                        detailPane
                            .modifier(PCodeNavigationTransition(workspace: workspace))
                            .padding(.leading, detailLeadingInset)
                            .padding(.trailing, PCodeChromeStyle.panelOuterInset)
                            .padding(.bottom, PCodeChromeStyle.panelOuterInset)

                        ZStack(alignment: .leading) {
                            if sidebarVisible {
                                ZStack(alignment: .trailing) {
                                    PCodeSidebarHost(
                                        workspace: workspace,
                                        ghostty: ghostty,
                                        folderDrag: folderDrag,
                                        onEditProjectSettings: { projectSettingsGroup = $0 }
                                    )
                                    .frame(width: panelWidth)

                                    if sidebarHandleHovered || sidebarDragStart != nil {
                                        Capsule(style: .continuous)
                                            .fill(PCodeChromeStyle.activeResizeIndicatorColor())
                                            .frame(width: 2)
                                            .padding(.vertical, 12)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .frame(width: panelWidth, height: geometry.size.height)
                                .transition(reduceMotion ? .opacity : .move(edge: .leading))
                            }
                        }
                        .frame(
                            width: panelWidth,
                            height: geometry.size.height,
                            alignment: .leading
                        )
                        .clipped()
                        .allowsHitTesting(sidebarVisible)
                        .accessibilityHidden(!sidebarVisible)
                        .zIndex(2)
                        .animation(PCodeMotion.panel(reduceMotion: reduceMotion), value: sidebarVisible)
                        .animation(PCodeMotion.panel(reduceMotion: reduceMotion), value: workspace.sessionSearchActive)
                        .onChange(of: sidebarVisible) { visible in
                            if visible {
                                workspace.scheduleSidebarHideIfPointerOutside()
                            } else {
                                workspace.isSidebarDropTargeted = false
                                folderDrag.end()
                                workspace.peek.clearHoverAndUnpinned()
                            }
                        }

                        // Mounted above both sidebar and detailPane so Ghostty's NSView
                        // never steals cursor tracking from the resize hit zone. Hidden while
                        // searching: it would sit in the middle of the widened panel.
                        if sidebarVisible && !workspace.sessionSearchActive {
                            PCodeResizeHandle(
                                orientation: .horizontal,
                                onHover: { sidebarHandleHovered = $0 },
                                onDoubleClick: { workspace.resetSidebarWidth() },
                                onDragStart: {
                                    sidebarDragStart = sidebarWidth
                                    workspace.isResizingSidebar = true
                                },
                                onDragChanged: { delta in
                                    let start = sidebarDragStart ?? sidebarWidth
                                    workspace.sidebarWidth = PCodeSidebarLayout.clampedWidth(
                                        start + delta,
                                        totalWidth: totalWidth
                                    )
                                },
                                onDragEnded: {
                                    sidebarDragStart = nil
                                    workspace.isResizingSidebar = false
                                    workspace.scheduleSidebarHideIfPointerOutside()
                                }
                            )
                            .frame(width: 11)
                            .offset(x: sidebarWidth - 5)
                            .zIndex(5)
                        }
                    }
                    .background(frameBackground, ignoresSafeAreaEdges: [])
                }

                let showingDirectoryOverlay = workspace.showingDirectoryPicker && workspace.selectedPane != nil

                // Each overlay owns its own ZStack, hit-testing gate, and scoped animation so
                // dismissing overlays never leak animations into `sidebar`/`detailPane`, never
                // swallow clicks during fade-out, and preserve strict z-ordering.
                ZStack(alignment: .top) {
                    if showingDirectoryOverlay {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture { workspace.dismissDirectoryPicker() }
                            .transition(.opacity)

                        PCodeProjectLauncher(workspace: workspace, mode: .overlay)
                            .transition(PCodeMotion.modalTransition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(showingDirectoryOverlay)
                .animation(
                    PCodeMotion.overlay(isOpen: showingDirectoryOverlay, reduceMotion: reduceMotion),
                    value: showingDirectoryOverlay
                )
                .zIndex(22)

                ZStack(alignment: .top) {
                    if workspace.showingQuickAddTask {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture { workspace.showingQuickAddTask = false }
                            .transition(.opacity)

                        PCodeQuickAddTaskOverlay(
                            workspace: workspace,
                            initialProjectPath: workspace.quickAddProjectPath ?? workspace.effectiveBoardProjectPath,
                            onDismiss: { workspace.showingQuickAddTask = false }
                        )
                        .transition(PCodeMotion.modalTransition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(workspace.showingQuickAddTask)
                .animation(
                    PCodeMotion.overlay(isOpen: workspace.showingQuickAddTask, reduceMotion: reduceMotion),
                    value: workspace.showingQuickAddTask
                )
                .zIndex(24)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        // Keep workspace keyboard shortcuts mounted even when the sidebar is auto-hidden.
        .background { PCodeWorkspaceShortcutKeys(workspace: workspace, boardEnabled: taskBoard.enabled) }
        .onChange(of: taskBoard.enabled) { enabled in
            // Its entry points just disappeared, so don't leave the board up with no way out.
            if !enabled {
                workspace.closeBoard()
                workspace.showingQuickAddTask = false
            }
        }
        .onAppear {
            folderDrag.onDraggingChanged = { [weak workspace] dragging in
                workspace?.isDraggingFolder = dragging
            }
            workspace.peek.startMonitoring()
            workspace.startSidebarMonitoring()
        }
        .onDisappear {
            folderDrag.end()
            folderDrag.onDraggingChanged = nil
            workspace.peek.stopMonitoring()
            workspace.stopSidebarMonitoring()
        }
        .sheet(item: $projectSettingsGroup) { group in
            PCodeProjectSettingsSheet(
                projectName: group.name,
                projectPath: group.path,
                onDismiss: { projectSettingsGroup = nil }
            )
        }
        .sheet(item: $workspace.editingTask) { target in
            PCodeTaskDetailSheet(
                workspace: workspace,
                projectPath: target.projectPath,
                task: target.task,
                startInEditMode: target.startInEditMode,
                onDismiss: { workspace.editingTask = nil }
            )
            .environmentObject(ghostty)
        }
        .sheet(item: $workspace.editingSchedule) { target in
            PCodeScheduleSheet(workspace: workspace, target: target) { workspace.editingSchedule = nil }
        }
        .sheet(isPresented: $workspace.showingArchivedSessions) {
            PCodeArchivedSessionsSheet(workspace: workspace)
        }
    }

    private var detailPane: some View {
        GeometryReader { proxy in
            let totalWidth = proxy.size.width
            let conductorVisible = workspace.showingConductor && !workspace.isConductorPoppedOut
            let conductorUseOverlay = PCodeConductorLayout.shouldUseOverlay(totalWidth: totalWidth)
            let conductorIsSplit = conductorVisible && !conductorUseOverlay
            let conductorIsOverlay = conductorVisible && conductorUseOverlay
            // Size and style the card from the layout mode alone (not ANDed with visibility),
            // so a closing overlay card keeps its width and shadow while it slides out.
            let conductorCardWidth = PCodeConductorLayout.cardWidth(
                in: totalWidth,
                fraction: workspace.conductorWidthFraction,
                isOverlay: conductorUseOverlay
            )

            let panelIsDark = !NSColor(ghostty.config.backgroundColor).isLightColor

            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    ZStack {
                        if workspace.showingBoard {
                            PCodeBoardView(workspace: workspace)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .pcodeInsetPanel(
                                    background: ghostty.config.backgroundColor,
                                    isDark: panelIsDark
                                )
                        } else if workspace.showingGlobalBrowser && !workspace.isGlobalBrowserPoppedOut {
                            PCodeGlobalBrowserView(
                                workspace: workspace,
                                store: workspace.displayedBrowserStore
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .pcodeInsetPanel(
                                background: ghostty.config.backgroundColor,
                                isDark: panelIsDark
                            )
                        } else if let pane = workspace.selectedPane {
                            // Keep `PCodeInspectorSplit` outside `.id(pane.id)` and completely unwrapped at
                            // rest so Metal surfaces, transcript scroll views, and WKWebView pay zero mask/
                            // shadow compositor overhead. Scope the transient Peek -> Active reveal strictly
                            // to the main session pane so it never sweeps across the right inspector/activity panel.
                            PCodeInspectorSplit(pane: pane, suppressInspector: conductorVisible) {
                                ZStack {
                                    PCodeSessionPaneView(pane: pane, showInspector: false, canOpenInspector: true)
                                        .environment(\.pcodeWorkspace, workspace)
                                        .id(pane.id)

                                    if let activePromotion = workspace.peekPromotion, activePromotion.matches(pane: pane) {
                                        let bgNSColor = NSColor(ghostty.config.backgroundColor)
                                        let leftPaneWidth = conductorIsSplit
                                            ? max(1, totalWidth - PCodeConductorLayout.reservedSplitWidth(cardWidth: conductorCardWidth))
                                            : totalWidth
                                        PCodePeekRevealOverlay(
                                            token: activePromotion.token,
                                            detailWidth: leftPaneWidth,
                                            wasTerminalPane: activePromotion.wasTerminalPane,
                                            surfaceBackground: bgNSColor,
                                            showsOuterVeil: !activePromotion.wasTerminalPane,
                                            startCornerRadius: activePromotion.wasTerminalPane ? 4 : 12,
                                            reduceMotion: reduceMotion,
                                            onComplete: {
                                                workspace.clearPeekPromotion(token: activePromotion.token)
                                            }
                                        )
                                        .allowsHitTesting(false)
                                    }
                                }
                            }
                            .modifier(PCodeDetailCoverage(
                                peek: workspace.peek,
                                coveredByPanel: conductorIsOverlay
                                    || workspace.showingDirectoryPicker
                                    || workspace.showingQuickAddTask))
                            .environment(\.pcodeWorkspace, workspace)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            PCodeProjectLauncher(workspace: workspace, mode: .inline)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .pcodeInsetPanel(
                                    background: ghostty.config.backgroundColor,
                                    isDark: panelIsDark
                                )
                        }

                        PCodePeekOverlay(
                            workspace: workspace,
                            peek: workspace.peek,
                            resolveLivePane: { paneID in
                                guard paneID != workspace.selected, paneID != workspace.alongsideID else { return nil }
                                return workspace.panes.first { $0.id == paneID }
                            },
                            onForkFromTurn: { target, turnID, turnNumber, excerpt in
                                MainActor.assumeIsolated {
                                    workspace.presentForkSheet(
                                        forPeek: target, turnID: turnID, turnNumber: turnNumber, promptExcerpt: excerpt)
                                }
                            },
                            onWakeAndInteract: { target, action in
                                workspace.wakePeekTarget(target, action: action)
                            }
                        ) { target in
                            workspace.openPeekTarget(target)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !workspace.showingBoard, !workspace.isGlobalBrowserFullWidth,
                       let side = workspace.alongsidePane {
                        Divider()
                        VStack(spacing: 0) {
                            HStack {
                                Text(workspace.peekTarget(for: side).title).lineLimit(1)
                                Spacer()
                                Button { workspace.select(side) } label: {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                }.help("Show as Main Session")
                                Button {
                                    workspace.dismissAlongside()
                                } label: { Image(systemName: "xmark") }.help("Dismiss Split")
                            }
                            .buttonStyle(.borderless)
                            .padding(8)
                            PCodeSessionPaneView(pane: side, showInspector: false)
                                .environment(\.pcodeWorkspace, workspace)
                                .id(side.id)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    if conductorIsSplit {
                        Color.clear
                            .frame(width: PCodeConductorLayout.reservedSplitWidth(cardWidth: conductorCardWidth))
                            .frame(maxHeight: .infinity)
                            .allowsHitTesting(false)
                    }
                }

                PCodeConductorSidePanel(
                    workspace: workspace,
                    totalWidth: totalWidth,
                    cardWidth: conductorCardWidth,
                    isOverlay: conductorUseOverlay
                )

                PCodeUsageCardHost(
                    workspace: workspace,
                    pane: workspace.selectedPane,
                    detailSize: proxy.size,
                    conductorVisible: conductorVisible
                )

                PCodeInAppNotificationOverlay(watcher: workspace.notificationWatcher)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { workspace.detailSize = proxy.size }
            .onChange(of: proxy.size) { workspace.detailSize = $0 }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A help string without its trailing shortcut, e.g. "Browser (⌥⌘G)" -> "Browser".
    static func accessibilityLabel(fromHelp help: String) -> String {
        guard help.hasSuffix(")"), let open = help.lastIndex(of: "(") else { return help }
        return help[..<open].trimmingCharacters(in: .whitespaces)
    }
}

/// Hosts the sidebar in its own `NSHostingView` with `sizingOptions = []`. Isolating its
/// `ViewGraph` and `AccessibilityViewGraph` from `PCodeWorkspaceView` keeps layout passes
/// in `detailPane` (composer, transcript, inspector) from walking every sidebar row's
/// accessibility focus responders, and vice versa. Reads `workspace.windowVisibility`
/// directly inside its own root so `PCodeWorkspaceView` doesn't invalidate on focus changes,
/// and inherits `colorScheme` natively from the window's effective appearance.
private struct PCodeSidebarHost: NSViewRepresentable {
    let workspace: PCodeWorkspace
    let ghostty: Ghostty.App
    let folderDrag: PCodeSidebarFolderDragState
    let onEditProjectSettings: (PCodeProjectGroup) -> Void

    final class Coordinator {
        var onEditProjectSettings: (PCodeProjectGroup) -> Void

        init(onEditProjectSettings: @escaping (PCodeProjectGroup) -> Void) {
            self.onEditProjectSettings = onEditProjectSettings
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onEditProjectSettings: onEditProjectSettings)
    }

    func makeNSView(context: Context) -> NSHostingView<PCodeSidebarHostRoot> {
        let coordinator = context.coordinator
        let root = PCodeSidebarHostRoot(
            workspace: workspace,
            ghostty: ghostty,
            folderDrag: folderDrag,
            onEditProjectSettings: { coordinator.onEditProjectSettings($0) }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        return hosting
    }

    func updateNSView(_ nsView: NSHostingView<PCodeSidebarHostRoot>, context: Context) {
        context.coordinator.onEditProjectSettings = onEditProjectSettings
    }
}

private struct PCodeSidebarHostRoot: View {
    let workspace: PCodeWorkspace
    let ghostty: Ghostty.App
    let folderDrag: PCodeSidebarFolderDragState
    let onEditProjectSettings: (PCodeProjectGroup) -> Void

    var body: some View {
        PCodeWindowVisibilityReader(
            visibility: workspace.windowVisibility,
            content: PCodeSidebarView(
                workspace: workspace,
                folderDrag: folderDrag,
                onEditProjectSettings: onEditProjectSettings
            )
            .environmentObject(ghostty)
        )
    }
}

struct PCodeChromeToggleStyle: ButtonStyle {
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PCodeChromeHighlight(active: active, pressed: configuration.isPressed))
    }
}

private struct PCodeChromeHighlight: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    let active: Bool
    let pressed: Bool

    func body(content: Content) -> some View {
        let highlight = enabled && (hovering || pressed)
        return content
            .background {
                ZStack {
                    if active { Color.accentColor.opacity(0.16) }
                    if highlight { Color.primary.opacity(pressed ? 0.14 : 0.07) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(1)
            }
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovering = $0 }
    }
}

struct PCodeWorkspaceDestinations: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    let boardEnabled: Bool
    let compact: Bool

    var body: some View {
        let count = registry.entries.count
        let running = workspace.isConductorRunning
        let unread = workspace.unreadCount
        let status = [running ? "Running" : nil, unread > 0 ? PCodeUnread.countDescription(unread) : nil]
            .compactMap { $0 }.joined(separator: ", ")
        HStack(spacing: compact ? 0 : 2) {
            destination("Browser", symbol: "globe", active: workspace.showingGlobalBrowser || workspace.isGlobalBrowserPoppedOut,
                        help: PCodeShortcutAction.toggleGlobalBrowser.help("Browse all tabs") + " · " + PCodeShortcutAction.findBrowserTab.help("Find a tab"),
                        value: count == 0 ? "" : count == 1 ? "1 tab" : "\(count) tabs", count: count) {
                workspace.toggleGlobalBrowser()
            }
            if boardEnabled {
                destination("Board", symbol: "rectangle.split.3x1", active: workspace.showingBoard,
                            help: PCodeShortcutAction.toggleBoard.help("Toggle Task Board")) { workspace.toggleBoard() }
            }
            destination("Conductor", symbol: PCodeConductor.systemImage,
                        active: workspace.showingConductor || workspace.isConductorPoppedOut,
                        help: PCodeShortcutAction.toggleConductor.help("Conductor") + ": \(PCodeConductor.shortSummary)",
                        value: status, running: running, unread: unread > 0) { workspace.toggleConductor() }
        }
    }

    private func destination(_ title: String, symbol: String, active: Bool, help: String,
                             value: String = "", count: Int = 0, running: Bool = false, unread: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(compact ? PCodeChromeStyle.titleBarIconFont : .system(size: 13, weight: .medium))
                    .frame(width: compact ? PCodeDestinationLayout.toggleWidth : nil,
                           height: compact ? PCodeChromeStyle.titleBarControlHeight : 16)
                    .overlay(alignment: .topTrailing) {
                        if unread && !active {
                            Circle().fill(Color.accentColor)
                                .frame(width: 5, height: 5)
                                .offset(x: compact ? -3 : 6, y: compact ? 3 : 0)
                        }
                    }
                    .overlay(alignment: compact ? .bottomTrailing : .leading) {
                        if count > 0 {
                            let badge = Text(count > 99 ? "99+" : "\(count)")
                                .font(.system(size: compact ? 8 : 9, weight: .medium).monospacedDigit())
                                .fixedSize()
                            if compact {
                                badge.padding(.horizontal, 2).background(.regularMaterial, in: Capsule())
                            } else {
                                badge.offset(x: 18)
                            }
                        }
                    }
                if !compact {
                    Text(title).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                }
            }
            .frame(maxWidth: compact ? nil : .infinity, minHeight: compact ? nil : 40)
            .contentShape(Rectangle())
        }
        .modifier(DestinationStyle(compact: compact, active: active, running: running))
        .help(value.isEmpty ? help : "\(help) — \(value)")
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    /// Compact copies sit beside the title bar's own buttons, so they share its style;
    /// the labelled sidebar copies keep the sidebar's.
    private struct DestinationStyle: ViewModifier {
        let compact: Bool
        let active: Bool
        let running: Bool

        func body(content: Content) -> some View {
            if compact {
                content.buttonStyle(PCodeTitleBarButtonStyle(active: active, accented: running))
            } else {
                content
                    .foregroundStyle(active || running ? Color.accentColor : Color.primary.opacity(0.78))
                    .buttonStyle(PCodeChromeToggleStyle(active: active))
            }
        }
    }
}

/// Back-to-Sessions header shown at the top of the left sidebar while viewing the full Browser.
struct PCodeBrowserSidebarHeader: View {
    @ObservedObject var workspace: PCodeWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var accessibilityText: String {
        workspace.unreadCount > 0
            ? "Back to Sessions, \(PCodeUnread.countDescription(workspace.unreadCount))"
            : "Back to Sessions"
    }

    var body: some View {
        Button { workspace.dismissGlobalBrowser() } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovering ? Color.primary : Color.secondary)
                    .offset(x: (!reduceMotion && hovering) ? -1.5 : 0)
                Text("Sessions")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(hovering ? Color.primary : Color.primary.opacity(0.84))
                Spacer(minLength: 4)
                if let badge = PCodeUnread.badgeLabel(workspace.unreadCount) {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(BackRowButtonStyle(hovering: $hovering, reduceMotion: reduceMotion))
        .help(PCodeShortcutAction.toggleGlobalBrowser.help("Back to Sessions"))
        .accessibilityLabel(accessibilityText)
    }

    private struct BackRowButtonStyle: ButtonStyle {
        @Binding var hovering: Bool
        let reduceMotion: Bool

        func makeBody(configuration: Configuration) -> some View {
            let active = hovering || configuration.isPressed
            return configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.13 : (hovering ? 0.07 : 0)))
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
        }
    }
}

/// The pane's boot cover. A resumed session's is sized like the dock card, from
/// the same cell height and rows the transcript reserves room for, so the two
/// always agree and the card's arrival moves nothing.
private struct PCodePaneStartupOverlay: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var surface: Ghostty.SurfaceView
    @ObservedObject var dock: PCodeDock

    var body: some View {
        let cell = surface.cellSize.height > 0 ? surface.cellSize.height : 18
        PCodeStartupOverlay(
            isReady: pane.isReady,
            label: (pane.projectPath as NSString).lastPathComponent,
            resuming: pane.resuming,
            compactCardHeight: pane.resuming ? PCodeDock.cardHeight(rows: dock.rows, cell: cell) : nil)
    }
}

/// A session: pcode's terminal with everything pcode lays over it, and the bottom shell.
struct PCodeSessionPaneView: View {
    @ObservedObject var pane: PCodeSessionPane
    var showInspector = true
    /// True where the pane has a Session Inspector (either embedded or hoisted by the
    /// workspace) so strip actions like background jobs can jump into it; nil defaults to `showInspector`.
    var canOpenInspector: Bool? = nil
    /// False for a non-interactive snapshot; true for active panes and interactive Peek.
    var interactive = true
    /// Fired on composer/popover interaction when mounted in Peek.
    var onInteract: (() -> Void)? = nil
    /// Optional background override (e.g. Conductor's lifted side-card surface).
    var surfaceBackground: NSColor? = nil
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodeWorkspace) private var workspace
    /// The shell's height, set by dragging its top edge; shared by every session.
    @AppStorage("PCodeWorkspaceShellHeight") private var shellHeight: Double = 200
    @State private var dragStart: Double?
    private static let minShell: CGFloat = 80
    /// pcode's own pane keeps at least this much above the shell.
    private static let minSession: CGFloat = 200

    var body: some View {
        if showInspector {
            PCodeInspectorSplit(pane: pane) {
                paneContent
            }
        } else {
            paneContent
        }
    }

    /// Whether this pane has an inspector that strip actions can open.
    var effectiveCanOpenInspector: Bool { canOpenInspector ?? showInspector }

    private var paneContent: some View {
        GeometryReader { geometry in
            let maxShell = max(Self.minShell, geometry.size.height - Self.minSession)
            VStack(spacing: 0) {
                if interactive, let workspace {
                    PCodeSessionAttentionHost(workspace: workspace, pane: pane)
                }
                ZStack {
                    if let surface = pane.surface {
                        Ghostty.InspectableSurface(surfaceView: surface, isSplit: false)
                        PCodeSurfaceOverlay(surfaceView: surface)
                        PCodePaneStartupOverlay(pane: pane, surface: surface, dock: surface.pcodeDock)
                    } else if let composer = pane.composer {
                        PCodeNativeSessionPaneContent(
                            pane: pane,
                            session: composer,
                            interactive: interactive,
                            canOpenInspector: effectiveCanOpenInspector,
                            onInteract: onInteract,
                            surfaceBackground: surfaceBackground)
                    }
                }
                if pane.shellVisible, let shell = pane.shell {
                    handle(maxShell: maxShell)
                    Ghostty.SurfaceWrapper(surfaceView: shell, isSplit: false)
                        .id(ObjectIdentifier(shell))
                        .frame(height: min(maxShell, max(Self.minShell, shellHeight)))
                }
            }
        }
    }

    /// The shell's top edge: a hairline to see, a taller strip to drag.
    private func handle(maxShell: CGFloat) -> some View {
        Rectangle()
            .fill(ghostty.config.splitDividerColor)
            .frame(height: 1)
            .overlay(
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .backport.pointerStyle(.resizeUpDown)
                    .onHover { inside in
                        if #available(macOS 15, *) { return }
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(coordinateSpace: .global)
                            .onChanged { gesture in
                                let start = dragStart ?? shellHeight
                                dragStart = start
                                shellHeight = min(maxShell, max(Self.minShell, start - gesture.translation.height))
                            }
                            .onEnded { _ in dragStart = nil }
                    )
            )
            .zIndex(1)
    }
}

enum PCodeDestinationLayout {
    static let toggleWidth: CGFloat = PCodeChromeStyle.titleBarIconWidth
    static let dividerWidth: CGFloat = PCodeChromeStyle.titleBarDividerWidth

    static func sidebarVisible(autoHide: Bool, revealed: Bool) -> Bool {
        !autoHide || revealed
    }

    static func compactWidth(sidebarVisible: Bool, boardEnabled: Bool) -> CGFloat {
        sidebarVisible ? 0 : toggleWidth * (boardEnabled ? 3 : 2) + dividerWidth
    }
}

/// Tells the main session's transcript when workspace-level surfaces cover its text (an
/// overlay Conductor with its scrim, Peek over the detail area, or full-window modal overlays
/// like the directory picker and Quick Add Task), so it pauses following the bottom. A split
/// Conductor and the Usage card sit beside or above the text and don't.
private struct PCodeDetailCoverage: ViewModifier {
    @ObservedObject var peek: PCodePeekController
    let coveredByPanel: Bool

    func body(content: Content) -> some View {
        content.environment(\.pcodeDetailCovered, coveredByPanel || peek.isShowing)
    }
}
