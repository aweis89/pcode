import AppKit
import SwiftUI

// MARK: - Model

/// The app-wide ⌘K palette: one field that jumps to a session, project, task, browser tab,
/// Settings pane, or runs any app action. Pure, so ranking, prefixes, and what each key does
/// are testable without a window.
///
/// A leading `>` lists only commands and Settings, `@` sessions and projects, `#` tasks,
/// and `/` browser tabs. Full-text search, the directory browser, and file Quick Open stay
/// in their own pickers; the palette hands off to them.
struct PCodeCommandPalette: Equatable {
    /// What a leading prefix narrows the list to.
    enum Scope: Equatable {
        case all, commands, sessions, tasks, tabs

        static func parse(_ query: String) -> (Scope, String) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = trimmed.first else { return (.all, "") }
            let scope: Scope
            switch first {
            case ">": scope = .commands
            case "@": scope = .sessions
            case "#": scope = .tasks
            case "/": scope = .tabs
            default: return (.all, trimmed)
            }
            return (scope, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var placeholder: String {
            switch self {
            case .all: return "Jump to a session, project, task, tab, or action…"
            case .commands: return "Run an action or open Settings…"
            case .sessions: return "Find a session or project…"
            case .tasks: return "Find a task…"
            case .tabs: return "Find a browser tab…"
            }
        }
    }

    /// An action the palette runs: an app shortcut, or one of the few with no chord.
    enum Command: Hashable {
        case shortcut(PCodeShortcutAction)
        case newSession
        case newTerminalTab
        case newTerminalInSession
        case archivedSessions

        /// Every command, in the order an empty list shows them.
        static let all: [Command] = [.newSession]
            + PCodeShortcutAction.allCases.filter { $0 != .commandPalette && $0 != .quickKeys }.map(Command.shortcut)
            + [.newTerminalTab, .newTerminalInSession, .archivedSessions]

        var title: String {
            switch self {
            case .newSession: return "New Session"
            case .newTerminalTab: return "New Terminal Tab"
            case .newTerminalInSession: return "New Terminal in Current Session"
            case .archivedSessions: return "Show Archived Sessions"
            case .shortcut(let action):
                switch action {
                case .toggleBoard: return "Show or Hide Task Board"
                case .toggleGlobalBrowser: return "Show or Hide Browser"
                case .toggleConductor: return "Show or Hide Conductor"
                case .usage: return "Show Plan Usage"
                case .findSession: return "Search Session Content"
                case .openProject: return "Open or Add Project…"
                default:
                    let title = action.title
                    return title.prefix(1).uppercased() + title.dropFirst()
                }
            }
        }

        var icon: String {
            switch self {
            case .newSession: return "square.and.pencil"
            case .newTerminalTab, .newTerminalInSession: return "terminal"
            case .archivedSessions: return "archivebox"
            case .shortcut(let action):
                switch action {
                case .openProject: return "folder.badge.plus"
                case .findSession: return "text.magnifyingglass"
                case .forkSession: return "arrow.triangle.branch"
                case .quickAddTask: return "plus.rectangle.on.rectangle"
                case .reviewChanges: return "eye"
                case .openInEditor: return "arrow.up.forward.app"
                case .quickOpenFile: return "doc.text.magnifyingglass"
                case .navigateBack: return "chevron.left"
                case .navigateForward: return "chevron.right"
                case .modelPicker: return "cpu"
                case .effortUp: return "brain.head.profile"
                case .effortDown: return "brain"
                case .togglePlan: return "checklist"
                case .insertFile: return "at"
                case .dictate: return "mic"
                case .commandPalette: return "command"
                case .quickKeys: return "keyboard"
                case .toggleShell, .showTerminal: return "terminal"
                case .toggleSidebarAutoHide: return "sidebar.left"
                case .toggleInspector, .expandInspector: return "sidebar.right"
                case .inspectorFiles: return "doc.text"
                case .inspectorActivity: return "bolt.horizontal"
                case .conversationTree: return "point.3.connected.trianglepath.dotted"
                case .toggleGlobalBrowser: return "globe"
                case .showSessions, .showBrowser, .showBoard, .splitSessions,
                     .splitBrowser, .splitBoard, .splitTerminal, .toggleSpaceSplit,
                     .focusLeftSpace, .focusRightSpace, .rotateSplits, .moveSplitLeft, .moveSplitRight,
                     .zoomSplit: return "rectangle.split.2x1"
                case .toggleBoard: return "rectangle.split.3x1"
                case .findBrowserTab: return "square.on.square"
                case .browserHistory: return "clock"
                case .toggleConductor: return "wand.and.stars"
                case .usage: return "gauge.with.dots.needle.33percent"
                case .nextUnread, .previousUnread, .toggleUnread: return "circle.badge"
                }
            }
        }

