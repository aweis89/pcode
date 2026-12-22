import AppKit
import SwiftUI

/// The Sessions space: one session, or up to `PCodeSessionSplit.maxColumns` side by side.
/// Every column is the same view, so focusing, moving or zooming one never rebuilds a
/// transcript.
struct PCodeSessionColumns: View {
    @ObservedObject var workspace: PCodeWorkspace
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.pcodeDetailCovered) private var searchFloats
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let width: CGFloat
    let conductorVisible: Bool
    let conductorIsOverlay: Bool
    let peekOverlay: PCodePeekOverlay

    @State private var hoveredDivider: UUID?
    @State private var dragStart: CGFloat?
    @State private var dropTarget: UUID?

    private static let gap = PCodeChromeStyle.panelChannelWidth

    var body: some View {
        let shown = workspace.sessionColumns(in: width)
        let widths = PCodeSessionSplit.widths(of: shown, in: width, gap: Self.gap)
        HStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, column in
                if index > 0 { divider(after: index - 1, shown: shown, widths: widths) }
                if let pane = workspace.panes.first(where: { $0.id == column.paneID }) {
                    VStack(spacing: 0) {
                        if workspace.sessionSplit.isSplit {
                            PCodeSessionColumnHeader(
                                workspace: workspace, pane: pane, columnID: column.id,
                                hiddenCount: index == shown.count - 1
                                    ? workspace.sessionSplit.columns.count - shown.count : 0)
                        }
                        session(pane, width: widths[index], alone: shown.count == 1, first: index == 0)
                    }
                    // A lone column fills the space, so panel animations beside it stay smooth.
                    .frame(width: shown.count > 1 ? widths[index] : nil)
                    .frame(maxWidth: shown.count > 1 ? nil : .infinity, maxHeight: .infinity)
                    .overlay {
                        if dropTarget == column.id {
                            RoundedRectangle(cornerRadius: PCodeChromeStyle.panelCornerRadius)
                                .fill(Color.accentColor.opacity(0.17))
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: shown.map(\.id))
        .onDrop(of: [PCodeSessionColumnDrop.dragType], delegate: PCodeSessionColumnDrop(
            workspace: workspace, columns: shown, widths: widths, gap: Self.gap, target: $dropTarget))
        .onChange(of: shown.map(\.paneID)) { _ in workspace.syncOcclusion() }
    }

    private func session(_ pane: PCodeSessionPane, width: CGFloat, alone: Bool, first: Bool) -> some View {
        // Keep `PCodeInspectorSplit` outside `.id(pane.id)` and completely unwrapped at
        // rest so Metal surfaces, transcript scroll views, and WKWebView pay zero mask/
        // shadow compositor overhead. Scope the transient Peek -> Active reveal strictly
        // to the session pane so it never sweeps across the right inspector/activity panel.
        PCodeInspectorSplit(
            pane: pane,
            suppressInspector: conductorVisible || (workspace.spaceLayout.isSplit && self.width < 700),
            sidebarPeek: first ? peekOverlay : nil
        ) {
            ZStack {
                PCodeSessionPaneView(pane: pane, showInspector: false, canOpenInspector: true)
                    .environment(\.pcodeWorkspace, workspace)
                    .id(pane.id)

                if alone, let promotion = workspace.peekPromotion, promotion.matches(pane: pane) {
                    PCodePeekRevealOverlay(
                        token: promotion.token,
                        // Where the card was laid out: clear of the then-selected
                        // session's split Inspector.
                        detailWidth: max(1, width - promotion.placement.trailingReserve),
                        splitWidth: promotion.placement.splitWidth,
                        surfaceBackground: NSColor(surfaceColors.background),
                        startCornerRadius: 12,
                        reduceMotion: reduceMotion,
                        onComplete: { workspace.clearPeekPromotion(token: promotion.token) }
                    )
                    .allowsHitTesting(false)
                }
            }
        }
        .modifier(PCodeDetailCoverage(
            coveredByPanel: conductorIsOverlay || workspace.showingDirectoryPicker || workspace.showingQuickAddTask))
        .environment(\.pcodeWorkspace, workspace)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PCodeSpaceClick { event in clicked(pane, event) })
    }

    /// Clicking anywhere in a column focuses it. The click is also seen through anything
    /// floating above, so then only one that lands on this session's own views counts.
    private func clicked(_ pane: PCodeSessionPane, _ event: NSEvent) {
        guard pane.id != workspace.selected else { return }
        let covered = searchFloats || conductorIsOverlay || workspace.peek.isShowing
            || workspace.showingDirectoryPicker || workspace.showingQuickAddTask || workspace.usagePopoverShown
            || !workspace.resources.attention.notificationWatcher.activeToasts.isEmpty
        if covered {
            // `hitTest` takes a point in the superview's coordinates.
            guard let content = event.window?.contentView else { return }
            let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            guard pane.ownsFocus(content.hitTest(point)) else { return }
        }
        workspace.focusSessionColumn(pane, clicked: true)
    }

    private func divider(after index: Int, shown: [PCodeSessionSplit.Column], widths: [CGFloat]) -> some View {
        let id = shown[index].id
        func resize(_ proposed: CGFloat) {
            workspace.sessionSplit.resize(shown, after: index, to: proposed, in: width, gap: Self.gap)
        }
        return PCodeResizeHandle(
            orientation: .horizontal,
            onHover: { hoveredDivider = $0 ? id : nil },
            onDoubleClick: { workspace.equalizeSessionColumns() },
            onDragStart: { dragStart = widths[index] },
            onDragChanged: { delta in resize((dragStart ?? widths[index]) + delta) },
            onDragEnded: {
                dragStart = nil
                workspace.saveSpacePresentation()
            }
        )
        .frame(width: 12)
        .frame(width: Self.gap)
        .overlay { PCodeResizeGrip(hovered: hoveredDivider == id, dragging: dragStart != nil && hoveredDivider == id) }
        .zIndex(1)
        .modifier(PCodeDividerControls(
            label: "Session divider, left session", size: widths[index], actionTitle: "Equal widths",
            action: { workspace.equalizeSessionColumns() }, resize: resize
        ))
    }
}

