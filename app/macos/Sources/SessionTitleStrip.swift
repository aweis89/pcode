import AppKit
import SwiftUI

/// Where session names go in the window title bar while the window is split, so each sits
/// directly above its own session and none needs a row of its own.
struct SessionTitles: Equatable {
    struct Slot: Identifiable, Equatable {
        /// The column's id, which outlives the session in it.
        let id: UUID
        let paneID: UUID
        let minX: CGFloat
        let width: CGFloat
    }

    /// The part of the window the title bar and the spaces below it share.
    struct Span: Equatable {
        /// Where the spaces start, right of the sidebar, and how much room they have.
        let detailMinX: CGFloat
        let detailWidth: CGFloat
        /// Where the title bar's own leading and trailing controls leave off.
        let leading: CGFloat
        let trailing: CGFloat
    }

    /// A name with less room than this gets a row above its session instead. It fits the
    /// change counts, the attachments and the split's buttons beside a short name.
    static let minTitleWidth: CGFloat = 289
    /// With less than this, the changes beside a name drop their words. The focused
    /// session's controls fold into one button rather than leave a long name less.
    static let comfortableTitleWidth: CGFloat = 419
    /// Between a name and the controls after it.
    static let controlsGap: CGFloat = 10

    let slots: [Slot]
    /// Columns of this split that are off screen: zoomed away, or waiting for room.
    let hiddenCount: Int

    /// The room offered to the focused session's controls: what the last name, `titleIdeal`
    /// wide in full, can spare, but never less than `minimum`, their folded width.
    func controlsRoom(titleIdeal: CGFloat, minimum: CGFloat, in span: Span) -> CGFloat {
        guard let last = slots.last else { return minimum }
        let title = min(titleIdeal, Self.comfortableTitleWidth)
        return max(minimum, span.trailing - Self.controlsGap - last.minX - title)
    }

    /// `slot` less whatever the controls, `controlsWidth` wide, cover of it.
    func visibleWidth(of slot: Slot, controlsWidth: CGFloat, in span: Span) -> CGFloat {
        max(0, min(slot.width, span.trailing - controlsWidth - Self.controlsGap - slot.minX))
    }

    /// The title-bar room above each column, or nil if any name would be squeezed: names
    /// stay together, all in the title bar or all in rows. `controls` is what the focused
    /// session's controls usually take. It is an allowance, not a measurement, so moving
    /// focus never changes the answer and shifts every transcript.
    static func slots(
        for columns: [SessionSplit.Column], width: CGFloat, minX: CGFloat, gap: CGFloat,
        controls: CGFloat, in span: Span
    ) -> [Slot]? {
        var edge = minX
        var slots: [Slot] = []
        for column in columns {
            let start = max(edge, span.leading)
            let end = edge + width
            guard min(end, span.trailing - controls - controlsGap) - start >= minTitleWidth else { return nil }
            slots.append(Slot(id: column.id, paneID: column.paneID, minX: start, width: end - start))
            edge = end + gap
        }
        return slots.isEmpty ? nil : slots
    }
}

extension Workspace {
    /// Title-bar places for the sessions on screen, or nil when the window isn't split or
    /// they don't fit.
    func sessionTitles(in span: SessionTitles.Span, controls: CGFloat) -> SessionTitles? {
        guard namesPanes, spaceLayout.visible.contains(.sessions) else { return nil }
        let space = spaceLayout.width(of: .sessions, in: span.detailWidth, fraction: spaceFraction)
        let onRight = spaceLayout.isSplit && spaceLayout.right == .sessions
        let columns = sessionColumnLayout(in: space)
        return SessionTitles.slots(
            for: columns.shown, width: columns.width,
            minX: span.detailMinX + (onRight ? span.detailWidth - space : 0),
            gap: ChromeStyle.panelChannelWidth, controls: controls, in: span
        ).map { .init(slots: $0, hiddenCount: sessionSplit.columns.count - columns.shown.count) }
    }
}

/// The names of the sessions on screen, each above its own in the window title bar, then the
/// focused session's controls. The space around them still drags the window.
struct SessionTitleStrip<Controls: View>: View {
    let workspace: Workspace
    let titles: SessionTitles
    let span: SessionTitles.Span
    /// The controls' width once folded.
    let minControlsWidth: CGFloat
    @ViewBuilder let controls: () -> Controls
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SessionTitleLayout(titles: titles, span: span, minControlsWidth: minControlsWidth) {
            ForEach(titles.slots) { slot in
                if let pane = workspace.panes.first(where: { $0.id == slot.paneID }) {
                    SessionColumnTitle(
                        workspace: workspace, pane: pane, columnID: slot.id,
                        // What it gets at best: its real width depends on what it asks for.
                        width: titles.visibleWidth(of: slot, controlsWidth: minControlsWidth, in: span),
                        hiddenCount: slot.id == titles.slots.last?.id ? titles.hiddenCount : 0,
                        showsProject: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .sessionTitleSlot(slot)
                }
            }
            // In step with the columns below.
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: titles.slots.map(\.id))
            controls()
        }
    }
}

private struct SessionTitleSlotKey: LayoutValueKey {
    static let defaultValue: SessionTitles.Slot? = nil
}

extension View {
    /// Marks a name for `SessionTitleLayout`.
    func sessionTitleSlot(_ slot: SessionTitles.Slot) -> some View {
        layoutValue(key: SessionTitleSlotKey.self, value: slot)
    }
}