        /// Extra words the command matches besides its title.
        var keywords: [String] {
            switch self {
            case .newSession: return ["create", "start", "chat", "conversation"]
            case .newTerminalTab: return ["shell", "console", "tab", "terminal"]
            case .newTerminalInSession: return ["shell", "worktree", "directory", "terminal"]
            case .archivedSessions: return ["archive", "restore", "hidden"]
            case .shortcut(let action):
                var words = [action.title]
                switch action {
                case .toggleBoard, .quickAddTask: words += ["tasks", "kanban", "backlog"]
                case .reviewChanges: words += ["merge", "pr", "pull request", "changes", "inbox", "in progress", "edits"]
                case .findSession: words += ["history", "transcript", "find"]
                case .openProject: words += ["folder", "directory", "workspace"]
                case .conversationTree: words += ["tree", "branch", "rewind"]
                case .toggleShell: words += ["terminal", "drawer"]
                case .usage: words += ["limits", "quota", "rate"]
                case .modelPicker: words += ["model", "provider"]
                default: break
                }
                return words
            }
        }
    }

    struct Session: Equatable {
        let id: String
        let title: String
        /// The project's folder name (the main checkout's, for a worktree session).
        let project: String
        /// Worktree and relative time.
        let detail: String?
        var isOpen = false

