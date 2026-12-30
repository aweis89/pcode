import SwiftUI

/// What opening a session would do to the sessions on screen, worked out before it happens
/// so the buttons that do it can show it. Built from the split as it is and as it would be,
/// never from separate rules, so it can't disagree with the click.
struct OpenPreview: Equatable {
    enum Effect: Equatable {
        /// It belongs to another Space, which opens instead.
        case otherSpace
        /// It is on screen in another window, which comes forward instead.
        case otherWindow
        /// It already has a column.
        case focus
        /// It takes over the lone session's place.
        case show
        /// It gets a column of its own and every session on screen stays.
        case add
        /// It takes the place of a session on screen or in the split.
        case replace
    }

    let effect: Effect
    /// Columns on screen afterwards, and which of them the session lands in.
    var columns = 1
    var landing = 0
    /// The session that leaves the split.
    var removed: UUID?
    /// The session that stays in the split but goes off screen for want of room.
    var hidden: UUID?
    /// The session whose place it takes: the one seen to go, if any is.
    var displaced: UUID? { hidden ?? removed }

    /// It opens somewhere other than this window.
    init(elsewhere effect: Effect) { self.effect = effect }

    /// `shownBefore` and `shownAfter` are the sessions on screen, left to right.
    init(
        opening paneID: UUID, from before: SessionSplit, showing shownBefore: [UUID],
        to after: SessionSplit, showing shownAfter: [UUID]
    ) {
        columns = max(1, shownAfter.count)
        landing = shownAfter.firstIndex(of: paneID) ?? 0
        if before.contains(paneID) {
            effect = .focus
        } else if !after.isSplit {
            effect = .show
        } else {
            let removed = before.paneIDs.first { !after.contains($0) }
            let hidden = shownBefore.first { $0 != removed && !shownAfter.contains($0) }
            effect = removed != nil || hidden != nil ? .replace : .add
            self.removed = removed
            self.hidden = hidden
        }
    }

    /// Where it lands, when there is more than one place it could.
    private var place: String? {
        guard columns > 1 else { return nil }
        if landing == 0 { return "left" }
        return landing == columns - 1 ? "right" : "middle"
    }

    /// One line for the Peek header. The name comes last, so a long one is what gets cut.
    func caption(title: (UUID) -> String) -> String {
        switch effect {
        case .otherSpace: return "Open in its own Space"
        case .otherWindow: return "Go to its window"
        case .focus: return "Go to its column"
        case .show: return "Open here"
        case .add: return "Add a column on the \(place ?? "right")"
        case .replace:
            return "Replace\(place.map { " \($0)" } ?? ""): \(displaced.map(title) ?? "")"
        }
    }

    /// The tooltip and accessibility hint: the caption, plus what becomes of the others.
    func explanation(title: (UUID) -> String) -> String {
        var lines = [caption(title: title)]
        if let hidden { lines.append("“\(title(hidden))” stays in the split, off screen until there is room.") }
        if let removed { lines.append("“\(title(removed))” leaves the split and stays open in the sidebar.") }
        return lines.joined(separator: "\n")
    }

    /// The sidebar menu's name for opening a session alongside.
    func menuTitle(title: (UUID) -> String) -> String {
        guard let displaced else { return "Open Alongside" }
        let name = title(displaced)
        return "Open Alongside, Replacing “\(name.count > 32 ? name.prefix(31) + "…" : name)”"
    }
}

/// The columns as they would be, the landing one filled, badged with a plus when it is
/// extra or swap arrows when it takes another session's place.
struct OpenPreviewGlyph: View {
    let preview: OpenPreview

    private static let size = CGSize(width: 19, height: 13)

    private var badge: String? {
        switch preview.effect {
        case .add: "plus"
        case .replace: "arrow.left.arrow.right"
        case .focus, .show, .otherSpace, .otherWindow: nil
        }
    }

    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(0..<preview.columns, id: \.self) { index in
                let shape = RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                if index == preview.landing {
                    shape.fill(Color.accentColor)
                } else {
                    shape.strokeBorder(.primary.opacity(0.55), lineWidth: 1)
                }
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .overlay(alignment: .topTrailing) {
            if let badge {
                Image(systemName: badge)
                    .font(.system(size: 6, weight: .black))
                    .foregroundStyle(.white)
                    .frame(width: 10, height: 10)
                    .background(Circle().fill(preview.effect == .replace ? Color.orange : .green))
                    .offset(x: 5, y: -5)
            }
        }
        .accessibilityHidden(true)
    }
}

