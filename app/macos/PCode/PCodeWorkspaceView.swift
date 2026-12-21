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
    static let rowStatusGap: CGFloat = 5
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

    /// How session search sits beside the session: `panelWidth` wide, and either pushing
    /// the session over (`reflows`) or floating over its left edge behind a scrim.
    struct SearchPresentation: Equatable {
        let panelWidth: CGFloat
        let reflows: Bool
    }

    @MainActor
    static func searchPresentation(
        sidebarWidth: CGFloat, totalWidth: CGFloat, layout: PCodeSpaceLayout = .init(),
        fraction: CGFloat = 0.5, alongside: Bool = false
    ) -> SearchPresentation {
        let width = searchWidth(sidebarWidth, totalWidth: totalWidth)
        // Don't turn a split Inspector, Conductor or side chat into an overlay just by
        // searching. Measure the Sessions space, not the entire area right of the sidebar.
        let detail = totalWidth - width - PCodeChromeStyle.panelOuterInset
        var available = detail
        if layout.visible.contains(.sessions) {
            available = layout.width(of: .sessions, in: detail, fraction: fraction)
            if alongside && !layout.isSplit { available = (available - 1) / 2 }
        } else if layout.isSplit, let right = layout.right {
            // Without a session, protect both spaces (especially a running terminal).
            available = min(layout.width(of: layout.left, in: detail, fraction: fraction),
                            layout.width(of: right, in: detail, fraction: fraction))
        }
        let required = max(PCodeInspectorState.splitMinContainerWidth,
                           PCodeConductorLayout.splitThreshold, PCodeBtwSideChatLayout.splitThreshold)
        return SearchPresentation(panelWidth: width, reflows: width <= sidebarWidth || available >= required)
    }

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

    /// Back/Forward, Next/Previous Unread, Browser History and Insert File are caught by
    /// the navigation monitor, their menu items, or the composer instead.
    static let actions: [PCodeShortcutAction] = [
        .showSessions, .showBrowser, .showTerminal, .splitSessions, .splitBrowser, .splitTerminal,
        .toggleSpaceSplit, .focusLeftSpace, .focusRightSpace,
        .commandPalette, .toggleShell, .openProject, .openInEditor, .findSession, .forkSession, .reviewChanges,
        .toggleSidebarAutoHide, .toggleInspector, .inspectorFiles, .inspectorActivity, .conversationTree,
        .inspectorBrowser, .findBrowserTab, .toggleGlobalBrowser, .toggleConductor, .quickOpenFile,
        .expandInspector, .modelPicker, .effortUp, .effortDown, .togglePlan, .usage, .toggleUnread,
        .dictate,
    ]

    var body: some View {
        ForEach(Self.actions, id: \.self) { key($0) }
        if boardEnabled {
            key(.showBoard)
            key(.splitBoard)
            key(.toggleBoard)
            key(.quickAddTask)
        }
    }

    private func key(_ action: PCodeShortcutAction) -> some View {
        Button("") { MainActor.assumeIsolated { workspace.performShortcut(action) } }
            .pcodeShortcut(action, store: shortcuts)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct PCodeWorkspaceView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var sidebar: PCodeSidebarAutoHide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// `workspace.sidebarWidth` when the current resize drag began.
    @State private var sidebarDragStart: CGFloat?
    @State private var sidebarHandleHovered = false
    @FocusState private var sidebarHandleFocused: Bool
    @State private var projectSettingsGroup: PCodeProjectGroup?
    @State private var spaceEditor: PCodeSpaceDraft?
    @StateObject private var folderDrag = PCodeSidebarFolderDragState()
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared

    // A plain stack, not NavigationSplitView, and no toolbar: on macOS 26+
    // those lay glass (blur sampled every frame) over the terminal, which is
    // a scroll view, and make the window composite translucent layers.
    var body: some View {
        VStack(spacing: 0) {
            PCodeWindowTitleBar(workspace: workspace, sidebar: sidebar)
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
                .background {
                    // Its own anchor: one view can't present two `.sheet(item:)`s.
                    Color.clear.sheet(
                        item: $workspace.commandPalette,
                        onDismiss: { MainActor.assumeIsolated { workspace.runPendingCommandPaletteAction() } }
                    ) { _ in
                        PCodeCommandPaletteView(
                            buildSources: { workspace.commandPaletteSources() },
                            onAction: { workspace.performCommandPaletteAction($0) },
                            dismiss: { workspace.commandPalette = nil })
                    }
                }
                .zIndex(10)
            ZStack(alignment: .top) {
                GeometryReader { geometry in
                    let totalWidth = geometry.size.width
                    let sidebarWidth = workspace.effectiveSidebarWidth(in: totalWidth)
                    // Search widens the sidebar to give result snippets room. With space to
                    // spare the session moves over; otherwise search floats over its left
                    // edge behind a scrim that dismisses it, so it reads as temporary.
                    let search = workspace.sessionSearchActive
                        ? PCodeSidebarLayout.searchPresentation(
                            sidebarWidth: sidebarWidth, totalWidth: totalWidth,
                            layout: workspace.spaceLayout, fraction: workspace.spaceFraction,
                            alongside: workspace.alongsideID != nil)
                        : PCodeSidebarLayout.SearchPresentation(panelWidth: sidebarWidth, reflows: true)
                    let panelWidth = search.panelWidth
                    let sidebarVisible = sidebar.visible
                    let searchFloats = sidebarVisible && !search.reflows
                    let detailLeadingInset: CGFloat = sidebarVisible
                        ? (search.reflows ? panelWidth : sidebarWidth)
                        : PCodeChromeStyle.panelOuterInset
                    let frameBackground = PCodeChromeStyle.frameBackground(
                        for: NSColor(surfaceColors.background)
                    )
                    ZStack(alignment: .leading) {
                        // Snap detailPane straight to its target width/position so transcript
                        // reflow and terminal resize happen once instead of jumping through
                        // intermediate widths while the sidebar animates.
                        detailPane
                            .environment(\.pcodeDetailCovered, searchFloats)
                            .modifier(PCodeNavigationTransition(workspace: workspace))
                            .padding(.trailing, PCodeChromeStyle.panelOuterInset)
                            // Outside the navigation clip so the drawer reaches the window edge.
                            .overlay {
                                GeometryReader { proxy in
                                    PCodeUsageCardHost(
                                        workspace: workspace,
                                        pane: workspace.selectedPane,
                                        detailSize: proxy.size,
                                        conductorVisible: workspace.conductor.isDockedVisible
                                    )
                                }
                                if PCodeWorkspaceController.existing?.workspace === workspace {
                                    PCodeInAppNotificationOverlay(watcher: workspace.notificationWatcher)
                                        .padding(.trailing, PCodeChromeStyle.panelOuterInset)
                                }
                            }
                            .padding(.leading, detailLeadingInset)
                            .padding(.bottom, PCodeChromeStyle.panelOuterInset)

                        ZStack {
                            if searchFloats {
                                PCodeSessionSearchScrim(peek: workspace.peekTargetMirror) { workspace.endSessionSearch() }
                                    .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.leading, panelWidth)
                        .allowsHitTesting(searchFloats)
                        .animation(PCodeMotion.panel(reduceMotion: reduceMotion), value: searchFloats)
                        .zIndex(1)

                        ZStack(alignment: .leading) {
                            if sidebarVisible {
                                PCodeSidebarHost(
                                    workspace: workspace,
                                    ghostty: ghostty,
                                    folderDrag: folderDrag,
                                    spaceEditor: $spaceEditor,
                                    onEditProjectSettings: { projectSettingsGroup = $0 }
                                )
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
                                sidebar.scheduleHideIfPointerOutside()
                            } else {
                                sidebar.isDropTargeted = false
                                folderDrag.end()
                                workspace.peek.clearHoverAndUnpinned()
                            }
                        }

                        // A search result can be previewed from *any* space. Keep it above
                        // the floating sidebar and out of individual panes' clipping rects.
                        if workspace.sessionSearchActive {
                            let preview = PCodePeekOverlay.searchLayout(totalWidth: totalWidth, panelWidth: panelWidth)
                            peekOverlay(sideInset: preview.sideInset)
                                .padding(.leading, preview.leading)
                                .padding(.trailing, PCodeChromeStyle.panelOuterInset)
                                .padding(.bottom, PCodeChromeStyle.panelOuterInset)
                                .zIndex(3)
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
                                    sidebar.isResizing = true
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
                                    sidebar.isResizing = false
                                    sidebar.scheduleHideIfPointerOutside()
                                }
                            )
                            .frame(width: 11)
                            .modifier(PCodeDividerControls(
                                label: "Sidebar divider", size: sidebarWidth,
                                action: { workspace.resetSidebarWidth() },
                                resize: { workspace.sidebarWidth = PCodeSidebarLayout.clampedWidth($0, totalWidth: totalWidth) }
                            ))
                            .focused($sidebarHandleFocused)
                            .onChange(of: sidebarHandleFocused) { _, focused in sidebar.dividerFocused = focused }
                            .onDisappear { sidebar.dividerFocused = false }
                            .overlay {
                                PCodeResizeGrip(hovered: sidebarHandleHovered || sidebarHandleFocused, dragging: sidebarDragStart != nil)
                            }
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
                workspace?.sidebar.isDraggingFolder = dragging
            }
            workspace.peek.startMonitoring()
            sidebar.startMonitoring()
        }
        .onDisappear {
            folderDrag.end()
            folderDrag.onDraggingChanged = nil
            workspace.peek.stopMonitoring()
            sidebar.stopMonitoring()
        }
        .onReceive(NotificationCenter.default.publisher(for: PCodeSpaceMenu.showEditor, object: workspace)) { note in
            spaceEditor = note.userInfo?["draft"] as? PCodeSpaceDraft
        }
        // Anchor outside the auto-hiding sidebar so moving to the sheet can't dismiss it.
        .sheet(item: $spaceEditor) { draft in
            PCodeSpaceEditor(workspace: workspace, draft: draft)
        }
        .sheet(item: $projectSettingsGroup) { group in
            PCodeProjectSettingsSheet(
                projectName: group.name,
                projectPath: group.path,
                onDismiss: { projectSettingsGroup = nil }
            )
        }
        .sheet(item: $workspace.inProgressTarget) { target in
            PCodeInProgressView(workspace: workspace, pane: target.pane, sessionID: target.id)
                .pcodeGhostty(ghostty)
        }
        .sheet(item: $workspace.reviewTarget) { target in
            PCodeReviewView(workspace: workspace, sessionID: target.id)
                .pcodeGhostty(ghostty)
        }
        .sheet(item: $workspace.editingTask) { target in
            PCodeTaskDetailSheet(
                workspace: workspace,
                projectPath: target.projectPath,
                task: target.task,
                startInEditMode: target.startInEditMode,
                onDismiss: { workspace.editingTask = nil }
            )
            .pcodeGhostty(ghostty)
        }
        .sheet(item: $workspace.editingSchedule) { target in
            PCodeScheduleSheet(workspace: workspace, target: target) { workspace.editingSchedule = nil }
        }
        .sheet(isPresented: $workspace.showingArchivedSessions) {
            PCodeArchivedSessionsSheet(workspace: workspace)
        }
    }

    private var detailPane: some View {
        PCodeSpacePanes(workspace: workspace) { space in
            switch space {
            case .sessions: sessionsPane
            case .terminal:
                if let pane = workspace.terminalPane {
                    PCodeTerminalSpace(workspace: workspace, pane: pane)
                        .id(pane.id)
                        .pcodeInsetPanel(background: surfaceColors.background,
                                         isDark: !NSColor(surfaceColors.background).isLightColor)
                } else {
                    Text("Open a session to use its terminal.").foregroundStyle(.secondary)
                }
            case .board:
                PCodeBoardView(filter: workspace.boardFilter, workspace: workspace)
                    .pcodeInsetPanel(background: surfaceColors.background,
                                     isDark: !NSColor(surfaceColors.background).isLightColor)
            case .browser:
                PCodeGlobalBrowserView(workspace: workspace, sidebar: sidebar, store: workspace.displayedBrowserStore)
                    .pcodeInsetPanel(background: surfaceColors.background,
                                     isDark: !NSColor(surfaceColors.background).isLightColor)
            }
        }
    }

    private func peekOverlay(
        sideInset: CGFloat = PCodePeekOverlay.cardSideInset, trailingReserve: CGFloat = 0
    ) -> some View {
        PCodePeekOverlay(
            workspace: workspace, peek: workspace.peek, sideInset: sideInset,
            trailingReserve: trailingReserve,
            resolveLivePane: { paneID in
                guard paneID != workspace.selected, paneID != workspace.alongsideID else { return nil }
                return workspace.panes.first { $0.id == paneID && workspace.otherOwner(of: $0) == nil }
            },
            onForkFromTurn: { target, turnID, turnNumber, excerpt in
                MainActor.assumeIsolated {
                    workspace.presentForkSheet(
                        forPeek: target, turnID: turnID, turnNumber: turnNumber, promptExcerpt: excerpt)
                }
            },
            onWakeAndInteract: { target, action in workspace.wakePeekTarget(target, action: action) },
            onOpen: { workspace.openPeekTarget($0) }
        )
    }

    private var sessionsPane: some View {
        GeometryReader { proxy in
            let totalWidth = proxy.size.width
            let conductorVisible = workspace.conductor.isDockedVisible
            let conductorUseOverlay = PCodeConductorLayout.shouldUseOverlay(totalWidth: totalWidth)
            let conductorIsSplit = conductorVisible && !conductorUseOverlay
            let conductorIsOverlay = conductorVisible && conductorUseOverlay
            // Size and style the card from the layout mode alone (not ANDed with visibility),
            // so a closing overlay card keeps its width and shadow while it slides out.
            let conductorCardWidth = PCodeConductorLayout.cardWidth(
                in: totalWidth,
                fraction: workspace.conductor.widthFraction,
                isOverlay: conductorUseOverlay
            )

            let panelIsDark = !NSColor(surfaceColors.background).isLightColor
            let suppressInspector = conductorVisible || (workspace.spaceLayout.isSplit && totalWidth < 700)

            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    ZStack {
                        if let pane = workspace.selectedPane {
                            // Keep `PCodeInspectorSplit` outside `.id(pane.id)` and completely unwrapped at
                            // rest so Metal surfaces, transcript scroll views, and WKWebView pay zero mask/
                            // shadow compositor overhead. Scope the transient Peek -> Active reveal strictly
                            // to the main session pane so it never sweeps across the right inspector/activity panel.
                            PCodeInspectorSplit(pane: pane, suppressInspector: suppressInspector) {
                                ZStack {
                                    PCodeSessionPaneView(pane: pane, showInspector: false, canOpenInspector: true)
                                        .environment(\.pcodeWorkspace, workspace)
                                        .id(pane.id)

                                    if let activePromotion = workspace.peekPromotion, activePromotion.matches(pane: pane) {
                                        let bgNSColor = NSColor(surfaceColors.background)
                                        let leftPaneWidth = conductorIsSplit
                                            ? max(1, totalWidth - PCodeConductorLayout.reservedSplitWidth(cardWidth: conductorCardWidth))
                                            : totalWidth
                                        PCodePeekRevealOverlay(
                                            token: activePromotion.token,
                                            // Where the card was laid out: clear of the then-selected
                                            // session's split Inspector.
                                            detailWidth: max(1, leftPaneWidth - activePromotion.cardTrailingReserve),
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
                                    background: surfaceColors.background,
                                    isDark: panelIsDark
                                )
                        }

                        if !workspace.sessionSearchActive {
                            // Center floating Peek cards on the session, not on its split Inspector.
                            PCodeInspectorReserveReader(
                                inspectorState: workspace.selectedPane?.inspectorState,
                                suppressInspector: suppressInspector,
                                onReserveChange: { workspace.peek.cardTrailingReserve = $0 }
                            ) { peekOverlay(trailingReserve: $0) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !workspace.spaceLayout.isSplit, let side = workspace.alongsidePane {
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

/// Passes `content` the trailing width the selected session's split Inspector takes from
/// this container (0 without one), tracking the Inspector as it opens, closes and resizes.
/// Watches only the three inputs that decide the column, not the whole (busy) Inspector
/// state, and keeps one structure with or without a pane so `content` never remounts.
private struct PCodeInspectorReserveReader<Content: View>: View {
    let inspectorState: PCodeInspectorState?
    let suppressInspector: Bool
    /// Told the current reserve, for state that must outlive this layout (Peek promotion).
    var onReserveChange: (CGFloat) -> Void = { _ in }
    @ViewBuilder let content: (CGFloat) -> Content

    private struct Inputs: Equatable {
        var isOpen = false
        var isExpanded = false
        var splitFraction: CGFloat = 0
    }

    @State private var inputs = Inputs()

    private var inputsPublisher: AnyPublisher<Inputs, Never> {
        guard let state = inspectorState else { return Just(Inputs()).eraseToAnyPublisher() }
        return Publishers.CombineLatest3(state.$isOpen, state.$isExpanded, state.$splitFraction)
            .map { Inputs(isOpen: $0, isExpanded: $1, splitFraction: $2) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var body: some View {
        GeometryReader { proxy in
            let reserve = PCodeInspectorSplit<EmptyView>.reservedSplitWidth(
                isOpen: inputs.isOpen, isExpanded: inputs.isExpanded, splitFraction: inputs.splitFraction,
                in: max(1, proxy.size.width), suppressInspector: suppressInspector)
            content(reserve)
                .onAppear { onReserveChange(reserve) }
                .onChange(of: reserve) { onReserveChange($0) }
        }
        .onReceive(inputsPublisher) { if inputs != $0 { inputs = $0 } }
        .onDisappear { onReserveChange(0) }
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
    @Binding var spaceEditor: PCodeSpaceDraft?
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
            spaceEditor: $spaceEditor,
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
    @Binding var spaceEditor: PCodeSpaceDraft?
    let onEditProjectSettings: (PCodeProjectGroup) -> Void

    var body: some View {
        PCodeWindowVisibilityReader(
            visibility: workspace.windowVisibility,
            content: PCodeSidebarView(
                workspace: workspace,
                folderHeights: workspace.folderHeights,
                folderDrag: folderDrag,
                spaceEditor: $spaceEditor,
                onEditProjectSettings: onEditProjectSettings
            )
            .pcodeGhostty(ghostty)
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
            label: PCodeProjectGroup.displayName(
                forPath: pane.projectPath,
                profileName: { PCodeProfileStore.shared.profile(id: $0)?.name }),
            resuming: pane.resuming,
            compactCardHeight: pane.resuming ? PCodeDock.cardHeight(rows: dock.rows, cell: cell) : nil)
    }
}

private struct PCodeTerminalSpace: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                let sessionName = pane.title.isEmpty ? pane.directory : pane.title
                PCodeShellTabStrip(pane: pane, shells: pane.shells, activeShell: pane.shell, workspace: workspace) {
                    Text(sessionName)
                        .lineLimit(1).truncationMode(.middle).help(pane.directory)
                }
                // With several tabs the session's name gives way to them; keep it on hover.
                .help(pane.shells.count > 1 ? sessionName : "")
                let pinned = workspace.pinnedTerminalID == pane.id
                Button {
                    workspace.pinnedTerminalID = pinned ? nil : pane.id
                } label: { Image(systemName: pinned ? "pin.fill" : "pin") }
                .help(pinned ? "Follow the selected session" : "Keep this terminal when switching sessions")
                Button { workspace.dockTerminal() } label: { Image(systemName: "rectangle.bottomthird.inset.filled") }
                    .help("Move terminal below its session")
                let closeLabel = workspace.spaceLayout.isSplit ? "Close terminal split" : "Close terminal"
                Button { workspace.closeTerminalSpace() } label: { Image(systemName: "xmark") }
                    .help(closeLabel)
                    .accessibilityLabel(closeLabel)
            }
            .font(.system(size: 12, weight: .medium)).buttonStyle(.borderless)
            .padding(.horizontal, 10).frame(height: 28)
            Divider()
            if let shell = pane.shell {
                Ghostty.SurfaceWrapper(surfaceView: shell, isSplit: false)
                    .id(ObjectIdentifier(shell))
                    .modifier(PCodeShellInset())
                    .onAppear { focusShell() }
                    .onChange(of: workspace.spaceLayout.focused) { _ in focusShell() }
            } else {
                Spacer()
            }
        }
        .onAppear {
            workspace.ensureShell(for: pane)
            workspace.syncOcclusion()
        }
    }

    private func focusShell() {
        DispatchQueue.main.async {
            guard workspace.spaceLayout.focused == .terminal, workspace.terminalPane === pane,
                  let shell = pane.shell else { return }
            Ghostty.moveFocus(to: shell)
        }
    }
}

/// Inner inset around a shell terminal (Terminal space and bottom drawer) so its text lines
/// up with the header's 10pt inset (with Ghostty's own `window-padding-x`) instead of running
/// into the card's edges. The inset is filled with the terminal's background.
private struct PCodeShellInset: ViewModifier {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    func body(content: Content) -> some View {
        content
            .padding(PCodeShellDrawerLayout.surfaceInset)
            .background(surfaceColors.background.opacity(surfaceColors.backgroundOpacity))
    }
}

enum PCodeShellDrawerLayout {
    /// Padding between a shell's header/card edges and its terminal grid.
    static let surfaceInset = EdgeInsets(top: 4, leading: 8, bottom: 6, trailing: 4)
    static let headerHeight: CGFloat = 28
    static let minTerminalHeight: CGFloat = 80
    static let minShell: CGFloat = headerHeight + minTerminalHeight
    static let minSession: CGFloat = 200

    static func effectivePath(pwd: String?, fallback: String) -> String {
        if let pwd {
            let trimmed = pwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return PCodeWorkspace.normalizePath(trimmed)
            }
        }
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedFallback.isEmpty ? "" : PCodeWorkspace.normalizePath(trimmedFallback)
    }

    static func displayPath(pwd: String?, fallback: String) -> String {
        PCodeWorkspace.abbreviatePath(effectivePath(pwd: pwd, fallback: fallback))
    }

    static func clampedHeight(
        requested: CGFloat,
        totalHeight: CGFloat,
        minShell: CGFloat = Self.minShell,
        minSession: CGFloat = Self.minSession
    ) -> CGFloat {
        let available = max(0, totalHeight - minSession)
        return min(available, max(minShell, requested))
    }
}

/// The title area of a shell header. With one tab it shows `single` (the header's usual
/// title); with more it becomes a row of compact tabs, so tabs cost no extra height.
/// A trailing `+` opens another tab when `workspace` is set (interactive headers only).
/// Takes the tabs as values, not by observing `pane`, so a streaming turn doesn't redraw it.
struct PCodeShellTabStrip<Single: View>: View {
    let pane: PCodeSessionPane
    let shells: [Ghostty.SurfaceView]
    let activeShell: Ghostty.SurfaceView?
    let workspace: PCodeWorkspace?
    @ViewBuilder let single: () -> Single

    var body: some View {
        HStack(spacing: 4) {
            if shells.count > 1 {
                // Sized to the tabs while they fit, so `+` sits right after them; scrolls past that.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        tabs
                        newTabButton
                    }
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                tabs
                                newTabButton
                            }
                        }
                        .onChange(of: activeShell?.id) { id in
                            guard let id else { return }
                            proxy.scrollTo(id)
                        }
                    }
                }
            } else {
                single()
                newTabButton
            }
            Spacer(minLength: 0)
        }
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(shells, id: \.id) { shell in
                PCodeShellTab(
                    shell: shell,
                    fallback: pane.directory,
                    active: shell === activeShell,
                    onSelect: { workspace?.selectShellTab(shell, for: pane) },
                    onClose: workspace.map { workspace in { workspace.closeShellTab(shell) } }
                )
                .id(shell.id)
            }
        }
    }

    @ViewBuilder private var newTabButton: some View {
        if let workspace {
            Button {
                workspace.newShellTab(for: pane)
            } label: {
                Image(systemName: "plus")
            }
            .help("New terminal tab")
            .accessibilityLabel("New terminal tab")
        }
    }
}

/// One shell tab: the terminal's title (else its directory's name) and, on hover or when
/// active, a close button.
struct PCodeShellTab: View {
    @ObservedObject var shell: Ghostty.SurfaceView
    let fallback: String
    let active: Bool
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @State private var hovering = false

    /// Longest label a tab shows; longer titles lose their middle. Tabs size to their text,
    /// so this caps them by characters rather than by a frame (which would stretch short ones).
    static let maxLabelLength = 24

    static func label(title: String, pwd: String?, fallback: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return truncatedMiddle(trimmed) }
        let path = PCodeShellDrawerLayout.effectivePath(pwd: pwd, fallback: fallback)
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "Shell" : truncatedMiddle(name)
    }

    static func truncatedMiddle(_ text: String, limit: Int = maxLabelLength) -> String {
        guard text.count > limit else { return text }
        let keep = limit - 1
        return String(text.prefix(keep - keep / 2)) + "…" + String(text.suffix(keep / 2))
    }

    var body: some View {
        let label = Self.label(title: shell.title, pwd: shell.pwd, fallback: fallback)
        HStack(spacing: 3) {
            Button(action: onSelect) {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(active ? .primary : .secondary)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle())
                }
                .opacity(hovering || active ? 1 : 0)
                .help("Close tab")
                .accessibilityLabel("Close tab")
            }
        }
        .padding(.leading, 7)
        .padding(.trailing, onClose == nil ? 7 : 4)
        .frame(height: 20)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(active ? 0.12 : (hovering ? 0.06 : 0)))
        )
        .onHover { hovering = $0 }
        .help(PCodeShellDrawerLayout.effectivePath(pwd: shell.pwd, fallback: fallback))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Isolated header for the bottom-docked terminal drawer so `shell.pwd`
/// updates never re-render the parent session transcript or composer.
private struct PCodeShellDrawerHeader: View {
    let pane: PCodeSessionPane
    @ObservedObject var shell: Ghostty.SurfaceView
    /// All of the pane's shell tabs; `shell` is the active one.
    let shells: [Ghostty.SurfaceView]
    let interactive: Bool
    let workspace: PCodeWorkspace?

    var body: some View {
        let effectivePath = PCodeShellDrawerLayout.effectivePath(pwd: shell.pwd, fallback: pane.directory)
        let displayPath = PCodeWorkspace.abbreviatePath(effectivePath)
        HStack {
            PCodeShellTabStrip(
                pane: pane, shells: shells, activeShell: shell, workspace: interactive ? workspace : nil
            ) {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                        .foregroundStyle(.secondary)
                    Text(displayPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(effectivePath)
            }
            if interactive {
                if let workspace {
                    Button {
                        workspace.undockTerminal(from: pane)
                    } label: {
                        Image(systemName: "rectangle.righthalf.inset.filled")
                    }
                    .help("Move terminal to side split")
                    .accessibilityLabel("Move terminal to side split")
                }
                Button {
                    if let workspace {
                        workspace.hideShell(for: pane)
                    } else {
                        pane.shellVisible = false
                    }
                } label: {
                    Image(systemName: "xmark")
                }
                .help("Hide terminal")
                .accessibilityLabel("Hide terminal")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: PCodeShellDrawerLayout.headerHeight)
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
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.pcodeWorkspace) private var workspace
    /// The shell's height, set by dragging its top edge; shared by every session.
    @AppStorage("PCodeWorkspaceShellHeight") private var shellHeight: Double = 200
    @State private var dragStart: Double?
    private static let minShell: CGFloat = PCodeShellDrawerLayout.minShell
    /// pcode's own pane keeps at least this much above the shell.
    private static let minSession: CGFloat = PCodeShellDrawerLayout.minSession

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
            let shellChromeHeight: CGFloat = (pane.shellVisible && pane.shell != nil)
                ? PCodeShellDrawerLayout.clampedHeight(
                    requested: CGFloat(shellHeight),
                    totalHeight: geometry.size.height,
                    minShell: Self.minShell,
                    minSession: Self.minSession
                ) + 1
                : 0
            VStack(spacing: 0) {
                // A session's own pane draws the banner itself, with its transcript
                // (`PCodeNativeSessionPaneContent`).
                if interactive, let workspace, !PCodeSessionResultPlacement.applies(
                    interactive: interactive, isConductor: pane.composer?.isConductor ?? true,
                    inPeek: onInteract != nil, isBlank: pane.isBlank)
                {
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
                            agentUI: pane.activeAgentsUI,
                            interactive: interactive,
                            canOpenInspector: effectiveCanOpenInspector,
                            onInteract: onInteract,
                            surfaceBackground: surfaceBackground)
                    }
                }
                if pane.shellVisible, let shell = pane.shell {
                    let clampedHeight = PCodeShellDrawerLayout.clampedHeight(
                        requested: CGFloat(shellHeight),
                        totalHeight: geometry.size.height,
                        minShell: Self.minShell,
                        minSession: Self.minSession
                    )
                    handle(totalHeight: geometry.size.height, clampedHeight: clampedHeight)
                    VStack(spacing: 0) {
                        PCodeShellDrawerHeader(
                            pane: pane,
                            shell: shell,
                            shells: pane.shells,
                            interactive: interactive,
                            workspace: workspace
                        )
                        Divider()
                        Ghostty.SurfaceWrapper(surfaceView: shell, isSplit: false)
                            .id(ObjectIdentifier(shell))
                            .modifier(PCodeShellInset())
                    }
                    .frame(height: clampedHeight)
                    .clipped()
                }
            }
            .transformPreference(PCodeInspectorOverlayBottomInsetKey.self) { value in
                if pane.composer != nil && shellChromeHeight > 0 {
                    value += shellChromeHeight
                }
            }
        }
    }

    /// The shell's top edge: a hairline to see, a taller strip to drag.
    /// Aligned to the bottom so the hit strip extends upward above the hairline
    /// and never steals clicks from the drawer header buttons below.
    private func handle(totalHeight: CGFloat, clampedHeight: CGFloat) -> some View {
        Rectangle()
            .fill(surfaceColors.divider)
            .frame(height: 1)
            .overlay(alignment: .bottom) {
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
                                let start = dragStart ?? Double(clampedHeight)
                                let next = PCodeShellDrawerLayout.clampedHeight(
                                    requested: CGFloat(start) - gesture.translation.height,
                                    totalHeight: totalHeight,
                                    minShell: Self.minShell,
                                    minSession: Self.minSession
                                )
                                if dragStart == nil, next == clampedHeight { return }
                                dragStart = start
                                shellHeight = Double(next)
                            }
                            .onEnded { _ in dragStart = nil }
                    )
            }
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
        sidebarVisible ? 0 : toggleWidth * CGFloat(PCodeSurface.available(boardEnabled: boardEnabled).count) + dividerWidth
    }
}

/// Tells the main session's transcript when workspace-level surfaces cover its text (an
/// overlay Conductor with its scrim, Peek over the detail area, or full-window modal overlays
/// like the directory picker and Quick Add Task), so it pauses following the bottom. A split
/// Conductor and the Usage card sit beside or above the text and don't.
private struct PCodeDetailCoverage: ViewModifier {
    @ObservedObject var peek: PCodePeekController
    @Environment(\.pcodeDetailCovered) private var coveredBySearch
    let coveredByPanel: Bool

    func body(content: Content) -> some View {
        content.environment(\.pcodeDetailCovered, coveredBySearch || coveredByPanel || peek.isShowing)
    }
}
