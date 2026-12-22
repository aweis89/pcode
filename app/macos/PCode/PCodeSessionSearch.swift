import AppKit
import SwiftUI

// MARK: - Helper protocol

/// One session's matches from `pcode --history-search-serve` (`src/pcode/history_serve.py`).
struct PCodeHistorySearchHit: Decodable, Equatable, Sendable {
    struct Turn: Decodable, Equatable, Hashable, Sendable {
        let turnID: String
        let time: String
        let snippet: String

        enum CodingKeys: String, CodingKey {
            case turnID = "turn_id", time, snippet
        }
    }

    let sessionID: String
    let title: String
    let workspace: String
    let updated: String
    let turns: [Turn]

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id", title, workspace, updated, turns
    }
}

/// One reply line: `sessions` and `pending` for a search, or `error`.
struct PCodeHistorySearchReply: Decodable, Equatable, Sendable {
    let id: Int?
    let sessions: [PCodeHistorySearchHit]?
    let pending: Int?
    let error: String?
}

/// The long-lived `pcode --history-search-serve` process: a JSON request per line in, a
/// reply per line out, in order. Started on the first search, and again on the next
/// one after it exits. When the app quits its stdin closes and it exits too.
final class PCodeHistorySearchClient: @unchecked Sendable {
    // Process state is touched only on `queue`.
    private let queue = DispatchQueue(label: "com.pcode.history-search")
    private var process: Process?
    private var input: FileHandle?
    private let onReply: @Sendable (PCodeHistorySearchReply) -> Void
    private let onExit: @Sendable () -> Void

    init(
        onReply: @escaping @Sendable (PCodeHistorySearchReply) -> Void,
        onExit: @escaping @Sendable () -> Void
    ) {
        self.onReply = onReply
        self.onExit = onExit
    }

    deinit {
        process?.terminate()
    }

    /// Stop a helper that stopped answering; the next `send` starts a fresh one.
    func terminate() {
        queue.async { [self] in
            process?.terminate()
            process = nil
            input = nil
        }
    }

    func send(_ request: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: request) else { return }
        line.append(0x0A)
        queue.async { [self] in
            if process?.isRunning != true { start() }
            guard let input else { return onExit() }
            do {
                try input.write(contentsOf: line)
            } catch {
                process?.terminate()
                process = nil
                self.input = nil
                onExit()
            }
        }
    }

    private func start() {
        PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
        let home = NSHomeDirectory()
        let launch = PCodeWorkspaceMode.launchConfig(["--history-search-serve"], directory: home)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "exec \(launch.command)"]
        proc.currentDirectoryURL = URL(fileURLWithPath: home)
        proc.environment = ProcessInfo.processInfo.environment.merging(launch.env) { _, new in new }
        let stdin = Pipe()
        let stdout = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = Self.logHandle() ?? FileHandle.nullDevice
        // A write after the helper died fails with EPIPE rather than killing the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // Each process its own buffer, touched only by its read handler: a restart
        // can't splice the old helper's partial line into the new one's replies.
        let buffer = LineBuffer()
        let onReply = onReply
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            buffer.data.append(data)
            for reply in Self.replies(consuming: &buffer.data) { onReply(reply) }
        }
        proc.terminationHandler = { [weak self] ended in
            self?.queue.async {
                guard let self, self.process === ended else { return }
                self.process = nil
                self.input = nil
                self.onExit()
            }
        }
        do {
            try proc.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            return
        }
        process = proc
        input = stdin.fileHandleForWriting
    }

    /// The helper's stderr (tracebacks of failed searches): `<state>/pcode/history-search.log`,
    /// started afresh with each helper.
    private static func logHandle() -> FileHandle? {
        let env = ProcessInfo.processInfo.environment
        let state = env["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        let directory = (state as NSString).appendingPathComponent("pcode")
        let path = (directory as NSString).appendingPathComponent("history-search.log")
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: path, contents: nil) else { return nil }
        return FileHandle(forWritingAtPath: path)
    }

    /// One process's unread output; only its read handler touches it, one call at a time.
    private final class LineBuffer: @unchecked Sendable {
        var data = Data()
    }

    /// The complete lines at the front of `buffer` as replies, leaving any partial line.
    static func replies(consuming buffer: inout Data) -> [PCodeHistorySearchReply] {
        var replies: [PCodeHistorySearchReply] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if let reply = try? JSONDecoder().decode(PCodeHistorySearchReply.self, from: line) {
                replies.append(reply)
            }
        }
        return replies
    }
}

