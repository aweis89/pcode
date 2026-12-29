import AppKit
import SwiftUI

// MARK: - Helper protocol

/// One session's matches from `pcode --history-search-serve` (`src/pcode/history_serve.py`).
struct HistorySearchHit: Decodable, Equatable, Sendable {
    struct Turn: Decodable, Equatable, Hashable, Sendable {
        let turnID: String
        let time: String
        let snippet: String
        /// Whose words matched (`SearchMatch.Role`); nil when unknown.
        var role: String?

        enum CodingKeys: String, CodingKey {
            case turnID = "turn_id", time, snippet, role
        }
    }

    let sessionID: String
    let title: String
    let workspace: String
    let updated: String
    let turns: [Turn]
    /// How many turns matched, which can be more than `turns` holds.
    var matches: Int?
    var total: Int { max(matches ?? 0, turns.count) }

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id", title, workspace, updated, turns, matches
    }
}

/// One reply line: `sessions` and `pending` for a search, or `error`.
struct HistorySearchReply: Decodable, Equatable, Sendable {
    let id: Int?
    let sessions: [HistorySearchHit]?
    let pending: Int?
    let error: String?
}

/// The long-lived `pcode --history-search-serve` process: a JSON request per line in, a
/// reply per line out, in order. Started on the first search, and again on the next
/// one after it exits. When the app quits its stdin closes and it exits too.
final class HistorySearchClient: @unchecked Sendable {
    // Process state is touched only on `queue`.
    private let queue = DispatchQueue(label: "com.pcode.history-search")
    private var process: Process?
    private var input: FileHandle?
    private let onReply: @Sendable (HistorySearchReply) -> Void
    private let onExit: @Sendable () -> Void

    init(
        onReply: @escaping @Sendable (HistorySearchReply) -> Void,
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
        WorkspaceMode.awaitLoginShellCache(timeout: 3)
        let home = NSHomeDirectory()
        let launch = WorkspaceMode.launchConfig(["--history-search-serve"], directory: home)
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
    static func replies(consuming buffer: inout Data) -> [HistorySearchReply] {
        var replies: [HistorySearchReply] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if let reply = try? JSONDecoder().decode(HistorySearchReply.self, from: line) {
                replies.append(reply)
            }
        }
        return replies
    }
}

// MARK: - Model

/// A result row: a session matched by title, by conversation content, or both.
struct SessionSearchRow: Identifiable, Equatable {
    let id: String
    let title: String
    let workspace: String
    let worktreeName: String?
    let updatedDate: Date?
    /// The best matching turns, each a line to jump to.
    let turns: [HistorySearchHit.Turn]
    var matches = 0
}

/// The sidebar's session search: titles filter locally as you type, and conversation
/// content comes from the search helper a moment later.
@MainActor
final class SessionSearchModel: ObservableObject {
    enum Scope: String, CaseIterable {
        case project = "Project"
        case space = "This Space"
        case all = "All Spaces"
    }

    /// Content search starts at this many characters; fewer match half the index.
    static let minContentQuery = 2
    static let titleLimit = 12
    static let recentLimit = 30
    /// Matches a session lists before "more" is asked for.
    static let collapsedMatches = 3

