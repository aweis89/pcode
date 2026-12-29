import AppKit
import SwiftUI

/// How the Running section fits the height the sidebar has for it. It never scrolls and never
/// cuts a row: it shows whole rows and "3 more" for the rest, or, with room for fewer than two,
/// one line for them all. What isn't shown is in a card beside it.
enum RunningTray {
    enum Presentation: Equatable {
        /// Folded away by the user.
        case folded
        /// No room for rows: one line that stands for all of them.
        case line
        case rows(Int)
    }

    /// `FlatSidebarSectionsView`'s rows and the space around them. A row is half a point less on
    /// a Retina screen, which only leaves a little space at the end.
    static let rowHeight: CGFloat = 44
    private static let rowGap: CGFloat = 2
    private static let rowsMargin: CGFloat = 2 + 6
    /// `SidebarSectionEdge`'s two heights.
    static let edgeHeight: CGFloat = 22
    static let lineHeight: CGFloat = 28
    static let moreHeight: CGFloat = 28
    /// One row beside "5 more" reads as the whole list with something odd under it.
    static let minimumRows = 2

    static let collapsedKey = "PCodeSidebarRunningCollapsed"

    static func rowsHeight(_ rows: Int) -> CGFloat {
        rowsMargin + CGFloat(rows) * rowHeight + CGFloat(max(0, rows - 1)) * rowGap
    }

    static func height(_ presentation: Presentation, of count: Int) -> CGFloat {
        switch presentation {
        case .folded, .line: lineHeight
        case .rows(let shown): edgeHeight + rowsHeight(shown) + (shown < count ? moreHeight : 0)
        }
    }

    /// `count` sessions in `room`. Given the height this comes to, it gives the same answer.
    static func fit(_ count: Int, in room: CGFloat) -> Presentation {
        let slack = room + 0.5
        if height(.rows(count), of: count) <= slack { return .rows(count) }
        let shown = (minimumRows..<max(minimumRows, count)).last { height(.rows($0), of: count) <= slack }
        return shown.map(Presentation.rows) ?? .line
    }

    /// The tray's height with `rows` rows (none while folded) in `room`.
    static func idealHeight(_ rows: Int, in room: CGFloat = .infinity) -> CGFloat {
        rows == 0 ? lineHeight : height(fit(rows, in: room), of: rows)
    }

    /// The rows to show and the ones for the card, both in order. The open session always
    /// shows, in place of the last that would have.
    static func split<Row>(_ rows: [Row], showing count: Int, isOpen: (Row) -> Bool) -> (shown: [Row], hidden: [Row]) {
        guard count > 0 else { return ([], rows) }
        guard count < rows.count else { return (rows, []) }
        guard let open = rows.firstIndex(where: isOpen), open >= count else {
            return (Array(rows.prefix(count)), Array(rows.dropFirst(count)))
        }
        var hidden = Array(rows.dropFirst(count - 1))
        let row = hidden.remove(at: open - (count - 1))
        return (Array(rows.prefix(count - 1)) + [row], hidden)
    }

    /// Tells `SidebarFooterLayout` how many rows the tray has, none while it is folded.
    struct RowCount: LayoutValueKey {
        static let defaultValue = 0
    }
}

/// The Running section of To Do and Status, anchored to the bottom right above Done or Read.
struct RunningFooter<Content: View>: View {
    let count: Int
    let rows: [SidebarRowList.FolderRow]
    /// The selected row's key when it lives inside Running, else `nil`.
    let selectedRowKey: String?
    /// The selected row this last unfolded for. The open session leaves Running for each
    /// question it asks, and coming back must not undo the user folding the section. Kept by
    /// the sidebar, since this view goes away with the last running session.
    @Binding var revealedRowKey: String?
    let workspace: Workspace
    @ViewBuilder var content: ([SidebarRowList.FolderRow]) -> Content
    @AppStorage(RunningTray.collapsedKey) private var collapsed = false
    @State private var card = RunningCardState.closed
    @State private var unfolding = false

    private func unfoldForSelection() {
        guard let selectedRowKey, selectedRowKey != revealedRowKey else { return }
        revealedRowKey = selectedRowKey
        collapsed = false
    }

    var body: some View {
        // Read here, where a new session and the height the layout gives for it come together.
        GeometryReader { geometry in
            tray(collapsed ? .folded : RunningTray.fit(rows.count, in: geometry.size.height))
        }
        .clipped()
        .onAppear { unfoldForSelection() }
        .onChange(of: selectedRowKey) { _, _ in unfoldForSelection() }
        // Here and not in the button, which can go with the card still open.
        .onChange(of: card != .closed) { _, isOpen in cardChanged(isOpen: isOpen) }
        .onDisappear {
            if card != .closed { cardChanged(isOpen: false) }
        }
        // Last: the modifiers above would keep it from the layout.
        .layoutValue(key: RunningTray.RowCount.self, value: collapsed ? 0 : rows.count)
    }

