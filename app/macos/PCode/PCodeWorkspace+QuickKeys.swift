import AppKit
import SwiftUI

/// What Quick Keys can do in this window: which surface it is about, what each key says
/// now, whether it can run, and running it.
@MainActor
extension PCodeWorkspace {
    /// Nothing that takes typing is over the window, and no text is being composed.
    var canStartQuickKeys: Bool {
        guard let window, window.isKeyWindow || !NSApp.isActive, window.attachedSheet == nil,
              commandPalette == nil, browserPalette == nil, !showingDirectoryPicker, !showingQuickAddTask,
              PCode.keyboardPicker(in: window) == nil, PCode.keyboardOverlay(in: window) == nil else { return false }
        return (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }

    /// The focused surface. The shell drawer counts as Terminal while it has the keyboard.
    var quickSurface: PCodeSurface {
        if spaceLayout.focused == .sessions, drawerShellHasFocus { return .terminal }
        return spaceLayout.focused
    }

    private var drawerShellHasFocus: Bool {
        guard let shell = selectedPane?.shell, let view = window?.firstResponder as? NSView else { return false }
        return view === shell || view.isDescendant(of: shell)
    }

    /// The pane whose shell tabs the Terminal keys act on.
    private var quickTerminalPane: PCodeSessionPane? {
        spaceLayout.focused == .terminal ? terminalPane : selectedPane
    }

    /// The project a new session starts in: the focused surface's. Nil asks with the picker.
    var quickProjectPath: String? {
        let path: String?
        switch spaceLayout.focused {
        case .board: path = effectiveBoardProjectPath
        case .terminal: path = terminalPane.map { projectPath(for: $0) }
        case .sessions, .browser: path = selectedPane.map { projectPath(for: $0) }
        }
        return path.flatMap { $0.isEmpty ? nil : $0 }
    }

    var quickProjectName: String? {
        quickProjectPath.map {
            $0 == PCodePaths.normalize(NSHomeDirectory()) ? "~" : ($0 as NSString).lastPathComponent
        }
    }

    // MARK: Menu

    func quickMenu(after path: String, surface: PCodeSurface, map: PCodeQuickKeyMap) -> PCodeQuickMenu {
        var menu = PCodeQuickMenu()
        // Working out the Board's cards walks every session, so once per menu.
        let card = surface == .board && path.isEmpty ? selectedBoardCard : nil
        menu.subject = card?.title
        menu.local = items(after: path, in: .surface(surface), map: map, card: card)
        let shared = items(after: path, in: .workspace, map: map, card: nil)
        // The four surfaces lead, whether that means show or open alongside.
        menu.surfaces = shared.filter { Self.isSurface($0, alongside: path == "w") }
        menu.shared = shared.filter { !Self.isSurface($0, alongside: path == "w") }
        switch path {
        case "":
            menu.shared.insert(.init(key: "/", title: "Search everything", target: .search), at: min(2, menu.shared.count))
        case "g" where browserRegistry.spaces.count < 2: break
        case "g", "wn":
            menu.shared += browserRegistry.spaces.prefix(9).enumerated().map { index, space in
                PCodeQuickItem(
                    key: "\(index + 1)", title: space.name,
                    target: .command(.space(index, newWindow: path == "wn")), enabled: space.id != activeSpaceID)
            }
        case PCodeQuickKeyMap.customPrefix:
            menu.shared += PCodeViLeaderBindings.custom().sorted { $0.key < $1.key }.map { key, target in
                PCodeQuickItem(
                    key: key, title: PCodeViLeaderBindings.labels[target]?.capitalized ?? target,
                    target: .command(.custom(key)), enabled: selectedPane != nil)
            }
        default: break
        }
        return menu
    }

    private static func isSurface(_ item: PCodeQuickItem, alongside: Bool) -> Bool {
        guard case .command(.app(let action)) = item.target else { return false }
        return PCodeSurface.allCases.contains { (alongside ? $0.splitAction : $0.showAction) == action }
    }

    private func items(
        after path: String, in scope: PCodeQuickScope, map: PCodeQuickKeyMap, card: PCodeBoardCard?
    ) -> [PCodeQuickItem] {
        let commands = map.bindings(after: path, in: scope).compactMap { binding -> PCodeQuickItem? in
            let enabled = canPerformQuick(binding.command, card: card)
            // Dimmed says "not right now"; with nothing split there is nothing to learn from
            // a list of pane keys, so those wait until they mean something.
            guard enabled || !binding.command.needsLayout else { return nil }
            return PCodeQuickItem(
                key: String(map.keys(for: binding).suffix(1)), title: quickTitle(binding, map: map, card: card),
                target: .command(binding.command), enabled: enabled)
        }
        let groups = map.groups(after: path, in: scope).compactMap { group -> PCodeQuickItem? in
            if group.keys == PCodeQuickKeyMap.customPrefix, PCodeViLeaderBindings.custom().isEmpty { return nil }
            if group.keys == "wn", browserRegistry.spaces.count < 2 { return nil }
            return PCodeQuickItem(key: String(group.keys.suffix(1)), title: group.title, target: .group(group.keys))
        }
        return commands + groups
    }

    /// The binding's title, or a truer one for the state it would act on.
    private func quickTitle(_ binding: PCodeQuickBinding, map: PCodeQuickKeyMap, card: PCodeBoardCard?) -> String {
        switch binding.command {
        case .quick(.newSession): return quickProjectName.map { "New session in \($0)" } ?? "New session…"
        case .quick(.jump): return browserOwnsSidebar ? "Jump to tab…" : binding.title
        case .quick(.zoomPane):
            return spaceLayout.maximized || sessionSplit.zoomed ? "Restore split" : "Zoom"
        case .quick(.swapPanes): return quickColumns ? "Rotate sessions" : "Swap sides"
        case .app(.toggleShell) where binding.scope == .surface(.terminal):
            return spaceLayout.focused == .terminal ? "Dock below session" : "Hide drawer"
        case .quick(.pinTerminal):
            return quickTerminalPane?.id == terminals.pinnedID ? "Unpin terminal" : binding.title
        case .quick(.boardRun): return boardRunTitle(card)
        case .quick(.boardDone):
            return card.map { $0.column == .done || $0.task?.done == true } == true ? "Reopen" : binding.title
        case .app(let action) where PCodeSurface.allCases.contains { $0.splitAction == action }:
            // Moved out of `w`, "Browser" alone wouldn't say which of the two it is.
            return map.keys(for: binding).hasPrefix("w") ? binding.title : action.title
        default: return binding.title
        }
    }

    // MARK: Availability

    /// `card` is the Board's selected card, for a caller that has it to hand.
    func canPerformQuick(_ command: PCodeQuickCommand, card: PCodeBoardCard?) -> Bool {
        switch command {
        case .app(let action):
            if let surface = PCodeSurface.allCases.first(where: { $0.splitAction == action }) {
                return surface != spaceLayout.focused && canPerform(action)
            }
            switch action {
            case .focusLeftSpace: return canFocusPane(-1)
            case .focusRightSpace: return canFocusPane(1)
            default: return canPerform(action)
            }
        case .space(let index, _): return browserRegistry.spaces.indices.contains(index)
        case .custom: return selectedPane != nil
        case .quick(let action): return canPerformQuick(action, card: card)
        }
    }

    private func canFocusPane(_ offset: Int) -> Bool {
        if spaceLayout.focused == .sessions, sessionSplit.neighbour(offset) != nil { return true }
        guard spaceLayout.isSplit else { return false }
        return spaceLayout.focused != (offset < 0 ? spaceLayout.left : spaceLayout.right)
    }

    /// Several sessions side by side, with Sessions focused: pane keys mean those columns.
    private var quickColumns: Bool { spaceLayout.focused == .sessions && sessionSplit.isSplit }

    private func canPerformQuick(_ action: PCodeQuickAction, card: PCodeBoardCard?) -> Bool {
        let shells = quickTerminalPane?.shells.count ?? 0
        let page = displayedBrowserStore.activeTab
        switch action {
        case .jump, .newSession, .archivedSessions, .settings, .shortcutSettings, .boardFilter, .newBrowserTab: return true
        case .lastSession: return previousSelection != nil
        case .nextSession, .previousSession: return steppedRows.contains { $0.key != sidebarList.selectedRowKey }
        case .zoomPane: return spaceLayout.right != nil || sessionSplit.isSplit
        case .onlyPane, .closePane, .swapPanes: return spaceLayout.isSplit || quickColumns
        case .equalPanes, .widerPane, .narrowerPane: return spaceLayout.isSplit
        case .nextWindow: return Self.quickWindows.count > 1
        case .previousSpace: return browserRegistry.spaces.count > 1
        case .sideChat: return selectedPane != nil
        case .newTerminalTab: return quickTerminalPane != nil
        case .closeTerminalTab, .findInTerminal: return shells > 0
        case .nextTerminalTab, .previousTerminalTab: return shells > 1
        case .pinTerminal: return spaceLayout.focused == .terminal && terminalPane != nil
        case .findOnPage, .reloadPage, .editAddress, .closeBrowserTab: return !page.isClosed
        case .pageBack: return page.canGoBack
        case .pageForward: return page.canGoForward
        case .copyAddress, .openExternally: return Self.copyableBrowserURL(of: page) != nil
        case .reopenBrowserTab: return !page.settings.isBitwardenIsolated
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

    func performQuick(_ command: PCodeQuickCommand) {
        let before = spaceLayout.focused
        run(command)
        // Asking for the surface you are on goes to its main input, out of a drawer or filter.
        let again = spaceLayout.focused == before && command == .app(before.showAction)
        // The other surfaces take the keyboard as they gain focus. Browser waits for a click,
        // which would leave the keys going to the pane you just left.
        let arrived = spaceLayout.focused == .browser && before != .browser
        if again || arrived { focusSurfaceInput() }
    }

    private func run(_ command: PCodeQuickCommand) {
        switch command {
        case .app(let action):
            // Showing and splitting never close anything: pressed twice, the pane is still there.
            if let surface = PCodeSurface.allCases.first(where: { $0.splitAction == action }) {
                splitWith(surface)
            } else {
                perform(action)
            }
        case .space(let index, let newWindow):
            let spaces = browserRegistry.spaces
            guard spaces.indices.contains(index) else { return }
            if newWindow { openSpaceInNewWindow(spaces[index].id) } else { switchSpace(spaces[index].id) }
        case .custom(let key):
            selectedPane?.composer.runLeaderShortcut(key)
        case .quick(let action): performQuick(action)
        }
    }

    private func performQuick(_ action: PCodeQuickAction) {
        let page = displayedBrowserStore.activeTab
        switch action {
        case .jump: PCodeQuickKeys.shared.startJump(in: self)
        case .newSession:
            if let path = quickProjectPath { newSession(directory: path) } else { openDirectoryPicker() }
        case .lastSession: selectPreviousSession()
        case .nextSession: stepSession(1)
        case .previousSession: stepSession(-1)
        case .archivedSessions: showingArchivedSessions = true
        case .settings: PCodeSettingsController.shared.show()
        case .shortcutSettings: PCodeSettingsController.shared.show(.forPane(.shortcuts))

        case .zoomPane:
            if spaceLayout.right != nil { toggleSpaceMaximize() } else { arrangeSessionColumns(.zoomSplit) }
        case .onlyPane:
            if quickColumns {
                splitPanes.filter { $0 !== selectedPane }.forEach(closeSessionColumn)
            } else {
                closeOtherSpace()
            }
        case .closePane: closeQuickPane()
        case .swapPanes: if quickColumns { arrangeSessionColumns(.rotateSplits) } else { swapSpaces() }
        case .equalPanes: equalizeSpaces()
        case .widerPane: resizeFocusedPane(0.05)
        case .narrowerPane: resizeFocusedPane(-0.05)
        case .nextWindow:
            // Front to back: raising the last each time goes round them all.
            Self.quickWindows.last?.makeKeyAndOrderFront(nil)
        case .previousSpace: switchToPreviousSpace()

        case .sideChat: selectedPane?.composer.toggleBtw()

        case .newTerminalTab:
            guard let pane = quickTerminalPane else { return }
            terminals.newShellTab(for: pane)
        case .nextTerminalTab: stepTerminalTab(1)
        case .previousTerminalTab: stepTerminalTab(-1)
        case .closeTerminalTab: quickTerminalPane?.shell.map(terminals.closeShellTab)
        case .findInTerminal: quickTerminalPane?.shell?.find(nil)
        case .pinTerminal:
            guard let pane = terminalPane else { return }
            terminals.pinnedID = terminals.pinnedID == pane.id ? nil : pane.id

        case .newBrowserTab: showBrowserPalette()
        case .findOnPage: page.showFind()
        case .reloadPage: page.reloadOrStop()
        case .pageBack: page.goBack()
        case .pageForward: page.goForward()
        case .editAddress: page.requestAddressFocus()
        case .copyAddress: copyBrowserURL(of: page)
        case .openExternally: page.openInDefaultBrowser()
        case .closeBrowserTab: closeBrowserTabs([page.id])
        case .reopenBrowserTab: if !reopenClosedBrowserTab() { NSSound.beep() }

        case .boardRun: selectedBoardCard.map(runBoardCard)
        case .boardEdit:
            guard let task = selectedBoardCard?.task else { return }
            editBoardTask(task, projectPath: effectiveBoardProjectPath)
        case .boardDone: selectedBoardCard.map(toggleBoardCard)
        case .boardFilter: boardKeyboard.focusFilter()
        case .boardInbox: selectBoardLane(.needsYou)
        case .boardSummarize:
            summarizeInbox(projectName: quickProjectName, projectPath: effectiveBoardProjectPath)
        case .boardCopyID: (selectedBoardCard?.task?.id).map(PCodeSystemActions.copy)
        case .boardNextProject: stepBoardProject(1)
        case .boardPreviousProject: stepBoardProject(-1)
        }
    }

    private static var quickWindows: [NSWindow] {
        NSApp.orderedWindows.filter { $0.windowController is PCodeWorkspaceController && $0.isVisible }
    }

    /// Open a browser tab from its letter. Unlike a click, that has to move the keyboard too.
    func jumpToBrowserTab(_ open: () -> Void) {
        open()
        if spaceLayout.focused == .browser { focusSurfaceInput() }
    }

    private func focusSurfaceInput() {
        switch spaceLayout.focused {
        case .sessions: selectedPane?.focusInput()
        case .board: boardKeyboard.takeFocus()
        case .terminal: terminalPane?.shell.map { Ghostty.moveFocus(to: $0) }
        case .browser:
            // A tab that was in the background isn't in the window until the next display.
            PCodePendingSelection.afterDisplay { [weak self] in
                guard let self, self.spaceLayout.focused == .browser, self.window?.attachedSheet == nil else { return }
                let page = self.displayedBrowserStore.activeTab
                if Self.copyableBrowserURL(of: page) == nil {
                    // A blank tab: the next thing typed is an address.
                    page.requestAddressFocus()
                } else {
                    // Still loading its view, it takes no keys, but nor does the pane just left.
                    let view = page.loadedWebView
                    self.window?.makeFirstResponder(view?.window === self.window ? view : nil)
                }
            }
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

    /// Next/previous session works through what is left to do, not what is folded into Done.
    private var steppedRows: [PCodeSidebarRow] {
        guard sidebarList.groupMode == .todo else { return sidebarList.rows }
        return sidebarList.flatSections().filter { $0.kind != .done }.flatMap { $0.entries.map(\.row) }
    }

    private func stepSession(_ offset: Int) {
        let rows = steppedRows
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.key == sidebarList.selectedRowKey } ?? (offset > 0 ? -1 : 0)
        choose(rows[(current + offset + rows.count) % rows.count])
    }

    // MARK: Panes

    /// Takes the focused pane out of the layout. What it showed keeps running.
    private func closeQuickPane() {
        if quickColumns { return closeFocusedColumn() }
        switch spaceLayout.focused {
        case .terminal: closeTerminalSpace()
        case .board: closeBoard()
        case .sessions, .browser: spaceLayout.remove(spaceLayout.focused)
        }
        if spaceLayout.focused == .sessions { selectedPane?.focusInput() }
    }

    private func resizeFocusedPane(_ amount: CGFloat) {
        let left = spaceLayout.focused == spaceLayout.left
        spaceFraction = min(0.8, max(0.2, spaceFraction + (left ? amount : -amount)))
    }

    private func stepTerminalTab(_ offset: Int) {
        guard let pane = quickTerminalPane, let shell = pane.shell,
              let index = pane.shells.firstIndex(where: { $0 === shell }) else { return }
        terminals.selectShellTab(pane.shells[(index + offset + pane.shells.count) % pane.shells.count], for: pane)
    }

    // MARK: Board

    private var boardHasInbox: Bool {
        !(boardColumns(for: effectiveBoardProjectPath)[.needsYou] ?? []).isEmpty
    }

    private func reviewable(_ card: PCodeBoardCard) -> String? {
        guard let id = card.sessionID, card.session?.canAutoComplete == true, !card.isBlocked,
              reviewItems[id]?.snapshot.showsChange == true else { return nil }
        return id
    }

    /// The card's own main button, spelled out.
    private func boardRunTitle(_ card: PCodeBoardCard?) -> String {
        guard let card else { return "Start task…" }
        if card.column == .backlog { return "Start task…" }
        return reviewable(card) == nil ? "Open session" : "Review changes"
    }

    private func canRunBoardCard(_ card: PCodeBoardCard) -> Bool {
        card.column == .backlog ? card.task != nil && !card.isBlocked : card.sessionID != nil || card.session?.paneID != nil
    }

    /// Starting an agent costs money, so a Backlog card opens its start prompt instead of
    /// launching on one key.
    private func runBoardCard(_ card: PCodeBoardCard) {
        if card.column == .backlog, let task = card.task {
            editBoardTask(task, projectPath: effectiveBoardProjectPath)
        } else if let id = reviewable(card) {
            showReview(sessionID: id)
        } else {
            openBoardCard(card)
        }
    }

    private func canToggleBoardCard(_ card: PCodeBoardCard) -> Bool {
        if card.task?.done == true || card.column == .done { return true }
        guard !card.hasOutstandingWork else { return false }
        return card.task != nil || (card.column == .needsYou && card.session?.canAutoComplete == true)
    }

    private func toggleBoardCard(_ card: PCodeBoardCard) {
        let reopen = card.task?.done == true || card.column == .done
        if let task = card.task {
            setTaskDone(!reopen, id: task.id, projectPath: effectiveBoardProjectPath)
        } else {
            setSessionDone(!reopen, card: card, project: effectiveBoardProjectPath)
        }
    }
}

extension PCodeSurface {
    /// The shortcut action that opens this surface beside the focused one.
    var splitAction: PCodeShortcutAction {
        switch self {
        case .sessions: .splitSessions
        case .browser: .splitBrowser
        case .board: .splitBoard
        case .terminal: .splitTerminal
        }
    }

    var symbol: String {
        switch self {
        case .sessions: "bubble.left.and.bubble.right"
        case .browser: "globe"
        case .board: "rectangle.split.3x1"
        case .terminal: "terminal"
        }
    }
}