    /// Where the keyboard was when the search opened, to put it back on closing.
    struct Origin {
        weak var responder: NSView?
        let surface: WorkspaceSurface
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
            if isActive { focus() }
        }
    }

    nonisolated static func availableScopes(for projectPath: String?) -> [Scope] {
        Scope.allCases.filter { $0 != .project || projectPath != nil }
    }
    @Published private(set) var hits: [HistorySearchHit] = []
    @Published private(set) var searching = false
    /// Sessions the index has yet to cover; their matches are still to come.
    @Published private(set) var pending = 0
    @Published private(set) var failed = false
    /// The keyboard-selected row, an index into `rows`.
    @Published var selection = 0
    /// Sessions listing all their matches.
    @Published private(set) var expandedIDs: Set<String> = []
    /// Bumped to put the keyboard in the search field.
    @Published private(set) var focusRequest = 0
    /// Whether the field has the keyboard: only then do ↑/↓, Return and Esc drive the list.
    var fieldFocused = false
    /// The row under the pointer, once the pointer itself has moved there: rows also slide
    /// under a still one while typing or stepping through the list.
    private(set) var hoveredID: String?
    /// The hover last reported to Peek, to end it whatever the pointer goes to next.
    var hoverTarget: PeekTarget?
    private var pointerAtLastKey: NSPoint?
    private var preview: Task<Void, Never>?
    /// Holding an arrow key down passes rows without loading each one's transcript.
    static let previewDelay: Duration = .milliseconds(90)
    private(set) var projectPath: String?
    private var spaceID: UUID?
    /// Canonical project roots; nil includes every project, [] includes none.
    private var projects: Set<String>?

    private lazy var client = HistorySearchClient(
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

    func noteKey(pointer: NSPoint) {
        pointerAtLastKey = pointer
        hoveredID = nil
    }

    /// True when the pointer has just come to `id` by its own movement.
    func pointerEntered(_ id: String, at pointer: NSPoint) -> Bool {
        guard hoveredID != id, pointer != pointerAtLastKey else { return false }
        hoveredID = id
        return true
    }

    /// True when the pointer had been on `id`.
    func pointerLeft(_ id: String) -> Bool {
        guard hoveredID == id else { return false }
        hoveredID = nil
        return true
    }

    /// Run `show` once the selection has settled.
    func schedulePreview(_ show: @escaping @MainActor () -> Void) {
        preview?.cancel()
        preview = Task { [weak self] in
            try? await Task.sleep(for: Self.previewDelay)
            guard !Task.isCancelled, self?.isActive == true else { return }
            show()
        }
    }

    func cancelPreview() { preview?.cancel() }

    func showAllMatches(ofSession id: String) { expandedIDs.insert(id) }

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

    /// The row index to reselect for `pendingID`, once `ids` lists it. A session listed only
    /// by its matches is reselected at the first.
    nonisolated static func restoredSelection(pendingID: String?, ids: [String]) -> Int? {
        guard let pendingID else { return nil }
        return ids.firstIndex(of: pendingID)
            ?? ids.firstIndex { Rows.Target.sessionID(ofMatch: $0) == pendingID }
    }

    /// Reselect the remembered row if `ids` lists it now.
    @discardableResult
    func applyPendingSelection(ids: [String]) -> Bool {
        guard let index = Self.restoredSelection(pendingID: pendingSelectionID, ids: ids) else {
            guard !searching, let pendingSelectionID else { return false }
            // Every match is in and this one isn't: its session is the closest thing listed.
            self.pendingSelectionID = nil
            guard let session = Rows.Target.sessionID(ofMatch: pendingSelectionID),
                  let index = Self.restoredSelection(pendingID: session, ids: ids) else { return false }
            selection = index
            return true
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
    /// `targetIDs` are the rows it listed, in order; `openedID` the session just opened, which
    /// wins over a selection elsewhere. Returns where the search was opened from.
    @discardableResult
    func end(targetIDs: [String] = [], openedID: String? = nil) -> Origin? {
        isActive = false
        defer { origin = nil }
        cancelPreview()
        hoveredID = nil
        hoverTarget = nil
        if let spaceID {
            let selected = targetIDs.indices.contains(selection) ? targetIDs[selection] : nil
            // The match opened, when it was one, rather than just its session.
            let openedSelection = openedID != nil
                && selected.flatMap { Rows.Target.sessionID(ofMatch: $0) } == openedID
            memories[spaceID] = Self.remembering(
                query: query, scope: scope, projectPath: projectPath,
                selectedID: (openedSelection ? selected : openedID) ?? pendingSelectionID ?? selected)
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
        expandedIDs = []
        pendingSelectionID = nil
        cancelPreview()
        failed = false
        scheduleSearch()
    }

    func retry() {
        guard failed else { return }
        failed = false
        focus()
        scheduleSearch()
    }

    private func scheduleSearch() {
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
        failed = false
        searching = true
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

    private func received(_ reply: HistorySearchReply) {
        guard let asked = inFlight, reply.id == asked.id else { return }
        inFlight = nil
        timeout?.cancel()
        let current = asked.query == trimmedQuery && asked.scope == scope
        if current {
            if reply.error != nil {
                conversationSearchFailed()
            } else {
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
        if stale {
            stale = false
            search()
        } else {
            conversationSearchFailed()
        }
    }

    func conversationSearchFailed() {
        // Don't keep snippets from the previous query when only titles can be searched.
        cancelPreview()
        hits = []
        pending = 0
        searching = false
        failed = trimmedQuery.count >= Self.minContentQuery
    }

    struct Rows {
        let titles: [SessionSearchRow]
        let content: [SessionSearchRow]
        /// Sessions listing all their matches rather than the best few.
        var expandedIDs: Set<String> = []

        /// A row the keyboard can select.
        enum Target: Identifiable {
            case session(SessionSearchRow)
            case match(SessionSearchRow, HistorySearchHit.Turn)
            /// The rest of a session's matches, not listed yet.
            case more(SessionSearchRow, count: Int)

            var id: String {
                switch self {
                case .session(let row): return row.id
                case .match(let row, let turn): return "\(row.id)#\(turn.turnID)"
                case .more(let row, _): return "\(row.id)#more"
                }
            }

            /// The session a match's `id` belongs to; nil for any other row's.
            static func sessionID(ofMatch id: String) -> String? {
                guard let mark = id.firstIndex(of: "#") else { return nil }
                return String(id[..<mark])
            }

            var resultDate: Date? {
                switch self {
                case .session(let row): return row.updatedDate
                case .match(_, let turn): return TimeFormat.parseISO8601(turn.time)
                case .more: return nil
                }
            }

            /// The session this row opens, and the turn it opens at.
            var destination: (row: SessionSearchRow, turn: HistorySearchHit.Turn?)? {
                switch self {
                case .session(let row): return (row, row.turns.first)
                case .match(let row, let turn): return (row, turn)
                case .more: return nil
                }
            }
        }

        /// A target as listed, with what is drawn above it.
        struct Line: Identifiable {
            let target: Target
            var heading: (title: String, count: Int?)?
            /// The session named above its first match, when only its conversation matched.
            var caption: SessionSearchRow?
            var id: String { target.id }
        }

        func lines(recent: Bool) -> [Line] {
            var lines = titles.flatMap { [Line(target: .session($0))] + matches(of: $0) }
            if !lines.isEmpty { lines[0].heading = recent ? ("Recent", nil) : ("Sessions", titles.count) }
            if !content.isEmpty {
                let start = lines.count
                for row in content {
                    var found = matches(of: row)
                    if found.isEmpty { found = [Line(target: .session(row))] } else { found[0].caption = row }
                    lines += found
                }
                lines[start].heading = ("In conversations", content.count)
            }
            return lines
        }

        var targets: [Target] { lines(recent: false).map(\.target) }

        private func matches(of row: SessionSearchRow) -> [Line] {
            // One more is shown rather than hidden behind a row as tall as itself.
            let limit = SessionSearchModel.collapsedMatches
            let showsAll = expandedIDs.contains(row.id) || row.turns.count <= limit + 1
            let shown = showsAll ? row.turns : Array(row.turns.prefix(limit))
            return shown.map { Line(target: .match(row, $0)) }
                + (showsAll ? [] : [Line(target: .more(row, count: row.turns.count - limit))])
        }
    }

    /// Where `turn` matched the current query.
    func match(for turn: HistorySearchHit.Turn?) -> SearchMatch? {
        turn.map {
            SearchMatch(
                turnID: $0.turnID, role: $0.role.flatMap(SearchMatch.Role.init),
                terms: SearchTerms(query: trimmedQuery))
        }
    }

    func rows(
        sessions: [SessionInfo],
        profileName: (UUID) -> String? = { _ in nil }
    ) -> Rows {
        let path = scope == .project ? projectPath : nil
        let query = trimmedQuery
        let visible: [SessionInfo]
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
        return Rows(titles: rows.titles, content: rows.content, expandedIDs: expandedIDs)
    }

    /// Friendly project/folder label for a search result row (never a raw Conductor profile UUID).
    nonisolated static func folderDisplayName(
        for row: SessionSearchRow,
        profileName: (UUID) -> String? = { _ in nil }
    ) -> String {
        if let conductorName = Conductor.displayName(forWorkspace: row.workspace, profileName: profileName) {
            return conductorName
        }
        if let worktree = row.worktreeName, !worktree.isEmpty {
            return worktree
        }
        return ProjectGroup.displayName(forPath: row.workspace, profileName: profileName)
    }

    /// Sessions in scope whose title, folder or ID holds every query word, newest first.
    nonisolated static func titleMatches(
        _ sessions: [SessionInfo],
        query: String,
        projectPath: String?,
        limit: Int,
        profileName: (UUID) -> String? = { _ in nil }
    ) -> [SessionInfo] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        var result: [SessionInfo] = []
        for info in sessions where result.count < limit {
            if let projectPath, info.normalizedProjectPath != projectPath { continue }
            let folderName = ProjectGroup.displayName(
                forPath: info.normalizedProjectPath,
                profileName: profileName)
            let haystack = [info.label, folderName, info.directoryName, info.worktreeName ?? "", info.id]
                .joined(separator: " ").lowercased()
            if words.allSatisfy({ haystack.contains($0) }) { result.append(info) }
        }
        return result
    }

    nonisolated static func merge(
        titles: [SessionInfo], hits: [HistorySearchHit], known: [SessionInfo],
        projects: Set<String>? = nil
    ) -> (titles: [SessionSearchRow], content: [SessionSearchRow]) {
        let hitsByID = Dictionary(hits.map { ($0.sessionID, $0) }, uniquingKeysWith: { a, _ in a })
        let titleRows = titles.map { info in
            SessionSearchRow(
                id: info.id, title: info.label, workspace: info.workspace,
                worktreeName: info.worktreeName, updatedDate: info.updatedDate,
                turns: hitsByID[info.id]?.turns ?? [], matches: hitsByID[info.id]?.total ?? 0)
        }
        let titleIDs = Set(titles.map(\.id))
        let infos = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let contentRows = hits.compactMap { hit -> SessionSearchRow? in
            guard !titleIDs.contains(hit.sessionID) else { return nil }
            let info = infos[hit.sessionID]
            // Older installed helpers can ignore the projects field. Prefer the
            // canonical root over a worktree's folder when metadata is available.
            if let projects, !projects.contains(info?.normalizedProjectPath ?? Paths.normalize(hit.workspace)) {
                return nil
            }
            return SessionSearchRow(
                id: hit.sessionID,
                title: info?.label ?? (hit.title.isEmpty ? "Untitled session" : hit.title),
                workspace: info?.workspace ?? hit.workspace,
                worktreeName: info?.worktreeName,
                updatedDate: info?.updatedDate ?? TimeFormat.parseISO8601(hit.updated),
                turns: hit.turns, matches: hit.total)
        }
        return (titleRows, contentRows)
    }

    /// `text` with each occurrence of a search term marked, as the transcript marks it.
    nonisolated static func highlighted(_ text: String, terms: SearchTerms) -> AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        for mark in terms.ranges(in: text).compactMap({ Range($0, in: text) }) {
            result += AttributedString(text[cursor..<mark.lowerBound])
            var match = AttributedString(text[mark])
            match.swiftUI.foregroundColor = .primary
            match.swiftUI.backgroundColor = Color(nsColor: SearchTerms.markColor)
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
struct SessionSearchPanel: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var search: SessionSearchModel
    @ObservedObject private var peeked: PeekTargetMirror
    @ObservedObject private var profileStore = ProfileStore.shared
    @FocusState private var fieldFocused: Bool
    @StateObject private var keys = PickerKeyMonitor()

    init(workspace: Workspace, search: SessionSearchModel) {
        self.workspace = workspace
        self.search = search
        self.peeked = workspace.peekTargetMirror
    }

    var body: some View {
        let recent = search.trimmedQuery.isEmpty
        let all = search.rows(
            sessions: workspace.resources.sessionHistory.allHistory,
            profileName: { profileStore.profile(id: $0)?.name }).lines(recent: recent)
        let selected = search.selection
        let terms = SearchTerms(query: search.trimmedQuery)
        VStack(alignment: .leading, spacing: 0) {
            field
            SessionSearchScopePicker(
                scopes: SessionSearchModel.availableScopes(for: search.projectPath),
                selection: $search.scope,
                onSelect: { search.focus() }
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            if search.failed {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Conversation search unavailable").fontWeight(.medium)
                        Text("You can still search session titles.").foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Retry") { search.retry() }
                        .controlSize(.small)
                        .help("Search conversations again with this query and scope")
                }
                .font(.callout)
                .padding(8)
                .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 12)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // A session can move from conversation matches to Recent as the query
                        // clears. Separate lazy collections sharing a scroll ID can reuse the
                        // old snippet and selection. Give each target one row in keyboard order.
                        ForEach(Array(all.enumerated()), id: \.element.id) { index, line in
                            self.line(line, index: index, terms: terms, selected: index == selected)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 12)
                }
                .overlay { if all.isEmpty, !search.searching, !search.failed { emptyState } }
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
            footer(hasResults: !all.isEmpty)
        }
        .onAppear {
            keys.handler = { [weak workspace = workspace, weak search = search] event in
                guard let workspace, let search, search.fieldFocused else { return event }
                search.noteKey(pointer: NSEvent.mouseLocation)
                // The keyboard has the list now: no card opens for where the pointer was.
                search.hoverTarget = nil
                workspace.peek.cancelHoverOpen()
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
        .onChange(of: search.query) { _, _ in dismissSearchPreview(restoreFocus: false) }
        .onChange(of: search.scope) { _, _ in dismissSearchPreview(restoreFocus: false) }
        .onChange(of: search.failed) { _, failed in
            guard failed else { return }
            workspace.peek.cancelHoverOpen()
            if workspace.peek.target?.searchMatch != nil { dismissSearchPreview(restoreFocus: !fieldFocused) }
        }
        .onChange(of: search.focusRequest) { _, _ in restoreFieldFocus() }
        .onChange(of: fieldFocused) { _, focused in search.fieldFocused = focused }
    }

    private func restoreFieldFocus() {
        fieldFocused = true
        // AppKit segmented control clicks can resign the text field's editor after
        // the binding updates in the same run-loop turn.
        DispatchQueue.main.async {
            if search.isActive { fieldFocused = true }
        }
    }

    private func dismissSearchPreview(restoreFocus: Bool) {
        guard workspace.sessionSearch.isActive, workspace.peek.isShowing else { return }
        workspace.peek.dismiss(restoreFocus: restoreFocus)
    }

    private var field: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search sessions", text: $search.query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
            if !search.query.isEmpty {
                Button {
                    search.query = ""
                    search.focus()
                } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Clear")
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "text.magnifyingglass")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(search.trimmedQuery.isEmpty ? "No saved sessions yet" : "No matches for “\(search.trimmedQuery)”")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if !search.trimmedQuery.isEmpty, search.scope != .all {
                Button("Search All Spaces") { search.scope = .all }
                    .buttonStyle(.link)
            }
        }
        .padding(24)
    }

    /// Progress and the keys, below the list so neither moves the results as they arrive.
    private func footer(hasResults: Bool) -> some View {
        let progress: String? = if search.pending > 0 {
            "Indexing \(search.pending) more session\(search.pending == 1 ? "" : "s")…"
        } else if search.searching {
            "Searching conversations…"
        } else {
            nil
        }
        return HStack(spacing: 8) {
            if let progress { Text(progress).layoutPriority(1) }
            Spacer(minLength: 0)
            if hasResults {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        if workspace.searchPeekFitsBeside { Text("↑↓ Navigate") }
                        Text("⌥↩ Preview")
                        Text("⌘↩ Open Alongside")
                        Text("↩ Open")
                    }
                    Text("⌥↩ Preview   ⌘↩ Alongside   ↩ Open")
                    Text("⌥↩   ⌘↩   ↩")
                }
                .help("⌥Return to preview, ⌘Return to open alongside, Return to open")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 24)
    }

    @ViewBuilder
    private func line(
        _ line: SessionSearchModel.Rows.Line, index: Int, terms: SearchTerms, selected: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let heading = line.heading { header(heading.title, count: heading.count) }
            if let row = line.caption {
                target(.match(row, row.turns[0]), index: index, selected: false, date: row.updatedDate) {
                    SessionSearchTitle(row: row, terms: terms, folder: folder(of: row))
                }
                .padding(.top, line.heading == nil ? 8 : 0)
            }
            target(line.target, index: index, selected: selected, date: line.target.resultDate) {
                content(line.target, terms: terms, selected: selected)
            }
            .accessibilityAddTraits(selected ? [.isSelected] : [])
        }
    }

    @ViewBuilder
    private func content(
        _ target: SessionSearchModel.Rows.Target, terms: SearchTerms, selected: Bool
    ) -> some View {
        switch target {
        case .session(let row):
            SessionSearchTitle(row: row, terms: terms, folder: folder(of: row))
        case .match(_, let turn):
            SessionSearchSnippet(turn: turn, terms: terms, isSelected: selected)
        case .more(_, let count):
            Text("Show \(count) more matches")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
                .padding(.leading, SessionSearchSnippet.textInset)
        }
    }

    /// One clickable row; pointing at a session or a match previews it, as the sidebar does.
    private func target<Content: View>(
        _ target: SessionSearchModel.Rows.Target, index: Int, selected: Bool, date: Date?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        OpenOnPressButton {
            search.selection = index
            Self.open(target, workspace: workspace, search: search)
        } label: {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, target.destination == nil ? 0 : 54)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
        }
        .focusable(false)
        .modifier(SessionSearchRowFill(
            isSelected: selected, isPeeked: isPeeked(target), date: date,
            actionable: target.destination != nil,
            preview: {
                search.selection = index
                search.cancelPreview()
                Self.peek(target, workspace: workspace, search: search)
            },
            alongside: {
                search.selection = index
                Self.open(target, workspace: workspace, search: search, alongside: true)
            }))
        .onContinuousHover { phase in
            switch phase {
            case .active: hover(target, inside: true)
            case .ended: hover(target, inside: false)
            }
        }
    }

    private func hover(_ target: SessionSearchModel.Rows.Target, inside: Bool) {
        let changed = inside
            ? search.pointerEntered(target.id, at: NSEvent.mouseLocation) : search.pointerLeft(target.id)
        guard changed else { return }
        // Entering a row can come before leaving the last one, which may have nothing to Peek.
        if let left = search.hoverTarget {
            search.hoverTarget = nil
            workspace.peek.rowHoverChanged(left, hovering: false)
        }
        guard inside, workspace.searchPeekFitsBeside, let (row, turn) = target.destination,
              let entered = workspace.searchPeekTarget(sessionID: row.id, match: search.match(for: turn))
        else { return }
        search.cancelPreview()
        // Not while the reader is typing in the Peek itself.
        if search.fieldFocused { workspace.peek.releasePin() }
        search.hoverTarget = entered
        workspace.peek.rowHoverChanged(entered, hovering: true)
    }

    private func isPeeked(_ target: SessionSearchModel.Rows.Target) -> Bool {
        guard let showing = peeked.target, let (row, turn) = target.destination, showing.sessionID == row.id
        else { return false }
        if case .session = target { return showing.searchMatch == nil }
        return showing.searchMatch?.turnID == turn?.turnID
    }

    private func folder(of row: SessionSearchRow) -> String {
        SessionSearchModel.folderDisplayName(for: row, profileName: { profileStore.profile(id: $0)?.name })
    }

    private func header(_ title: String, count: Int?) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.caption.weight(.semibold))
            if let count { Text("\(count)").font(.caption).monospacedDigit().opacity(0.7) }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private static func open(
        _ target: SessionSearchModel.Rows.Target, workspace: Workspace, search: SessionSearchModel,
        alongside: Bool = false
    ) {
        switch target {
        case .session, .match:
            guard let (row, turn) = target.destination else { return }
            workspace.openSearchResult(sessionID: row.id, match: search.match(for: turn), alongside: alongside)
        case .more(let row, _):
            search.showAllMatches(ofSession: row.id)
        }
    }

    /// Peek the selected row, or close a Peek it has nothing to show in.
    @discardableResult
    private static func peek(
        _ target: SessionSearchModel.Rows.Target?, workspace: Workspace, search: SessionSearchModel
    ) -> Bool {
        guard let (row, turn) = target?.destination else {
            workspace.peek.dismiss()
            return false
        }
        return workspace.peekSearchResult(sessionID: row.id, match: search.match(for: turn))
    }

    /// ↑/↓ (or ⌃P/⌃N) move the selection and its preview, Return opens it, Esc closes the
    /// preview, then clears, then closes.
    private static func handle(
        _ event: NSEvent, workspace: Workspace, search: SessionSearchModel
    ) -> NSEvent? {
        guard event.window === workspace.window, event.window?.attachedSheet == nil else { return event }
        if let client = event.window?.firstResponder as? NSTextInputClient, client.hasMarkedText() {
            return event
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let action = SessionSearchKey.action(
            keyCode: event.keyCode, flags: flags,
            queryIsEmpty: search.query.isEmpty, peekIsShowing: workspace.peek.isShowing)
        guard action != .pass else { return event }
        let all = search.rows(
            sessions: workspace.resources.sessionHistory.allHistory,
            profileName: { ProfileStore.shared.profile(id: $0)?.name }).targets
        let selected = all.indices.contains(search.selection) ? all[search.selection] : nil
        switch action {
        case .pass:
            return event
        case .dismissPeek:
            search.cancelPreview()
            workspace.peek.dismiss()
        case .clearQuery:
            search.query = ""
        case .close:
            workspace.endSessionSearch()
        case .move(let delta):
            search.moveSelection(by: delta, count: all.count)
            guard workspace.peek.isShowing || workspace.searchPeekFitsBeside,
                  all.indices.contains(search.selection) else { break }
            let target = all[search.selection]
            search.schedulePreview { peek(target, workspace: workspace, search: search) }
        case .open, .alongside:
            if let selected { open(selected, workspace: workspace, search: search, alongside: action == .alongside) }
        case .peek:
            search.cancelPreview()
            if !peek(selected, workspace: workspace, search: search) { NSSound.beep() }
        }
        return nil
    }
}

/// Full-width native segmented control for switching session search scope.
/// Spans the available width cleanly (matching the search bar) and notifies `onSelect`
/// so focus immediately returns to the search text field while keeping VoiceOver and
/// keyboard accessibility intact on the control itself.
struct SessionSearchScopePicker: NSViewRepresentable {
    let scopes: [SessionSearchModel.Scope]
    @Binding var selection: SessionSearchModel.Scope
    let onSelect: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: scopes.map(\.rawValue),
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        control.controlSize = .small
        control.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel("Search scope")
        apply(to: control)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        apply(to: control)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let fitting = nsView.fittingSize
        let width = proposal.width.map { max($0, 0) } ?? fitting.width
        return CGSize(width: width, height: fitting.height)
    }

    private func apply(to control: NSSegmentedControl) {
        let labels = scopes.map(\.rawValue)
        let currentLabels = (0..<control.segmentCount).map { control.label(forSegment: $0) ?? "" }
        if currentLabels != labels {
            control.segmentCount = labels.count
            for (index, label) in labels.enumerated() {
                control.setLabel(label, forSegment: index)
            }
        }
        let targetIndex = scopes.firstIndex(of: selection) ?? -1
        if control.selectedSegment != targetIndex {
            control.selectedSegment = targetIndex
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: SessionSearchScopePicker

        init(parent: SessionSearchScopePicker) {
            self.parent = parent
        }

        @objc func changed(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            if parent.scopes.indices.contains(index) {
                let next = parent.scopes[index]
                if parent.selection != next {
                    parent.selection = next
                }
            }
            parent.onSelect()
        }
    }
}

/// A result's background: filled when the keyboard is on it, outlined while a Peek shows it.
private struct SessionSearchRowFill: ViewModifier {
    let isSelected: Bool
    let isPeeked: Bool
    let date: Date?
    let actionable: Bool
    let preview: () -> Void
    let alongside: () -> Void
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        content
            // Keep the action buttons outside the press-to-open button, including for VoiceOver.
            .overlay(alignment: .trailing) {
                if actionable {
                    // Reserve the same space for age and actions so snippets never rewrap on hover.
                    ZStack(alignment: .trailing) {
                        if hovering || isSelected {
                            HStack(spacing: 2) {
                                Button(action: preview) {
                                    Image(systemName: "eye").frame(width: 23, height: 22).contentShape(Rectangle())
                                }
                                .accessibilityLabel("Preview")
                                .help("Preview without opening (⌥Return)")
                                Button(action: alongside) {
                                    Image(systemName: "rectangle.split.2x1")
                                        .frame(width: 23, height: 22).contentShape(Rectangle())
                                }
                                .accessibilityLabel("Open Alongside")
                                .help("Open alongside the current session (⌘Return)")
                            }
                            .buttonStyle(.borderless)
                            .focusable(false)
                        } else if let age = TimeFormat.relative(date) {
                            Text(age).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 48, height: 22, alignment: .trailing)
                    .padding(.trailing, 8)
                }
            }
            .background(
                shape.fill(isSelected
                    ? Color.accentColor.opacity(0.22) : (hovering || isPeeked ? Color.primary.opacity(0.06) : Color.clear)))
            .overlay { if isPeeked { shape.strokeBorder(PeekStyle.outline, lineWidth: PeekStyle.outlineWidth) } }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// The session a result is in: its name and age, then its folder and how much of it matched.
private struct SessionSearchTitle: View {
    let row: SessionSearchRow
    let terms: SearchTerms
    let folder: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(SessionSearchModel.highlighted(row.title, terms: terms))
                    .fontWeight(.medium)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            HStack(spacing: 4) {
                Image(systemName: "folder").imageScale(.small)
                Text(SessionSearchModel.highlighted(folder, terms: terms)).truncationMode(.middle)
                if row.matches > 1 { Text("· \(row.matches) matches").layoutPriority(1) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }
}

/// One match: who said it, the words around it, and when.
private struct SessionSearchSnippet: View {
    let turn: HistorySearchHit.Turn
    let terms: SearchTerms
    let isSelected: Bool

    private static let iconWidth: CGFloat = 16
    private static let spacing: CGFloat = 7
    static let textInset = iconWidth + spacing

    private var speaker: (symbol: String, name: String) {
        switch turn.role.flatMap(SearchMatch.Role.init) {
        case .user: return ("person.fill", "You")
        case .tool: return ("terminal", "Tool call")
        case .error: return ("exclamationmark.triangle", "Error")
        case .assistant, nil: return ("text.bubble", "Reply")
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Self.spacing) {
            Image(systemName: speaker.symbol)
                .font(.system(size: 10))
                .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                .frame(width: Self.iconWidth)
                .help(speaker.name)
                .accessibilityLabel(speaker.name)
            Text(SessionSearchModel.highlighted(turn.snippet, terms: terms))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help("Open at this turn")
    }
}

/// What a key does while the search field has the keyboard.
enum SessionSearchKey: Equatable {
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
    case alongside
    /// ⌥Return Peeks the selected session without opening it.
    case peek

    static func action(
        keyCode: UInt16, flags: NSEvent.ModifierFlags, queryIsEmpty: Bool, peekIsShowing: Bool
    ) -> SessionSearchKey {
        switch keyCode {
        case 53 where flags.isEmpty:
            if peekIsShowing { return .dismissPeek }
            return queryIsEmpty ? .close : .clearQuery
        case 125 where flags.isEmpty, 45 where flags == .control: return .move(1)
        case 126 where flags.isEmpty, 35 where flags == .control: return .move(-1)
        case 36 where flags.isEmpty, 76 where flags.isEmpty: return .open
        case 36 where flags == .option, 76 where flags == .option: return .peek
        case 36 where flags == .command, 76 where flags == .command: return .alongside
        default: return .pass
        }
    }
}

/// Dims the session a floating search covers; clicking it closes the search, which
/// remembers its query and selection for next time.
/// A Peek opened from the search brings its own backdrop, so the scrim steps aside
/// rather than dimming (and swallowing clicks on) the Peek card. Observes `peek` here so
/// Peek target changes redraw only this view.
struct SessionSearchScrim: View {
    @ObservedObject var peek: PeekTargetMirror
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
final class SessionSearchMenu: NSObject, NSMenuItemValidation {
    static let shared = SessionSearchMenu()
    static let title = "Find Session…"

    /// Add the item after New Session, once.
    func install(in fileMenu: NSMenu) {
        guard !fileMenu.items.contains(where: { $0.action == #selector(findSession(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(findSession(_:)), keyEquivalent: "")
        ShortcutStore.shared.bind(item, to: .findSession)
        item.target = self
        let after = fileMenu.items.firstIndex { $0.action == Selector(("newTab:")) }
        fileMenu.insertItem(item, at: after.map { $0 + 1 } ?? fileMenu.items.count)
    }

    private var workspace: Workspace? { WorkspaceController.existing?.workspace }

    @objc func findSession(_ sender: Any?) {
        MainActor.assumeIsolated { workspace?.beginSessionSearch() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        workspace != nil
    }
}