        /// `worktree · age`, either part left out when missing.
        static func detail(worktreeName: String?, updated: Date?, now: Date = Date()) -> String? {
            let parts = [worktreeName, PCodeTime.relative(updated, now: now)].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    struct Project: Equatable {
        let path: String
        let name: String
        let abbreviatedPath: String
    }

    struct TaskRow: Equatable {
        let id: String
        let projectPath: String
        let title: String
        let project: String
        var done = false
    }

    struct TerminalRow: Equatable {
        let id: UUID
        let title: String
        let path: String
        let project: String?
    }

    /// Everything the palette searches, in each source's own priority order (newest first).
    struct Sources: Equatable {
        var sessions: [Session] = []
        var projects: [Project] = []
        var tasks: [TaskRow] = []
        var tabs: [PCodeBrowserPalette.Tab] = []
        var terminals: [TerminalRow] = []
        var commands: [Command] = Command.all
        /// Settings panes and rows (`PCodeSettingsSearch.entries`); the panes alone by default.
        var settings: [PCodeSettingsSearch.Entry] = PCodeSettingsSearch.paneEntries
        /// The session already on screen, left out of the empty list.
        var currentSessionID: String?
    }

    enum Item: Equatable {
        case session(Session)
        case project(Project)
        case task(TaskRow)
        case tab(PCodeBrowserPalette.Tab)
        case terminal(TerminalRow)
        case command(Command)
        case setting(PCodeSettingsSearch.Entry)
        /// Hand the text to the full-text session search (⇧⌘O).
        case searchContent(String)

        var section: String? {
            switch self {
            case .session: return "Sessions"
            case .project: return "Projects"
            case .task: return "Tasks"
            case .tab: return "Browser Tabs"
            case .terminal: return "Terminals"
            case .command: return "Commands"
            case .setting: return "Settings"
            case .searchContent: return nil
            }
        }
    }

    enum Action: Equatable {
        case openSession(String, alongside: Bool)
        case newSession(inProject: String)
        case openTask(projectPath: String, id: String)
        case switchToTab(UUID, beside: Bool)
        case switchToTerminal(UUID)
        case run(Command)
        case openSettings(PCodeSettingsSearch.Entry)
        case searchContent(String)
    }

    typealias Modifiers = PCodeBrowserPalette.Modifiers

    /// Per-section caps while searching everything; a prefix lifts them to `scopedLimit`.
    static let limits: [String: Int] = [
        "Sessions": 8, "Projects": 5, "Terminals": 6, "Commands": 6, "Settings": 4, "Tasks": 6, "Browser Tabs": 6,
    ]
    static let scopedLimit = 60
    /// Sections in the order ties (and the empty list) show them.
    static let sectionOrder = ["Sessions", "Projects", "Terminals", "Commands", "Settings", "Tasks", "Browser Tabs"]

    let query: String
    let scope: Scope
    let items: [Item]
    private(set) var selection: Int?

    init(query: String, sources: Sources) {
        self.query = query
        let (scope, text) = Scope.parse(query)
        self.scope = scope
        let terms = PCodePickMatch.terms(text)

        func wanted(_ section: String) -> Bool {
            switch scope {
            case .all: return terms.isEmpty ? ["Sessions", "Projects", "Commands"].contains(section) : true
            case .commands: return section == "Commands" || section == "Settings"
            case .sessions: return section == "Sessions" || section == "Projects"
            case .tasks: return section == "Tasks"
            case .tabs: return section == "Browser Tabs"
            }
        }

        // Each section: its matches, best first (stable, so recency breaks ties), and its best score.
        var sections: [(name: String, items: [Item], best: Int)] = []
        func add(_ name: String, _ candidates: [(Item, Int?)]) {
            guard wanted(name) else { return }
            let ranked = candidates.enumerated()
                .compactMap { offset, pair in pair.1.map { (pair.0, $0, offset) } }
                .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
            let limit = scope == .all ? Self.limits[name] ?? 6 : Self.scopedLimit
            let kept = ranked.prefix(limit)
            guard let best = kept.first?.1 else { return }
            // An exact project name breaks ties within Projects, not across sections.
            sections.append((name, kept.map(\.0), max(0, best)))
        }

        let sessions = terms.isEmpty && scope == .all
            ? sources.sessions.filter { $0.id != sources.currentSessionID }
            : sources.sessions
        add("Sessions", sessions.map { session in
            (.session(session), Self.score(terms, title: session.title,
                                           details: [session.project, session.detail ?? "", session.id]))
        })
        let foldedQuery = PCodePickMatch.casefold(text)
        add("Projects", sources.projects.map { project in
            (.project(project), Self.projectScore(terms, query: foldedQuery, name: project.name,
                                                  paths: [project.abbreviatedPath]))
        })
        // Commands and Settings match substrings only, so stray letters never list them.
        add("Commands", sources.commands.map { command in
            (.command(command), Self.score(terms, title: command.title, details: command.keywords, fuzzy: false))
        })
        // Before anything is typed, only panes; rows come up by name or synonym.
        let settings = terms.isEmpty ? sources.settings.filter { $0.anchor == nil } : sources.settings
        add("Settings", settings.map { entry in
            (.setting(entry), PCodeSettingsSearch.score(entry, terms: terms))
        })
        let tasks = sources.tasks.filter { !$0.done } + sources.tasks.filter(\.done)
        add("Tasks", tasks.map { task in
            (.task(task), Self.score(terms, title: task.title, details: [task.project, task.id]))
        })
        add("Browser Tabs", sources.tabs.map { tab in
            (.tab(tab), Self.score(terms, title: tab.title,
                                   details: [PCodeBrowserHistory.displayURL(tab.url)] + tab.details))
        })
        add("Terminals", sources.terminals.map { terminal in
            (.terminal(terminal), Self.score(terms, title: terminal.title,
                                             details: [terminal.path, terminal.project ?? "", "terminal", "shell"]))
        })

        let order = { (name: String) in Self.sectionOrder.firstIndex(of: name) ?? .max }
        let ordered = terms.isEmpty
            ? sections.sorted { order($0.name) < order($1.name) }
            : sections.sorted { ($0.best, order($0.name)) < ($1.best, order($1.name)) }
        var items = ordered.flatMap(\.items)
        if !text.isEmpty, scope == .all || scope == .sessions {
            items.append(.searchContent(text))
        }
        self.items = items
        selection = items.isEmpty ? nil : 0
    }

    /// Both project pickers list the current project first. A prefix match there
    /// must not take Return away from the exact folder name the user typed.
    static func projectScore(_ terms: [String], query: String, name: String, paths: [String]) -> Int? {
        if !query.isEmpty, PCodePickMatch.casefold(name) == query { return -1 }
        return score(terms, title: name, details: paths)
    }

    /// Lower is better; nil is no match. Per word: a word prefix of the title scores 0, a
    /// substring of it 1, a substring of a detail 2, and (when `fuzzy`) a joined-word-prefix
    /// match 4. No words matches everything.
    static func score(_ terms: [String], title: String, details: [String], fuzzy: Bool = true) -> Int? {
        let title = PCodePickMatch.casefold(title)
        let details = details.map(PCodePickMatch.casefold)
        let titleWords = title.split { !$0.isLetter && !$0.isNumber }
        var total = 0
        for term in terms {
            if title.hasPrefix(term) || titleWords.contains(where: { $0.hasPrefix(term) }) {
                continue
            } else if title.contains(term) {
                total += 1
            } else if details.contains(where: { $0.contains(term) }) {
                total += 2
            } else if fuzzy, ([title] + details).contains(where: { PCodePickMatch.fuzzy(term, $0) }) {
                total += 4
            } else {
                return nil
            }
        }
        return total
    }

    var selectedItem: Item? { selection.map { items[$0] } }

    /// ↑/↓, wrapping around.
    mutating func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        let current = selection ?? (delta > 0 ? -1 : 0)
        selection = ((current + delta) % items.count + items.count) % items.count
    }

