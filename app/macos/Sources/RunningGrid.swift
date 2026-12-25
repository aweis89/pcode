import AppKit
import SwiftUI

/// Every running session at once, in up to two rows of three, laid over the Sessions space
/// for as long as the reader is watching. The focused tile is the workspace's `selected`
/// session, so typing and commands follow it. The split that was there comes back on closing.
///
/// A tile stays when its session finishes: taking it away would move the others about and
/// hide the result the reader was waiting for.
struct RunningGrid: Equatable {
    static let maxTiles = 6
    static let maxColumns = 3
    /// Enough to follow a transcript, not to read one comfortably.
    static let minTileWidth: CGFloat = 340
    static let minTileHeight: CGFloat = 240

    /// The split to put back.
    private(set) var returnSplit: SessionSplit
    private(set) var tiles: [UUID] = []
    /// Taken out by hand: these stay out until the grid is opened again.
    private(set) var dismissed: Set<UUID> = []
    /// Running sessions there was no tile for.
    private(set) var waitingCount = 0

    init(returnSplit: SessionSplit) { self.returnSplit = returnSplit }

    func contains(_ paneID: UUID) -> Bool { tiles.contains(paneID) }

    /// The tiles, and the sessions waiting underneath to be put back.
    var heldPaneIDs: [UUID] { tiles + returnSplit.paneIDs }

    /// Bring the tiles up to date with `running`, in the order the sessions started. A new one
    /// takes a free place, then that of the longest-shown session in `replaceable` (finished
    /// and read), never one still running. `unattached` more run with no pane here.
    mutating func update(
        running: [UUID], unattached: Int = 0, replaceable: Set<UUID>, exists: (UUID) -> Bool
    ) {
        tiles.removeAll { !exists($0) }
        waitingCount = unattached
        for id in running where !tiles.contains(id) && !dismissed.contains(id) {
            if tiles.count < Self.maxTiles {
                tiles.append(id)
            } else if let index = tiles.firstIndex(where: { replaceable.contains($0) && !running.contains($0) }) {
                tiles[index] = id
            } else {
                waitingCount += 1
            }
        }
    }

    /// Take a tile out, returning the one to focus in its place.
    @discardableResult
    mutating func remove(_ paneID: UUID) -> UUID? {
        guard let index = tiles.firstIndex(of: paneID) else { return nil }
        tiles.remove(at: index)
        dismissed.insert(paneID)
        return tiles.isEmpty ? nil : tiles[min(index, tiles.count - 1)]
    }

    /// `paneID`'s session is closing: it leaves the split underneath as well.
    mutating func close(_ paneID: UUID) -> UUID? {
        returnSplit.remove(paneID)
        return remove(paneID)
    }

    /// The tile `offset` places from `paneID`, or nil past either end.
    func neighbour(of paneID: UUID?, _ offset: Int) -> UUID? {
        guard let paneID, let index = tiles.firstIndex(of: paneID), tiles.indices.contains(index + offset)
        else { return nil }
        return tiles[index + offset]
    }

    // MARK: Layout

    /// How many tiles each row holds: one row while they fit side by side, then two, the
    /// first the fuller one.
    static func rows(_ count: Int, in size: CGSize) -> [Int] {
        guard count > 0 else { return [] }
        let columns = min(maxColumns, max(1, Int(size.width / minTileWidth)))
        if count <= columns { return [count] }
        guard size.height >= 2 * minTileHeight else { return [columns] }
        let shown = min(count, columns * 2)
        return [(shown + 1) / 2, shown / 2]
    }

    /// The tiles there is room for in `size`. The focused one always shows.
    func visible(in size: CGSize, focused: UUID?) -> [UUID] {
        var shown = tiles
        let room = Self.rows(tiles.count, in: size).reduce(0, +)
        while shown.count > room, let index = shown.lastIndex(where: { $0 != focused }) {
            shown.remove(at: index)
        }
        return shown
    }

    static func frames(_ count: Int, in size: CGSize, gap: CGFloat) -> [CGRect] {
        let rows = rows(count, in: size)
        let height = max(0, size.height - gap * CGFloat(rows.count - 1)) / CGFloat(max(1, rows.count))
        return rows.enumerated().flatMap { row, columns in
            let width = max(0, size.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
            return (0..<columns).map { column in
                CGRect(x: CGFloat(column) * (width + gap), y: CGFloat(row) * (height + gap),
                       width: width, height: height)
            }
        }
    }
}

/// Places the tiles from one flat list, so a session moving to another row keeps its views.
private struct RunningGridLayout: Layout {
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, RunningGrid.frames(subviews.count, in: bounds.size, gap: gap)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }
}

