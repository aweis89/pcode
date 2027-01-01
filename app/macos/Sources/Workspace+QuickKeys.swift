import AppKit
import SwiftUI

/// What Quick Keys can do in this window: which surface it is about, what each key says
/// now, whether it can run, and running it.
@MainActor
extension Workspace {
    /// Nothing that takes typing is over the window, and no text is being composed.
    var canStartQuickKeys: Bool {
        guard let window, window.isKeyWindow || !NSApp.isActive, window.attachedSheet == nil,
              commandPalette == nil, !showingDirectoryPicker, !showingQuickAddTask,
              PCode.keyboardPicker(in: window) == nil, PCode.keyboardOverlay(in: window) == nil else { return false }
        return (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }

    /// The focused surface. The shell drawer counts as Terminal while it has the keyboard.
    var quickSurface: WorkspaceSurface {
        if spaceLayout.focused == .sessions, drawerShellHasFocus { return .terminal }
        return spaceLayout.focused
    }

    private var drawerShellHasFocus: Bool {
        guard isTerminalDrawerMounted, let shell = activeTerminalSurface,
              let view = window?.firstResponder as? NSView else { return false }
        return view === shell || view.isDescendant(of: shell)
    }

    /// The project a new session starts in: the focused surface's. Nil asks with the picker.
    var quickProjectPath: String? {
        let path: String?
        switch spaceLayout.focused {
        case .board: path = effectiveBoardProjectPath
        case .terminal: path = activeTerminalTab?.projectPath ?? selectedPane.map { projectPath(for: $0) }
        case .sessions: path = selectedPane.map { projectPath(for: $0) }
        }
        return path.flatMap { $0.isEmpty ? nil : $0 }
    }

    var quickProjectName: String? {
        quickProjectPath.map {
            $0 == Paths.normalize(NSHomeDirectory()) ? "~" : ($0 as NSString).lastPathComponent
        }
    }

    // MARK: Menu

    func quickMenu(after path: String, surface: WorkspaceSurface, map: QuickKeyMap) -> QuickMenu {
        var menu = QuickMenu()
        // Working out the Board's cards walks every session, so once per menu.
        let card = surface == .board && path.isEmpty ? selectedBoardCard : nil
        menu.subject = card?.title
        menu.local = items(after: path, in: .surface(surface), map: map, card: card)
        let shared = items(after: path, in: .workspace, map: map, card: nil)
        // With pages to switch between they lead, whether that means show or open alongside.
        let pages = shared.filter { Self.isSurface($0, alongside: path == "w") }
        menu.surfaces = pages.count > 1 ? pages : []
        menu.shared = pages.count > 1 ? shared.filter { !pages.contains($0) } : shared
        switch path {
        case "":
            menu.shared.insert(.init(key: "/", title: "Search everything", target: .search), at: min(2, menu.shared.count))
        case "g" where spaceStore.spaces.count < 2: break
        case "g", "wn":
            menu.shared += spaceStore.spaces.prefix(9).enumerated().map { index, space in
                QuickItem(
                    key: "\(index + 1)", title: space.name,
                    target: .command(.space(index, newWindow: path == "wn")), enabled: space.id != activeSpaceID)
            }
        case QuickKeyMap.customPrefix:
            menu.shared += ViLeaderBindings.custom().sorted { $0.key < $1.key }.map { key, target in
                QuickItem(
                    key: key, title: ViLeaderBindings.labels[target]?.capitalized ?? target,
                    target: .command(.custom(key)), enabled: selectedPane != nil)
            }
        default: break
        }
        return menu
    }

    private static func isSurface(_ item: QuickItem, alongside: Bool) -> Bool {
        guard case .command(.app(let action)) = item.target else { return false }
        return WorkspaceSurface.allCases.contains { (alongside ? $0.splitAction : $0.showAction) == action }
    }

    private func items(
        after path: String, in scope: QuickScope, map: QuickKeyMap, card: BoardCard?
    ) -> [QuickItem] {
        let commands = map.bindings(after: path, in: scope).compactMap { binding -> QuickItem? in
            guard offers(binding.command) else { return nil }
            let enabled = canPerformQuick(binding.command, card: card)
            // Dimmed says "not right now"; with nothing split there is nothing to learn from
            // a list of pane keys, so those wait until they mean something.
            guard enabled || !binding.command.needsLayout else { return nil }
            return QuickItem(
                key: String(map.keys(for: binding).suffix(1)), title: quickTitle(binding, map: map, card: card),
                target: .command(binding.command), enabled: enabled)
        }
        let groups = map.groups(after: path, in: scope).compactMap { group -> QuickItem? in
            if group.keys == QuickKeyMap.customPrefix, ViLeaderBindings.custom().isEmpty { return nil }
            if group.keys == "wn", spaceStore.spaces.count < 2 { return nil }
            return QuickItem(key: String(group.keys.suffix(1)), title: group.title, target: .group(group.keys))
        }
        return commands + groups
    }

    /// A page is only offered once its extension is added or it is open, and Sessions once
    /// there is somewhere to come back from.
    private func offers(_ command: QuickCommand) -> Bool {
        guard case .app(let action) = command else { return true }
        switch action {
        case .showSessions: return tabs().count > 1 || quickSurface != .sessions
        case .splitSessions: return tabs().count > 1
        default: return action.pageExtension == nil || canPerform(action)
        }
    }

    /// The binding's title, or a truer one for the state it would act on.
    private func quickTitle(_ binding: QuickBinding, map: QuickKeyMap, card: BoardCard?) -> String {
        switch binding.command {
        case .quick(.newSession): return quickProjectName.map { "New session in \($0)" } ?? "New session…"
        case .quick(.zoomPane):
            return isMaximized(focusedPane) ? "Restore split" : "Maximize"
        case .quick(.swapPanes): return quickColumns ? "Rotate sessions" : "Swap sides"
        case .app(.toggleShell) where binding.scope == .surface(.terminal):
            return spaceLayout.focused == .terminal ? "Dock below sessions" : "Hide drawer"
        case .quick(.boardRun): return boardRunTitle(card)
        case .quick(.boardDone):
            return card.map { $0.column == .done || $0.task?.done == true } == true ? "Reopen" : binding.title
        case .app(let action) where WorkspaceSurface.allCases.contains { $0.splitAction == action }:
            // Moved out of `w`, "Board" alone wouldn't say which of the two it is.
            return map.keys(for: binding).hasPrefix("w") ? binding.title : action.title
        default: return binding.title
        }
    }

    // MARK: Availability

    /// `card` is the Board's selected card, for a caller that has it to hand.
    func canPerformQuick(_ command: QuickCommand, card: BoardCard?) -> Bool {
        switch command {
        case .app(let action):
            if let surface = WorkspaceSurface.allCases.first(where: { $0.splitAction == action }) {
                return surface != spaceLayout.focused && canPerform(action)
            }
            switch action {
            case .focusLeftSpace: return canFocusPane(-1)
            case .focusRightSpace: return canFocusPane(1)
            default: return canPerform(action)
            }
        case .space(let index, _): return spaceStore.spaces.indices.contains(index)
        case .custom: return selectedPane != nil
        case .quick(let action): return canPerformQuick(action, card: card)
        }
    }

    private func canFocusPane(_ offset: Int) -> Bool {
        if spaceLayout.focused == .sessions, sessionNeighbour(offset) != nil { return true }
        guard spaceLayout.isSplit else { return false }
        return spaceLayout.focused != (offset < 0 ? spaceLayout.left : spaceLayout.right)
    }

    /// Several sessions side by side, with Sessions focused: pane keys mean those columns.
    private var quickColumns: Bool { spaceLayout.focused == .sessions && sessionSplit.isSplit }

    private func canPerformQuick(_ action: QuickKeyAction, card: BoardCard?) -> Bool {
        let shells = terminalTabs.count
        switch action {
        case .jump, .newSession, .archivedSessions, .settings, .shortcutSettings, .boardFilter, .clickByLetter,
             .newTerminalTab: return true
        case .lastSession: return previousSelection != nil
        case .nextSession, .previousSession: return steppedRows.contains { $0.key != sidebarList.selectedRowKey }
        case .zoomPane: return isSplit(focusedPane)
        case .onlyPane, .closePane, .swapPanes: return spaceLayout.isSplit || quickColumns
        case .equalPanes, .widerPane, .narrowerPane: return spaceLayout.isSplit
        case .nextWindow: return Self.quickWindows.count > 1
        case .previousSpace: return spaceStore.spaces.count > 1
        case .sideChat, .previousPrompt, .nextPrompt, .foldWork: return selectedPane != nil
        case .mainAgent: return selectedPane?.switchableAgents.isVisible == true
        case .openFork: return selectedPane?.composer.backgroundFork != nil
        case .nextQuestion: return !questionRows.isEmpty
        case .closeTerminalTab, .findInTerminal: return shells > 0
        case .nextTerminalTab, .previousTerminalTab: return shells > 1
        case .boardRun: return card.map(canRunBoardCard) ?? false
        case .boardEdit, .boardCopyID: return card?.task != nil
        case .boardDone: return card.map(canToggleBoardCard) ?? false
        case .boardInbox: return boardHasInbox
        // It prompts Conductor, so never for an empty Inbox.
        case .boardSummarize: return !isConductorRunning && boardHasInbox
        case .boardNextProject, .boardPreviousProject: return sidebarList.projectGroups.count > 1
        }
    }

    // MARK: Running

    func performQuick(_ command: QuickCommand) {
        let before = spaceLayout.focused
        run(command)
        // Asking for the surface you are on goes to its main input, out of a drawer or filter.
        let again = spaceLayout.focused == before && command == .app(before.showAction)
        if again { focusSurfaceInput() }
    }

    private func run(_ command: QuickCommand) {
        switch command {
        case .app(let action):
            // Showing and splitting never close anything: pressed twice, the pane is still there.
            if let surface = WorkspaceSurface.allCases.first(where: { $0.splitAction == action }) {
                splitWith(surface)
            } else {
                perform(action)
            }
        case .space(let index, let newWindow):
            let spaces = spaceStore.spaces
            guard spaces.indices.contains(index) else { return }
            if newWindow { openSpaceInNewWindow(spaces[index].id) } else { switchSpace(spaces[index].id) }
        case .custom(let key):
            selectedPane?.composer.runLeaderShortcut(key)
        case .quick(let action): performQuick(action)
        }
    }

    private func performQuick(_ action: QuickKeyAction) {
        switch action {
        case .jump: QuickKeys.shared.startJump(in: self)
        case .newSession:
            if let path = quickProjectPath { newSession(directory: path) } else { openDirectoryPicker() }
        case .lastSession: selectPreviousSession()
        case .nextSession: stepSession(1)
        case .previousSession: stepSession(-1)
        case .archivedSessions: showingArchivedSessions = true
        case .settings: SettingsController.shared.show()
        case .shortcutSettings: SettingsController.shared.show(.forPane(.shortcuts))

        case .zoomPane: toggleMaximize(focusedPane)
        case .onlyPane: closeOtherPanes()
        case .closePane: close(focusedPane)
        case .swapPanes: if quickColumns { arrangeSessionColumns(.rotateSplits) } else { swapSpaces() }
        case .equalPanes: equalizeSpaces()
        case .widerPane: resizeFocusedPane(0.05)
        case .narrowerPane: resizeFocusedPane(-0.05)
        case .nextWindow:
            // Front to back: raising the last each time goes round them all.
            Self.quickWindows.last?.makeKeyAndOrderFront(nil)
        case .previousSpace: switchToPreviousSpace()

        case .sideChat: selectedPane?.composer.toggleBtw()
        case .nextQuestion: selectNextQuestion()
        case .clickByLetter: QuickKeys.shared.startClicking(in: self)
        case .previousPrompt: stepPrompt(-1)
        case .nextPrompt: stepPrompt(1)
        case .foldWork: if quickTranscript?.toggleWorkInView() != true { NSSound.beep() }
        case .openFork: selectedPane?.composer.backgroundFork?.open()
        case .mainAgent: selectedPane?.showActiveAgent(ActiveAgents.mainID)

        case .newTerminalTab:
            newTerminalTab()
        case .nextTerminalTab: stepTerminalTab(1)
        case .previousTerminalTab: stepTerminalTab(-1)
        case .closeTerminalTab: activeTerminalSurface.map(terminals.closeTab)
        case .findInTerminal: activeTerminalSurface?.find(nil)


        case .boardRun: selectedBoardCard.map(runBoardCard)
        case .boardEdit:
            guard let task = selectedBoardCard?.task else { return }
            editBoardTask(task, projectPath: effectiveBoardProjectPath)
        case .boardDone: selectedBoardCard.map(toggleBoardCard)
        case .boardFilter: boardKeyboard.focusFilter()
        case .boardInbox: selectBoardLane(.needsYou)
        case .boardSummarize:
            summarizeInbox(projectName: quickProjectName, projectPath: effectiveBoardProjectPath)
        case .boardCopyID: (selectedBoardCard?.task?.id).map(SystemActions.copy)
        case .boardNextProject: stepBoardProject(1)
        case .boardPreviousProject: stepBoardProject(-1)
        }
    }

    private static var quickWindows: [NSWindow] {
        NSApp.orderedWindows.filter { $0.windowController is WorkspaceController && $0.isVisible }
    }

    /// Put the keyboard in `editor`, bringing focus to the surface and column it is in.
    func focusEditor(_ editor: ComposerTextView) {
        let owner = visibleSessionColumns.lazy
            .compactMap { column in self.panes.first { $0.id == column.paneID } }
            .first { $0.ownsEditor(editor) }
        if owner != nil || conductorPane?.ownsEditor(editor) == true,
           spaceLayout.focused != .sessions, spaceLayout.visible.contains(.sessions) { spaceLayout.activate(.sessions) }
        // As a click there would: the keyboard goes to this editor, not the column's main one.
        if let owner { focusSessionColumn(owner, clicked: true) }
        editor.window?.makeFirstResponder(editor)
    }

    func focusSurfaceInput() {
        switch spaceLayout.focused {
        case .sessions: selectedPane?.focusInput()
        case .board: boardKeyboard.takeFocus()
        case .terminal: activeTerminalSurface.map { Ghostty.moveFocus(to: $0) }
        }
    }

    // MARK: Sessions

    /// Back to the session shown before this one; again returns.
    private func selectPreviousSession() {
        guard let previous = previousSelection else { return }
        if let pane = panes.first(where: { $0.id == previous.paneID }) {
            select(pane)
        } else if previous.sessionID.flatMap({ openSessionByID($0) }) == nil {
            NSSound.beep()
        }
    }

    /// Next/previous session works through what is left to do, not what is put away in Done or
    /// a folded Read.
    private var steppedRows: [SidebarRow] {
        let skipped: SidebarFlatSectionKind
        switch sidebarList.groupMode {
        case .todo: skipped = .done
        case .status where UserDefaults.standard.object(forKey: SidebarStore.readCollapsedKey) as? Bool ?? true:
            skipped = .read
        case .status, .project, .none: return sidebarList.rows
        }
        return sidebarList.flatSections().filter { $0.kind != skipped }.flatMap { $0.entries.map(\.row) }
    }

    /// Sessions waiting for an answer or an approval.
    private var questionRows: [SidebarRow] {
        let facts = rowFacts
        return sidebarList.rows.filter { facts.activity(for: $0) == .waiting }
    }

    private func selectNextQuestion() {
        let waiting = questionRows
        guard let key = Unread.neighbour(
            in: sidebarList.rows.map(\.key), unread: Set(waiting.map(\.key)),
            current: sidebarList.selectedRowKey, forward: true),
            let row = waiting.first(where: { $0.key == key }) else { return NSSound.beep() }
        choose(row)
    }

    /// The transcript the session keys act on: the selected session's, or the worker's or side
    /// thread's lying over it.
    var quickTranscript: TranscriptDocumentView? {
        guard let content = window?.contentView else { return nil }
        let shown = TranscriptDocumentView.reachable(in: content)
        let own = selectedPane?.transcriptScrollView?.transcriptDocumentView
        if let own, shown.contains(where: { $0 === own }) { return own }
        // Side by side, the one in the column that has the keyboard.
        guard let place = own?.enclosingScrollView.map({ $0.convert($0.bounds, to: nil) }) else { return shown.first }
        return shown.first { view in
            view.enclosingScrollView.map { $0.convert($0.bounds, to: nil).intersects(place) } == true
        }
    }

    private func stepPrompt(_ offset: Int) {
        if quickTranscript?.stepPrompt(offset) != true { NSSound.beep() }
    }

    func stepSession(_ offset: Int) {
        let rows = steppedRows
        guard !rows.isEmpty else { return }
        let listed = rows.map(\.key), keys = sidebarList.orderAroundReadSelection(listed) ?? listed
        let current = keys.firstIndex { $0 == sidebarList.selectedRowKey } ?? (offset > 0 ? -1 : 0)
        let key = keys[(current + offset + keys.count) % keys.count]
        guard let row = rows.first(where: { $0.key == key }) else { return }
        sidebarList.willStep(to: key)
        choose(row)
    }

    // MARK: Panes

    private func resizeFocusedPane(_ amount: CGFloat) {
        let left = spaceLayout.focused == spaceLayout.left
        spaceFraction = min(0.8, max(0.2, spaceFraction + (left ? amount : -amount)))
    }

    private func stepTerminalTab(_ offset: Int) {
        terminals.stepTab(offset, in: activeSpaceID, focus: true)
    }

    // MARK: Board

    private var boardHasInbox: Bool {
        !(boardColumns(for: effectiveBoardProjectPath)[.needsYou] ?? []).isEmpty
    }

    private func reviewable(_ card: BoardCard) -> String? {
        guard let id = card.sessionID, card.session?.canAutoComplete == true, !card.isBlocked,
              reviewItems[id]?.snapshot.showsChange == true else { return nil }
        return id
    }

    /// The card's own main button, spelled out.
    private func boardRunTitle(_ card: BoardCard?) -> String {
        guard let card else { return "Start task…" }
        if card.column == .backlog { return "Start task…" }
        return reviewable(card) == nil ? "Open session" : "Review changes"
    }

    private func canRunBoardCard(_ card: BoardCard) -> Bool {
        card.column == .backlog ? card.task != nil && !card.isBlocked : card.sessionID != nil || card.session?.paneID != nil
    }

    /// Starting an agent costs money, so a Backlog card opens its start prompt instead of
    /// launching on one key.
    private func runBoardCard(_ card: BoardCard) {
        if card.column == .backlog, let task = card.task {
            editBoardTask(task, projectPath: effectiveBoardProjectPath)
        } else if let id = reviewable(card) {
            showReview(sessionID: id)
        } else {
            openBoardCard(card)
        }
    }

    private func canToggleBoardCard(_ card: BoardCard) -> Bool {
        if card.task?.done == true || card.column == .done { return true }
        guard !card.hasOutstandingWork else { return false }
        return card.task != nil || (card.column == .needsYou && card.session?.canAutoComplete == true)
    }

    private func toggleBoardCard(_ card: BoardCard) {
        let reopen = card.task?.done == true || card.column == .done
        if let task = card.task {
            setTaskDone(!reopen, id: task.id, projectPath: effectiveBoardProjectPath)
        } else {
            setSessionDone(!reopen, card: card, project: effectiveBoardProjectPath)
        }
    }
}

extension WorkspaceSurface {
    /// The shortcut action that opens this surface beside the focused one.
    var splitAction: ShortcutAction {
        switch self {
        case .sessions: .splitSessions
        case .board: .splitBoard
        case .terminal: .splitTerminal
        }
    }

    var symbol: String {
        switch self {
        case .sessions: "bubble.left.and.bubble.right"
        case .board: "rectangle.split.3x1"
        case .terminal: "terminal"
        }
    }
}