    mutating func select(_ index: Int) {
        if items.indices.contains(index) { selection = index }
    }

    /// Return opens the selected item. Cmd-Return opens a session alongside the current one;
    /// Option-Return shows a browser tab beside the session.
    func action(_ modifiers: Modifiers) -> Action? {
        guard let item = selectedItem else { return nil }
        switch item {
        case .session(let session): return .openSession(session.id, alongside: modifiers.contains(.command))
        case .project(let project): return .newSession(inProject: project.path)
        case .task(let task): return .openTask(projectPath: task.projectPath, id: task.id)
        case .tab(let tab): return .switchToTab(tab.id, beside: modifiers.contains(.option))
        case .terminal(let terminal): return .switchToTerminal(terminal.id)
        case .command(let command): return .run(command)
        case .setting(let entry): return .openSettings(entry)
        case .searchContent(let text): return .searchContent(text)
        }
    }

    var returnHintLabel: String {
        switch selectedItem {
        case .session: return "Open"
        case .project: return "New Session"
        case .task: return "Show Task"
        case .tab: return "Switch to Tab"
        case .terminal: return "Switch to Terminal"
        case .command: return "Run"
        case .setting(let entry): return entry.anchor == nil ? "Open Settings" : "Show Setting"
        case .searchContent: return "Search"
        case nil: return "Open"
        }
    }

    var modifierHint: (key: String, label: String)? {
        switch selectedItem {
        case .session: return ("⌘↩", "Open Alongside")
        case .tab: return ("⌥↩", "Beside Session")
        default: return nil
        }
    }
}

/// Bumped to present the palette; a new id reopens it fresh.
struct PCodeCommandPaletteRequest: Identifiable, Equatable {
    let id = UUID()
}

// MARK: - Workspace

extension PCodeWorkspace {
    /// ⌘K. Again while open, it closes.
    @MainActor
    func toggleCommandPalette() {
        if commandPalette != nil {
            commandPalette = nil
            return
        }
        // Sheets don't stack: behind another one the request would sit unshown until it closes.
        guard window?.attachedSheet == nil else {
            NSSound.beep()
            return
        }
        peek.dismiss(restoreFocus: false)
        window?.makeKeyAndOrderFront(nil)
        commandPalette = PCodeCommandPaletteRequest()
    }