// MARK: - Model

/// A result row: a session matched by title, by conversation content, or both.
struct PCodeSessionSearchRow: Identifiable, Equatable {
    let id: String
    let title: String
    let workspace: String
    let worktreeName: String?
    let updatedDate: Date?
    /// The best matching turns, each a line to jump to.
    let turns: [PCodeHistorySearchHit.Turn]
}

/// The sidebar's session search: titles filter locally as you type, and conversation
/// content comes from the search helper a moment later.
@MainActor
final class PCodeSessionSearchModel: ObservableObject {
    enum Scope: String, CaseIterable {
        case project = "Project"
        case space = "This Space"
        case all = "All Spaces"
    }

    /// Content search starts at this many characters; fewer match half the index.
    static let minContentQuery = 2
    static let titleLimit = 12
    static let recentLimit = 30

    /// Where the keyboard was when the search opened, to put it back on closing.
    struct Origin {
        weak var responder: NSView?
        let surface: PCodeSurface
    }

    /// The sidebar shows session search instead of the project list.
    @Published private(set) var isActive = false
    private var origin: Origin?
    @Published var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }
    @Published var scope: Scope = .space {
        didSet {
            guard scope != oldValue else { return }
            // Keep old hits while typing, but never across a scope change.
            hits = []
            pending = 0
            queryChanged()
        }
    }
    @Published private(set) var hits: [PCodeHistorySearchHit] = []
    @Published private(set) var searching = false
    /// Sessions the index has yet to cover; their matches are still to come.
    @Published private(set) var pending = 0
    @Published private(set) var failed = false
    /// The keyboard-selected row, an index into `rows`.
    @Published var selection = 0
    /// Bumped to put the keyboard in the search field.
    @Published private(set) var focusRequest = 0
    /// Whether the field has the keyboard: only then do ↑/↓, Return and Esc drive the list.
    var fieldFocused = false
    private(set) var projectPath: String?
    private var spaceID: UUID?
    /// Canonical project roots; nil includes every project, [] includes none.
    private var projects: Set<String>?

    private lazy var client = PCodeHistorySearchClient(
        onReply: { [weak self] reply in Task { @MainActor in self?.received(reply) } },
        onExit: { [weak self] in Task { @MainActor in self?.helperExited() } }
    )
    private var nextID = 0
    private var inFlight: (id: Int, query: String, scope: Scope)?
    /// The query changed while a search ran: search again when it answers.
    private var stale = false
    private var debounce: Task<Void, Never>?
    /// Gives up on a search the helper hasn't answered (stuck on a locked index, say).
    private var timeout: Task<Void, Never>?
    /// A search's whole budget, a cold start included (the helper refreshes for 2s at most).
    static let replyTimeout: UInt64 = 10_000_000_000

    /// Made by the (not main-actor) workspace; touched only from the main thread.
    nonisolated init() {}

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What a closed search showed, so reopening it in the same project picks up where
    /// it left off: reading the answer a result opened and coming back is one round trip.
    struct Memory: Equatable {
        let query: String
        let scope: Scope
        let projectPath: String?
        /// The selected row's `Rows.Target.id`, reselected once it is listed again.
        let selectedID: String?
    }
    private var memories: [UUID: Memory] = [:]
    /// A remembered row to reselect when the rows first list it; cleared by any typing
    /// or keyboard movement.
    private(set) var pendingSelectionID: String?

    func begin(projectPath: String?, spaceID: UUID, projects: Set<String>?, explicitProject: Bool = false,
               origin: Origin? = nil) {
        self.origin = origin
        self.spaceID = spaceID
        self.projects = projects
        self.projectPath = projectPath
        if let restored = Self.restoring(memories[spaceID], projectPath: projectPath),
           !explicitProject || restored.scope == .project {
            scope = restored.scope
            query = restored.query
            pendingSelectionID = restored.selectedID
        } else {
            // Only the folder magnifier starts narrower than the current Space.
            scope = explicitProject && projectPath != nil ? .project : .space
        }
        focusRequest += 1
        isActive = true
    }

    /// Within a Space, only a project search depends on the selected project.
    nonisolated static func restoring(_ memory: Memory?, projectPath: String?) -> Memory? {
        guard let memory, !memory.query.isEmpty else { return nil }
        return memory.scope != .project || memory.projectPath == projectPath ? memory : nil
    }

    nonisolated static func remembering(
        query: String, scope: Scope, projectPath: String?, selectedID: String?
    ) -> Memory? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Memory(query: query, scope: scope, projectPath: projectPath, selectedID: selectedID)
    }

    /// The row index to reselect for `pendingID`, once `ids` lists it.
    nonisolated static func restoredSelection(pendingID: String?, ids: [String]) -> Int? {
        guard let pendingID else { return nil }
        return ids.firstIndex(of: pendingID)
    }

    /// Reselect the remembered row if `ids` lists it now.
    @discardableResult
    func applyPendingSelection(ids: [String]) -> Bool {
        guard let index = Self.restoredSelection(pendingID: pendingSelectionID, ids: ids) else {
            if !searching { pendingSelectionID = nil }
            return false
        }
        pendingSelectionID = nil
        selection = index
        return true
    }

    /// Move the keyboard selection by `delta` rows within `count`.
    func moveSelection(by delta: Int, count: Int) {
        pendingSelectionID = nil
        guard count > 0 else { return }
        selection = min(max(selection + delta, 0), count - 1)
    }

    func focus() {
        focusRequest += 1
    }

    /// Close the search, remembering its query and selected row (an empty query forgets).
    /// `targetIDs` are the rows it listed, in order; `openedID` a row just clicked open,
    /// which wins over the keyboard selection. Returns where the search was opened from.
    @discardableResult
    func end(targetIDs: [String] = [], openedID: String? = nil) -> Origin? {
        isActive = false
        defer { origin = nil }
        if let spaceID {
            memories[spaceID] = Self.remembering(
                query: query, scope: scope, projectPath: projectPath,
                selectedID: openedID ?? pendingSelectionID
                    ?? (targetIDs.indices.contains(selection) ? targetIDs[selection] : nil))
        }
        // A reply for the same words and scope in another Space isn't reusable.
        inFlight = nil
        timeout?.cancel()
        stale = false
        pendingSelectionID = nil
        debounce?.cancel()
        query = ""
        hits = []
        pending = 0
        searching = false
        failed = false
        return origin
    }

    private func queryChanged() {
        selection = 0
        pendingSelectionID = nil
        debounce?.cancel()
        guard trimmedQuery.count >= Self.minContentQuery else {
            hits = []
            pending = 0
            searching = false
            return
        }
        searching = true
        debounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            self?.search()
        }
    }

    private func search() {
        guard inFlight == nil else {
            stale = true
            return
        }
        let query = trimmedQuery
        guard query.count >= Self.minContentQuery else { return }
        nextID += 1
        inFlight = (nextID, query, scope)
        var request: [String: Any] = ["id": nextID, "query": query, "scope": scope == .project ? "project" : "all"]
        if scope == .project, let projectPath { request["workspace"] = projectPath }
        if scope != .all, let projects { request["projects"] = Array(projects) }
        client.send(request)
        let id = nextID
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.replyTimeout)
            guard !Task.isCancelled, let self, self.inFlight?.id == id else { return }
            self.client.terminate()
            self.helperExited()
        }
    }

    private func received(_ reply: PCodeHistorySearchReply) {
        guard let asked = inFlight, reply.id == asked.id else { return }
        inFlight = nil
        timeout?.cancel()
        let current = asked.query == trimmedQuery && asked.scope == scope
        if current {
            failed = reply.error != nil
            if reply.error == nil {
                hits = reply.sessions ?? []
                pending = reply.pending ?? 0
            }
        }
        if stale {
            stale = false
            search()
        } else if current, pending > 0, !failed {
            // The index is still filling in: ask again for what it has covered since.
            debounce = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                self?.search()
            }
        } else {
            searching = false
        }
    }

    private func helperExited() {
        guard inFlight != nil else { return }
        inFlight = nil
        timeout?.cancel()
        stale = false
        searching = false
        failed = true
    }

    struct Rows {
        let titles: [PCodeSessionSearchRow]
        let tabs: [PCodeBrowserEntry]
        let content: [PCodeSessionSearchRow]

        enum Target: Identifiable {
            case session(PCodeSessionSearchRow)
            case tab(PCodeBrowserEntry)

            var id: String {
                switch self {
                case .session(let row): return row.id
                case .tab(let tab): return "tab:\(tab.id)"
                }
            }
        }

        var targets: [Target] {
            titles.map(Target.session) + tabs.map(Target.tab) + content.map(Target.session)
        }

        func heading(at index: Int, recent: Bool) -> String? {
            if index == 0, !titles.isEmpty { return recent ? "Recent" : "Sessions" }
            if index == titles.count, !tabs.isEmpty { return "Browser tabs" }
            if index == titles.count + tabs.count, !content.isEmpty { return "In conversations" }
            return nil
        }
    }

    func rows(
        sessions: [PCodeSessionInfo],
        tabs: [PCodeBrowserEntry],
        profileName: (UUID) -> String? = { _ in nil }
    ) -> Rows {
        let path = scope == .project ? projectPath : nil
        let query = trimmedQuery
        let visible: [PCodeSessionInfo]
        if scope != .all, let projects {
            visible = sessions.filter { projects.contains($0.normalizedProjectPath) }
        } else {
            visible = sessions
        }
        let titles = Self.titleMatches(
            visible, query: query, projectPath: path,
            limit: query.isEmpty ? Self.recentLimit : Self.titleLimit,
            profileName: profileName)
        // Hits answer an earlier query while the next one runs, which keeps the list
        // steady as you type; they are dropped once the query is too short to search.
        let hits = query.count >= Self.minContentQuery ? hits : []
        let rows = Self.merge(titles: titles, hits: hits, known: sessions,
                              projects: scope == .all ? nil : projects)
        let matches = query.isEmpty ? [] : tabs.filter { tab in
            guard tab.matches(query) else { return false }
            if scope == .all { return true }
            if let project = tab.projectPath.map(PCodePaths.normalize) {
                return (path == nil || project == path) && (projects?.contains(project) ?? true)
            }
            return path == nil && tab.belongs(to: spaceID)
        }
        return Rows(titles: rows.titles, tabs: matches, content: rows.content)
    }

    /// Friendly project/folder label for a search result row (never a raw Conductor profile UUID).
    nonisolated static func folderDisplayName(
        for row: PCodeSessionSearchRow,
        profileName: (UUID) -> String? = { _ in nil }
    ) -> String {
        if let conductorName = PCodeConductor.displayName(forWorkspace: row.workspace, profileName: profileName) {
            return conductorName
        }
        if let worktree = row.worktreeName, !worktree.isEmpty {
            return worktree
        }
        return PCodeProjectGroup.displayName(forPath: row.workspace, profileName: profileName)
    }

    /// Sessions in scope whose title, folder or ID holds every query word, newest first.
    nonisolated static func titleMatches(
        _ sessions: [PCodeSessionInfo],
        query: String,
        projectPath: String?,
        limit: Int,
        profileName: (UUID) -> String? = { _ in nil }
    ) -> [PCodeSessionInfo] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        var result: [PCodeSessionInfo] = []
        for info in sessions where result.count < limit {
            if let projectPath, info.normalizedProjectPath != projectPath { continue }
            let folderName = PCodeProjectGroup.displayName(
                forPath: info.normalizedProjectPath,
                profileName: profileName)
            let haystack = [info.label, folderName, info.directoryName, info.worktreeName ?? "", info.id]
                .joined(separator: " ").lowercased()
            if words.allSatisfy({ haystack.contains($0) }) { result.append(info) }
        }
        return result
    }

    nonisolated static func merge(
        titles: [PCodeSessionInfo], hits: [PCodeHistorySearchHit], known: [PCodeSessionInfo],
        projects: Set<String>? = nil
    ) -> (titles: [PCodeSessionSearchRow], content: [PCodeSessionSearchRow]) {
        let turnsByID = Dictionary(hits.map { ($0.sessionID, $0.turns) }, uniquingKeysWith: { a, _ in a })
        let titleRows = titles.map { info in
            PCodeSessionSearchRow(
                id: info.id, title: info.label, workspace: info.workspace,
                worktreeName: info.worktreeName, updatedDate: info.updatedDate,
                turns: turnsByID[info.id] ?? [])
        }
        let titleIDs = Set(titles.map(\.id))
        let infos = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let contentRows = hits.compactMap { hit -> PCodeSessionSearchRow? in
            guard !titleIDs.contains(hit.sessionID) else { return nil }
            let info = infos[hit.sessionID]
            // Older installed helpers can ignore the projects field. Prefer the
            // canonical root over a worktree's folder when metadata is available.
            if let projects, !projects.contains(info?.normalizedProjectPath ?? PCodePaths.normalize(hit.workspace)) {
                return nil
            }
            return PCodeSessionSearchRow(
                id: hit.sessionID,
                title: info?.label ?? (hit.title.isEmpty ? "Untitled session" : hit.title),
                workspace: info?.workspace ?? hit.workspace,
                worktreeName: info?.worktreeName,
                updatedDate: info?.updatedDate ?? PCodeTime.parseISO8601(hit.updated),
                turns: hit.turns)
        }
        return (titleRows, contentRows)
    }

    /// `text` with each occurrence of a query word emphasized.
    nonisolated static func highlighted(_ text: String, words: [String]) -> AttributedString {
        var marks: [Range<String.Index>] = []
        for word in words where !word.isEmpty {
            var from = text.startIndex
            while let found = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
                marks.append(found)
                from = found.upperBound
            }
        }
        marks.sort { $0.lowerBound < $1.lowerBound }
        var result = AttributedString()
        var cursor = text.startIndex
        for mark in marks where mark.lowerBound >= cursor {
            result += AttributedString(text[cursor..<mark.lowerBound])
            var match = AttributedString(text[mark])
            match[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = .primary
            match.inlinePresentationIntent = .stronglyEmphasized
            result += match
            cursor = mark.upperBound
        }
        result += AttributedString(text[cursor...])
        return result
    }
}