extension Workspace {
    /// The split and surfaces after giving `paneID` a column, which `addSessionColumn` applies
    /// and `previewOpeningAlongside` describes.
    func layoutAdding(_ paneID: UUID, in layout: SpaceLayout) -> (split: SessionSplit, layout: SpaceLayout) {
        var split = sessionSplit, layout = layout
        split.open(paneID)
        // Beside a Browser, Board or Terminal there may only be room for one session.
        if visibleColumns(of: split, in: layout).count < 2 { layout.keep(.sessions) }
        // The session just asked for is the one to show; an older one waits for room.
        let shown = visibleColumns(of: split, in: layout)
        if !shown.contains(where: { $0.paneID == paneID }),
           let added = split.columns.first(where: { $0.paneID == paneID }),
           let older = shown.first(where: { $0.paneID != selected }) {
            split.move(added.id, onto: older.id)
        }
        return (split, layout)
    }

    /// What `openAlongside` would do with this session.
    @MainActor func previewOpeningAlongside(_ target: PeekTarget) -> OpenPreview {
        guard selectedPane != nil else { return previewOpening(target) }
        return preview(target) { paneID, layout in layoutAdding(paneID, in: layout) }
    }

    /// What `openPeekTarget` would do with this session.
    @MainActor func previewOpening(_ target: PeekTarget) -> OpenPreview {
        preview(target) { paneID, layout in
            var split = sessionSplit
            split.select(paneID)
            return (split, layout)
        }
    }

    @MainActor private func preview(
        _ target: PeekTarget,
        opening: (UUID, SpaceLayout) -> (split: SessionSplit, layout: SpaceLayout)
    ) -> OpenPreview {
        let pane = panes.first { target.matches(paneID: $0.id, sessionID: $0.sessionID) }
        let project = pane.map { projectPath(for: $0) } ?? target.info?.normalizedProjectPath
        if pane.flatMap(otherOwner) != nil { return OpenPreview(elsewhere: .otherWindow) }
        if project.map(includesProject) == false { return OpenPreview(elsewhere: .otherSpace) }
        // A saved session has no pane yet; any id stands in for the one it will get.
        let paneID = pane?.id ?? UUID()
        var layout = spaceLayout
        layout.activate(.sessions)
        let after = opening(paneID, layout)
        return OpenPreview(
            opening: paneID,
            from: sessionSplit, showing: visibleSessionColumns.map(\.paneID),
            to: after.split, showing: visibleColumns(of: after.split, in: after.layout).map(\.paneID))
    }

    func openPreviewTitle(_ paneID: UUID) -> String {
        panes.first { $0.id == paneID }.map { displayTitle(for: $0) } ?? "session"
    }
}

/// The top row of a session Peek card: its name, then the buttons that open it. Each button
/// shows where the session would land, and hovering one says so in place of the name.
struct PeekHeader<Title: View, Status: View>: View {
    private enum Choice { case open, alongside }

    @ObservedObject var workspace: Workspace
    let target: PeekTarget
    let pinned: Bool
    let showsBadge: Bool
    let cardBackground: Color
    let onOpen: () -> Void
    let onOpenAlongside: () -> Void
    let onClose: () -> Void
    @ViewBuilder let title: () -> Title
    /// What the session changed, at the leading end.
    @ViewBuilder let status: (_ showsWords: Bool) -> Status
    @State private var hovered: Choice?
    @State private var leadingWidth: CGFloat = 0
    @State private var width: CGFloat = 0

    /// Space kept clear on each side of the centered name: three 26pt buttons 6pt apart, plus a gap.
    private static var buttonsClearance: CGFloat { 102 }
    private static var leadingMaxWidth: CGFloat { 274 }
    /// The status drops its words before the name has less than this.
    private static var minTitleWidth: CGFloat { 180 }