    /// Whether `action` can run now: the board's actions need the board turned on.
    @MainActor
    func canPerform(_ action: PCodeShortcutAction) -> Bool {
        switch action {
        case .toggleBoard, .showBoard, .splitBoard, .quickAddTask: return PCodeTaskBoardVisibility.shared.enabled
        case .navigateBack: return canNavigateBack
        case .navigateForward: return canNavigateForward
        case .rotateSplits, .zoomSplit:
            return sessionSplit.isSplit && spaceLayout.visible.contains(.sessions)
        case .moveSplitLeft:
            return sessionSplit.neighbour(-1) != nil && spaceLayout.visible.contains(.sessions)
        case .moveSplitRight:
            return sessionSplit.neighbour(1) != nil && spaceLayout.visible.contains(.sessions)
        case .conversationTree, .quickOpenFile:
            return selectedPane != nil && !showingDirectoryPicker && !browser.isFullWidth
        case .insertFile, .dictate:
            return selectedPane != nil && selectedPane?.activeAgentsUI.selectedAgentID == nil
                && !PCodeDictationHoldKeyMonitor.workerSelected(responder: window?.firstResponder, pane: selectedPane)
        case .toggleShell:
            return spaceLayout.visible.contains(.terminal) || !browser.isFullWidth
        case .forkSession, .openInEditor, .modelPicker, .effortUp, .effortDown, .togglePlan,
             .toggleInspector, .expandInspector, .inspectorFiles, .inspectorActivity,
             .toggleUnread:
            return selectedPane != nil
        default: return true
        }
    }

    /// Runs an app action, as its shortcut or URL handler does.
    /// `.showTerminal` stays idempotent here so `pcode://space/terminal` always shows Terminal;
    /// interactive menus, shortcuts, and the command palette call `performShortcut(_:)` to toggle it.
    @MainActor
    func perform(_ action: PCodeShortcutAction) {
        switch action {
        case .openProject: openDirectoryPicker()
        case .findSession: beginSessionSearch()
        case .forkSession: presentForkSheetForSelectedPane()
        case .quickAddTask: openQuickAddTask()
        case .reviewChanges:
            if let pane = selectedPane, let id = pane.sessionID, inspectInProgress(pane, sessionID: id) { return }
            let available = reviewQueue.filter { inProgressPane(sessionID: $0.id) == nil }
            let current = available.first { $0.id == selectedPane?.sessionID }
            let next = available.first { $0.snapshot.status == .review } ?? available.first
            if let item = current?.snapshot.status.needsAction == true ? current : next {
                openInboxReview(item)
            } else {
                resources.attention.notificationWatcher.setHistoryPresented(true, by: self)
            }
        case .openInEditor: openSelectedInEditor()
        case .quickOpenFile: openQuickFilePicker()
        case .navigateBack: navigateBack()
        case .navigateForward: navigateForward()
        case .modelPicker: openModelPickerForActiveOrPeek()
        case .effortUp: adjustEffortForActiveOrPeek(1)
        case .effortDown: adjustEffortForActiveOrPeek(-1)
        case .togglePlan: togglePlanForActiveOrPeek()
        case .insertFile, .dictate:
            guard canPerform(action), let composer = selectedPane?.composer else { return }
            if action == .insertFile { composer.openFilePicker() }
            // A side thread with the keyboard is dictated into, as its shortcut does.
            else { PCodeDictation.shared.toggle(PCodeDictationHoldKeyMonitor.focusedComposer() ?? composer) }
        case .commandPalette: toggleCommandPalette()
        case .quickKeys: if canStartQuickKeys { PCodeQuickKeys.shared.begin(in: self, immediately: true) }
        case .toggleShell: toggleShell()
        case .toggleSidebarAutoHide: sidebar.toggleAutoHide()
        case .toggleInspector: toggleInspector()
        case .expandInspector: toggleInspectorExpanded()
        case .inspectorFiles: selectInspectorTab(.files)
        case .inspectorActivity: selectInspectorTab(.activity)
        case .conversationTree: showConversationTree()
        case .showSessions: activateSurface(.sessions)
        case .showBrowser: activateSurface(.browser)
        case .showBoard: activateSurface(.board)
        case .showTerminal: activateSurface(.terminal)
        case .splitSessions: splitWith(.sessions)
        case .splitBrowser: splitWith(.browser)
        case .splitBoard: splitWith(.board)
        case .splitTerminal: toggleTerminalSplit()
        case .toggleSpaceSplit: toggleSpaceSplit()
        case .focusLeftSpace: focusPane(-1)
        case .rotateSplits, .moveSplitLeft, .moveSplitRight, .zoomSplit:
            if canPerform(action) { arrangeSessionColumns(action) }
        case .focusRightSpace: focusPane(1)
        case .toggleBoard: toggleBoard()
        case .toggleGlobalBrowser: browser.toggle()
        case .findBrowserTab: browser.showPalette(.tabs)
        case .browserHistory: PCodeBrowserHistoryWindow.show(browser: browser)
        case .toggleConductor: toggleConductor()
        case .usage: toggleUsagePopover()
        case .nextUnread: selectUnread(forward: true)
        case .previousUnread: selectUnread(forward: false)
        case .toggleUnread: toggleSelectedUnread()
        }
    }