// MARK: - View

/// The sidebar while searching: the field, a scope switch, and the results.
struct PCodeSessionSearchPanel: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var search: PCodeSessionSearchModel
    @ObservedObject private var registry: PCodeBrowserRegistry
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @FocusState private var fieldFocused: Bool
    @StateObject private var keys = PCodePickerKeyMonitor()

    init(workspace: PCodeWorkspace, search: PCodeSessionSearchModel) {
        self.workspace = workspace
        self.search = search
        self.registry = workspace.browserRegistry
    }

    var body: some View {
        let rows = search.rows(
            sessions: workspace.resources.sessionHistory.allHistory,
            tabs: registry.entries,
            profileName: { profileStore.profile(id: $0)?.name })
        let all = rows.targets
        let selected = search.selection
        let words = search.trimmedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        VStack(alignment: .leading, spacing: 0) {
            field
            Picker("Scope", selection: $search.scope) {
                ForEach(PCodeSessionSearchModel.Scope.allCases, id: \.self) { scope in
                    if scope != .project || search.projectPath != nil {
                        Text(scope.rawValue).tag(scope)
                    }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            status(isEmpty: all.isEmpty)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        // A session can move from conversation matches to Recent as the query
                        // clears. Separate lazy collections sharing a scroll ID can reuse the
                        // old snippet and selection. Give each target one row in keyboard order.
                        ForEach(Array(all.enumerated()), id: \.element.id) { index, target in
                            VStack(alignment: .leading, spacing: 2) {
                                if let title = rows.heading(at: index, recent: words.isEmpty) { header(title) }
                                switch target {
                                case .session(let row): resultRow(row, words: words, selected: index == selected)
                                case .tab(let tab): tabRow(tab, selected: index == selected)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 12)
                }
                // A live tab can stop matching or move while navigating the list.
                .onChange(of: all.map(\.id)) { previous, current in
                    if search.applyPendingSelection(ids: current) { return }
                    let index = search.selection
                    guard index > 0, previous.indices.contains(index) else { return }
                    search.selection = current.firstIndex(of: previous[index]) ?? min(index, max(0, current.count - 1))
                }
                .onChange(of: search.selection) { _, selection in
                    guard all.indices.contains(selection) else { return }
                    proxy.scrollTo(all[selection].id)
                }
                .onAppear {
                    // A reopened search's titles are listed at once; its row may be among them.
                    search.applyPendingSelection(ids: all.map(\.id))
                    if all.indices.contains(search.selection) { proxy.scrollTo(all[search.selection].id) }
                }
            }
        }
        .onAppear {
            keys.handler = { [weak workspace = workspace, weak search = search] event in
                guard let workspace, let search, search.fieldFocused else { return event }
                return Self.handle(event, workspace: workspace, search: search)
            }
            keys.start()
            DispatchQueue.main.async { fieldFocused = true }
        }
        .onDisappear {
            keys.stop()
            keys.handler = nil
            search.fieldFocused = false
        }
        // A new search has no preview yet, even while the previous hits are still listed.
        .onChange(of: search.query) { dismissSearchPreview() }
        .onChange(of: search.scope) { dismissSearchPreview() }
        .onChange(of: search.focusRequest) { _ in fieldFocused = true }
        .onChange(of: fieldFocused) { search.fieldFocused = $0 }
    }

    private func dismissSearchPreview() {
        guard workspace.sessionSearch.isActive, workspace.peek.isShowing else { return }
        // Clearing or switching scope can remove the focused Peek editor. When the
        // reader is already typing in search, don't interrupt its field editor.
        workspace.peek.dismiss(restoreFocus: !fieldFocused)
    }

    private var field: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search sessions and tabs", text: $search.query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
            if !search.query.isEmpty {
                Button { search.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Clear")
            }
            Button("Done") { workspace.endSessionSearch() }
                .buttonStyle(.borderless)
                .help("Close search; reopening it returns to this query (Esc clears, then closes)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func status(isEmpty: Bool) -> some View {
        let text: String? = if search.failed {
            "Conversation search is unavailable."
        } else if search.pending > 0 {
            "Indexing \(search.pending) more session\(search.pending == 1 ? "" : "s")…"
        } else if search.searching {
            "Searching conversations…"
        } else if isEmpty {
            search.trimmedQuery.isEmpty ? "No saved sessions yet." : "No matches."
        } else {
            nil
        }
        if let text {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
        }
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func resultRow(_ row: PCodeSessionSearchRow, words: [String], selected: Bool) -> some View {
        PCodeSessionSearchResultRow(
            row: row,
            words: words,
            subtitle: PCodeSidebarRowList.sessionSubtitle(
                folderName: PCodeSessionSearchModel.folderDisplayName(
                    for: row,
                    profileName: { profileStore.profile(id: $0)?.name }),
                updatedDate: row.updatedDate),
            isSelected: selected,
            onOpen: { turnID in workspace.openSearchResult(sessionID: row.id, turnID: turnID) })
    }

    private func tabRow(_ tab: PCodeBrowserEntry, selected: Bool) -> some View {
        Button { Self.openTab(tab, workspace: workspace) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(tab.title)
                Text([tab.profileName, tab.sessionName, tab.url].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.accentColor.opacity(0.22) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(tab.url)
    }

    private static func openTab(_ tab: PCodeBrowserEntry, workspace: PCodeWorkspace) {
        workspace.endSessionSearch(openedID: PCodeSessionSearchModel.Rows.Target.tab(tab).id)
        workspace.showBrowserTab(tab.id)
    }

    /// ↑/↓ (or ⌃P/⌃N) move the selection, Return opens it, Esc clears then closes.
    private static func handle(
        _ event: NSEvent, workspace: PCodeWorkspace, search: PCodeSessionSearchModel
    ) -> NSEvent? {
        guard event.window === workspace.window, event.window?.attachedSheet == nil else { return event }
        if let client = event.window?.firstResponder as? NSTextInputClient, client.hasMarkedText() {
            return event
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let action = PCodeSessionSearchKey.action(
            keyCode: event.keyCode, flags: flags,
            queryIsEmpty: search.query.isEmpty, peekIsShowing: workspace.peek.isShowing)
        guard action != .pass else { return event }
        let all = search.rows(
            sessions: workspace.resources.sessionHistory.allHistory,
            tabs: workspace.browserRegistry.entries,
            profileName: { PCodeProfileStore.shared.profile(id: $0)?.name }).targets
        let selected = all.indices.contains(search.selection) ? all[search.selection] : nil
        switch action {
        case .pass:
            return event
        case .dismissPeek:
            workspace.peek.dismiss()
        case .clearQuery:
            search.query = ""
        case .close:
            workspace.endSessionSearch()
        case .move(let delta):
            search.moveSelection(by: delta, count: all.count)
            // An open Peek follows the selection, as ⌥-hover follows the pointer.
            if workspace.peek.isShowing {
                if all.indices.contains(search.selection), case .session(let row) = all[search.selection] {
                    workspace.peekSearchResult(sessionID: row.id)
                } else {
                    workspace.peek.dismiss()
                }
            }
        case .open:
            switch selected {
            case .session(let row)?: workspace.openSearchResult(sessionID: row.id, turnID: row.turns.first?.turnID)
            case .tab(let tab)?: openTab(tab, workspace: workspace)
            case nil: break
            }
        case .peek:
            guard case .session(let row)? = selected, workspace.peekSearchResult(sessionID: row.id) else {
                NSSound.beep()
                return nil
            }
        }
        return nil
    }
}

/// One result: the session's title and folder, then its matching lines, each opening
/// the session at that turn.
private struct PCodeSessionSearchResultRow: View {
    let row: PCodeSessionSearchRow
    let words: [String]
    let subtitle: String?
    let isSelected: Bool
    let onOpen: (_ turnID: String?) -> Void
    @State private var hovering = false

    var body: some View {
        Button { onOpen(row.turns.first?.turnID) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(PCodeSessionSearchModel.highlighted(row.title, words: words))
                    .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                ForEach(row.turns, id: \.turnID) { turn in
                    PCodeSessionSearchSnippet(text: PCodeSessionSearchModel.highlighted(turn.snippet, words: words)) {
                        onOpen(turn.turnID)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(
                        isSelected
                            ? Color.accentColor.opacity(0.22)
                            : (hovering ? Color.primary.opacity(0.06) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PCodeSidebarRowButtonStyle())
        .focusable(false)
        .onHover { hovering = $0 }
    }
}

private struct PCodeSessionSearchSnippet: View {
    let text: AttributedString
    let onOpen: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(hovering ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03)))
                .contentShape(Rectangle())
        }
        .buttonStyle(PCodeSidebarRowButtonStyle())
        .focusable(false)
        .onHover { hovering = $0 }
        .help("Open at this turn")
    }
}

/// What a key does while the search field has the keyboard.
enum PCodeSessionSearchKey: Equatable {
    case pass
    /// Esc with a Peek open closes the Peek first, keeping the search.
    case dismissPeek
    /// Esc clears the query, then closes the search.
    case clearQuery
    case close
    /// ↑/↓ or ⌃P/⌃N.
    case move(Int)
    /// Return opens the selected result.
    case open
    /// ⌥Return Peeks the selected session without opening it.
    case peek

    static func action(
        keyCode: UInt16, flags: NSEvent.ModifierFlags, queryIsEmpty: Bool, peekIsShowing: Bool
    ) -> PCodeSessionSearchKey {
        switch keyCode {
        case 53 where flags.isEmpty:
            if peekIsShowing { return .dismissPeek }
            return queryIsEmpty ? .close : .clearQuery
        case 125 where flags.isEmpty, 45 where flags == .control: return .move(1)
        case 126 where flags.isEmpty, 35 where flags == .control: return .move(-1)
        case 36 where flags.isEmpty, 76 where flags.isEmpty: return .open
        case 36 where flags == .option, 76 where flags == .option: return .peek
        default: return .pass
        }
    }
}

/// Dims the session a floating search covers; clicking it closes the search, which
/// remembers its query and selection for next time.
/// A Peek opened from the search brings its own backdrop, so the scrim steps aside
/// rather than dimming (and swallowing clicks on) the Peek card. Observes `peek` here so
/// Peek target changes redraw only this view.
struct PCodeSessionSearchScrim: View {
    @ObservedObject var peek: PCodePeekTargetMirror
    let onDismiss: () -> Void

    /// Strong enough that the transcript lines and composer the panel cuts off read as
    /// set aside, not as content clipped mid-word.
    static let dimming: Double = 0.4

    var body: some View {
        if peek.target == nil {
            Rectangle()
                .fill(Color.black.opacity(Self.dimming))
                // An edge gradient avoids rendering the entire sidebar into a shadow.
                .overlay(alignment: .leading) {
                    LinearGradient(colors: [.black.opacity(0.22), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 14)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)
                .accessibilityElement()
                .accessibilityLabel("Close search")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onDismiss() }
                .help("Close search")
        }
    }
}

/// File > Find Session… (⌘⇧O). Targets this object rather than the responder chain,
/// so it works whichever view has the keyboard.
final class PCodeSessionSearchMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeSessionSearchMenu()
    static let title = "Find Session…"

    /// Add the item after New Session, once.
    func install(in fileMenu: NSMenu) {
        guard !fileMenu.items.contains(where: { $0.action == #selector(findSession(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(findSession(_:)), keyEquivalent: "")
        PCodeShortcutStore.shared.bind(item, to: .findSession)
        item.target = self
        let after = fileMenu.items.firstIndex { $0.action == Selector(("newTab:")) }
        fileMenu.insertItem(item, at: after.map { $0 + 1 } ?? fileMenu.items.count)
    }

    private var workspace: PCodeWorkspace? { PCodeWorkspaceController.existing?.workspace }

    @objc func findSession(_ sender: Any?) {
        MainActor.assumeIsolated { workspace?.beginSessionSearch() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        workspace != nil
    }
}