/// Names (`sessionTitleSlot`) and the controls after them, placed in one pass: a name gets
/// exactly what the controls leave. Handing the controls' width over through state let a late
/// report from the session losing focus draw the name underneath them.
struct SessionTitleLayout: Layout {
    let titles: SessionTitles
    let span: SessionTitles.Span
    let minControlsWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let last = subviews.first { $0[SessionTitleSlotKey.self] != nil && $0[SessionTitleSlotKey.self] == titles.slots.last }
        let room = ProposedViewSize(
            width: titles.controlsRoom(
                titleIdeal: last?.sizeThatFits(.unspecified).width ?? 0, minimum: minControlsWidth, in: span),
            height: bounds.height)
        var controlsWidth: CGFloat = 0
        for controls in subviews where controls[SessionTitleSlotKey.self] == nil {
            controlsWidth = max(controlsWidth, controls.sizeThatFits(room).width)
            controls.place(
                at: CGPoint(x: bounds.minX + span.trailing, y: bounds.midY), anchor: .trailing, proposal: room)
        }
        for title in subviews {
            guard let slot = title[SessionTitleSlotKey.self] else { continue }
            title.place(
                at: CGPoint(x: bounds.minX + slot.minX, y: bounds.minY),
                proposal: ProposedViewSize(
                    width: titles.visibleWidth(of: slot, controlsWidth: controlsWidth, in: span),
                    height: bounds.height))
        }
    }
}

/// A session's status and name while the window is split, and its pane's controls at the far
/// end. The name is the pane's handle: drag it to move the pane, double-click to maximize.
struct SessionColumnTitle: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var pane: SessionPane
    let columnID: UUID
    /// Room for all of it: the name, the changes and the buttons.
    let width: CGFloat
    /// Columns of this split that are off screen: zoomed away, or waiting for room.
    let hiddenCount: Int
    var showsProject = false
    /// A row of its own above the column: all of it takes clicks and drags, not just the name.
    var fillsRow = false
    @State private var hovered = false
    @State private var dropTarget: UUID?

    var body: some View {
        let paneID = workspace.sessionsPane(pane.id)
        HStack(spacing: 4) {
            Group {
                if workspace.sessionSplit.isSplit {
                    label
                        .onDrop(of: [SessionColumnDrop.dragType], delegate: SessionColumnDrop(
                            workspace: workspace, column: { _ in columnID }, target: $dropTarget))
                        .onDrag { SessionColumnDrop.provider(for: columnID) }
                } else {
                    label.onDrag { WorkspaceSurface.sessions.dragProvider() }
                }
            }
            .contextMenu { PaneMenuItems(workspace: workspace, pane: paneID) }
            .layoutPriority(1)
            // The space between still drags the window in the title bar.
            Spacer(minLength: 0)
            PaneControls(workspace: workspace, pane: paneID)
                .layoutPriority(2)
                .padding(.trailing, fillsRow ? 4 : 0)
        }
    }

    private var label: some View {
        let split = workspace.sessionSplit.isSplit
        let focused = pane.id == workspace.selected
        let highlighted = focused && (split || workspace.spaceLayout.focused == .sessions)
        let title = workspace.displayTitle(for: pane)
        let status = workspace.statusResolution(for: .pane(pane))
        return HStack(spacing: 7) {
            if status.activity != .idle || status.runningCommands > 0 {
                ActivityIndicator(
                    activity: status.activity, failureHelp: status.failureReason, attention: status.attention,
                    runningCommands: status.runningCommands)
                    .frame(width: 10, height: 10)
            }
            ViewThatFits(in: .horizontal) {
                if showsProject {
                    HStack(spacing: 7) {
                        name(title, focused: focused)
                        Text(project).font(.system(size: 11.5)).foregroundStyle(.secondary.opacity(0.72)).lineLimit(1)
                    }
                }
                name(title, focused: focused)
            }
            ForkTreeButton(workspace: workspace, resources: workspace.resources, pane: pane)
                .layoutPriority(1)
            if hiddenCount > 0 {
                Text("+\(hiddenCount)")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                    .help(workspace.sessionSplit.zoomed ? "Hidden while zoomed" : "Hidden until the window is wider")
            }
            HStack(spacing: SessionOutputPill.spacing) {
                changes.layoutPriority(1)
                SessionAssetsButton(
                    workspace: workspace, pane: pane,
                    showsWords: width >= SessionTitles.comfortableTitleWidth + 100)
            }
            // The column can change session, whose totals are not a rise of the last one's.
            .id(pane.id)
            .layoutPriority(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background {
            RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
                .fill(dropTarget != nil ? Color.accentColor.opacity(0.17)
                    : Color.primary.opacity(highlighted ? 0.08 : hovered ? 0.04 : 0))
        }
        .frame(maxWidth: fillsRow ? .infinity : nil, alignment: .leading)
        .frame(height: fillsRow ? 28 : nil)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture {
            workspace.activateSurface(.sessions)
            workspace.focusSessionColumn(pane)
        }
        // Simultaneous, so a single click focuses at once instead of waiting for a second.
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            workspace.toggleMaximize(workspace.sessionsPane(pane.id))
        })
        .help("\(title)\n\(project)\nDrag to move this pane; double-click to maximize")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(split && focused ? "\(title), focused" : title)
    }

    private var changes: some View {
        WorkTitleStatus(
            pane: pane, workspace: workspace, showsWords: width >= SessionTitles.comfortableTitleWidth)
    }

    private var project: String {
        let worktree = workspace.info(for: pane)?.worktreeName ?? pane.worktreeName
        return [workspace.projectName(for: pane), worktree ?? ""].filter { !$0.isEmpty }.joined(separator: " / ")
    }

    private func name(_ title: String, focused: Bool) -> some View {
        Text(title)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(focused ? Color.primary.opacity(0.92) : .secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}