    /// Runs a user-triggered shortcut (AppKit menu, keyboard shortcut, or command palette).
    /// Toggles the Terminal space for `.showTerminal` while keeping `perform(.showTerminal)`
    /// idempotent for `pcode://space/terminal`.
    @MainActor
    func performShortcut(_ action: PCodeShortcutAction) {
        if action == .showTerminal {
            toggleTerminalSpace()
        } else {
            perform(action)
        }
    }

    /// What the palette searches right now.
    @MainActor
    func commandPaletteSources() -> PCodeCommandPalette.Sources {
        let profileNames = Dictionary(
            uniqueKeysWithValues: PCodeProfileStore.shared.profiles.map { ($0.id, $0.name) }
        )
        let profileName: (UUID) -> String? = { profileNames[$0] }
        let open = openSessionIDs
        let sessions = resources.sessionHistory.allHistory.filter { includesProject($0.normalizedProjectPath) }.map { info in
            PCodeCommandPalette.Session(
                id: info.id,
                title: info.label,
                // `projectPath` is the main checkout for a worktree session; its workspace's
                // name would just repeat the worktree name in the detail.
                project: PCodeProjectGroup.displayName(forPath: info.projectPath, profileName: profileName),
                detail: PCodeCommandPalette.Session.detail(
                    worktreeName: info.worktreeName, updated: info.updatedDate),
                isOpen: open.contains(info.id))
        }
        let projects = pickerCandidates.map {
            PCodeCommandPalette.Project(path: $0.path, name: $0.name, abbreviatedPath: $0.abbreviatedPath)
        }
        var tasks: [PCodeCommandPalette.TaskRow] = []
        if PCodeTaskBoardVisibility.shared.enabled {
            for (path, list) in resources.taskBoard.tasksByProject.sorted(by: { $0.key < $1.key }) where includesProject(path) {
                let project = PCodeProjectGroup.displayName(forPath: path, profileName: profileName)
                tasks += list.filter { !$0.archived }.map {
                    PCodeCommandPalette.TaskRow(id: $0.id, projectPath: path, title: $0.title, project: project,
                                                done: $0.done)
                }
            }
        }
        browserRegistry.sync(browser)
        let terminalRows = terminalTabs.map { tab in
            let path = tab.effectivePath
            let project = tab.projectPath.map { PCodeProjectGroup.displayName(forPath: $0, profileName: profileName) }
            return PCodeCommandPalette.TerminalRow(
                id: tab.id,
                title: tab.displayLabel,
                path: PCodePaths.abbreviate(path),
                project: project
            )
        }
        let commands = PCodeCommandPalette.Command.all.filter {
            switch $0 {
            case .shortcut(let action): return canPerform(action)
            case .newTerminalInSession: return selectedPane != nil
            case .newSession, .newTerminalTab, .archivedSessions: return true
            }
        }
        return PCodeCommandPalette.Sources(
            sessions: sessions, projects: projects, tasks: tasks,
            tabs: browserRegistry.entries.filter { $0.belongs(to: activeSpace) }.map { PCodeBrowserPalette.Tab($0) },
            terminals: terminalRows,
            commands: commands, settings: PCodeSettingsSearch.entries, currentSessionID: selectedPane?.sessionID)
    }

    /// Closes the palette; the choice runs from the sheet's `onDismiss`
    /// (`runPendingCommandPaletteAction`), so a sheet it opens isn't dropped mid-dismissal.
    @MainActor
    func performCommandPaletteAction(_ action: PCodeCommandPalette.Action) {
        pendingCommandPaletteAction = action
        commandPalette = nil
    }

    @MainActor
    func runPendingCommandPaletteAction() {
        guard let action = pendingCommandPaletteAction else { return }
        pendingCommandPaletteAction = nil
        runCommandPaletteAction(action)
    }

