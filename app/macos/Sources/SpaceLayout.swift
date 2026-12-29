import SwiftUI

enum WorkspaceSurface: String, CaseIterable, Codable {
    case sessions, board, terminal

    /// The user's tab order (drag a tab icon to change it), as comma-separated raw values.
    static let orderKey = "PCodeSurfaceOrder"

    /// Tabs in display order, which is also the sidebar swipe order: Sessions, the extensions
    /// the user added, and anything else that is open, so there is always a way back from it.
    static func available(
        added: Set<AppExtension>, open: SpaceLayout,
        order: String = UserDefaults.standard.string(forKey: orderKey) ?? ""
    ) -> [Self] {
        ordered(order).filter { surface in
            guard let item = AppExtension(surface) else { return true }
            return added.contains(item) || open.contains(surface)
        }
    }

    /// Saved ids this version doesn't know drop out; surfaces added since append in declaration order.
    static func ordered(_ saved: String) -> [Self] {
        var seen = Set<Self>()
        let known = saved.split(separator: ",").compactMap { Self(rawValue: String($0)) }
            .filter { seen.insert($0).inserted }
        return known + allCases.filter { !seen.contains($0) }
    }

    static func encode(_ order: [Self]) -> String { order.map(\.rawValue).joined(separator: ",") }

    /// Take `target`'s slot: after it when moving right, before it when moving left.
    static func reordered(_ order: [Self], moving: Self, onto target: Self) -> [Self] {
        guard moving != target, let from = order.firstIndex(of: moving),
              let to = order.firstIndex(of: target) else { return order }
        var result = order
        result.remove(at: from)
        result.insert(moving, at: to)
        return result
    }

    static let dragType = "app.pcode.workspace-space"

    /// The shortcut action that shows this space.
    var showAction: ShortcutAction {
        switch self {
        case .sessions: .showSessions
        case .board: .showBoard
        case .terminal: .showTerminal
        }
    }
}

/// Focus drives command routing. Visibility drives mounting, so a click in the
/// other pane never tears down the current transcript.
struct SpaceLayout: Equatable {
    private(set) var left: WorkspaceSurface = .sessions
    private(set) var right: WorkspaceSurface?
    private(set) var focused: WorkspaceSurface = .sessions
    private(set) var maximized = false
    private var previous: (WorkspaceSurface, WorkspaceSurface)?
    var isSplit: Bool { right != nil && !maximized }
    /// Open in either place, on screen or behind a maximized pane.
    func contains(_ space: WorkspaceSurface) -> Bool { space == left || space == right }
    var visible: [WorkspaceSurface] { if let right, !maximized { [left, right] } else { [focused] } }

    static func == (a: Self, b: Self) -> Bool {
        a.left == b.left && a.right == b.right && a.focused == b.focused && a.maximized == b.maximized
            && a.previous?.0 == b.previous?.0 && a.previous?.1 == b.previous?.1
    }

    mutating func activate(_ space: WorkspaceSurface) {
        guard space != focused else { return }
        if space == left || space == right {
            maximized = false
        } else if focused == left {
            left = space
        } else {
            right = space
        }
        focused = space
    }

    mutating func split(with space: WorkspaceSurface, onLeft: Bool? = nil) {
        guard space != focused || right != nil else { return }
        maximized = false
        if let right, space == left || space == right {
            if let onLeft, (space == left) != onLeft { swapSides() }
        } else if onLeft ?? (right != nil && focused == left) {
            if right == nil { right = left }
            left = space
        } else {
            right = space
        }
        focused = space
    }

    /// Toggles `space` in a split: closes it if already split and visible, otherwise splits with it.
    mutating func toggleSplit(with space: WorkspaceSurface) {
        if isSplit && visible.contains(space) {
            remove(space)
        } else {
            split(with: space)
        }
    }

    /// Shows `space` beside `anchor` without moving `anchor` or its focus: unsplit, `space`
    /// takes the right; split, it replaces whatever is opposite `anchor`.
    mutating func place(_ space: WorkspaceSurface, beside anchor: WorkspaceSurface) {
        guard space != anchor else { return }
        maximized = false
        if right != nil, anchor == right {
            left = space
        } else {
            left = anchor
            right = space
        }
        focused = anchor
    }

    /// Same panes in the same places, whichever one has focus.
    func sameArrangement(as other: Self) -> Bool {
        sameSurfaces(as: other) && maximized == other.maximized
    }

    /// Same panes in the same places, even with one of them maximized.
    func sameSurfaces(as other: Self) -> Bool { left == other.left && right == other.right }

    mutating func swapSides() {
        guard let right else { return }
        self.right = left
        left = right
    }

    mutating func maximize() {
        if right != nil { maximized.toggle() }
    }

    mutating func keep(_ space: WorkspaceSurface) {
        if let right { previous = (left, right) }
        self.right = nil
        left = space
        focused = space
        maximized = false
    }

    mutating func remove(_ space: WorkspaceSurface) {
        guard space == left || space == right else { return }
        keep(space == left ? right ?? .sessions : left)
    }

