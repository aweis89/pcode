import AppKit
import SwiftUI

/// The Board's selected card and who has its keyboard. One per window, like the filter.
@MainActor
final class PCodeBoardKeyboard: ObservableObject {
    struct Lane: Equatable {
        let column: PCodeTaskColumn
        let cards: [String]
    }

    enum Direction { case up, down, left, right }

    @Published private(set) var selectedID: String?
    /// The Board itself has the keyboard (not its filter field), so plain keys reach it.
    @Published fileprivate(set) var focused = false
    /// Bumped to put the caret in the filter field.
    @Published private(set) var filterRequest = 0
    /// Where the selection last was, so a card that leaves hands over to its neighbour.
    private var place: (column: PCodeTaskColumn, index: Int)?
    private var project: String?
    fileprivate(set) weak var view: PCodeBoardKeyView.KeyView?

    func focusFilter() { filterRequest += 1 }

    /// Give the Board the keyboard, once SwiftUI has put it in the window. `politely` when
    /// the Board merely became the focused surface: a click on its filter field does that
    /// too, and the field keeps the caret.
    func takeFocus(politely: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let view = self?.view, let window = view.window, window.attachedSheet == nil else { return }
            // Focus moved on again before this ran.
            if politely, !view.active { return }
            if politely, let text = window.firstResponder as? NSTextView,
               view.bounds.intersects(view.convert(text.bounds, from: text)) { return }
            window.makeFirstResponder(view)
        }
    }

    /// The Board redrew with these cards. A selected card that left hands over to the one now
    /// in its place, so what the keys act on is always what is ringed; another project's
    /// board starts with nothing selected.
    func cardsChanged(to lanes: [Lane], project: String) {
        if project != self.project {
            self.project = project
            select(nil, in: lanes)
        } else if selectedID != nil, let current = current(in: lanes) {
            select(current, in: lanes)
        }
    }

    func select(_ id: String?, in lanes: [Lane]) {
        if selectedID != id { selectedID = id }
        place = id.flatMap { id in
            lanes.lazy.compactMap { lane in lane.cards.firstIndex(of: id).map { (lane.column, $0) } }.first
        }
    }

    /// The lane the selected card is in.
    var column: PCodeTaskColumn? { place?.column }

    /// The selected card, or the one now standing where it was.
    func current(in lanes: [Lane]) -> String? {
        if let selectedID, lanes.contains(where: { $0.cards.contains(selectedID) }) { return selectedID }
        guard let place, let cards = lanes.first(where: { $0.column == place.column })?.cards, !cards.isEmpty
        else { return nil }
        return cards[min(place.index, cards.count - 1)]
    }

    func move(_ direction: Direction, in lanes: [Lane]) {
        select(Self.next(direction, from: current(in: lanes), in: lanes), in: lanes)
    }

    /// Up and down stay in the lane; left and right skip empty lanes and keep the height.
    static func next(_ direction: Direction, from id: String?, in lanes: [Lane]) -> String? {
        guard let id, let lane = lanes.firstIndex(where: { $0.cards.contains(id) }),
              let row = lanes[lane].cards.firstIndex(of: id) else {
            return lanes.first { !$0.cards.isEmpty }?.cards.first
        }
        switch direction {
        case .up: return lanes[lane].cards[max(0, row - 1)]
        case .down: return lanes[lane].cards[min(lanes[lane].cards.count - 1, row + 1)]
        case .left, .right:
            let beyond = direction == .left ? Array(lanes[..<lane].reversed()) : Array(lanes[(lane + 1)...])
            guard let cards = beyond.first(where: { !$0.cards.isEmpty })?.cards else { return id }
            return cards[min(row, cards.count - 1)]
        }
    }
}

// MARK: - Workspace

@MainActor
extension PCodeWorkspace {
    private var shownBoardColumns: [PCodeTaskColumn: [PCodeBoardCard]] {
        boardFilter.filteredColumns(boardColumns(for: effectiveBoardProjectPath))
    }

    static func boardLanes(_ columns: [PCodeTaskColumn: [PCodeBoardCard]]) -> [PCodeBoardKeyboard.Lane] {
        PCodeTaskColumn.allCases.map { .init(column: $0, cards: (columns[$0] ?? []).map(\.id)) }
    }

    /// The card the Board's keys act on: the ringed one, and only while it is shown.
    var selectedBoardCard: PCodeBoardCard? {
        guard let id = boardKeyboard.selectedID else { return nil }
        return shownBoardColumns.values.lazy.flatMap { $0 }.first { $0.id == id }
    }

    func moveBoardSelection(_ direction: PCodeBoardKeyboard.Direction) {
        boardKeyboard.move(direction, in: Self.boardLanes(shownBoardColumns))
    }

    /// Select the first card waiting in `column`.
    func selectBoardLane(_ column: PCodeTaskColumn) {
        let lanes = Self.boardLanes(shownBoardColumns)
        guard let id = lanes.first(where: { $0.column == column })?.cards.first else { return NSSound.beep() }
        boardKeyboard.select(id, in: lanes)
        boardKeyboard.takeFocus()
    }

    /// What a click on the card does: open its session, or the task's details.
    func openSelectedBoardCard() {
        guard let card = selectedBoardCard else { return NSSound.beep() }
        activateBoardCard(card, projectPath: effectiveBoardProjectPath)
    }