    @MainActor
    private func runCommandPaletteAction(_ action: PCodeCommandPalette.Action) {
        switch action {
        case .openSession(let id, let alongside):
            if alongside, selectedPane != nil {
                if let pane = panes.first(where: { $0.sessionID == id }) {
                    openAlongside(.pane(pane))
                } else if let info = resources.sessionHistory.allHistory.first(where: { $0.id == id }) {
                    openAlongside(.recent(info))
                }
            } else {
                openSearchResult(sessionID: id, match: nil)
            }
        case .newSession(let path):
            newSession(directory: path)
        case .openTask(let projectPath, let id):
            guard let task = resources.taskBoard.tasksByProject[projectPath]?.first(where: { $0.id == id }) else { return }
            editingTask = PCodeTaskEditTarget(projectPath: projectPath, task: task)
        case .switchToTab(let id, let beside):
            browser.showTab(id, beside: beside ? selectedPane : nil)
        case .switchToTerminal(let id):
            selectTerminalTab(id, reveal: true)
        case .run(.shortcut(let shortcut)):
            performShortcut(shortcut)
        case .run(.newSession):
            newSession()
        case .run(.newTerminalTab):
            newTerminalTab(reveal: true)
        case .run(.newTerminalInSession):
            if let pane = selectedPane {
                newTerminalTab(directory: pane.directory, projectPath: projectPath(for: pane), reveal: true)
            } else {
                newTerminalTab(reveal: true)
            }
        case .run(.archivedSessions):
            showingArchivedSessions = true
        case .openSettings(let entry):
            PCodeSettingsController.shared.show(entry)
        case .searchContent(let text):
            beginSessionSearch()
            sessionSearch.scope = .space
            sessionSearch.query = text
        }
    }
}

/// View > Command Palette… (⌘K). Targets this object rather than the responder chain, so it
/// works whichever view has the keyboard.
final class PCodeCommandPaletteMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeCommandPaletteMenu()
    static let title = "Command Palette…"

    func installInViewMenu(_ viewMenu: NSMenu) {
        guard !viewMenu.items.contains(where: { $0.action == #selector(showCommandPalette(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(showCommandPalette(_:)), keyEquivalent: "")
        PCodeShortcutStore.shared.bind(item, to: .commandPalette)
        item.target = self
        viewMenu.insertItem(item, at: 0)
    }

    @objc private func showCommandPalette(_ sender: Any?) {
        MainActor.assumeIsolated { PCodeWorkspaceController.existing?.workspace.toggleCommandPalette() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainActor.assumeIsolated { PCodeWorkspaceController.existing != nil }
    }
}

// MARK: - View

@MainActor
struct PCodeCommandPaletteView: View {
    let buildSources: () -> PCodeCommandPalette.Sources
    let onAction: (PCodeCommandPalette.Action) -> Void
    let dismiss: () -> Void

    @State private var query = ""
    @State private var selection: Int?
    @State private var sources: PCodeCommandPalette.Sources?

    private var palette: PCodeCommandPalette {
        var palette = PCodeCommandPalette(query: query, sources: sources ?? PCodeCommandPalette.Sources())
        if let selection { palette.select(selection) }
        return palette
    }

    var body: some View {
        let palette = palette
        VStack(spacing: 0) {
            PCodeBrowserSearchField(
                query: Binding(
                    get: { query },
                    set: {
                        if query != $0 {
                            query = $0
                            selection = nil
                        }
                    }
                ),
                placeholder: palette.scope.placeholder,
                move: { delta in
                    var next = self.palette
                    next.move(delta)
                    selection = next.selection
                },
                submit: { flags in submit(PCodeCommandPalette.Modifiers(flags)) },
                cancel: dismiss)
                .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if palette.items.isEmpty {
                            Text("No matches")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.top, 24)
                        }
                        ForEach(Array(palette.items.enumerated()), id: \.offset) { index, item in
                            if let section = item.section,
                               index == 0 || palette.items[index - 1].section != section {
                                Text(section)
                                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 8).padding(.top, index == 0 ? 2 : 8).padding(.bottom, 2)
                            }
                            PCodeCommandPaletteRow(item: item, selected: index == palette.selection)
                                .id(index)
                                .onTapGesture {
                                    var picked = self.palette
                                    picked.select(index)
                                    let flags = PCodeCommandPalette.Modifiers(NSEvent.modifierFlags)
                                    if let action = picked.action(flags) { onAction(action) }
                                }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: palette.selection) { _, index in
                    if let index { proxy.scrollTo(index) }
                }
            }
            .frame(height: 360)
            Divider()
            HStack(spacing: 14) {
                hint("↩", palette.returnHintLabel)
                if let extra = palette.modifierHint { hint(extra.key, extra.label) }
                Spacer()
                hint(">", "Actions")
                hint("@", "Sessions")
                hint("#", "Tasks")
                hint("/", "Tabs")
                hint("esc", "Close")
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        .frame(width: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if sources == nil { sources = buildSources() } }
        .background {
            // The field editor doesn't see Cmd/Option-Return in a sheet; key equivalents reach
            // these first. `submit` reads `self.palette` at keypress time (see the Browser palette).
            Button("") { submit(.command) }.keyboardShortcut(.return, modifiers: .command).hidden()
            Button("") { submit(.option) }.keyboardShortcut(.return, modifiers: .option).hidden()
            Button("", action: dismiss).keyboardShortcut(.cancelAction).hidden()
        }
    }

    private func submit(_ modifiers: PCodeCommandPalette.Modifiers) {
        guard let action = palette.action(modifiers) else { return }
        onAction(action)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key).font(.system(size: 10.5, weight: .semibold, design: .rounded))
            Text(label)
        }
    }
}

private struct PCodeCommandPaletteRow: View {
    let item: PCodeCommandPalette.Item
    let selected: Bool

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                if let subtitle {
                    Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 32)
        .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var icon: String {
        switch item {
        case .session(let session): return session.isOpen ? "bubble.left.fill" : "bubble.left"
        case .project: return "folder"
        case .task(let task): return task.done ? "checkmark.circle" : "circle"
        case .tab(let tab): return tab.pinned ? "pin.fill" : "globe"
        case .terminal: return "terminal"
        case .command(let command): return command.icon
        case .setting(let entry): return entry.pane.symbol
        case .searchContent: return "text.magnifyingglass"
        }
    }