    /// Docking keeps an unrelated neighbor and restores Sessions even from a maximized shell.
    mutating func dockTerminal() {
        if left == .sessions || right == .sessions {
            remove(.terminal)
        } else {
            activate(.terminal)
            activate(.sessions)
            maximized = false
        }
    }

    /// Moves a docked shell drawer into a side split beside Sessions without displacing Sessions.
    mutating func undockTerminal() {
        place(.terminal, beside: .sessions)
        activate(.terminal)
    }

    /// What a split toggle shows beside `focused`: its last neighbour, else `fallback`.
    func reopen(boardEnabled: Bool, fallback: WorkspaceSurface = .terminal) -> WorkspaceSurface {
        if let previous, boardEnabled || (previous.0 != .board && previous.1 != .board) {
            if previous.0 == focused { return previous.1 }
            if previous.1 == focused { return previous.0 }
        }
        return focused == .sessions ? fallback : .sessions
    }
    var reopenOnLeft: Bool { previous?.1 == focused }

    var fractionKey: String { "pcode.workspace.width.\(left.rawValue).\(right?.rawValue ?? "single")" }
    static func leftWidth(_ width: CGFloat, fraction: CGFloat) -> CGFloat {
        let minimum = min(340, width / 2)
        return max(minimum, min(width - minimum, (width * fraction).rounded()))
    }

    /// The same proposal for the real pane and for decisions about resizing it (e.g. search).
    func width(of space: WorkspaceSurface, in total: CGFloat, fraction: CGFloat) -> CGFloat {
        guard isSplit else { return max(0, total) }
        let width = max(0, total - ChromeStyle.panelChannelWidth)
        let first = Self.leftWidth(width, fraction: fraction)
        return space == left ? first : width - first
    }
}

extension SpaceLayout: Codable {
    enum CodingKeys: CodingKey { case left, right, focused, maximized }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // A surface that is gone (`browser`) leaves its neighbour with the window.
        func surface(_ key: CodingKeys) throws -> WorkspaceSurface? {
            try values.decodeIfPresent(String.self, forKey: key).flatMap(WorkspaceSurface.init(rawValue:))
        }
        let sides = try [surface(.left), surface(.right)].compactMap { $0 }
        left = sides.first ?? .sessions
        right = sides.count == 2 && sides[1] != left ? sides[1] : nil
        focused = try surface(.focused) ?? left
        if focused != left && focused != right { focused = left }
        maximized = try values.decode(Bool.self, forKey: .maximized) && right != nil
    }
}

extension Workspace {
    /// This window's tabs, in `WorkspaceSurface.available` order.
    @MainActor func tabs(
        order: String = UserDefaults.standard.string(forKey: WorkspaceSurface.orderKey) ?? ""
    ) -> [WorkspaceSurface] {
        WorkspaceSurface.available(added: ExtensionStore.shared.added, open: spaceLayout, order: order)
    }

    /// Take a removed extension's page off screen, handing the keyboard back if it had it.
    @MainActor func closeExtension(_ item: AppExtension) {
        switch item {
        case .board: closeBoard()
        case .terminal: closeTerminalSpace()
        }
    }

    @MainActor func activateSurface(_ space: WorkspaceSurface) {
        guard space != spaceLayout.focused else { return }
        switch space {
        case .board: openBoard(for: effectiveBoardProjectPath)
        case .terminal:
            if showingBoard { leaveNavigationLocation() }
            ensureTerminal()
            spaceLayout.activate(.terminal)
        case .sessions:
            if showingBoard { leaveNavigationLocation() }
            spaceLayout.activate(.sessions)
            selectedPane?.focusInput()
        }
    }

    @MainActor func splitWith(_ space: WorkspaceSurface, onLeft: Bool? = nil) {
        guard space != .board || TaskBoardVisibility.shared.enabled else { return }
        var next = spaceLayout
        next.split(with: space, onLeft: onLeft)
        guard next != spaceLayout else { return }
        if space == .sessions || !spaceLayout.visible.contains(space) { activateSurface(space) }
        spaceLayout = next
    }

    func swapSpaces() { spaceLayout.swapSides() }
    func equalizeSpaces() { spaceFraction = 0.5 }
    func closeOtherSpace() { spaceLayout.keep(spaceLayout.focused) }
    @MainActor func toggleSpaceSplit() {
        if spaceLayout.maximized { spaceLayout.maximize() }
        else if spaceLayout.isSplit { closeOtherSpace() }
        else {
            var partner = spaceLayout.reopen(
                boardEnabled: TaskBoardVisibility.shared.enabled,
                fallback: tabs().first { $0 != .sessions } ?? .terminal)
            // The one it was last beside may have been removed since.
            if !tabs().contains(partner) {
                guard let other = tabs().first(where: { $0 != spaceLayout.focused }) else { return AlertSound.play() }
                partner = other
            }
            splitWith(partner, onLeft: spaceLayout.reopenOnLeft)
        }
    }
}
