import AppKit
import SwiftUI

/// Where session names go in the window title bar while the window is split, so each sits
/// directly above its own session and none needs a row of its own.
struct PCodeSessionTitles: Equatable {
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
    /// change counts and the split's buttons beside a short name.
    static let minTitleWidth: CGFloat = 230
    /// With less than this, the changes beside a name drop their words.
    static let minWidthForStatusWords: CGFloat = 360
    /// Between a name and the controls after it.
    static let controlsGap: CGFloat = 10

    let slots: [Slot]
    /// Columns of this split that are off screen: zoomed away, or waiting for room.
    let hiddenCount: Int

    /// How far the focused session's controls may reach in from the right.
    func maxControlsWidth(in span: Span) -> CGFloat {
        guard let last = slots.last else { return 0 }
        return max(0, span.trailing - Self.controlsGap - last.minX - Self.minTitleWidth)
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
        for columns: [PCodeSessionSplit.Column], width: CGFloat, minX: CGFloat, gap: CGFloat,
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

extension PCodeWorkspace {
    /// Title-bar places for the sessions on screen, or nil when the window isn't split or
    /// they don't fit.
    func sessionTitles(in span: PCodeSessionTitles.Span, controls: CGFloat) -> PCodeSessionTitles? {
        guard sessionSplit.isSplit || spaceLayout.isSplit, spaceLayout.visible.contains(.sessions) else { return nil }
        let space = spaceLayout.width(of: .sessions, in: span.detailWidth, fraction: spaceFraction)
        let onRight = spaceLayout.isSplit && spaceLayout.right == .sessions
        let columns = sessionColumnLayout(in: space)
        return PCodeSessionTitles.slots(
            for: columns.shown, width: columns.width,
            minX: span.detailMinX + (onRight ? span.detailWidth - space : 0),
            gap: PCodeChromeStyle.panelChannelWidth, controls: controls, in: span
        ).map { .init(slots: $0, hiddenCount: sessionSplit.columns.count - columns.shown.count) }
    }
}

/// The names of the sessions on screen, each above its own in the window title bar. The
/// space around them still drags the window.
struct PCodeSessionTitleStrip: View {
    let workspace: PCodeWorkspace
    let titles: PCodeSessionTitles
    let span: PCodeSessionTitles.Span
    /// Measured width of the focused session's controls, which float over the last name's end.
    let controlsWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .leading) {
            ForEach(titles.slots) { slot in
                if let pane = workspace.panes.first(where: { $0.id == slot.paneID }) {
                    let width = titles.visibleWidth(of: slot, controlsWidth: controlsWidth, in: span)
                    PCodeSessionColumnTitle(
                        workspace: workspace, pane: pane, columnID: slot.id, width: width,
                        hiddenCount: slot.id == titles.slots.last?.id ? titles.hiddenCount : 0,
                        showsProject: true)
                        .frame(width: width, alignment: .leading)
                        .offset(x: slot.minX)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        // In step with the columns below.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: titles.slots.map(\.id))
    }
}

/// A session's status and name while the window is split. In a session split it is also the
/// column's drag handle and carries its zoom and close buttons.
struct PCodeSessionColumnTitle: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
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
        if workspace.sessionSplit.isSplit {
            label
                .onDrop(of: [PCodeSessionColumnDrop.dragType], delegate: PCodeSessionColumnDrop(
                    workspace: workspace, column: { _ in columnID }, target: $dropTarget))
                .onDrag { PCodeSessionColumnDrop.provider(for: columnID) }
        } else {
            HStack(spacing: 0) {
                label
                changes
            }
        }
    }

    private var label: some View {
        let split = workspace.sessionSplit.isSplit
        let focused = pane.id == workspace.selected
        let title = workspace.displayTitle(for: pane)
        let status = workspace.statusResolution(for: .pane(pane))
        return HStack(spacing: 7) {
            if status.activity != .idle || status.runningCommands > 0 {
                PCodeActivityIndicator(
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
            if hiddenCount > 0 {
                Text("+\(hiddenCount)")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                    .help(workspace.sessionSplit.zoomed ? "Hidden while zoomed" : "Hidden until the window is wider")
            }
            if split {
                changes
                buttons.opacity(focused || hovered ? 1 : 0)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background {
            // Only a session split has a focused one to tell apart.
            RoundedRectangle(cornerRadius: PCodeChromeStyle.titleBarCornerRadius, style: .continuous)
                .fill(dropTarget != nil ? Color.accentColor.opacity(0.17)
                    : Color.primary.opacity(split && focused ? 0.08 : hovered ? 0.04 : 0))
        }
        .frame(maxWidth: fillsRow ? .infinity : nil, alignment: .leading)
        .frame(height: fillsRow ? 28 : nil)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture {
            workspace.activateSurface(.sessions)
            workspace.focusSessionColumn(pane)
        }
        .help(split ? "\(title)\n\(project)\nDrag to move this session" : "\(title)\n\(project)")
        // A lone session's name has nothing to click, so it drags the window like the bar around it.
        .allowsHitTesting(split)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(split && focused ? "\(title), focused" : title)
    }

    private var changes: some View {
        PCodeWorkTitleStatus(
            pane: pane, workspace: workspace, showsWords: width >= PCodeSessionTitles.minWidthForStatusWords)
            .layoutPriority(1)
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

    private var buttons: some View {
        let zoomed = workspace.sessionSplit.zoomed
        return HStack(spacing: 7) {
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
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
        .fixedSize()
    }
}