struct RunningGridView: View {
    @ObservedObject var workspace: Workspace
    /// Publishes when a session anywhere starts or stops.
    @ObservedObject private var list: SidebarStore
    let grid: RunningGrid
    let covered: Bool
    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    init(workspace: Workspace, grid: RunningGrid, covered: Bool) {
        self.workspace = workspace
        list = workspace.sidebarList
        self.grid = grid
        self.covered = covered
    }

    var body: some View {
        VStack(spacing: ChromeStyle.panelChannelWidth) {
            MessageEveryoneField(workspace: workspace) { workspace.selectedPane?.composer.focus() }
                .pcodeInsetPanel(background: surfaceColors.background,
                                 isDark: !NSColor(surfaceColors.background).isLightColor)
            tiles
        }
        .background(RunningGridEscape(workspace: workspace))
        // A place frees up when a finished tile is read or left, not only when a turn ends.
        .onChange(of: workspace.gridRows.map(\.key)) { _, _ in workspace.updateRunningGrid() }
        .onChange(of: workspace.replaceableTiles) { _, _ in workspace.updateRunningGrid() }
        // Sessions can start while another surface covers this one.
        .onAppear { DispatchQueue.main.async { workspace.updateRunningGrid() } }
    }

    private var tiles: some View {
        GeometryReader { proxy in
            let shown = grid.visible(in: proxy.size, focused: workspace.selected)
            let hidden = grid.tiles.count - shown.count + grid.waitingCount
            RunningGridLayout(gap: ChromeStyle.panelChannelWidth) {
                ForEach(shown, id: \.self) { id in
                    if let pane = workspace.panes.first(where: { $0.id == id }) {
                        RunningTile(
                            workspace: workspace, pane: pane, covered: covered,
                            hiddenCount: id == shown.last ? hidden : 0)
                    }
                }
            }
        }
    }
}