    /// Hide the "Open alongside" button when there is no open session to open beside, since
    /// `previewOpeningAlongside` falls back to the same `.show` action as the primary button.
    static func showsAlongsideButton(hasSelectedPane: Bool) -> Bool {
        hasSelectedPane
    }

    var body: some View {
        let open = workspace.previewOpening(target)
        let showsAlongside = Self.showsAlongsideButton(hasSelectedPane: workspace.selectedPane != nil)
        let alongside = showsAlongside ? workspace.previewOpeningAlongside(target) : open
        let activeHover: Choice? = (hovered == .alongside && !showsAlongside) ? nil : hovered
        // Centered like the window's title. Both sides keep the buttons' width clear, so the
        // name stays centered on the card and is cut off before it reaches them. A status
        // wider than that moves it over.
        ZStack(alignment: .trailing) {
            title()
                .frame(maxWidth: .infinity)
                .padding(.leading, max(Self.buttonsClearance, leadingWidth + 10))
                .padding(.trailing, Self.buttonsClearance)
                .opacity(activeHover == nil ? 1 : 0)
            // Makes way for a button's caption, like the name.
            HStack(spacing: 6) {
                if showsBadge { PeekBadge().allowsHitTesting(false) }
                status(width >= Self.leadingMaxWidth + Self.minTitleWidth + Self.buttonsClearance)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { leadingWidth = $0 }
            .frame(maxWidth: Self.leadingMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(activeHover == nil ? 1 : 0)
            .allowsHitTesting(activeHover == nil)
            if let activeHover {
                Text((activeHover == .open ? open : alongside).caption(title: workspace.openPreviewTitle))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, Self.buttonsClearance)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 6) {
                button(.open, open, label: target.isOpen ? "Switch to session" : "Open session", action: onOpen)
                if showsAlongside {
                    button(.alongside, alongside, label: "Open alongside", action: onOpenAlongside)
                }
                if pinned {
                    PeekIconButton(
                        help: "Close Peek (Esc)", accessibilityLabel: "Close Peek",
                        cardBackground: cardBackground, action: onClose
                    ) {
                        Image(systemName: "xmark").font(.system(size: 10.5, weight: .semibold))
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: showsAlongside) { _, shown in
            if !shown, hovered == .alongside { hovered = nil }
        }
        // Outline the column that goes off screen, and keep up if focus or the split changes
        // while the pointer rests on a button.
        .onChange(of: activeHover.flatMap { ($0 == .open ? open : alongside).displaced }) { _, leaving in
            if let leaving {
                workspace.columnSpotlight.show(leaving, .replacing)
            } else {
                workspace.columnSpotlight.clear(.replacing)
            }
        }
        // A click takes the card away without the pointer leaving the button.
        .onDisappear { workspace.columnSpotlight.clear(.replacing) }
    }

    private func button(
        _ choice: Choice, _ preview: OpenPreview, label: String, action: @escaping () -> Void
    ) -> some View {
        PeekIconButton(
            help: preview.explanation(title: workspace.openPreviewTitle), accessibilityLabel: label,
            cardBackground: cardBackground,
            onHover: { inside in
                if inside { hovered = choice } else if hovered == choice { hovered = nil }
            },
            action: action
        ) {
            // With one place to open it, the arrow says it better than a lone filled box.
            if preview.columns > 1 {
                OpenPreviewGlyph(preview: preview)
            } else {
                Image(systemName: "arrow.up.right.square").font(.system(size: 12, weight: .medium))
            }
        }
    }
}

/// The sidebar menu's Open Alongside, which names the session it would replace.
struct OpenAlongsideMenuItem: View {
    @ObservedObject var workspace: Workspace
    let row: SidebarRow

    var body: some View {
        let preview = workspace.previewOpeningAlongside(workspace.peekTarget(for: row))
        Button { workspace.openAlongside(row) } label: {
            Label(preview.menuTitle(title: workspace.openPreviewTitle), systemImage: "rectangle.split.2x1")
        }
    }
}
