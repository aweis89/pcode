import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Pure geometry helpers for the workspace sidebar's width bounds and auto-hide hit zones.
enum SidebarLayout {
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
        sidebarWidth: CGFloat, totalWidth: CGFloat, layout: SpaceLayout = .init(),
        fraction: CGFloat = 0.5, sessionColumns: Int = 1
    ) -> SearchPresentation {
        let width = searchWidth(sidebarWidth, totalWidth: totalWidth)
        // Don't turn a split Inspector, Conductor or side chat into an overlay just by
        // searching. Measure the Sessions space, not the entire area right of the sidebar.
        let detail = totalWidth - width - ChromeStyle.panelOuterInset
        var available = detail
        if layout.visible.contains(.sessions) {
            available = layout.width(of: .sessions, in: detail, fraction: fraction)
            available /= CGFloat(max(1, sessionColumns))
        } else if layout.isSplit, let right = layout.right {
            // Without a session, protect both spaces (especially a running terminal).
            available = min(layout.width(of: layout.left, in: detail, fraction: fraction),
                            layout.width(of: right, in: detail, fraction: fraction))
        }
        let required = max(InspectorState.splitMinContainerWidth,
                           ConductorLayout.splitThreshold, BtwSideChatLayout.splitThreshold)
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

/// The workspace's app-wide shortcuts as hidden buttons, each on its `ShortcutStore`
/// chord. Several also back a menu item, whose key equivalent alone misses the chord once
/// the composer has the keyboard.
struct WorkspaceShortcutKeys: View {
    let onAction: (ShortcutAction) -> Void
    let boardEnabled: Bool
    let terminalOffered: Bool
    @ObservedObject var shortcuts: ShortcutStore

    init(
        workspace: Workspace,
        boardEnabled: Bool,
        terminalOffered: Bool,
        shortcuts: ShortcutStore = .shared
    ) {
        self.onAction = { action in MainActor.assumeIsolated { workspace.performShortcut(action) } }
        self.boardEnabled = boardEnabled
        self.terminalOffered = terminalOffered
        self.shortcuts = shortcuts
    }

    init(
        boardEnabled: Bool,
        terminalOffered: Bool,
        shortcuts: ShortcutStore,
        onAction: @escaping (ShortcutAction) -> Void
    ) {
        self.onAction = onAction
        self.boardEnabled = boardEnabled
        self.terminalOffered = terminalOffered
        self.shortcuts = shortcuts
    }

    /// Back/Forward, Next/Previous Unread, and Insert File are caught by
    /// the navigation monitor, their menu items, or the composer instead.
    static let actions: [ShortcutAction] = [
        .showSessions, .splitSessions,
        .toggleSpaceSplit, .focusLeftSpace, .focusRightSpace,
        .rotateSplits, .moveSplitLeft, .moveSplitRight, .zoomSplit,
        .commandPalette, .toggleShell, .openProject, .openInEditor, .findSession, .forkSession, .showForks, .sessionInfo, .reviewChanges,
        .toggleSidebarAutoHide, .toggleInspector, .inspectorFiles, .inspectorActivity, .inspectorApps, .toggleLiveBrowser, .conversationTree,
        .previousAgent, .nextAgent, .toggleConductor, .quickOpenFile,
        .expandInspector, .modelPicker, .effortUp, .effortDown, .toggleThinking, .togglePlan, .usage, .toggleUnread,
        .dictate,
    ]

    var body: some View {
        ZStack {
            ForEach(Self.actions, id: \.self) { key($0) }
            // Not while the page can't be shown: the chord may be another action's by then.
            if terminalOffered {
                key(.showTerminal)
                key(.splitTerminal)
            }
            if boardEnabled {
                key(.showBoard)
                key(.splitBoard)
                key(.toggleBoard)
                key(.quickAddTask)
            }
        }
    }

    private func key(_ action: ShortcutAction) -> some View {
        Button("") {
            MainActor.assumeIsolated {
                guard shouldPerform(action) else { return }
                onAction(action)
            }
        }
        .pcodeShortcut(action, store: shortcuts)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @MainActor
    private func shouldPerform(_ action: ShortcutAction) -> Bool {
        guard let shortcut = shortcuts.shortcut(for: action) else { return false }
        guard NSApp.isActive, NSApp.keyWindow != nil else { return true }
        return shortcut.allowsActionDispatch(for: NSApp.currentEvent)
    }
}

/// What the title bar lines up with below it, and whether the sidebar is there.
private struct TitleAnchors: Equatable {
    let cardMinX: CGFloat
    let span: SessionTitles.Span?
    let sidebarOpen: Bool
}

private struct SidebarSlidingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The sidebar is sliding, which changes the content card's width on every frame.
    var pcodeSidebarSliding: Bool {
        get { self[SidebarSlidingKey.self] }
        set { self[SidebarSlidingKey.self] = newValue }
    }
}

/// Keeps a terminal at its old width until the sidebar has stopped, then resizes it once.
/// Each resize signals the program inside, and some shells leave a stray prompt line for it.
struct TerminalWidthHold: ViewModifier {
    @Environment(\.pcodeSidebarSliding) private var sliding
    @State private var settledWidth: CGFloat?

    static func width(available: CGFloat, settled: CGFloat?, sliding: Bool) -> CGFloat {
        sliding ? settled ?? available : available
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            content
                .frame(width: Self.width(available: proxy.size.width, settled: settledWidth, sliding: sliding),
                       height: proxy.size.height)
                .onChange(of: proxy.size.width, initial: true) { _, width in
                    if !sliding { settledWidth = width }
                }
                .onChange(of: sliding) { _, sliding in
                    if !sliding { settledWidth = proxy.size.width }
                }
        }
        .clipped()
    }
}