    private var title: String {
        switch item {
        case .session(let session): return session.title
        case .project(let project): return project.name
        case .task(let task): return task.title.isEmpty ? "Untitled task" : task.title
        case .tab(let tab): return tab.title.isEmpty ? "New Tab" : tab.title
        case .terminal(let terminal): return terminal.title
        case .command(let command): return command.title
        case .setting(let entry): return entry.anchor == nil ? "Settings: \(entry.title)" : entry.title
        case .searchContent(let text): return "Search conversations for \u{201C}\(text)\u{201D}"
        }
    }

    private var subtitle: String? {
        switch item {
        case .session(let session):
            return ([session.project] + [session.detail].compactMap { $0 }).joined(separator: " · ")
        case .project(let project): return project.abbreviatedPath
        case .task(let task): return task.project
        case .tab(let tab):
            let url = tab.url.isEmpty ? [] : [PCodeBrowserHistory.displayURL(tab.url)]
            let text = (url + tab.details.prefix(1)).joined(separator: " · ")
            return text.isEmpty ? nil : text
        case .terminal(let terminal):
            let parts = [terminal.project, terminal.path].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case .setting(let entry): return entry.anchor == nil ? nil : "Settings › \(entry.location)"
        case .command, .searchContent: return nil
        }
    }

    /// A command's Quick Keys and chord, so the palette teaches both.
    private var trailing: String? {
        guard case .command(let command) = item else { return nil }
        let labels: [String?]
        switch command {
        case .shortcut(let action): labels = [PCodeQuickKeysStore.shared.label(for: .app(action)), action.hint]
        case .newSession: labels = [PCodeQuickKeysStore.shared.label(for: .quick(.newSession)), "⌘N"]
        case .newTerminalTab: labels = [PCodeQuickKeysStore.shared.label(for: .quick(.newTerminalTab))]
        case .newTerminalInSession: labels = []
        case .archivedSessions: labels = [PCodeQuickKeysStore.shared.label(for: .quick(.archivedSessions))]
        }
        let shown = labels.compactMap { $0 }
        return shown.isEmpty ? nil : shown.joined(separator: "    ")
    }
}