    func activateBoardCard(_ card: PCodeBoardCard, projectPath: String) {
        if card.column == .running || card.column == .needsYou {
            openBoardCard(card)
        } else if let task = card.task {
            peek.dismiss(restoreFocus: false)
            editingTask = PCodeTaskEditTarget(projectPath: projectPath, task: task)
        } else if card.sessionID != nil {
            openBoardCard(card)
        }
    }

    func editBoardTask(_ task: PCodeTask, projectPath: String) {
        peek.dismiss(restoreFocus: false)
        editingTask = PCodeTaskEditTarget(projectPath: projectPath, task: task, startInEditMode: true)
    }

    /// Step to the next project's board, in sidebar order.
    func stepBoardProject(_ offset: Int) {
        let paths = sidebarList.projectGroups.map { PCodePaths.normalize($0.path) }
        guard paths.count > 1 else { return NSSound.beep() }
        let index = paths.firstIndex(of: effectiveBoardProjectPath) ?? 0
        openBoard(for: paths[(index + offset + paths.count) % paths.count])
    }
}

// MARK: - Views

/// Holds the keyboard for the Board. A real first responder, so plain keys work only while
/// nothing that takes text has focus.
struct PCodeBoardKeyView: NSViewRepresentable {
    let workspace: PCodeWorkspace
    let keyboard: PCodeBoardKeyboard
    /// The Board is the focused surface.
    let active: Bool

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.workspace = workspace
        view.keyboard = keyboard
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.active = active
    }

    static func dismantleNSView(_ view: KeyView, coordinator: ()) {
        if view.keyboard?.view === view { view.keyboard?.focused = false }
    }

    final class KeyView: NSView {
        weak var workspace: PCodeWorkspace?
        weak var keyboard: PCodeBoardKeyboard? { didSet { keyboard?.view = self } }
        /// Focus moves here as the Board becomes the focused surface, not on every update:
        /// the filter field may have it since.
        var active = false {
            didSet { if active, !oldValue, window != nil { keyboard?.takeFocus(politely: true) } }
        }

        override var acceptsFirstResponder: Bool { true }
        /// Keys only. It lies behind the whole Board, and a click it caught would never reach
        /// the SwiftUI control in front.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, active { keyboard?.takeFocus(politely: true) }
        }

        override func becomeFirstResponder() -> Bool {
            keyboard?.focused = true
            // Quick Keys and the menus go by the layout's focus, so it has to agree with
            // where the keys are going.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder === self, let workspace = self.workspace,
                      workspace.spaceLayout.visible.contains(.board), workspace.spaceLayout.focused != .board
                else { return }
                workspace.spaceLayout.activate(.board)
            }
            return super.becomeFirstResponder()
        }

        override func resignFirstResponder() -> Bool {
            keyboard?.focused = false
            return super.resignFirstResponder()
        }

        override func keyDown(with event: NSEvent) {
            guard let workspace, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  let key = PCodeQuickKeys.key(of: event) else { return super.keyDown(with: event) }
            switch key {
            case .left, .character("h"): move(.left)
            case .right, .character("l"): move(.right)
            case .up, .character("k"): move(.up)
            case .down, .character("j"): move(.down)
            case .enter: if !event.isARepeat { workspace.openSelectedBoardCard() }
            case .character("/"): keyboard?.focusFilter()
            case .escape where !workspace.boardSearch.isEmpty: workspace.boardSearch = ""
            default: super.keyDown(with: event)
            }
        }

        private func move(_ direction: PCodeBoardKeyboard.Direction) {
            guard let workspace else { return }
            workspace.moveBoardSelection(direction)
            guard NSWorkspace.shared.isVoiceOverEnabled, let card = workspace.selectedBoardCard else { return }
            NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
                .announcement: "\(card.title), \(card.column.title)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .group }
        override func accessibilityLabel() -> String? { "Board cards. Use the arrow keys to move and Return to open." }
    }
}

/// The ring on the selected card. Its own view, so moving the selection redraws two rings
/// rather than the whole Board.
struct PCodeBoardSelectionRing: View {
    @ObservedObject var keyboard: PCodeBoardKeyboard
    let cardID: String

    var body: some View {
        if keyboard.selectedID == cardID {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor.opacity(keyboard.focused ? 1 : 0.35), lineWidth: 2)
                .background {
                    RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(keyboard.focused ? 0.07 : 0))
                }
                .allowsHitTesting(false)
        }
    }
}

/// The Board's bottom line: the few keys worth knowing, then the way to all the others.
struct PCodeBoardKeyLine: View {
    @ObservedObject private var store = PCodeQuickKeysStore.shared
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared

    var body: some View {
        if store.showsHints {
            ViewThatFits(in: .horizontal) {
                line(short: false)
                line(short: true)
                Color.clear.frame(width: 0, height: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 28)
            .padding(.horizontal, 14)
            .accessibilityHidden(true)
        }
    }

    private func line(short: Bool) -> some View {
        HStack(spacing: 14) {
            hint(["←", "↓", "↑", "→"], "Move")
            hint(["↩"], "Open")
            if !short {
                hint(["/"], "Filter")
                Spacer(minLength: 8)
                if let start = store.triggerLabel { hint([start], "Quick Keys") }
            }
        }
        .fixedSize(horizontal: short, vertical: true)
    }

    private func hint(_ keys: [String], _ label: String) -> some View {
        HStack(spacing: 5) {
            HStack(spacing: 2) { ForEach(keys, id: \.self) { PCodeQuickKeycap(key: $0, size: .small) } }
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .fixedSize()
    }
}