    private func tray(_ presentation: RunningTray.Presentation) -> some View {
        let shown = if case .rows(let shown) = presentation { shown } else { 0 }
        let split = RunningTray.split(rows, showing: shown) { $0.row.key == selectedRowKey }
        let needsCard = presentation != .folded && !split.hidden.isEmpty
        return VStack(spacing: 0) {
            if presentation != .line {
                SidebarSectionEdge(kind: .running, count: count, collapsed: Binding(get: { collapsed }, set: {
                    collapsed = $0
                    unfolding = !$0
                })) {
                    RunningDot()
                } controls: {
                    RunningControls(workspace: workspace)
                }
            }
            if shown > 0 { content(split.shown) }
            // One button for both forms, so its card stays open from one to the other.
            if needsCard { cardLine(split.hidden, isAlone: presentation == .line) }
        }
        .onChange(of: presentation) { _, new in
            // Unfolded where the rows don't fit: the card, instead of seeming to do nothing.
            if unfolding, new == .line { card = .pinned }
            unfolding = false
        }
        .onChange(of: needsCard) { _, needsCard in
            if !needsCard { card = .closed }
        }
    }

    private func cardChanged(isOpen: Bool) {
        // The card is over where Peek goes, so the sidebar's rows leave Peek alone meanwhile.
        if isOpen { workspace.peek.clearHoverAndUnpinned() }
        workspace.peek.setCard(.running, isOpen: isOpen)
        // Before the card takes the keyboard, which would hide a sidebar that hides itself.
        workspace.sidebar.isShowingPopover = isOpen
        guard !isOpen else { return }
        workspace.peek.rowsClosed()
        workspace.sidebar.scheduleHideIfPointerOutside()
    }

    /// `isAlone` stands for the whole section, not for what is left after some rows.
    private func cardLine(_ hidden: [SidebarRowList.FolderRow], isAlone: Bool) -> some View {
        let title = isAlone ? hidden.first { $0.row.key == selectedRowKey }
            .map { workspace.rowFacts.displayTitle(for: $0.row) } : nil
        let label = isAlone ? "Running, \(count) sessions" + (title.map { ", viewing \($0)" } ?? "")
            : "\(hidden.count) more running sessions"
        return HStack(spacing: 0) {
            RunningCardButton(
                state: $card, workspace: workspace, rows: hidden,
                clearance: isAlone ? RunningControls.width + 14 : 0, label: label, content: content
            ) { lit in
                if isAlone { summary(title, lit: lit) } else { more(hidden.count, lit: lit) }
            }
            if isAlone { RunningControls(workspace: workspace).padding(.trailing, 14) }
        }
    }

    private func summary(_ title: String?, lit: Bool) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: SidebarLayout.rowStatusGap) {
                RunningDot().frame(width: SidebarLayout.rowStatusSlot, height: SidebarLayout.rowStatusSlot)
                Text("Running").foregroundStyle(lit ? Color.primary.opacity(0.9) : Color.secondary)
            }
            .fixedSize()
            Text(count, format: .number).monospacedDigit()
                .foregroundStyle(Color.secondary.opacity(0.7))
                .fixedSize()
            if let title {
                Text(title).foregroundStyle(Color.primary.opacity(0.9)).truncationMode(.tail)
            }
            RunningCardArrow(lit: lit)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
        .padding(.leading, 11)
        .frame(height: RunningTray.lineHeight)
    }

    private func more(_ count: Int, lit: Bool) -> some View {
        HStack(spacing: 6) {
            Text("\(count) more").monospacedDigit()
            RunningCardArrow(lit: lit)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(lit ? Color.primary.opacity(0.9) : Color.secondary)
        // In the column of the titles above.
        .padding(.leading, 11 + SidebarLayout.rowStatusSlot + SidebarLayout.rowStatusGap)
        .frame(height: RunningTray.moreHeight - 6)
        .padding(.bottom, 6)
    }
}

/// Points at where the card opens.
private struct RunningCardArrow: View {
    let lit: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(lit ? Color.primary.opacity(0.9) : Color.secondary)
            .accessibilityHidden(true)
    }
}

enum RunningCardState {
    case closed
    /// Goes once the pointer leaves it.
    case hovering
    /// Clicked: it has the keyboard, and its rows open Peek.
    case pinned
}

/// Stands for running sessions there is no room for. Resting on it shows them in a card beside
/// the sidebar, as a submenu does. A click keeps the card open.
private struct RunningCardButton<Label: View, Content: View>: View {
    @Binding var state: RunningCardState
    let workspace: Workspace
    let rows: [SidebarRowList.FolderRow]
    /// The width of other controls between this and the edge the card opens past.
    var clearance: CGFloat = 0
    let label: String
    let content: ([SidebarRowList.FolderRow]) -> Content
    @ViewBuilder let face: (_ lit: Bool) -> Label
    @State private var hovering = false
    @State private var opening: Task<Void, Never>?
    @State private var closedAt = Date.distantPast