/// Moves a view's left edge frame by frame, on whole pixels so text stays sharp. `inset`
/// takes the room from the view's width; `offset` moves the view as it is. The slide's
/// animation stops here; the view's own animations are left alone.
struct SlidingLeadingEdge: ViewModifier, Animatable {
    private var inset: CGFloat
    private var offset: CGFloat
    /// Where the slide ends, unlike `inset` and `offset`, which step towards it.
    private let end: CGPoint
    @Environment(\.displayScale) private var displayScale

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(inset, offset) }
        set { (inset, offset) = (newValue.first, newValue.second) }
    }

    init(inset: CGFloat = 0, offset: CGFloat = 0) {
        self.inset = inset
        self.offset = offset
        end = CGPoint(x: inset, y: offset)
    }

    static func snapped(_ x: CGFloat, scale: CGFloat) -> CGFloat {
        let scale = max(1, scale)
        return (x * scale).rounded() / scale
    }

    func body(content: Content) -> some View {
        content
            .transaction(value: end) { $0.animation = nil }
            .padding(.leading, Self.snapped(inset, scale: displayScale))
            .offset(x: Self.snapped(offset, scale: displayScale))
    }
}

struct WorkspaceView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: Workspace
    @ObservedObject var sidebar: SidebarAutoHide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// `workspace.sidebarWidth` when the current resize drag began.
    @State private var sidebarDragStart: CGFloat?
    @State private var sidebarHandleHovered = false
    @FocusState private var sidebarHandleFocused: Bool
    @State private var projectSettingsGroup: ProjectGroup?
    @State private var spaceEditor: SpaceDraft?
    @StateObject private var folderDrag = SidebarFolderDragState()
    @ObservedObject private var taskBoard = TaskBoardVisibility.shared
    @ObservedObject private var providerSetup = ProviderSetup.shared
    @ObservedObject private var extensions = ExtensionStore.shared
    @ObservedObject private var quickKeys = QuickKeysStore.shared
    @ObservedObject private var memory = MemoryCenter.shared
    @AppStorage(ModelPlacement.key) private var modelPlacement = ModelPlacement.aboveEditor
    /// Nil unless the window is split, so an ordinary resize doesn't redraw this view.
    @State private var titleSpan: SessionTitles.Span?
    /// Where the content card starts, for the title bar above it.
    @State private var cardMinX: CGFloat = 0
    /// Where the sidebar and the card beside it sit, or are sliding to. Trails
    /// `sidebar.visible` by one main-queue hop (see `slideSidebar`).
    @State private var sidebarOpen: Bool
    /// The slide under way, if any. It keeps a closing sidebar mounted until it's out of sight.
    @State private var sidebarSlide: UUID?

    init(workspace: Workspace, sidebar: SidebarAutoHide) {
        self.workspace = workspace
        self.sidebar = sidebar
        _sidebarOpen = State(initialValue: sidebar.visible)
    }

    /// Slide the sidebar and the card together to match `sidebar.visible`, on the next
    /// main-queue turn: a sidebar mounted in this update pays for its first layout while
    /// parked off the edge, instead of using up the first frames of the slide.
    private func slideSidebar() {
        DispatchQueue.main.async {
            guard sidebarOpen != sidebar.visible else { return }
            let slide = UUID()
            withAnimation(Motion.sidebar(reduceMotion: reduceMotion)) {
                sidebarOpen = sidebar.visible
                sidebarSlide = slide
            } completion: {
                // Unless it has turned around, and a newer slide is on its way.
                if sidebarSlide == slide { sidebarSlide = nil }
            }
        }
    }

    /// Room for the focused session's controls beside the names.
    private var titleControlsAllowance: CGFloat {
        WindowTitleBarMetrics.minControlsWidth(modelInTitleBar: modelPlacement == .titleBar)
    }

    private func titleSpan(windowWidth: CGFloat, detailMinX: CGFloat) -> SessionTitles.Span? {
        guard workspace.namesPanes else { return nil }
        return .init(
            detailMinX: detailMinX,
            detailWidth: windowWidth - detailMinX - ChromeStyle.panelOuterInset,
            leading: WindowTitleBarMetrics.leadingClearance(
                windowInset: WindowTitleBar.windowInset(for: workspace),
                sidebarVisible: sidebarOpen, tabCount: workspace.tabs().count),
            trailing: windowWidth - WindowTitleBarMetrics.trailingClearance(
                sessionVisible: true,
                hasQuickKeys: quickKeys.showsHints,
                hasMemoryRequests: memory.showsButton(in: workspace)))
    }

    // A plain stack, not NavigationSplitView, and no toolbar: on macOS 26+
    // those lay glass (blur sampled every frame) over the terminal, which is
    // a scroll view, and make the window composite translucent layers.
    var body: some View {
        let titles = titleSpan.flatMap { workspace.sessionTitles(in: $0, controls: titleControlsAllowance) }
        VStack(spacing: 0) {
            WindowTitleBar(workspace: workspace, sidebar: sidebar, titles: titles, titleSpan: titleSpan, cardMinX: cardMinX,
                           sidebarOpen: sidebarOpen)
                .background {
                    // Its own anchor: one view can't present two `.sheet(item:)`s.
                    Color.clear.sheet(
                        item: $workspace.commandPalette,
                        onDismiss: { MainActor.assumeIsolated { workspace.runPendingCommandPaletteAction() } }
                    ) { _ in
                        CommandPaletteView(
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
                    let search = workspace.sessionSearch.isActive
                        ? SidebarLayout.searchPresentation(
                            sidebarWidth: sidebarWidth, totalWidth: totalWidth,
                            layout: workspace.spaceLayout, fraction: workspace.spaceFraction,
                            sessionColumns: workspace.visibleSessionColumns.count)
                        : SidebarLayout.SearchPresentation(panelWidth: sidebarWidth, reflows: true)
                    let panelWidth = search.panelWidth
                    let sidebarVisible = sidebar.visible
                    let searchFloats = sidebarVisible && !search.reflows
                    let detailLeadingInset: CGFloat = sidebarOpen
                        ? (search.reflows ? panelWidth : sidebarWidth)
                        : ChromeStyle.panelOuterInset
                    let frameBackground = surfaceColors.frame
                    ZStack(alignment: .leading) {
                        // The card's edge moves with the sidebar's, so the two read as one
                        // motion. That resizes the transcript on every frame, which it keeps
                        // cheap (`isWidthSettling`).
                        detailPane(titlesInTitleBar: titles != nil)
                            .onChange(of: TitleAnchors(
                                cardMinX: detailLeadingInset,
                                span: titleSpan(windowWidth: totalWidth, detailMinX: detailLeadingInset),
                                sidebarOpen: sidebarOpen
                            ), initial: true) { old, new in
                                // Titles follow a slide, but keep up with a divider drag.
                                let slides = old.sidebarOpen != new.sidebarOpen
                                withAnimation(slides ? Motion.sidebar(reduceMotion: reduceMotion) : nil) {
                                    cardMinX = new.cardMinX
                                    titleSpan = new.span
                                }
                            }
                            .environment(\.pcodeDetailCovered, searchFloats)
                            .environment(\.pcodeSidebarSliding, sidebarSlide != nil)
                            .modifier(SwipeNavigationTransition(workspace: workspace))
                            .padding(.trailing, ChromeStyle.panelOuterInset)
                            // Outside the navigation clip so the drawer reaches the window edge.
                            .overlay {
                                GeometryReader { proxy in
                                    UsageCardHost(
                                        workspace: workspace,
                                        pane: workspace.selectedPane,
                                        detailSize: proxy.size,
                                        conductorVisible: workspace.conductor.isDockedVisible
                                    )
                                }
                                if WorkspaceController.existing?.workspace === workspace {
                                    InAppNotificationOverlay(watcher: workspace.resources.attention.notificationWatcher)
                                        .padding(.trailing, ChromeStyle.panelOuterInset)
                                }
                            }
                            .modifier(SlidingLeadingEdge(inset: detailLeadingInset))
                            .padding(.bottom, ChromeStyle.panelOuterInset)
                            .accessibilityHidden(searchFloats)

                        ZStack {
                            if searchFloats {
                                SessionSearchScrim(peek: workspace.peekTargetMirror) { workspace.endSessionSearch() }
                                    .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.leading, panelWidth)
                        .allowsHitTesting(searchFloats)
                        .animation(Motion.panel(reduceMotion: reduceMotion), value: searchFloats)
                        .zIndex(1)

                        ZStack(alignment: .leading) {
                            if sidebarVisible || sidebarOpen || sidebarSlide != nil {
                                SidebarHost(
                                    workspace: workspace,
                                    ghostty: ghostty,
                                    folderDrag: folderDrag,
                                    spaceEditor: $spaceEditor,
                                    onEditProjectSettings: { projectSettingsGroup = $0 }
                                )
                                .frame(width: panelWidth, height: geometry.size.height)
                                .modifier(SlidingLeadingEdge(offset: sidebarOpen ? 0 : -panelWidth))
                                .transition(.identity)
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
                        .animation(Motion.panel(reduceMotion: reduceMotion), value: workspace.sessionSearch.isActive)
                        .onChange(of: sidebarVisible) { visible in
                            slideSidebar()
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
                        if workspace.sessionSearch.isActive {
                            let preview = PeekOverlay.searchLayout(totalWidth: totalWidth, panelWidth: panelWidth)
                            peekOverlay(sideInset: preview.sideInset)
                                .padding(.leading, preview.leading)
                                .padding(.trailing, ChromeStyle.panelOuterInset)
                                .padding(.bottom, ChromeStyle.panelOuterInset)
                                .zIndex(3)
                        }

                        // Mounted above both sidebar and detailPane so Ghostty's NSView
                        // never steals cursor tracking from the resize hit zone. Hidden while
                        // searching: it would sit in the middle of the widened panel.
                        if sidebarVisible && !workspace.sessionSearch.isActive {
                            ResizeHandle(
                                orientation: .horizontal,
                                onHover: { sidebarHandleHovered = $0 },
                                onDoubleClick: { workspace.resetSidebarWidth() },
                                onDragStart: {
                                    sidebarDragStart = sidebarWidth
                                    sidebar.isResizing = true
                                },
                                onDragChanged: { delta in
                                    let start = sidebarDragStart ?? sidebarWidth
                                    workspace.sidebarWidth = SidebarLayout.clampedWidth(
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
                            .modifier(DividerControls(
                                label: "Sidebar divider", size: sidebarWidth,
                                action: { workspace.resetSidebarWidth() },
                                resize: { workspace.sidebarWidth = SidebarLayout.clampedWidth($0, totalWidth: totalWidth) }
                            ))
                            .focused($sidebarHandleFocused)
                            .onChange(of: sidebarHandleFocused) { _, focused in sidebar.dividerFocused = focused }
                            .onDisappear { sidebar.dividerFocused = false }
                            .overlay {
                                ResizeGrip(hovered: sidebarHandleHovered || sidebarHandleFocused, dragging: sidebarDragStart != nil)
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

                        ProjectLauncher(workspace: workspace, mode: .overlay)
                            .transition(Motion.modalTransition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(showingDirectoryOverlay)
                .animation(
                    Motion.overlay(isOpen: showingDirectoryOverlay, reduceMotion: reduceMotion),
                    value: showingDirectoryOverlay
                )
                .zIndex(22)

                ZStack(alignment: .top) {
                    if workspace.showingQuickAddTask {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture { workspace.showingQuickAddTask = false }
                            .transition(.opacity)

                        QuickAddTaskOverlay(
                            workspace: workspace,
                            initialProjectPath: workspace.quickAddProjectPath ?? workspace.effectiveBoardProjectPath,
                            onDismiss: { workspace.showingQuickAddTask = false }
                        )
                        .transition(Motion.modalTransition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(workspace.showingQuickAddTask)
                .animation(
                    Motion.overlay(isOpen: workspace.showingQuickAddTask, reduceMotion: reduceMotion),
                    value: workspace.showingQuickAddTask
                )
                .zIndex(24)

                QuickKeysOverlay(workspace: workspace)
                    .zIndex(30)
            }
        }
        .overlay { QuickClickOverlay(workspace: workspace) }
        .ignoresSafeArea(.container, edges: .top)
        // Keep workspace keyboard shortcuts mounted even when the sidebar is auto-hidden.
        .background { WorkspaceShortcutKeys(
                workspace: workspace, boardEnabled: taskBoard.enabled, terminalOffered: workspace.canPerform(.showTerminal)) }
        .onChange(of: taskBoard.enabled) { enabled in
            // Its entry points just disappeared, so don't leave the board up with no way out.
            if !enabled {
                workspace.closeBoard()
                workspace.showingQuickAddTask = false
            }
        }
        .onChange(of: extensions.added) { before, after in
            // Removing an extension closes its page, which would otherwise keep its tab.
            for item in before.subtracting(after) where item != .board {
                workspace.closeExtension(item)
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
        .onReceive(NotificationCenter.default.publisher(for: SpaceMenu.showEditor, object: workspace)) { note in
            spaceEditor = note.userInfo?["draft"] as? SpaceDraft
        }
        // Anchor outside the auto-hiding sidebar so moving to the sheet can't dismiss it.
        .sheet(item: $spaceEditor) { draft in
            SpaceEditor(workspace: workspace, draft: draft)
        }
        .sheet(item: $projectSettingsGroup) { group in
            ProjectSettingsSheet(
                projectName: group.name,
                projectPath: group.path,
                onDismiss: { projectSettingsGroup = nil }
            )
        }
        .sheet(item: $workspace.inProgressTarget) { target in
            InProgressView(workspace: workspace, pane: target.pane, sessionID: target.id)
                .pcodeGhostty(ghostty)
        }
        .sheet(item: $workspace.reviewTarget) { target in
            ReviewView(workspace: workspace, sessionID: target.id)
                .pcodeGhostty(ghostty)
        }
        .sheet(item: $workspace.editingTask) { target in
            TaskDetailSheet(
                workspace: workspace,
                projectPath: target.projectPath,
                task: target.task,
                startInEditMode: target.startInEditMode,
                onDismiss: { workspace.editingTask = nil }
            )
            .pcodeGhostty(ghostty)
        }
        .sheet(item: $workspace.editingSchedule) { target in
            ScheduleSheet(workspace: workspace, target: target) { workspace.editingSchedule = nil }
        }
        .sheet(isPresented: $workspace.showingArchivedSessions) {
            ArchivedSessionsSheet(workspace: workspace)
        }
    }

    private func detailPane(titlesInTitleBar: Bool) -> some View {
        SpacePanes(workspace: workspace) { space in
            switch space {
            case .sessions: sessionsPane(titlesInTitleBar: titlesInTitleBar)
            case .terminal:
                TerminalSpace(workspace: workspace)
                    .id(workspace.activeSpaceID)
                    .pcodeInsetPanel(background: surfaceColors.background,
                                     isDark: !NSColor(surfaceColors.background).isLightColor)
            case .board:
                BoardView(filter: workspace.boardFilter, keyboard: workspace.boardKeyboard, workspace: workspace)
                    .pcodeInsetPanel(background: surfaceColors.background,
                                     isDark: !NSColor(surfaceColors.background).isLightColor)
            }
        }
    }

    private func peekOverlay(sideInset: CGFloat = PeekOverlay.cardSideInset) -> PeekOverlay {
        PeekOverlay(
            workspace: workspace, peek: workspace.peek, sideInset: sideInset,
            joinsSidebar: sidebar.visible
                && (!workspace.spaceLayout.isSplit || workspace.spaceLayout.left == .sessions),
            resolveLivePane: { paneID in
                guard !workspace.hasSessionPlace(paneID) else { return nil }
                return workspace.panes.first { $0.id == paneID && workspace.otherOwner(of: $0) == nil }
            },
            onForkFromTurn: { target, turnID, turnNumber, excerpt in
                MainActor.assumeIsolated {
                    workspace.presentForkSheet(
                        forPeek: target, turnID: turnID, turnNumber: turnNumber, promptExcerpt: excerpt)
                }
            },
            onWakeAndInteract: { target, action in workspace.wakePeekTarget(target, action: action) },
            onOpen: { workspace.openPeekTarget($0) },
            onOpenAlongside: { workspace.openAlongside($0) }
        )
    }

    private func sessionsPane(titlesInTitleBar: Bool) -> some View {
        GeometryReader { proxy in
            let totalWidth = proxy.size.width
            let conductorVisible = workspace.conductor.isDockedVisible
            let conductorUseOverlay = ConductorLayout.shouldUseOverlay(totalWidth: totalWidth)
            let conductorIsSplit = conductorVisible && !conductorUseOverlay
            let conductorIsOverlay = conductorVisible && conductorUseOverlay
            // Size and style the card from the layout mode alone (not ANDed with visibility),
            // so a closing overlay card keeps its width and shadow while it slides out.
            let conductorCardWidth = ConductorLayout.cardWidth(
                in: totalWidth,
                fraction: workspace.conductor.widthFraction,
                isOverlay: conductorUseOverlay
            )

            let panelIsDark = !NSColor(surfaceColors.background).isLightColor

            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if workspace.runningGrid != nil, workspace.spaceLayout.isSplit, !titlesInTitleBar {
                            HStack(spacing: 0) {
                                Spacer(minLength: 0)
                                PaneControls(workspace: workspace, pane: .surface(.sessions))
                            }
                            .padding(.trailing, 4)
                            .frame(height: 28)
                            .paneHandleBackground(workspace, .sessions)
                        }
                        ZStack {
                            if let grid = workspace.runningGrid, workspace.selectedPane != nil {
                                RunningGridView(
                                    workspace: workspace, grid: grid,
                                    covered: conductorIsOverlay || workspace.showingDirectoryPicker
                                        || workspace.showingQuickAddTask)
                                if !workspace.sessionSearch.isActive { peekOverlay() }
                            } else if workspace.selectedPane != nil {
                                SessionColumns(
                                    workspace: workspace,
                                    width: totalWidth - (conductorIsSplit
                                        ? ConductorLayout.reservedSplitWidth(cardWidth: conductorCardWidth) : 0),
                                    conductorVisible: conductorVisible,
                                    conductorIsOverlay: conductorIsOverlay,
                                    peekOverlay: peekOverlay(),
                                    titlesInTitleBar: titlesInTitleBar
                                )
                            } else {
                                Group {
                                    if providerSetup.isPresented {
                                        ProviderSetupView(workspace: workspace)
                                    } else {
                                        ProjectLauncher(workspace: workspace, mode: .inline)
                                    }
                                }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .pcodeInsetPanel(
                                        background: surfaceColors.background,
                                        isDark: panelIsDark
                                    )
                                    .overlay(alignment: .topTrailing) {
                                        // No session, so no name above to hold them.
                                        if workspace.spaceLayout.isSplit {
                                            PaneControls(workspace: workspace, pane: .surface(.sessions)).padding(8)
                                        }
                                    }
                                if !workspace.sessionSearch.isActive { peekOverlay() }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if workspace.isTerminalDrawerMounted, let tab = workspace.activeTerminalTab {
                            SharedShellDrawer(
                                workspace: workspace,
                                tab: tab,
                                tabs: workspace.terminalTabs,
                                totalHeight: proxy.size.height,
                                panelIsDark: panelIsDark
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if conductorIsSplit {
                        Color.clear
                            .frame(width: ConductorLayout.reservedSplitWidth(cardWidth: conductorCardWidth))
                            .frame(maxHeight: .infinity)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityHidden(conductorIsOverlay)

                ConductorSidePanel(
                    workspace: workspace,
                    totalWidth: totalWidth,
                    cardWidth: conductorCardWidth,
                    isOverlay: conductorUseOverlay
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { workspace.detailSize = proxy.size }
            .onChange(of: proxy.size) {
                workspace.detailSize = $0
                // Widening can bring back a session column that was waiting for room.
                if workspace.sessionSplit.isSplit { workspace.syncOcclusion() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A help string without its trailing shortcut, e.g. "Board (⌥⌘B)" -> "Board".
    static func accessibilityLabel(fromHelp help: String) -> String {
        guard help.hasSuffix(")"), let open = help.lastIndex(of: "(") else { return help }
        return help[..<open].trimmingCharacters(in: .whitespaces)
    }
}

/// Hosts the sidebar in its own `NSHostingView` with `sizingOptions = []`. Isolating its
/// `ViewGraph` and `AccessibilityViewGraph` from `WorkspaceView` keeps layout passes
/// in `detailPane` (composer, transcript, inspector) from walking every sidebar row's
/// accessibility focus responders, and vice versa. Reads `workspace.windowVisibility`
/// directly inside its own root so `WorkspaceView` doesn't invalidate on focus changes,
/// and inherits `colorScheme` natively from the window's effective appearance.
private struct SidebarHost: FillingRepresentable {
    let workspace: Workspace
    let ghostty: Ghostty.App
    let folderDrag: SidebarFolderDragState
    @Binding var spaceEditor: SpaceDraft?
    let onEditProjectSettings: (ProjectGroup) -> Void

    final class Coordinator {
        var onEditProjectSettings: (ProjectGroup) -> Void

        init(onEditProjectSettings: @escaping (ProjectGroup) -> Void) {
            self.onEditProjectSettings = onEditProjectSettings
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onEditProjectSettings: onEditProjectSettings)
    }

    func makeNSView(context: Context) -> NSHostingView<SidebarHostRoot> {
        let coordinator = context.coordinator
        let root = SidebarHostRoot(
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

    func updateNSView(_ nsView: NSHostingView<SidebarHostRoot>, context: Context) {
        context.coordinator.onEditProjectSettings = onEditProjectSettings
    }
}

private struct SidebarHostRoot: View {
    let workspace: Workspace
    let ghostty: Ghostty.App
    let folderDrag: SidebarFolderDragState
    @Binding var spaceEditor: SpaceDraft?
    let onEditProjectSettings: (ProjectGroup) -> Void

    var body: some View {
        WindowVisibilityReader(
            visibility: workspace.windowVisibility,
            content: SidebarView(
                workspace: workspace,
                folderDrag: folderDrag,
                spaceEditor: $spaceEditor,
                onEditProjectSettings: onEditProjectSettings
            )
            .pcodeGhostty(ghostty)
        )
    }
}

struct ChromeToggleStyle: ButtonStyle {
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ChromeHighlight(active: active, pressed: configuration.isPressed))
    }
}

private struct ChromeHighlight: ViewModifier {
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

private struct TerminalSpace: View {
    @ObservedObject var workspace: Workspace

    var body: some View {
        let tabs = workspace.terminalTabs
        let activeTab = workspace.activeTerminalTab
        VStack(spacing: 0) {
            TerminalSpaceHeader(workspace: workspace, tabs: tabs, activeTab: activeTab)
            Divider()
            if let shell = activeTab?.surface {
                Ghostty.SurfaceWrapper(surfaceView: shell, isSplit: false)
                    .id(ObjectIdentifier(shell))
                    .modifier(ShellInset())
                    .onAppear { focusShell() }
                    .onChange(of: workspace.spaceLayout.focused) { _ in focusShell() }
            } else {
                Spacer()
            }
        }
        .onAppear {
            if !workspace.waitingForSceneRestore {
                workspace.ensureTerminal()
            }
            workspace.syncOcclusion()
        }
    }

    private func focusShell() {
        DispatchQueue.main.async {
            guard workspace.spaceLayout.focused == .terminal,
                  let shell = workspace.activeTerminalSurface else { return }
            Ghostty.moveFocus(to: shell)
        }
    }
}

private struct TerminalSpaceHeader: View {
    @ObservedObject var workspace: Workspace
    let tabs: [TerminalTab]
    let activeTab: TerminalTab?

    var body: some View {
        HStack(spacing: 6) {
            if let activeTab {
                TerminalHeaderTitle(
                    workspace: workspace,
                    tabs: tabs,
                    activeTab: activeTab,
                    surface: activeTab.surface
                )
            } else {
                Text("Terminal")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Button { workspace.dockTerminal() } label: { Image(systemName: "rectangle.bottomthird.inset.filled") }
                .help("Move terminal below sessions")
                .accessibilityLabel("Move terminal below sessions")
            if workspace.spaceLayout.right != nil {
                PaneControls(workspace: workspace, pane: .surface(.terminal))
            } else {
                PaneControlButton(symbol: "xmark", label: "Close terminal", help: "Close terminal") {
                    workspace.closeTerminalSpace()
                }
            }
        }
        .font(.system(size: 12, weight: .medium)).buttonStyle(.borderless)
        .padding(.leading, 10).padding(.trailing, 8).frame(height: 28)
        .paneHandleBackground(workspace, .terminal)
    }
}

/// Observes the active shell's `pwd` cleanly so directory updates don't re-render the parent workspace view.
private struct TerminalHeaderTitle: View {
    @ObservedObject var workspace: Workspace
    let tabs: [TerminalTab]
    let activeTab: TerminalTab
    @ObservedObject var surface: Ghostty.SurfaceView

    var body: some View {
        let effectivePath = ShellDrawerLayout.effectivePath(pwd: surface.pwd, fallback: activeTab.initialDirectory)
        let displayPath = Paths.abbreviate(effectivePath)
        let offeredSessionDir = TerminalStore.sessionDirectoryToOffer(
            shellPWD: surface.pwd,
            shellFallback: activeTab.initialDirectory,
            sessionDirectory: workspace.selectedPane?.directory
        )
        HStack(spacing: 6) {
            ShellTabStrip(tabs: tabs, activeTab: activeTab, workspace: workspace) {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                        .foregroundStyle(.secondary)
                    Text(displayPath.isEmpty ? "Terminal" : displayPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(effectivePath)
            }
            if let sessionDir = offeredSessionDir {
                let name = (sessionDir as NSString).lastPathComponent
                let abbreviated = Paths.abbreviate(sessionDir)
                Button {
                    workspace.newTerminalTab(
                        directory: sessionDir,
                        projectPath: workspace.selectedPane.map { workspace.projectPath(for: $0) }
                    )
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(name.isEmpty ? abbreviated : name)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
                .help("New terminal tab in \(abbreviated)")
                .accessibilityLabel("New terminal tab in \(name.isEmpty ? abbreviated : name)")
            }
        }
    }
}

/// Inner inset around a shell terminal (Terminal space and bottom drawer) so its text lines
/// up with the header's 10pt inset (with Ghostty's own `window-padding-x`) instead of running
/// into the card's edges. The inset is filled with the terminal's background, read from the
/// config because the Peek drawer gives the panes in it a different surface color.
private struct ShellInset: ViewModifier {
    @EnvironmentObject private var ghostty: Ghostty.App

    func body(content: Content) -> some View {
        let surfaceColors = SurfaceColors(ghostty.config)
        content
            .modifier(TerminalWidthHold())
            .padding(ShellDrawerLayout.surfaceInset)
            .background(surfaceColors.background.opacity(surfaceColors.backgroundOpacity))
    }
}

enum ShellDrawerLayout {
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
                return Paths.normalize(trimmed)
            }
        }
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedFallback.isEmpty ? "" : Paths.normalize(trimmedFallback)
    }

    static func displayPath(pwd: String?, fallback: String) -> String {
        Paths.abbreviate(effectivePath(pwd: pwd, fallback: fallback))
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
struct ShellTabStrip<Single: View>: View {
    let tabs: [TerminalTab]
    let activeTab: TerminalTab?
    let workspace: Workspace?
    @ViewBuilder let single: () -> Single

    var body: some View {
        HStack(spacing: 4) {
            if tabs.count > 1 {
                // Sized to the tabs while they fit, so `+` sits right after them; scrolls past that.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        tabButtons
                        newTabButton
                    }
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                tabButtons
                                newTabButton
                            }
                        }
                        .onChange(of: activeTab?.id) { id in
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

    private var tabButtons: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                ShellTab(
                    shell: tab.surface,
                    fallback: tab.initialDirectory,
                    active: tab.id == activeTab?.id,
                    onSelect: { workspace?.selectTerminalTab(tab.id) },
                    onClose: workspace.map { workspace in { workspace.terminals.closeTab(tab.surface) } }
                )
                .id(tab.id)
            }
        }
    }

    @ViewBuilder private var newTabButton: some View {
        if let workspace {
            Button {
                workspace.newTerminalTab()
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
struct ShellTab: View {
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
        let path = ShellDrawerLayout.effectivePath(pwd: pwd, fallback: fallback)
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
        .help(ShellDrawerLayout.effectivePath(pwd: shell.pwd, fallback: fallback))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Shared bottom-docked terminal drawer mounted under Sessions, staying put as you switch
/// between sessions.
private struct SharedShellDrawer: View {
    @ObservedObject var workspace: Workspace
    let tab: TerminalTab
    let tabs: [TerminalTab]
    let totalHeight: CGFloat
    let panelIsDark: Bool
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @AppStorage("PCodeWorkspaceShellHeight") private var shellHeight: Double = 200
    @State private var dragStart: Double?
    @State private var hovered = false

    var body: some View {
        let clampedHeight = ShellDrawerLayout.clampedHeight(
            requested: CGFloat(shellHeight),
            totalHeight: totalHeight
        )
        if clampedHeight > 0 {
            VStack(spacing: 0) {
                handle(clampedHeight: clampedHeight)
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        TerminalHeaderTitle(
                            workspace: workspace,
                            tabs: tabs,
                            activeTab: tab,
                            surface: tab.surface
                        )
                        Button {
                            workspace.undockTerminal()
                        } label: {
                            Image(systemName: "rectangle.righthalf.inset.filled")
                        }
                        .help("Move terminal to side split")
                        .accessibilityLabel("Move terminal to side split")
                        Button {
                            workspace.hideShell()
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .help("Hide terminal")
                        .accessibilityLabel("Hide terminal")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 10)
                    .frame(height: ShellDrawerLayout.headerHeight)
                    Divider()
                    Ghostty.SurfaceWrapper(surfaceView: tab.surface, isSplit: false)
                        .id(ObjectIdentifier(tab.surface))
                        .modifier(ShellInset())
                }
                .frame(height: clampedHeight)
                .pcodeInsetPanel(
                    background: surfaceColors.background,
                    isDark: panelIsDark
                )
            }
        }
    }

    private func handle(clampedHeight: CGFloat) -> some View {
        func resize(_ height: CGFloat) {
            let next = ShellDrawerLayout.clampedHeight(
                requested: height,
                totalHeight: totalHeight
            )
            shellHeight = Double(next)
        }
        return ResizeHandle(
            orientation: .vertical,
            onHover: { hovered = $0 },
            onDoubleClick: { shellHeight = 200 },
            onDragStart: { dragStart = Double(clampedHeight) },
            onDragChanged: { delta in
                let start = dragStart ?? Double(clampedHeight)
                resize(CGFloat(start) - delta)
            },
            onDragEnded: { dragStart = nil }
        )
        .modifier(DividerControls(
            label: "Terminal drawer divider",
            size: clampedHeight,
            growth: .up,
            actionTitle: "Reset height",
            action: { shellHeight = 200 },
            resize: resize
        ))
        .frame(height: 12)
        .frame(height: ChromeStyle.panelChannelWidth)
        .overlay { ResizeGrip(orientation: .vertical, hovered: hovered, dragging: dragStart != nil) }
        .zIndex(1)
    }
}

/// A session: its native transcript and composer.
struct SessionPaneView: View {
    @ObservedObject var pane: SessionPane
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
    @Environment(\.pcodeWorkspace) private var workspace

    var body: some View {
        if showInspector {
            InspectorSplit(pane: pane) {
                paneContent.pcodePalette(forModel: pane.modelName)
            }
        } else {
            paneContent.pcodePalette(forModel: pane.modelName)
        }
    }

    /// Whether this pane has an inspector that strip actions can open.
    var effectiveCanOpenInspector: Bool { canOpenInspector ?? showInspector }

    private var paneContent: some View {
        VStack(spacing: 0) {
            // A session's own pane draws the banner itself, with its transcript
            // (`NativeSessionPaneContent`).
            if interactive, let workspace, !SessionResultPlacement.applies(
                interactive: interactive, isConductor: pane.composer.isConductor,
                inPeek: onInteract != nil, isBlank: pane.isBlank)
            {
                SessionAttentionHost(workspace: workspace, pane: pane)
            }
            NativeSessionPaneContent(
                pane: pane,
                session: pane.composer,
                agentUI: pane.activeAgentsUI,
                interactive: interactive,
                canOpenInspector: effectiveCanOpenInspector,
                onInteract: onInteract,
                surfaceBackground: surfaceBackground)
        }
    }
}

enum DestinationLayout {
    static let toggleWidth: CGFloat = ChromeStyle.titleBarIconWidth
    static let dividerWidth: CGFloat = ChromeStyle.titleBarDividerWidth

    static func sidebarVisible(autoHide: Bool, revealed: Bool) -> Bool {
        !autoHide || revealed
    }

    /// Room for the tabs beside the window controls. A lone tab has nothing to switch to, so it isn't drawn.
    static func compactWidth(sidebarVisible: Bool, tabCount: Int) -> CGFloat {
        sidebarVisible || tabCount < 2 ? 0 : toggleWidth * CGFloat(tabCount) + dividerWidth
    }
}

/// Tells the main session's transcript when workspace-level surfaces cover its text (an
/// overlay Conductor with its scrim or full-window modal overlays
/// like the directory picker and Quick Add Task), so it pauses following the bottom. A split
/// Conductor and the Usage card sit beside or above the text and don't.
struct DetailCoverage: ViewModifier {
    @Environment(\.pcodeDetailCovered) private var coveredBySearch
    let coveredByPanel: Bool

    func body(content: Content) -> some View {
        content.environment(\.pcodeDetailCovered, coveredBySearch || coveredByPanel)
    }
}