private struct RunningTile: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var pane: SessionPane
    let covered: Bool
    /// Running sessions with no tile on screen, counted on the last one.
    let hiddenCount: Int
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @State private var hovered = false

    private var focused: Bool { pane.id == workspace.selected }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            SessionPaneView(pane: pane, showInspector: false, canOpenInspector: false)
                .id(pane.id)
                .environment(\.pcodeWorkspace, workspace)
                .environment(\.pcodeOverviewHidesComposer, !focused)
                .environment(\.pcodeTranscriptPausePolicy, .coverage(covered: covered))
                .environment(\.pcodeTranscriptGlanced, !focused)
                .background(SpaceClick { event in clicked(event) })
        }
        .pcodeInsetPanel(background: surfaceColors.background,
                         isDark: !NSColor(surfaceColors.background).isLightColor)
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: ChromeStyle.panelCornerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .overlay { ColumnSpotlightOutline(spotlight: workspace.columnSpotlight, paneID: pane.id, alone: focused) }
        .onHover { hovered = $0 }
        // These need the room of the session's own view.
        .onReceive(pane.inspectorState.$revealToken.dropFirst()) { _ in openLater() }
        .onReceive(pane.composer.btwDrawer.$visible.dropFirst()) { if $0 { openLater() } }
    }

    private var header: some View {
        let title = workspace.displayTitle(for: pane)
        let status = workspace.statusResolution(for: .pane(pane))
        return HStack(spacing: 7) {
            Group {
                if status.activity == .idle, status.runningCommands == 0 {
                    Image(systemName: pane.unseen ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(pane.unseen ? Color.pcodeSuccess : .secondary)
                        .help("Finished")
                        .accessibilityLabel("Finished")
                } else {
                    ActivityIndicator(
                        activity: status.activity, failureHelp: status.failureReason,
                        attention: status.attention, runningCommands: status.runningCommands,
                        quiet: status.isQuiet)
                }
            }
            .frame(width: 11, height: 11)
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(focused ? Color.primary.opacity(0.92) : .secondary)
                .lineLimit(1)
            Text(workspace.projectName(for: pane))
                .font(.system(size: 11.5)).foregroundStyle(.tertiary).lineLimit(1)
            Spacer(minLength: 0)
            if hiddenCount > 0 {
                Text("+\(hiddenCount)")
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    .help("\(hiddenCount) more without room here")
            }
            HStack(spacing: 7) {
                Button { workspace.openFromRunningGrid(pane) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .help("Open this session")
                .accessibilityLabel("Open \(title)")
                Button { workspace.removeFromRunningGrid(pane) } label: { Image(systemName: "xmark") }
                    .help("Remove from this view; the session keeps running")
                    .accessibilityLabel("Remove \(title) from this view")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .opacity(focused || hovered ? 1 : 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { workspace.openFromRunningGrid(pane) }
        .simultaneousGesture(TapGesture().onEnded {
            if !focused, workspace.runningGrid != nil { workspace.focusSessionColumn(pane) }
        })
        .help("\(title)\nDouble-click to open")
    }

    /// The click is seen through anything floating above, so only one that lands on this
    /// session's own views counts then.
    private func clicked(_ event: NSEvent) {
        guard !focused else { return }
        if covered || workspace.peek.isShowing
            || !workspace.resources.attention.notificationWatcher.activeToasts.isEmpty {
            guard let content = event.window?.contentView else { return }
            let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            guard pane.ownsFocus(content.hitTest(point)) else { return }
        }
        workspace.focusSessionColumn(pane)
    }

    /// Not while the published change that asked for it is still landing.
    private func openLater() {
        DispatchQueue.main.async { workspace.openFromRunningGrid(pane) }
    }
}

/// Escape closes the grid, once nothing in the focused tile wants it.
private struct RunningGridEscape: NSViewRepresentable {
    let workspace: Workspace

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.workspace = workspace }

    final class MonitorView: NSView {
        weak var workspace: Workspace?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      window.attachedSheet == nil, let workspace = self.workspace,
                      MainActor.assumeIsolated({ workspace.escapeClosesRunningGrid })
                else { return event }
                MainActor.assumeIsolated { workspace.closeRunningGrid() }
                return nil
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

extension Workspace {
    /// Whether `paneID` has a place in this window's Sessions space, in the split or the grid.
    func hasSessionPlace(_ paneID: UUID) -> Bool {
        sessionSplit.contains(paneID) || runningGrid?.contains(paneID) == true
    }

    /// Whether `paneID` belongs to this window: on screen, or in the split under the grid.
    func holdsSession(_ paneID: UUID) -> Bool {
        sessionSplit.contains(paneID) || runningGrid?.heldPaneIDs.contains(paneID) == true
    }

    /// Tiles whose session finished and has been read, which a new one may take the place of.
    var replaceableTiles: Set<UUID> {
        let tiles = runningGrid?.tiles ?? []
        return Set(panes.filter {
            tiles.contains($0.id) && $0.id != selected && !$0.unseen
                && rowFacts.activity(for: .pane($0)) == .idle && rowFacts.runningCommands(for: .pane($0)) == 0
        }.map(\.id))
    }

    /// The running sessions a tile can show: open here, or with a host to attach to.
    var gridRows: [SidebarRow] {
        sidebarList.runningRows.filter { row in
            if case .pane = row { return true }
            return row.sessionID.map { resources.allHostStatuses[$0] != nil } ?? false
        }
    }

    @MainActor func toggleRunningGrid() {
        if runningGrid != nil { closeRunningGrid() } else { openRunningGrid() }
    }

    @MainActor func openRunningGrid() {
        guard runningGrid == nil else { return }
        navigator.supersede()
        if sessionSearch.isActive { endSessionSearch() }
        peek.dismiss(restoreFocus: false)
        var grid = RunningGrid(returnSplit: sessionSplit)
        fill(&grid)
        guard let first = grid.tiles.first else { return }
        let focus = selected.flatMap { grid.contains($0) ? $0 : nil } ?? first
        runningGrid = grid
        // One session in the split underneath, the focused tile, so everything that acts on
        // the split sees a single session.
        var single = SessionSplit()
        single.select(selected ?? focus)
        sessionSplit = single
        spaceLayout.activate(.sessions)
        if let pane = panes.first(where: { $0.id == focus }) { select(pane, recordHistory: false) }
    }

    /// Bring in sessions that started, and drop ones that were closed.
    @MainActor func updateRunningGrid() {
        guard var grid = runningGrid else { return }
        fill(&grid)
        if grid.tiles.isEmpty { return closeRunningGrid() }
        if grid != runningGrid { runningGrid = grid }
    }

    /// Put back the split the grid was opened over. `showingSessions` also brings the
    /// Sessions space forward; without it another surface keeps the window.
    @MainActor func closeRunningGrid(showingSessions: Bool = true) {
        guard let grid = runningGrid else { return }
        runningGrid = nil
        var split = grid.returnSplit
        for id in split.paneIDs where !canRestore(id) { split.remove(id) }
        guard let focus = split.focusedPaneID, canRestore(focus),
              let pane = panes.first(where: { $0.id == focus }) else { return }
        if showingSessions {
            select(pane, recordHistory: false)
        } else if selected != focus {
            selectedPane?.composer.saveDrafts()
            windowStoppedViewing()
            selected = focus
            selectedMaybeSeen()
        }
        sessionSplit = returning(split)
        syncOcclusion()
        saveSpacePresentation()
    }

    /// `split` as it comes back from under the grid: whole, if its maximized session's
    /// neighbouring surface returned meanwhile.
    private func returning(_ split: SessionSplit) -> SessionSplit {
        var split = split
        if spaceLayout.isSplit, split.zoomed { split.toggleZoom() }
        return split
    }

    /// Leave the grid for `pane`, in the focused column of the split it was opened over.
    @MainActor func openFromRunningGrid(_ pane: SessionPane) {
        guard runningGrid != nil else { return }
        closeRunningGrid()
        select(pane)
    }

    /// Take a closing session out, returning the one to show next. Without a tile left, that
    /// is the split underneath.
    @MainActor func closeGridSession(_ pane: SessionPane) -> UUID? {
        guard var grid = runningGrid else { return nil }
        let next = grid.close(pane.id)
        if grid.tiles.isEmpty {
            runningGrid = nil
            sessionSplit = returning(grid.returnSplit)
            return grid.returnSplit.focusedPaneID
        }
        runningGrid = grid
        return next
    }

    @MainActor func removeFromRunningGrid(_ pane: SessionPane) {
        guard var grid = runningGrid else { return }
        let next = grid.remove(pane.id)
        guard let next else { return closeRunningGrid() }
        // The place it leaves goes to a session that was waiting for one.
        fill(&grid)
        runningGrid = grid
        if pane.id == selected, let nextPane = panes.first(where: { $0.id == next }) {
            select(nextPane, recordHistory: false)
        }
    }

    /// The session `offset` places from the focused one, in the grid or the split.
    func sessionNeighbour(_ offset: Int) -> UUID? {
        if let runningGrid { return runningGrid.neighbour(of: selected, offset) }
        return sessionSplit.neighbour(offset)
    }

    @MainActor var escapeClosesRunningGrid: Bool {
        guard runningGrid != nil, spaceLayout.focused == .sessions, !peek.isShowing, !sessionSearchOwnsEscape,
              commandPalette == nil, !showingDirectoryPicker, !showingQuickAddTask, !conductor.isDockedVisible
        else { return false }
        guard WorkspacePreview.active(in: window) == nil else { return false }
        guard let text = window?.firstResponder as? NSTextView, text.isEditable else { return true }
        // Only the focused tile's own editor gives Escape up, and not while it has a use for it.
        guard let composer = selectedPane?.composer, let editor = composer.textView, text === editor else { return false }
        return !editor.hasMarkedText() && !composer.hasActivePopoverOrMenu
            && composer.pendingApproval?.mcpServer == nil && !Dictation.shared.isActive(for: composer)
            && (editor.vi == nil || editor.vi?.mode == .normal)
    }

    private func canRestore(_ paneID: UUID) -> Bool {
        panes.contains { $0.id == paneID && includesProject(projectPath(for: $0)) && otherOwner(of: $0) == nil }
    }

    /// A pane for a session running in the background, attached to as it is for Peek.
    /// Nil without a host to attach to, such as `pcode` in a plain terminal: opening that
    /// would start a host of its own, which forks a session another process holds.
    @MainActor func attachInBackground(_ row: SidebarRow) -> SessionPane? {
        guard let id = row.sessionID, resources.allHostStatuses[id] != nil, resources.releasing[id] == nil,
              let info = resources.sessionHistory.historyByID[id] ?? peekTarget(for: row).info else { return nil }
        return open(info, select: false)
    }

    @MainActor private func fill(_ grid: inout RunningGrid) {
        var running: [UUID] = []
        var unattached = 0
        for row in gridRows {
            switch row {
            case .pane(let pane):
                if otherOwner(of: pane) == nil, !grid.dismissed.contains(pane.id) { running.append(pane.id) }
            case .dormant, .hosted, .recent:
                // Past the last place, attaching would only cost a connection.
                guard running.count < RunningGrid.maxTiles else { unattached += 1; continue }
                guard let pane = attachInBackground(row) else { continue }
                running.append(pane.id)
            }
        }
        grid.update(
            running: running, unattached: unattached, replaceable: replaceableTiles, exists: canRestore)
    }
}