/// A split column's name, which doubles as its drag handle. The buttons show on hover.
private struct PCodeSessionColumnHeader: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    let columnID: UUID
    /// Columns of this split that are off screen: zoomed away, or waiting for room.
    let hiddenCount: Int
    @State private var hovered = false

    var body: some View {
        let focused = pane.id == workspace.selected
        let title = workspace.displayTitle(for: pane)
        let zoomed = workspace.sessionSplit.zoomed
        HStack(spacing: 7) {
            Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                .opacity(focused ? 1 : 0)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 12, weight: focused ? .semibold : .regular))
                .foregroundStyle(focused ? .primary : .secondary)
                .lineLimit(1)
            if hiddenCount > 0 {
                Text("+\(hiddenCount)")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .help(zoomed ? "Hidden while zoomed" : "Hidden until the window is wider")
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Button {
                    workspace.focusSessionColumn(pane)
                    workspace.arrangeSessionColumns(.zoomSplit)
                } label: {
                    Image(systemName: zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .help(PCodeShortcutStore.shared.help(zoomed ? "Restore split" : "Zoom", .zoomSplit))
                .accessibilityLabel(zoomed ? "Restore split" : "Zoom session")
                Button { workspace.closeSessionColumn(pane) } label: { Image(systemName: "xmark") }
                    .help("Remove from split; the session stays open")
                    .accessibilityLabel("Remove from split")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11, weight: .medium))
            .opacity(hovered || zoomed ? 1 : 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture { workspace.focusSessionColumn(pane) }
        .help("Drag to move this session")
        .onDrag {
            PCodeSessionColumnDrop.dragging = columnID
            let provider = NSItemProvider()
            provider.registerDataRepresentation(
                forTypeIdentifier: PCodeSessionColumnDrop.dragType, visibility: .ownProcess
            ) { completion in
                completion(Data(columnID.uuidString.utf8), nil)
                return nil
            }
            return provider
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(focused ? "\(title), focused" : title)
    }
}

/// Drops a dragged column into the place of the one under the pointer. Column ids are
/// unique to a window, so a drag from another window finds no match and does nothing.
private struct PCodeSessionColumnDrop: DropDelegate {
    static let dragType = "app.pcode.session-column"
    @MainActor static var dragging: UUID?

    let workspace: PCodeWorkspace
    let columns: [PCodeSessionSplit.Column]
    let widths: [CGFloat]
    let gap: CGFloat
    @Binding var target: UUID?

    private var dragged: UUID? {
        MainActor.assumeIsolated { Self.dragging }.flatMap { id in columns.contains { $0.id == id } ? id : nil }
    }

    private func column(at x: CGFloat) -> UUID? {
        var edge: CGFloat = 0
        for (column, width) in zip(columns, widths) {
            edge += width + gap
            if x < edge { return column.id }
        }
        return columns.last?.id
    }

    func validateDrop(info: DropInfo) -> Bool { dragged != nil }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let over = column(at: info.location.x)
        target = over == dragged ? nil : over
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { target = nil }

    func performDrop(info: DropInfo) -> Bool {
        target = nil
        guard let dragged, let over = column(at: info.location.x) else { return false }
        MainActor.assumeIsolated {
            Self.dragging = nil
            workspace.moveSessionColumn(dragged, onto: over)
        }
        return true
    }
}

extension PCodeWorkspace {
    /// The split's sessions, left to right, including any without room to show.
    var splitPanes: [PCodeSessionPane] {
        sessionSplit.paneIDs.compactMap { id in panes.first { $0.id == id } }
    }

    /// The columns the Sessions space shows when it is `width` wide.
    func sessionColumns(in width: CGFloat) -> [PCodeSessionSplit.Column] {
        guard sessionSplit.isSplit else { return sessionSplit.columns }
        // Room for a comfortable line of text at the current size, so bigger type shows
        // fewer columns. A wider Line width setting doesn't count against it.
        let comfortable = MainActor.assumeIsolated {
            let typography = PCodeTypography.shared.snapshot
            let prose = PCodeTranscriptDocumentView.readingMeasures(for: typography).prose
            return prose * min(1, PCodeSessionSplit.comfortableCharacters / typography.proseWidth)
                + 2 * PCodeTranscriptDocumentView.horizontalPadding
        }
        return sessionSplit.visible(in: width, comfortable: comfortable, minimum: spaceLayout.isSplit ? 1 : 2)
    }

    var visibleSessionColumns: [PCodeSessionSplit.Column] {
        guard spaceLayout.visible.contains(.sessions) else { return [] }
        return sessionColumns(in: sessionColumnsWidth(in: detailSize.width))
    }

    func isShowingColumn(_ paneID: UUID) -> Bool {
        visibleSessionColumns.contains { $0.paneID == paneID }
    }

    /// `total` less the column a docked Conductor takes.
    private func sessionColumnsWidth(in total: CGFloat) -> CGFloat {
        guard conductor.isDockedVisible, !PCodeConductorLayout.shouldUseOverlay(totalWidth: total) else { return total }
        return total - PCodeConductorLayout.reservedSplitWidth(cardWidth: PCodeConductorLayout.cardWidth(
            in: total, fraction: conductor.widthFraction, isOverlay: false))
    }

    /// How wide `paneID`'s column is in a Sessions space `total` wide.
    func sessionColumnWidth(of paneID: UUID, in total: CGFloat) -> CGFloat {
        let available = sessionColumnsWidth(in: total)
        let shown = sessionColumns(in: available)
        guard let index = shown.firstIndex(where: { $0.paneID == paneID }) else { return available }
        return PCodeSessionSplit.widths(of: shown, in: available, gap: PCodeChromeStyle.panelChannelWidth)[index]
    }

    /// Show `pane` in a new column, leaving focus where it is.
    @MainActor func addSessionColumn(_ pane: PCodeSessionPane) {
        pendingSplit = nil
        guard includesProject(projectPath(for: pane)) else { return }
        if let owner = otherOwner(of: pane) { return PCodeWorkspaceController.focus(owner) }
        if sessionSplit.contains(pane.id) { return focusSessionColumn(pane) }
        var split = sessionSplit
        split.open(pane.id)
        replaceSplit(with: split)
        // Beside a Browser, Board or Terminal there may only be room for one session.
        if visibleSessionColumns.count < 2 { spaceLayout.keep(.sessions) }
        // The session just asked for is the one to show; an older one waits for room.
        if !isShowingColumn(pane.id), let added = sessionSplit.columns.first(where: { $0.paneID == pane.id }),
           let older = visibleSessionColumns.first(where: { $0.paneID != selected }) {
            sessionSplit.move(added.id, onto: older.id)
        }
        // The move above can put a column on screen that was waiting when the split changed.
        closeInspectorsWithoutRoom()
        sessionColumnsChanged()
    }

    /// Focus `pane`'s column. A click already puts the keyboard where it landed; if that
    /// left it in the old column, take it, so typing can't go to the session left behind.
    @MainActor func focusSessionColumn(_ pane: PCodeSessionPane, clicked: Bool = false) {
        guard pane.id != selected else {
            if !clicked { pane.focusInput() }
            return
        }
        navigator.supersede()
        let previous = selectedPane
        let suppressed = suppressNextSelectFocus
        if clicked { suppressNextSelectFocus = true }
        select(pane, recordHistory: false)
        suppressNextSelectFocus = suppressed
        guard clicked else { return }
        DispatchQueue.main.async { [weak self, weak pane, weak previous] in
            guard let self, let pane, self.selectedPane === pane,
                  previous?.ownsFocus(self.window?.firstResponder) == true else { return }
            pane.focusInput()
        }
    }

    /// Take `pane` out of the split. Its session stays open in the sidebar.
    @MainActor func closeSessionColumn(_ pane: PCodeSessionPane) {
        guard sessionSplit.isSplit, sessionSplit.contains(pane.id) else { return }
        leaveNavigationLocation()
        if let nextID = sessionSplit.remove(pane.id), let next = panes.first(where: { $0.id == nextID }) {
            // Leaving an untouched new session discards it, as switching away does.
            select(next, recordHistory: false)
        } else {
            discardIfBlank(pane)
        }
        sessionColumnsChanged()
    }

    /// Swap in `split`, discarding any untouched new session it no longer shows.
    @MainActor func replaceSplit(with split: PCodeSessionSplit) {
        let dropped = splitPanes.filter { !split.contains($0.id) }
        sessionSplit = split
        dropped.forEach(discardIfBlank)
    }

    @MainActor private func discardIfBlank(_ pane: PCodeSessionPane) {
        guard PCodeBlankPane.shouldDiscardOnDeselect(
            isBlank: pane.isBlank, hasDraft: pane.hasDraft, hasShell: pane.shell != nil, restarting: false)
        else { return }
        close(pane)
    }

    @MainActor func closeFocusedColumn() {
        if let pane = selectedPane { closeSessionColumn(pane) }
    }

    @MainActor func moveSessionColumn(_ id: UUID, onto target: UUID) {
        sessionSplit.move(id, onto: target)
        sessionColumnsChanged()
    }

    @MainActor func equalizeSessionColumns() {
        sessionSplit.equalize()
        sessionColumnsChanged()
    }

    @MainActor func arrangeSessionColumns(_ action: PCodeShortcutAction) {
        switch action {
        case .rotateSplits: sessionSplit.rotate()
        case .moveSplitLeft: sessionSplit.moveFocused(-1)
        case .moveSplitRight: sessionSplit.moveFocused(1)
        case .zoomSplit: sessionSplit.toggleZoom()
        default: return
        }
        sessionColumnsChanged()
    }

    /// ⌃⌘[ and ⌃⌘]: the next session column that way, then the next surface.
    @MainActor func focusPane(_ offset: Int) {
        if spaceLayout.focused == .sessions, let id = sessionSplit.neighbour(offset),
           let pane = panes.first(where: { $0.id == id }) {
            focusSessionColumn(pane)
        } else if spaceLayout.isSplit, let right = spaceLayout.right {
            activateSurface(offset < 0 ? spaceLayout.left : right)
        }
    }

    /// Every way into or out of the split comes through here: a session that left gets back
    /// the inspector the split closed, and one that joined makes the columns narrower. Only
    /// this window's sessions are touched; `panes` holds every window's.
    @MainActor func fitInspectorsToSplit(from old: PCodeSessionSplit) {
        let before = Set(old.paneIDs), now = Set(sessionSplit.paneIDs)
        let left = sessionSplit.isSplit ? before.subtracting(now) : before
        for pane in panes where left.contains(pane.id) {
            pane.inspectorState.reopenAfterSplit(
                hasRoom: !PCodeInspectorState.shouldUseOverlay(containerWidth: detailSize.width))
        }
        if !now.isSubset(of: before) { closeInspectorsWithoutRoom() }
    }

    /// A split column too narrow for an inspector would be covered by it instead.
    @MainActor private func closeInspectorsWithoutRoom() {
        // Before the window's first layout there is no width to judge by.
        guard sessionSplit.isSplit, detailSize.width > 0 else { return }
        for column in visibleSessionColumns {
            guard let shown = panes.first(where: { $0.id == column.paneID }), shown.inspectorState.isOpen,
                  PCodeInspectorState.shouldUseOverlay(
                      containerWidth: sessionColumnWidth(of: column.paneID, in: detailSize.width)) else { continue }
            shown.inspectorState.closeForSplit()
        }
    }

    private func sessionColumnsChanged() {
        syncOcclusion()
        saveSpacePresentation()
    }
}