    /// Long enough to cross the line on the way to Read without opening anything.
    private static var rest: Duration { .milliseconds(200) }

    init(
        state: Binding<RunningCardState>, workspace: Workspace, rows: [SidebarRowList.FolderRow],
        clearance: CGFloat = 0, label: String,
        content: @escaping ([SidebarRowList.FolderRow]) -> Content, @ViewBuilder face: @escaping (_ lit: Bool) -> Label
    ) {
        _state = state
        self.workspace = workspace
        self.rows = rows
        self.clearance = clearance
        self.label = label
        self.content = content
        self.face = face
    }

    var body: some View {
        Button { state = state == .pinned ? .closed : .pinned } label: {
            face(hovering || state != .closed)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityLabel(label)
        .accessibilityValue(state == .closed ? "Collapsed" : "Expanded")
        .accessibilityHint("Shows them in a card beside the sidebar")
        .quickJump(in: workspace, title: label, open: { state = .pinned }, alongside: { state = .pinned })
        .onHover { inside in
            hovering = inside
            opening?.cancel()
            // A closing card uncovers this, which reads as the pointer arriving.
            guard inside, state == .closed, Date().timeIntervalSince(closedAt) > 0.4 else { return }
            opening = Task { @MainActor in
                try? await Task.sleep(for: Self.rest)
                guard !Task.isCancelled, state == .closed, !FloatingCardController.isAnyOpen,
                      !workspace.peek.pinned else { return }
                state = .hovering
            }
        }
        .floatingCard(
            isPresented: Binding(get: { state != .closed }, set: { if !$0 { state = .closed } }),
            edge: .trailing, clearance: clearance, hover: state == .hovering, onPin: { state = .pinned }
        ) {
            RunningCard(workspace: workspace, list: workspace.sidebarList, rows: rows, pinned: state == .pinned,
                        close: { state = .closed }, content: content)
        }
        .onChange(of: state) { _, new in
            if new == .closed { closedAt = Date() }
        }
        .onDisappear { opening?.cancel() }
    }
}

/// The running sessions that didn't fit, as the sidebar's own rows.
private struct RunningCard<Content: View>: View {
    let workspace: Workspace
    @ObservedObject var list: SidebarStore
    let rows: [SidebarRowList.FolderRow]
    let pinned: Bool
    let close: () -> Void
    let content: ([SidebarRowList.FolderRow]) -> Content
    /// By session, since runs start and end meanwhile.
    @State private var focused: String?
    @State private var frame = ForkTreeAnchor.Holder()

    static var width: CGFloat { 300 }
    private static var maxRows: Int { 10 }

    var body: some View {
        let list = ScrollViewReader { scroll in
            ScrollView(.vertical) { content(rows) }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: focused) { _, key in
                    if let id = rows.first(where: { $0.row.key == key })?.row.id { scroll.scrollTo(id) }
                }
        }
            .frame(width: Self.width, height: RunningTray.rowsHeight(min(rows.count, Self.maxRows)))
            .padding(.top, 4)
            .background(ForkTreeAnchor(holder: frame))
            .environment(\.sidebarRowHost, SidebarRowHost(
                focusedKey: focused, peek: pinned ? .card(peekPlace) : .none, opened: close))
        Group {
            if pinned {
                list.cardMenuKeyboard(
                    count: rows.count,
                    focused: Binding(
                        get: { rows.firstIndex { $0.row.key == focused } },
                        set: { focused = $0.map { rows[$0].row.key } }),
                    onAccept: { index in
                        workspace.choose(rows[index].row)
                        close()
                    })
            } else {
                list
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Running")
        .onChange(of: self.list.selectedRowKey) { _, _ in close() }
    }

    private func peekPlace() -> PeekRowPlace {
        guard let view = frame.view, let panel = view.window else { return .sidebar }
        return workspace.peekPlace(besideCard: panel.convertToScreen(view.convert(view.bounds, to: nil)))
    }
}

/// What a sidebar row shown somewhere else than the sidebar does differently.
struct SidebarRowHost {
    enum Peek {
        case sidebar
        case none
        /// In a card, which says where it is when asked.
        case card(() -> PeekRowPlace)
    }

    /// The row the arrow keys are on.
    var focusedKey: String?
    var peek = Peek.sidebar
    /// After a click on a row opened its session.
    var opened: () -> Void = {}

    /// Where Peek goes for the rows, or nil when pointing at one doesn't open it.
    var peekPlace: PeekRowPlace? {
        switch peek {
        case .sidebar: .sidebar
        case .none: nil
        case .card(let place): place()
        }
    }
}

private struct SidebarRowHostKey: EnvironmentKey {
    static let defaultValue = SidebarRowHost()
}

extension EnvironmentValues {
    var sidebarRowHost: SidebarRowHost {
        get { self[SidebarRowHostKey.self] }
        set { self[SidebarRowHostKey.self] = newValue }
    }
}
