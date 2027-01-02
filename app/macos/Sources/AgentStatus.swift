import AppKit
import Combine
import Foundation

/// One session worth knowing about from outside the app: it needs the user, failed, is
/// running, or finished with a response nobody has read. The menu bar item and the App
/// Intents both read these, so they always agree with each other and with the sidebar.
struct AgentStatusItem: Identifiable, Equatable {
    /// In the order the menu lists them.
    enum State: Int, CaseIterable {
        case needsYou, failed, running, finished

        var title: String {
            switch self {
            case .needsYou: "Needs you"
            case .failed: "Failed"
            case .running: "Running"
            case .finished: "Finished"
            }
        }
    }

    /// What `PendingApproval` shows, without its callback.
    struct Approval: Equatable {
        let id: UUID
        let title: String
        let message: String
        let detail: String
        /// The command (or other text) that runs on allow, verbatim.
        let code: String
        let allowLabel: String
        let denyLabel: String

        init(_ approval: PendingApproval) {
            id = approval.id
            // An MCP request is only answerable knowing which server sent it.
            title = approval.mcpServer.map { "\(approval.title) from \($0)" } ?? approval.title
            message = approval.message
            detail = approval.detail
            code = approval.code
            allowLabel = approval.allowLabel
            denyLabel = approval.denyLabel
        }

        /// Everything the user is agreeing to, for a confirmation that shows text only.
        var fullText: String {
            [title, message, code, detail].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
    }

    /// The session ID, or the pane's while a new session has none.
    let id: String
    let sessionID: String?
    let paneID: UUID?
    let title: String
    let project: String
    let state: State
    let detail: String
    /// When it started waiting or running, or finished.
    let since: Date?
    var approval: Approval? = nil
    /// The agent's question, when a text reply answers it.
    var question: SessionAttention? = nil
}

/// The counts and wording built from a list of items.
struct AgentStatusSummary: Equatable {
    let needsYou: Int
    let failed: Int
    let running: Int
    let finished: Int

    init(_ items: [AgentStatusItem]) {
        func count(_ state: AgentStatusItem.State) -> Int { items.filter { $0.state == state }.count }
        needsYou = count(.needsYou)
        failed = count(.failed)
        running = count(.running)
        finished = count(.finished)
    }

    /// "2 need you, 3 running", or "Nothing running".
    var text: String {
        var parts: [String] = []
        if needsYou > 0 { parts.append("\(needsYou) need\(needsYou == 1 ? "s" : "") you") }
        if failed > 0 { parts.append("\(failed) failed") }
        if running > 0 { parts.append("\(running) running") }
        if finished > 0 { parts.append("\(finished) finished") }
        return parts.isEmpty ? "Nothing running" : parts.joined(separator: ", ")
    }
}

extension AgentStatusItem {
    /// Most urgent state first; the longest wait first among those needing the user, else newest first.
    static func sorted(_ items: [AgentStatusItem]) -> [AgentStatusItem] {
        items.sorted { a, b in
            if a.state != b.state { return a.state.rawValue < b.state.rawValue }
            let left = a.since ?? .distantPast, right = b.since ?? .distantPast
            if left != right { return a.state == .needsYou ? left < right : left > right }
            return a.id < b.id
        }
    }

    /// The state a row's resolved sidebar status puts it in, nil when there is nothing to say.
    static func state(_ activity: SessionPane.Activity, isUnread: Bool) -> State? {
        switch activity {
        case .waiting: .needsYou
        case .failed: .failed
        case .running: .running
        case .idle: isUnread ? .finished : nil
        }
    }
}

extension Workspace {
    /// Every session, in any project or Space, that is worth showing outside the app.
    @MainActor
    var agentStatusItems: [AgentStatusItem] {
        let facts = rowFacts
        let hidden = resources.sessionHistory.hiddenFolders
        var items: [AgentStatusItem] = []
        var open: Set<String> = []
        for pane in panes {
            if let id = pane.sessionID { open.insert(id) }
            guard !pane.isBlank else { continue }
            if let item = statusItem(for: .pane(pane), facts: facts) { items.append(item) }
        }
        let others = facts.unseenIDs.union(facts.hosts.keys).union(facts.attention.keys)
            .union(resources.sessionHistory.savedActiveIDs).subtracting(open)
        for id in others {
            // No saved session means nothing to open yet: its host has not finished starting.
            guard let info = facts.historyByID[id], !info.isArchived,
                  let item = statusItem(for: .recent(info), facts: facts) else { continue }
            // A hidden project only speaks up for work that is live or waiting.
            if [.finished, .failed].contains(item.state), hidden.contains(info.normalizedProjectPath) { continue }
            items.append(item)
        }
        return AgentStatusItem.sorted(items)
    }

    @MainActor
    private func statusItem(for row: SidebarRow, facts: SidebarRowFacts) -> AgentStatusItem? {
        let status = facts.statusResolution(for: row)
        guard let state = AgentStatusItem.state(status.activity, isUnread: facts.isUnread(row)) else { return nil }
        var pane: SessionPane?
        if case .pane(let open) = row { pane = open }
        let approval = pane?.composer.pendingApproval.map(AgentStatusItem.Approval.init)
        let attention = status.attention
        let detail: String
        let since: Date?
        switch state {
        case .needsYou:
            // An approval comes first: it is what the buttons below answer.
            let asked = [approval?.title, attention?.question, attention?.message]
                .compactMap { $0 }.first { !$0.isEmpty }
            detail = asked ?? "Waiting for your input"
            since = facts.activityTracker.waitingSince[row.key]
        case .failed:
            detail = status.failureReason ?? "Last turn failed"
            since = facts.responseDate(for: row)
        case .running:
            detail = "Working"
            since = facts.activityTracker.runningSince[row.key]
        case .finished:
            detail = "Finished"
            since = facts.responseDate(for: row)
        }
        let label = row.sessionID.map { notificationCardLabel(sessionID: $0) }
        return AgentStatusItem(
            id: row.sessionID ?? pane?.id.uuidString ?? row.key,
            sessionID: row.sessionID, paneID: pane?.id,
            title: label?.title ?? facts.displayTitle(for: row),
            project: label?.project ?? pane.map { ProjectGroup.displayName(forPath: projectPath(for: $0)) } ?? "",
            state: state, detail: detail, since: since, approval: approval,
            question: attention.flatMap { $0.isPersistentAttention && approval == nil ? $0 : nil })
    }
}

/// Keeps `items` current while the app runs, and carries out what the user picks.
@MainActor
final class AgentStatusStore: ObservableObject {
    static let shared = AgentStatusStore()

    @Published private(set) var items: [AgentStatusItem] = []
    private weak var workspace: Workspace?
    var watcher: NotificationWatcher? { workspace?.resources.attention.notificationWatcher }
    private var subscription: AnyCancellable?
    /// Tells Siri which projects its phrases can name.
    private var projectNames: AnyCancellable?

    /// Follow the app's root workspace. Its window can be closed; sessions keep running.
    func start(_ workspace: Workspace) {
        self.workspace = workspace
        // The workspace publishes for far more than status changes, so look a few times a
        // second at most, and publish only a list that differs.
        subscription = workspace.objectWillChange
            .throttle(for: .milliseconds(300), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        projectNames = workspace.resources.sessionHistory.allHistoryChanged
            .map { _ in }.prepend(())
            .throttle(for: .seconds(5), scheduler: DispatchQueue.main, latest: true)
            .compactMap { [weak workspace] _ in
                MainActor.assumeIsolated { workspace.map { AppPromptBackend.entities($0).sorted { $0.id < $1.id } } }
            }
            .removeDuplicates()
            .sink { _ in PcodeShortcuts.updateAppShortcutParameters() }
        refresh()
    }

    func refresh() {
        let next = workspace?.agentStatusItems ?? []
        if next != items { items = next }
    }

    /// The item as it stands right now, not as it was last drawn.
    func current(_ id: String) -> AgentStatusItem? {
        refresh()
        return items.first { $0.id == id }
    }

    /// Answer exactly the request the user was shown. False when it has since been answered
    /// or replaced: nothing is approved then.
    func resolve(_ approval: AgentStatusItem.Approval, of item: AgentStatusItem, allow: Bool) -> Bool {
        guard let pane = workspace?.panes.first(where: { $0.id == item.paneID }),
              pane.composer.pendingApproval?.id == approval.id else {
            refresh()
            return false
        }
        pane.composer.resolveApproval(allow ? .accept : .decline, id: approval.id)
        refresh()
        return true
    }

    /// Answer the agent's question, by the same route as a notification reply.
    func reply(_ text: String, to question: SessionAttention) async -> Bool {
        guard let workspace else { return false }
        let sent = await workspace.resources.attention.notificationWatcher.reply(question, answer: text)
        refresh()
        return sent
    }

    /// Bring Pcode forward on the session.
    @discardableResult
    func open(_ item: AgentStatusItem) -> Bool {
        guard let target = Self.frontWorkspace() else { return false }
        if let pane = target.panes.first(where: { $0.id == item.paneID }) {
            let owner = target.presentation(for: pane)
            owner.select(pane)
            owner.window?.makeKeyAndOrderFront(nil)
            if item.question?.kind == SessionAttention.handover { pane.showLiveBrowser() }
            return true
        }
        return item.sessionID.map { open(sessionID: $0) } ?? false
    }

    /// Bring Pcode forward on any saved session.
    func open(sessionID: String) -> Bool {
        guard let target = Self.frontWorkspace(),
              let pane = target.openSessionFromNotification(sessionID: sessionID, allowWorkspaceFallback: false)
        else { return false }
        target.presentation(for: pane).window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// Activate the app and return its current window's workspace, reopening a closed window.
    @discardableResult
    static func frontWorkspace() -> Workspace? {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        guard let workspace = WorkspaceController.navigationWorkspace() else { return nil }
        if workspace.window?.isMiniaturized == true { workspace.window?.deminiaturize(nil) }
        workspace.window?.makeKeyAndOrderFront(nil)
        return workspace
    }
}
