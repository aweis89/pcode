import AppKit
import Foundation
import SwiftUI

/// Tabs available in the right-hand Session Inspector.
///
/// The inspector answers "what is this conversation touching?": `files` is the one file
/// list and viewer (a changed file is just a file that has a diff), and `activity` is the
/// sub-agents and commands the session ran.
enum InspectorTab: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case files
    case activity
    /// The GUI Sandbox's live preview; its tab shows only while the session has apps there.
    case gui
    /// The live browser (`LiveBrowser`); opening its tab starts one.
    case live

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return "Files"
        case .activity: return "Activity"
        case .gui: return "Apps"
        case .live: return "Browser"
        }
    }

    /// Shows something live to work in, rather than a list beside the conversation.
    var isStage: Bool { self == .gui || self == .live }

    var systemImage: String {
        switch self {
        case .files: return "doc.text"
        case .activity: return "bolt.horizontal"
        case .gui: return "macwindow.on.rectangle"
        case .live: return "globe"
        }
    }
}

/// Which files the Files tab lists.
enum FileListFilter: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Files changed in the current diff scope, most recently modified first.
    case changed
    /// The workspace directory tree, with changed files marked.
    case all
}

/// The Files list header's one-click choice: what changed in the session, what changed on the
/// branch (git), or the whole workspace. Maps onto `FileListFilter` and `DiffScope`
/// through `InspectorFiles.listSegment`.
enum FileListSegment: Hashable, Sendable {
    case session
    case branch
    case all
}

/// Derived git state for the Branch view, shared between the tab badge, file list, and diff viewer.
struct BranchViewState: Equatable, Sendable {
    let isLoading: Bool
    let hasGitRepo: Bool
    let baseBranchName: String?
    let gitError: String?
    /// True when the user asked for uncommitted-only or when the repo has no base branch.
    let effectiveUncommittedOnly: Bool
    /// True once loaded for a valid git repo with no error and no detected base branch.
    let lacksBaseBranch: Bool
    /// True once loaded and confirmed not a git repository (and no error).
    let isNotAGitRepo: Bool

    static func resolve(
        hasLoadedGit: Bool,
        isLoadingGit: Bool,
        hasGitRepo: Bool,
        baseBranchName: String?,
        gitError: String?,
        requestedUncommittedOnly: Bool
    ) -> BranchViewState {
        let loading = isLoadingGit || !hasLoadedGit
        let notAGitRepo = !loading && !hasGitRepo && gitError == nil
        let lacksBase = !loading && hasGitRepo && gitError == nil && baseBranchName == nil
        let effectiveUncommitted = requestedUncommittedOnly || lacksBase
        return BranchViewState(
            isLoading: loading,
            hasGitRepo: hasGitRepo,
            baseBranchName: hasGitRepo ? baseBranchName : nil,
            gitError: gitError,
            effectiveUncommittedOnly: effectiveUncommitted,
            lacksBaseBranch: lacksBase,
            isNotAGitRepo: notAGitRepo
        )
    }
}

/// What the Files tab's viewer shows for the listed files.
enum FileViewerMode: String, CaseIterable, Equatable, Hashable, Sendable {
    case diff
    case source

    var title: String {
        switch self {
        case .diff: return "Diff"
        case .source: return "Source"
        }
    }
}

/// Which kinds of entry the Activity tab lists.
enum ActivityFilter: String, CaseIterable, Equatable, Hashable, Sendable {
    case all
    case agents
    case commands

    var title: String {
        switch self {
        case .all: return "All"
        case .agents: return "Sub-agents"
        case .commands: return "Tools"
        }
    }
}

/// High-level category for a non-delegate tool call shown in the Activity tab.
enum ActivityToolKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case shell
    case mcp
    case other

    var title: String {
        switch self {
        case .shell: return "Shell"
        case .mcp: return "MCP"
        case .other: return "Other"
        }
    }

    var systemImage: String {
        switch self {
        case .shell: return "terminal"
        case .mcp: return "puzzlepiece.extension"
        case .other: return "wrench.and.screwdriver"
        }
    }
}

/// Filter applied to the Activity tab's Tools view from the top-row filter menu.
enum ActivityToolFilter: Equatable, Hashable, Sendable {
    case all
    case kind(ActivityToolKind)
    case mcpServer(String)

    var title: String {
        switch self {
        case .all: return "All Tools"
        case .kind(let kind): return kind.title
        case .mcpServer(let server): return server
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "line.3.horizontal.decrease"
        case .kind(let kind): return kind.systemImage
        case .mcpServer: return "puzzlepiece.extension"
        }
    }

    func matches(_ item: InspectorCommandItem) -> Bool {
        switch self {
        case .all:
            return true
        case .kind(let kind):
            return item.toolKind == kind
        case .mcpServer(let server):
            return item.toolKind == .mcp
                && item.mcpServer.caseInsensitiveCompare(server) == .orderedSame
        }
    }
}

/// Where a stored tab name lands now. The inspector used to have five tabs (`changes`,
/// `files`, `agents`, `commands`, `tree`); anything that kept one of those names maps onto
/// the two current tabs and the filter that shows the same content.
struct InspectorTabMigration: Equatable, Sendable {
    let tab: InspectorTab
    var fileFilter: FileListFilter?
    var viewerMode: FileViewerMode?
    var activityFilter: ActivityFilter?

    static func migrate(rawValue: String) -> InspectorTabMigration {
        switch rawValue {
        case "changes":
            return .init(tab: .files, fileFilter: .changed, viewerMode: .diff)
        case "files":
            // The old Files tab was the source editor beside the directory tree.
            return .init(tab: .files, fileFilter: .all, viewerMode: .source)
        case "agents":
            return .init(tab: .activity, activityFilter: .agents)
        case "commands":
            return .init(tab: .activity, activityFilter: .commands)
        case "activity":
            return .init(tab: .activity)
        case "gui":
            return .init(tab: .gui)
        case "live":
            return .init(tab: .live)
        default:
            // `tree` (now a popup), `browser` (removed), and any unknown
            // name fall back to the default tab.
            return .init(tab: .files)
        }
    }
}

/// Which set of diffs the Files tab lists under `Changed`.
enum DiffScope: Equatable, Hashable, Sendable {
    /// Edits created by this session (default), ordered by most recently modified.
    case session
    /// Git changes: the merge base with the base branch against the working tree (commits plus
    /// uncommitted and untracked files). `InspectorState.uncommittedOnly` narrows it to
    /// the working tree against `HEAD`.
    case branch
    /// One specific edit clicked from the transcript.
    case singleEdit(callID: String)
    /// One commit, clicked by its hash in the transcript.
    case commit(hash: String)

    var displayTitle: String {
        switch self {
        case .session: return "This Session"
        case .branch: return "Branch"
        case .singleEdit: return "Single Edit"
        case .commit(let hash): return "Commit \(hash.prefix(8))"
        }
    }
}

/// Visual layout for diff hunks.
enum DiffLayout: String, CaseIterable, Equatable, Hashable, Sendable {
    case unified
    case sideBySide
}

/// How `This Session` diffs are grouped in the Files tab's diff viewer.
enum SessionDiffViewMode: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Append-only chronological stream of edits, oldest to newest (bottom-pinned).
    case stream
    /// Combined per-file view for reviewing everything this session touched.
    case files

    var title: String {
        switch self {
        case .stream: return "Edits as They Happen"
        case .files: return "Combined per File"
        }
    }
}

/// File-level change status shown in diff headers and sidebar rows.
enum FileChangeKind: String, Equatable, Hashable, Sendable {
    case added
    case modified
    case deleted
    case renamed

    var badge: String {
        switch self {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        }
    }

    init(operation: String) {
        switch operation.lowercased() {
        case "create", "write", "add", "added", "new":
            self = .added
        case "delete", "deleted", "remove", "removed":
            self = .deleted
        case "rename", "renamed":
            self = .renamed
        default:
            self = .modified
        }
    }
}

/// A UTF-16 character range within a diff line that changed relative to its counterpart.
struct IntralineSpan: Equatable, Hashable, Sendable {
    let range: Range<Int>
    let emphasized: Bool

    init(range: Range<Int>, emphasized: Bool = true) {
        self.range = range
        self.emphasized = emphasized
    }
}

/// One line inside a diff hunk.
struct DiffLine: Identifiable, Equatable, Hashable, Sendable {
    enum Kind: String, Equatable, Hashable, Sendable {
        case context
        case added
        case deleted
        case meta
    }

    let id: String
    let kind: Kind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    /// Line text without the leading `+`, `-`, or space marker.
    let text: String
    let intralineSpans: [IntralineSpan]

    init(
        id: String,
        kind: Kind,
        oldLineNumber: Int? = nil,
        newLineNumber: Int? = nil,
        text: String,
        intralineSpans: [IntralineSpan] = []
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
        self.intralineSpans = intralineSpans
    }

    /// Preferred line number for editor jumps and `@path:L...` references.
    var referenceLineNumber: Int? {
        newLineNumber ?? oldLineNumber
    }
}

/// One unified diff hunk (`@@ -oldStart,oldCount +newStart,newCount @@`).
struct DiffHunk: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let header: String
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let lines: [DiffLine]

    init(
        id: String,
        header: String,
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        lines: [DiffLine]
    ) {
        self.id = id
        self.header = header
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.lines = lines
    }
}

/// Aggregated diff for a single file.
extension DiffHunk {
    /// The same hunk under IDs of its own, for a file whose diff is several patches together.
    func prefixingIDs(_ prefix: String) -> DiffHunk {
        DiffHunk(
            id: "\(prefix)-\(id)", header: header,
            oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount,
            lines: lines.map { line in
                DiffLine(
                    id: "\(prefix)-\(line.id)", kind: line.kind,
                    oldLineNumber: line.oldLineNumber, newLineNumber: line.newLineNumber,
                    text: line.text, intralineSpans: line.intralineSpans)
            })
    }
}

struct FileDiff: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    /// Display path (relative to session directory when inside it).
    let path: String
    /// Resolved absolute path on disk when available (for Open in Editor & context expansion).
    let absolutePath: String?
    let kind: FileChangeKind
    let added: Int
    let removed: Int
    let hunks: [DiffHunk]
    let rawPatch: String
    let lastModifiedAt: Date
    let editCount: Int
    /// True while an `editPreview` is in flight before `editCompleted` settles.
    let isStreaming: Bool
    let truncated: Bool
    /// Tool call IDs that contributed to this file diff in session scope.
    let callIDs: [String]
    /// Syntax language identifier for `SyntaxHighlighter`.
    let language: String?

    init(
        id: String? = nil,
        path: String,
        absolutePath: String? = nil,
        kind: FileChangeKind = .modified,
        added: Int = 0,
        removed: Int = 0,
        hunks: [DiffHunk] = [],
        rawPatch: String = "",
        lastModifiedAt: Date = Date(),
        editCount: Int = 1,
        isStreaming: Bool = false,
        truncated: Bool = false,
        callIDs: [String] = [],
        language: String? = nil
    ) {
        self.id = id ?? path
        self.path = path
        self.absolutePath = absolutePath
        self.kind = kind
        self.added = added
        self.removed = removed
        self.hunks = hunks
        self.rawPatch = rawPatch
        self.lastModifiedAt = lastModifiedAt
        self.editCount = editCount
        self.isStreaming = isStreaming
        self.truncated = truncated
        self.callIDs = callIDs
        self.language = language ?? Self.inferLanguage(for: path)
    }

    var basename: String {
        (path as NSString).lastPathComponent
    }

    var parentDirectory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    /// First changed line number in the file, useful for jumping when opening in an external editor.
    var firstChangedLine: Int? {
        for hunk in hunks {
            for line in hunk.lines where line.kind == .added || line.kind == .deleted {
                if let number = line.referenceLineNumber {
                    return number
                }
            }
            if hunk.newStart > 0 { return hunk.newStart }
        }
        return nil
    }

    static func inferLanguage(for path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        switch ext {
        case "swift": return "swift"
        case "py", "pyi": return "python"
        case "ts", "mts", "cts": return "typescript"
        case "tsx": return "tsx"
        case "js", "mjs", "cjs": return "javascript"
        case "jsx": return "jsx"
        case "rs": return "rust"
        case "go": return "go"
        case "zig": return "zig"
        case "c", "h": return "c"
        case "cc", "cpp", "cxx", "hpp", "mm": return "cpp"
        case "m": return "objectivec"
        case "rb": return "ruby"
        case "sh", "bash", "zsh": return "bash"
        case "json", "jsonc": return "json"
        case "yaml", "yml": return "yaml"
        case "toml": return "toml"
        case "md", "markdown": return "markdown"
        case "html", "htm": return "html"
        case "css": return "css"
        case "sql": return "sql"
        default: return ext
        }
    }
}

/// A user-selected line range inside a diff, formatted for `@path:L...` composer injection.
struct DiffSelection: Equatable, Hashable, Sendable {
    let path: String
    let startLine: Int
    let endLine: Int

    init(path: String, startLine: Int, endLine: Int) {
        self.path = path
        self.startLine = min(startLine, endLine)
        self.endLine = max(startLine, endLine)
    }

    var reference: LineReference { LineReference(path: path, lines: startLine...endLine) }
    var promptReference: String { reference.text }
}

/// A message belongs to a particular delegation, even when the worker resumes.
struct AgentMessage: Identifiable, Equatable, Sendable {
    let id: String
    let author: String
    let text: String
    let agentID: String
    var isReport = false
}

/// One delegated sub-agent displayed in the Inspector's Activity tab.
struct InspectorAgentItem: Identifiable, Equatable, Sendable {
    enum Status: String, Equatable, Hashable, Sendable {
        case running
        case waiting
        case completed
        case failed
        case cancelled
        /// A saved history ended with it still open, so nothing says how it went.
        case incomplete
    }

    let id: String
    let parentAgentID: String?
    let workerID: String?
    let role: String
    let detail: String
    let agentType: String
    let taskPrompt: String
    let activityPhase: String
    let model: String?
    let workspaceMode: String?
    let branch: String?
    let planStep: String?
    let tokens: Int?
    let review: String?
    let fallback: String?
    let livePlan: [PlanItem]
    /// It has streamed text or thinking; what it streamed is the store's `streamFeed`.
    let hasLiveOutput: Bool
    let status: Status
    let startedAt: Date?
    let elapsedSeconds: Double?
    let nestedCalls: [PeekToolCall]
    let reportMarkdown: String
    let pendingQuestion: String?
    let error: String?
    /// When it last did anything, and the order it did so among the session's agents and
    /// commands (`ActivitySequencer`): what the Activity tab sorts by.
    let lastActivityAt: Date
    let sequence: Int
    /// Sequence assigned when this agent first appeared, used for stable ordering of active rows.
    let createdSequence: Int
    let turnID: String?
    let turnIndex: Int?
    let turnTitle: String?

    init(
        id: String,
        parentAgentID: String? = nil,
        workerID: String? = nil,
        role: String,
        detail: String = "",
        agentType: String = "worker",
        taskPrompt: String = "",
        activityPhase: String = "",
        model: String? = nil,
        workspaceMode: String? = nil,
        branch: String? = nil,
        planStep: String? = nil,
        tokens: Int? = nil,
        review: String? = nil,
        fallback: String? = nil,
        livePlan: [PlanItem] = [],
        hasLiveOutput: Bool = false,
        status: Status = .running,
        startedAt: Date? = nil,
        elapsedSeconds: Double? = nil,
        nestedCalls: [PeekToolCall] = [],
        reportMarkdown: String = "",
        pendingQuestion: String? = nil,
        error: String? = nil,
        lastActivityAt: Date = .distantPast,
        sequence: Int = 0,
        createdSequence: Int? = nil,
        turnID: String? = nil,
        turnIndex: Int? = nil,
        turnTitle: String? = nil
    ) {
        self.id = id
        self.parentAgentID = parentAgentID
        self.workerID = workerID
        self.role = role
        self.detail = detail
        self.agentType = agentType
        self.taskPrompt = taskPrompt
        self.activityPhase = activityPhase
        self.model = model
        self.workspaceMode = workspaceMode
        self.branch = branch
        self.planStep = planStep
        self.tokens = tokens
        self.review = review
        self.fallback = fallback
        self.livePlan = livePlan
        self.hasLiveOutput = hasLiveOutput
        self.status = status
        self.startedAt = startedAt
        self.elapsedSeconds = elapsedSeconds
        self.nestedCalls = nestedCalls
        self.reportMarkdown = reportMarkdown
        self.pendingQuestion = pendingQuestion
        self.error = error
        self.lastActivityAt = lastActivityAt
        self.sequence = sequence
        self.createdSequence = createdSequence ?? sequence
        self.turnID = turnID
        self.turnIndex = turnIndex
        self.turnTitle = turnTitle
    }

    var isActive: Bool { status == .running || status == .waiting }
}

/// One shell command, background job, MCP call, or allowlisted external tool
/// displayed in the Inspector's Activity tab.
struct InspectorCommandItem: Identifiable, Equatable, Sendable {
    enum Status: String, Equatable, Hashable, Sendable {
        case running
        case succeeded
        case failed
        case exitedNonZero
    }

    let id: String
    let parentCallID: String
    let toolName: String
    let toolKind: ActivityToolKind
    let mcpServer: String
    let mcpTool: String
    let command: String
    let detail: String
    /// Bounded raw JSON arguments for non-shell tools (formatted lazily on expand).
    let arguments: String
    let output: String
    let status: Status
    let isBackgroundJob: Bool
    let exitCode: Int?
    let startedAt: Date?
    let elapsedSeconds: Double?
    /// See `InspectorAgentItem.lastActivityAt`.
    let lastActivityAt: Date
    let sequence: Int
    /// Sequence assigned when this command first appeared, used for stable ordering of active rows.
    let createdSequence: Int
    /// The registry job (`j3`) behind this row, when a call left one running.
    let jobID: String?
    let turnID: String?
    let turnIndex: Int?
    let turnTitle: String?

    init(
        id: String,
        parentCallID: String = "",
        toolName: String = "",
        toolKind: ActivityToolKind = .shell,
        mcpServer: String = "",
        mcpTool: String = "",
        command: String,
        detail: String = "",
        arguments: String = "",
        output: String = "",
        status: Status = .running,
        isBackgroundJob: Bool = false,
        exitCode: Int? = nil,
        startedAt: Date? = nil,
        elapsedSeconds: Double? = nil,
        lastActivityAt: Date = .distantPast,
        sequence: Int = 0,
        createdSequence: Int? = nil,
        jobID: String? = nil,
        turnID: String? = nil,
        turnIndex: Int? = nil,
        turnTitle: String? = nil
    ) {
        self.id = id
        self.parentCallID = parentCallID
        self.toolName = toolName
        self.toolKind = toolKind
        self.mcpServer = mcpServer
        self.mcpTool = mcpTool
        self.command = command
        self.detail = detail
        self.arguments = arguments
        self.output = output
        self.status = status
        self.isBackgroundJob = isBackgroundJob
        self.exitCode = exitCode
        self.startedAt = startedAt
        self.elapsedSeconds = elapsedSeconds
        self.lastActivityAt = lastActivityAt
        self.sequence = sequence
        self.createdSequence = createdSequence ?? sequence
        self.jobID = jobID
        self.turnID = turnID
        self.turnIndex = turnIndex
        self.turnTitle = turnTitle
    }

    var isRunning: Bool { status == .running }

    var isShell: Bool { toolKind == .shell }

    private var unwrappedToolName: String {
        InspectorCommandsStore.unwrapAntigravityBridgeName(toolName)
    }

    var isMCPSearch: Bool {
        toolKind == .mcp && unwrappedToolName.lowercased() == "mcp_search"
    }

    var isMCPProxyCall: Bool {
        toolKind == .mcp && unwrappedToolName.lowercased() == "mcp_call"
    }

    var displayTitle: String {
        switch toolKind {
        case .shell:
            if !detail.isEmpty { return detail }
            return command
        case .mcp:
            if isMCPSearch {
                return mcpServer.isEmpty ? "MCP search" : "\(mcpServer) · search"
            }
            if !mcpServer.isEmpty && !mcpTool.isEmpty {
                return "\(mcpServer) / \(mcpTool)"
            }
            if !mcpTool.isEmpty {
                return mcpTool
            }
            let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if isMCPProxyCall && !trimmedDetail.isEmpty {
                return trimmedDetail.replacingOccurrences(of: "/", with: " / ")
            }
            let unwrapped = unwrappedToolName
            if unwrapped.lowercased().hasPrefix("mcp_"), unwrapped.count > 4 {
                return String(unwrapped.dropFirst(4))
            }
            if !unwrapped.isEmpty { return unwrapped }
            return trimmedDetail.isEmpty ? "MCP" : trimmedDetail
        case .other:
            let unwrapped = unwrappedToolName
            let friendly = PeekToolCall.friendlyToolName(for: unwrapped, isShellLike: false)
            if !friendly.isEmpty { return friendly }
            if !detail.isEmpty { return detail }
            return command
        }
    }

    /// Secondary one-line summary shown under `displayTitle` for non-shell tools when distinct.
    var displaySubtitle: String? {
        switch toolKind {
        case .shell:
            return nil
        case .mcp:
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if isMCPSearch {
                let serverPrefix = mcpServer.isEmpty ? "" : "\(mcpServer): "
                if !serverPrefix.isEmpty && trimmed.hasPrefix(serverPrefix) {
                    let rest = String(trimmed.dropFirst(serverPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    return rest.isEmpty ? nil : rest
                }
                if !mcpServer.isEmpty && trimmed.caseInsensitiveCompare(mcpServer) == .orderedSame {
                    return nil
                }
                return trimmed
            }
            let compactTitle = (!mcpServer.isEmpty && !mcpTool.isEmpty) ? "\(mcpServer)/\(mcpTool)" : displayTitle
            if trimmed == displayTitle || trimmed == compactTitle {
                return nil
            }
            return trimmed
        case .other:
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || trimmed == displayTitle ? nil : trimmed
        }
    }

    /// Whether `displayTitle` should render in the code font (shell commands & MCP identifiers).
    var titleIsCode: Bool {
        switch toolKind {
        case .shell:
            return true
        case .mcp:
            return !isMCPSearch
        case .other:
            return false
        }
    }

    /// SF Symbol for this tool's Activity row.
    var kindSystemImage: String {
        switch toolKind {
        case .shell:
            return "terminal"
        case .mcp:
            return "puzzlepiece.extension"
        case .other:
            let lower = unwrappedToolName.lowercased()
            if ["web_search", "search_web", "web_fetch", "fetch_url", "get_page", "read_url_content"].contains(lower) {
                return "globe"
            }
            return "wrench.and.screwdriver"
        }
    }

    /// Accessibility kind label for this tool's Activity row.
    var kindAccessibilityLabel: String {
        switch toolKind {
        case .shell:
            return isBackgroundJob ? "Background job" : "Command"
        case .mcp:
            return "MCP tool"
        case .other:
            return "Tool"
        }
    }
}

/// Host/workspace callbacks injected into Inspector views so Tracks A-D stay decoupled from `Workspace`.
struct InspectorActions {
    let insertIntoComposer: @MainActor (String) -> Void
    /// Name lines in the prompt. The snippet is what was on screen, for lines a diff shows but
    /// the file may no longer hold; without one they are read from the file.
    let referenceLines: @MainActor (LineReference, LineSnippet?) -> Void
    let openInEditor: @MainActor (_ path: String, _ line: Int?) -> Void
    let openSource: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void
    let copyToClipboard: @MainActor (String) -> Void
    let stopJob: @MainActor (_ jobID: String) -> Void
    let openWorker: (@MainActor (String) -> Void)?
    let prefillWorkerAction: @MainActor (_ text: String) -> Void
    let manageWorker: (@MainActor (
        _ action: String,
        _ workerID: String,
        _ text: String,
        _ completion: @escaping @MainActor (Result<String, Error>) -> Void
    ) -> Void)?
    let scrollToTurn: @MainActor (_ turnID: String) -> Void
    let revealInTranscript: @MainActor (_ callID: String) -> Void
    let navigateTree: (@MainActor (
        _ nodeID: String?,
        _ completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) -> Void)?
    /// Put a turn's prompt in the composer, to send in its place. Works while a turn runs.
    let editPrompt: (@MainActor (_ nodeID: String, _ prompt: String) -> Void)?
    /// Fork the conversation from a specific turn into a brand-new parallel session.
    let forkFromTurn: (@MainActor (
        _ nodeID: String,
        _ turnNumber: Int?,
        _ promptExcerpt: String
    ) -> Void)?

    init(
        insertIntoComposer: @escaping @MainActor (String) -> Void = { _ in },
        referenceLines: (@MainActor (LineReference, LineSnippet?) -> Void)? = nil,
        openInEditor: @escaping @MainActor (_ path: String, _ line: Int?) -> Void = { _, _ in },
        openSource: @escaping @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void = { _, _, _ in },
        copyToClipboard: @escaping @MainActor (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        },
        stopJob: @escaping @MainActor (_ jobID: String) -> Void = { _ in },
        openWorker: (@MainActor (String) -> Void)? = nil,
        prefillWorkerAction: (@MainActor (_ text: String) -> Void)? = nil,
        manageWorker: (@MainActor (
            _ action: String,
            _ workerID: String,
            _ text: String,
            _ completion: @escaping @MainActor (Result<String, Error>) -> Void
        ) -> Void)? = nil,
        scrollToTurn: @escaping @MainActor (_ turnID: String) -> Void = { _ in },
        revealInTranscript: @escaping @MainActor (_ callID: String) -> Void = { _ in },
        navigateTree: (@MainActor (
            _ nodeID: String?,
            _ completion: @escaping @MainActor (Result<Void, Error>) -> Void
        ) -> Void)? = nil,
        editPrompt: (@MainActor (_ nodeID: String, _ prompt: String) -> Void)? = nil,
        forkFromTurn: (@MainActor (
            _ nodeID: String,
            _ turnNumber: Int?,
            _ promptExcerpt: String
        ) -> Void)? = nil
    ) {
        self.insertIntoComposer = insertIntoComposer
        self.referenceLines = referenceLines ?? { reference, _ in insertIntoComposer(reference.text + " ") }
        self.openInEditor = openInEditor
        self.openSource = openSource
        self.copyToClipboard = copyToClipboard
        self.stopJob = stopJob
        self.openWorker = openWorker
        self.prefillWorkerAction = prefillWorkerAction ?? insertIntoComposer
        self.manageWorker = manageWorker
        self.scrollToTurn = scrollToTurn
        self.revealInTranscript = revealInTranscript
        self.navigateTree = navigateTree
        self.editPrompt = editPrompt
        self.forkFromTurn = forkFromTurn
    }

    static let noop = InspectorActions()
}

/// Per-session UI state for the right-hand Session Inspector.
@MainActor
final class InspectorState: ObservableObject {
    /// Windows narrower than this degrade from a side-by-side split to a slide-over drawer.
    /// Minimum detail-pane width (excluding sidebar) before the Inspector degrades to a slide-over drawer.
    /// Corresponds to ~1110pt total window width with a default 250pt sidebar.
    static let splitMinContainerWidth: CGFloat = 860
    static let minSplitWidth: CGFloat = 320
    static let defaultSplitFraction: CGFloat = 0.42
    static let stageSplitFraction: CGFloat = 0.5
    static let minSplitFraction: CGFloat = 0.25
    static let maxSplitFraction: CGFloat = 0.72
    static let maxOverlayFraction: CGFloat = 0.85

    static let sessionDiffViewModeKey = "PCodeInspectorSessionDiffViewMode"
    static let diffWrapLinesKey = "PCodeInspectorDiffWrapLines"
    static let commandWrapLinesKey = "PCodeInspectorCommandWrapLines"
    static let showFileListKey = "PCodeInspectorShowFileList"
    /// Whether a new session's inspector starts open in a wide window: the last open/close
    /// the user chose there with the close button or ⌘I (`setOpenByUser`). Closed if never chosen.
    static let openByDefaultKey = "PCodeInspectorOpenByDefault"
    /// The same choice for a window narrower than `openByDefaultMinWindowWidth`, where the
    /// inspector starts closed if never chosen.
    static let openByDefaultCompactKey = "PCodeInspectorOpenByDefaultCompact"
    /// Windows at least this wide have room for the inspector beside a full-width answer
    /// column and the sidebar. A 13" or 14" laptop screen (1470pt, 1512pt) is narrower; a
    /// 16" one (1728pt) and external displays are not.
    static let openByDefaultMinWindowWidth: CGFloat = 1600

    /// The width of the window the inspector is in, or nil when there is none to ask.
    /// Replaced in tests.
    var windowWidth: () -> CGFloat? = InspectorState.currentWindowWidth
    private let openDefaults: UserDefaults

    @Published var isOpen: Bool {
        didSet {
            if isOpen != oldValue { closedForSplit = false }
            if !isOpen { dismissTransientOverlays() }
            refreshVisibleInlinePlan()
        }
    }
    /// Closed because the session's split column was too narrow, not by choice. Any later
    /// open or close clears it.
    private(set) var closedForSplit = false
    /// The tab the Apps tab took the place of in an open panel; nil when it opened the panel.
    private var tabBeforeApps: InspectorTab?
    @Published var activeTab: InspectorTab = .files {
        didSet {
            if activeTab == .gui, oldValue != .gui { tabBeforeApps = isOpen ? oldValue : nil }
            if activeTab != .files { dismissTransientOverlays() }
            refreshVisibleInlinePlan()
        }
    }

    // MARK: Inline plan

    /// A replacement view can appear before the old one disappears. Keep the surface
    /// visible until the last copy unmounts, even while switching sessions.
    private var planMountCounts: [InlinePlanSurface: Int] = [:]
    /// The inline plan in view, which the composer's floating plan defers to.
    @Published private(set) var visibleInlinePlan: InlinePlanSurface?
    /// Bumped to bring the inline plan into view and highlight it.
    @Published private(set) var planRevealToken = 0

    /// An inline plan appeared or went away (its view's appear and disappear).
    func setPlanSurface(_ surface: InlinePlanSurface, mounted: Bool) {
        let count = planMountCounts[surface, default: 0] + (mounted ? 1 : -1)
        planMountCounts[surface] = count > 0 ? count : nil
        refreshVisibleInlinePlan()
    }

    /// The plan shortcut, with the plan inline: open its steps and point at them.
    func revealInlinePlan(_ surface: InlinePlanSurface) {
        if surface == .activity { isPlanExpanded = true }
        planRevealToken &+= 1
    }

    private func refreshVisibleInlinePlan() {
        let visible = PlanPlacement.visibleInlineSurface(
            inspectorOpen: isOpen, activeTab: activeTab, mounted: Set(planMountCounts.keys))
        if visible != visibleInlinePlan { visibleInlinePlan = visible }
    }

    // MARK: Files tab

    /// Which files the list shows: the scope's changed files, or the whole directory tree.
    @Published var fileListFilter: FileListFilter = .changed {
        didSet {
            // Anything else that sets the filter is a choice, and ends following the session.
            if !isApplyingAutomaticFileList { fileListIsAutomatic = false }
        }
    }
    /// A new session's list starts on the workspace tree, since it has no edits to list, and
    /// moves to the session's edits when the first one lands (`sessionEditsBegan`). True
    /// until that happens or the user picks a list themselves.
    private(set) var fileListIsAutomatic = false
    private var isApplyingAutomaticFileList = false
    /// What the viewer shows. `InspectorFiles.effectiveViewerMode` is what it comes to
    /// once a file with no diff is selected.
    @Published var viewerMode: FileViewerMode = .diff
    /// Whether the list sits beside the viewer when the tab is wide enough for both. Too
    /// narrow, it is a dropdown under the toolbar instead (`isFileListDropdownPresented`).
    @Published var showFileList: Bool = InspectorState.storedShowFileList() {
        didSet {
            UserDefaults.standard.set(showFileList, forKey: Self.showFileListKey)
        }
    }
    /// Whether the file list column is shown beside the source editor when a file is open.
    /// Defaults to `false` so Source mode gets full horizontal breathing room; users can
    /// pop the file list back open with the sidebar toggle button.
    @Published var showFileListInSource: Bool = false
    @Published var isFileListDropdownPresented: Bool = false
    @Published var diffScope: DiffScope = .session
    /// Under `.branch`, list only uncommitted changes (the working tree against `HEAD`).
    @Published var uncommittedOnly: Bool = false
    @Published var sessionDiffViewMode: SessionDiffViewMode = {
        if let raw = UserDefaults.standard.string(forKey: InspectorState.sessionDiffViewModeKey),
           let mode = SessionDiffViewMode(rawValue: raw) {
            return mode
        }
        return .files
    }() {
        didSet {
            UserDefaults.standard.set(sessionDiffViewMode.rawValue, forKey: Self.sessionDiffViewModeKey)
        }
    }
    @Published var diffLayout: DiffLayout = .unified
    @Published var wrapDiffLines: Bool = UserDefaults.standard.bool(forKey: InspectorState.diffWrapLinesKey) {
        didSet {
            UserDefaults.standard.set(wrapDiffLines, forKey: Self.diffWrapLinesKey)
        }
    }
    @Published var wrapCommandOutput: Bool =
        UserDefaults.standard.object(forKey: InspectorState.commandWrapLinesKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(wrapCommandOutput, forKey: Self.commandWrapLinesKey)
        }
    }
    @Published var isExpanded: Bool = false
    /// Bumped by every request to show the inspector (`reveal()`), even when it's already
    /// open, so a panel hiding it (the `/btw` card) can step aside.
    @Published private(set) var revealToken = 0

    /// Show the inspector. Every open path comes through here rather than setting `isOpen`.
    func reveal() {
        isOpen = true
        revealToken &+= 1
    }
    /// Whether the diff moves to each incoming edit. Going anywhere in it by hand turns this
    /// off (`pauseFollowing`), so an edit never replaces what the user opened to read.
    @Published var followAgent: Bool = true
    /// The user picked something to read: stay on it until they turn Follow back on.
    func pauseFollowing() {
        if followAgent { followAgent = false }
    }
    /// A page or an app needs more room than a list, so those tabs keep a width of their own.
    @Published private var listFraction: CGFloat = InspectorState.defaultSplitFraction
    @Published private var stageFraction: CGFloat = InspectorState.stageSplitFraction
    /// The width that shows the agent's apps at their own size (`GUIStageFit`).
    @Published var appsWidth: CGFloat?
    /// The share of the width the user dragged the Apps tab to, which wins over `appsWidth`
    /// until the apps are gone.
    @Published private(set) var appsFraction: CGFloat?
    func fitApps() { appsFraction = nil }

    /// The panel's width in a split, or as a drawer over a narrow session.
    func panelWidth(in total: CGFloat, isOverlay: Bool = false) -> CGFloat {
        let floor = min(total, Self.minSplitWidth)
        func clamp(_ width: CGFloat, to share: CGFloat) -> CGFloat { min(max(floor, total * share), max(floor, width)) }
        guard activeTab == .gui else {
            return clamp(total * max(Self.minSplitFraction, splitFraction), to: isOverlay ? Self.maxOverlayFraction : Self.maxSplitFraction)
        }
        if let appsFraction { return clamp(total * appsFraction, to: isOverlay ? Self.maxOverlayFraction : Self.maxSplitFraction) }
        // Fitting an app never takes more than half; the user can drag it wider.
        return clamp(appsWidth ?? total * Self.stageSplitFraction, to: Self.stageSplitFraction)
    }

    /// The user dragged the panel's edge.
    func resizePanel(to width: CGFloat, in total: CGFloat, isOverlay: Bool = false) {
        let fraction = min(isOverlay ? Self.maxOverlayFraction : Self.maxSplitFraction, width / max(1, total))
        if activeTab == .gui {
            appsFraction = max(Self.minSplitWidth / max(Self.minSplitWidth, total), fraction)
        } else {
            splitFraction = max(Self.minSplitFraction, fraction)
        }
    }

    var splitFraction: CGFloat {
        get { activeTab.isStage ? stageFraction : listFraction }
        set { if activeTab.isStage { stageFraction = newValue } else { listFraction = newValue } }
    }

    /// The live browser ended: leave the tab, so the panel doesn't reopen on nothing.
    func leaveLive() {
        if tabBeforeApps == .live { tabBeforeApps = nil }
        guard activeTab == .live else { return }
        close()
        activeTab = .files
    }

    /// The agent's last app went: go back to the tab the apps replaced, or close the panel if
    /// it was closed before them.
    func leaveApps() {
        appsWidth = nil
        appsFraction = nil
        guard activeTab == .gui else { return }
        let previous = tabBeforeApps
        if previous == nil {
            close()
            closedForSplit = false  // Leaving the split has nothing to bring back.
        }
        isExpanded = false
        activeTab = previous ?? .files
    }
    @Published var focusedFilePath: String?
    /// Bumped to scroll the diff to `focusedFilePath` again when it hasn't changed.
    /// Bumped by `openChanges(filePath:)` / `select(_:)` even when the file is already focused.
    @Published var fileScrollToken: Int = 0
    /// Bumped by `openAgent` / `openCommand` so repeat clicks re-expand and re-scroll.
    @Published var activityRevealToken: Int = 0
    @Published var collapsedFiles: Set<String> = []
    /// Files an edit landed in while Follow was off and the user was reading elsewhere:
    /// pulsed in the diff's sticky headers and in the file list until looked at.
    @Published var unseenUpdatedFiles: Set<String> = []
    @Published var isQuickOpenPresented: Bool = false

    // MARK: Activity tab

    @Published var activityFilter: ActivityFilter = .all
    @Published var activityToolFilter: ActivityToolFilter = .all
    /// Whether the pinned Plan section shows its steps or only its one-line header.
    @Published var isPlanExpanded: Bool = true
    @Published var focusedAgentID: String?
    @Published var focusedCommandID: String?

    /// `windowWidth` nil asks the app for its window; tests pass one, and their own
    /// `openDefaults` to keep the open/closed choice out of the shared defaults.
    init(windowWidth: CGFloat? = nil, openDefaults: UserDefaults = .standard) {
        self.openDefaults = openDefaults
        isOpen = Self.opensByDefault(
            windowWidth: windowWidth ?? Self.currentWindowWidth(), defaults: openDefaults)
        if let windowWidth {
            self.windowWidth = { windowWidth }
        }
    }

    static func isCompactWindow(width: CGFloat?) -> Bool {
        // No window and no screen to measure: treat it as roomy, as before sizes mattered.
        guard let width else { return false }
        return width < openByDefaultMinWindowWidth
    }

    /// Whether a new session's inspector starts open in a window `windowWidth` wide: what
    /// the user last chose in a window of that size class, else closed.
    static func opensByDefault(windowWidth: CGFloat?, defaults: UserDefaults = .standard) -> Bool {
        let compact = isCompactWindow(width: windowWidth)
        let key = compact ? openByDefaultCompactKey : openByDefaultKey
        return defaults.bool(forKey: key)
    }

    /// The workspace window, set by its controller once it has its frame. Asked before
    /// the app's main window, which can be Settings or a popped-out browser, and before
    /// it is on screen, when sessions are restored at launch.
    static weak var workspaceWindow: NSWindow?

    /// The workspace window's width, or the main screen's when there is no window yet.
    static func currentWindowWidth() -> CGFloat? {
        workspaceWindow?.frame.width ?? NSScreen.main?.visibleFrame.width
    }

    /// Start a new session's list on the workspace tree until its first edit.
    func beginAutomaticFileList() {
        setFileListAutomatically(.all)
        fileListIsAutomatic = true
    }

    /// The session's first edit landed: show the session's edits, unless the user has
    /// since picked a list or opened a file to read.
    func sessionEditsBegan(hasOpenFile: Bool) {
        guard fileListIsAutomatic else { return }
        fileListIsAutomatic = false
        guard !(hasOpenFile && viewerMode == .source) else { return }
        setFileListAutomatically(.changed)
        diffScope = .session
    }

    /// Take `other`'s list as it stands, still automatic if it was: a relaunched host's
    /// pane carries on from the one it replaces.
    func adoptFileList(from other: InspectorState) {
        setFileListAutomatically(other.fileListFilter)
        fileListIsAutomatic = other.fileListIsAutomatic
    }

    private func setFileListAutomatically(_ filter: FileListFilter) {
        isApplyingAutomaticFileList = true
        fileListFilter = filter
        isApplyingAutomaticFileList = false
    }

    private static func storedShowFileList() -> Bool {
        // Absent means "never chosen": the list is shown.
        UserDefaults.standard.object(forKey: showFileListKey) == nil
            || UserDefaults.standard.bool(forKey: showFileListKey)
    }

    func dismissTransientOverlays() {
        if isQuickOpenPresented { isQuickOpenPresented = false }
        if isFileListDropdownPresented { isFileListDropdownPresented = false }
    }

    static func shouldUseOverlay(containerWidth: CGFloat) -> Bool {
        containerWidth < splitMinContainerWidth
    }

    /// ⌘I: flips the inspector and makes the result the default for new sessions.
    func toggle() {
        setOpenByUser(!isOpen)
    }

    /// An explicit open or close by the user (close button, ⌘I), remembered as the
    /// default for new sessions. Opens the code does on the user's behalf (a diff chip,
    /// a command link) and transient dismissals (an overlay's Esc) go through `close()`
    /// and the `open…` helpers instead, and leave the default alone.
    func setOpenByUser(_ open: Bool) {
        if open {
            reveal()
        } else {
            close()
        }
        let key = Self.isCompactWindow(width: windowWidth()) ? Self.openByDefaultCompactKey : Self.openByDefaultKey
        openDefaults.set(open, forKey: key)
    }

    func close() {
        isOpen = false
        isExpanded = false
        tabBeforeApps = nil
    }

    func closeForSplit() {
        let replaced = tabBeforeApps
        close()
        tabBeforeApps = replaced
        closedForSplit = true
    }

    /// The session left its split: show the inspector again if it fits beside it. Sets
    /// `isOpen` directly, as `windowSizeClassChanged` does.
    func reopenAfterSplit(hasRoom: Bool) {
        guard closedForSplit else { return }
        closedForSplit = false
        if hasRoom { isOpen = true }
    }

    /// The window was resized across `openByDefaultMinWindowWidth`: open or close as a
    /// new session would at the new width. Sets `isOpen` directly rather than `reveal()`,
    /// so a resize doesn't push the `/btw` card aside.
    func windowSizeClassChanged(windowWidth width: CGFloat?) {
        let open = Self.opensByDefault(windowWidth: width, defaults: openDefaults)
        closedForSplit = false
        guard open != isOpen else { return }
        if open { isOpen = true } else { close() }
    }

    func toggleExpanded() {
        reveal()
        isExpanded.toggle()
    }

    /// Apply a tab name, current or from before the inspector went from five tabs to two.
    func restoreTab(rawValue: String) {
        let migration = InspectorTabMigration.migrate(rawValue: rawValue)
        if let filter = migration.fileFilter { fileListFilter = filter }
        if let mode = migration.viewerMode { viewerMode = mode }
        if let filter = migration.activityFilter { activityFilter = filter }
        activeTab = migration.tab
    }

    func selectTab(_ tab: InspectorTab) {
        activeTab = tab
        reveal()
    }

    /// Open the Files tab on the session's changed files as a diff, scrolled to `filePath`
    /// when given. The sidebar and the transcript's edit cards come in through here.
    func openChanges(filePath: String? = nil, scope: DiffScope? = nil) {
        if let scope { diffScope = scope }
        if let filePath {
            pauseFollowing()
            if diffScope == .session {
                sessionDiffViewMode = .files
            }
            if focusedFilePath == filePath {
                fileScrollToken &+= 1
            } else {
                focusedFilePath = filePath
            }
            collapsedFiles.remove(filePath)
        }
        if case .singleEdit(let callID) = diffScope {
            collapsedFiles.remove(callID)
        }
        fileListFilter = .changed
        viewerMode = .diff
        activeTab = .files
        reveal()
    }

    /// Open the Files tab on one commit's diff.
    func openCommit(_ hash: String) {
        focusedFilePath = nil
        openChanges(scope: .commit(hash: hash))
    }

    /// Open the Files tab's source editor on whichever file the files store has active.
    func openSource() {
        viewerMode = .source
        activeTab = .files
        reveal()
    }

    /// Consumed once the expanded worker's Answer field is mounted.
    var pendingAnswerAgentID: String?

    func openAgent(callID: String? = nil, focusAnswer: Bool = false) {
        pendingAnswerAgentID = focusAnswer ? callID : nil
        // A list request must not re-reveal a nested command and switch back to Tools.
        focusedAgentID = callID
        focusedCommandID = nil
        if activityFilter == .commands { activityFilter = .all }
        activityRevealToken &+= 1
        activeTab = .activity
        reveal()
    }

    func openCommand(callID: String? = nil) {
        pendingAnswerAgentID = nil
        if let callID {
            focusedCommandID = callID
            focusedAgentID = nil
        }
        if activityFilter == .agents { activityFilter = .all }
        activityRevealToken &+= 1
        activeTab = .activity
        reveal()
    }

    func toggleCollapsed(filePath: String) {
        if collapsedFiles.contains(filePath) {
            collapsedFiles.remove(filePath)
        } else {
            collapsedFiles.insert(filePath)
        }
    }
}

/// The whole `.history` a session pane's inspector stores were last rebuilt from, so the
/// same history arriving again costs nothing. Showing a pane again draws its journal
/// from disk and then hears the host's welcome, and each used to re-ingest the entire
/// journal into every store (diff parsing included) though nothing had changed.
///
/// Only an identical history is skipped: every store rebuilds `.history` by resetting and
/// replaying with history semantics (settling whatever it leaves running), which applying
/// just a new suffix would not reproduce, so a longer history replays in full.
struct InspectorHistoryWatermark {
    private var sessionID: String?
    private var events: [HostEvent]?

    /// Whether the stores must ingest `event`, noting what they hold once they have.
    mutating func shouldApply(_ event: HostEvent, sessionID: String?) -> Bool {
        switch event {
        case .history(let history):
            // Matches shared-storage disk preloads in O(1), and treats a host welcome whose
            // `ToolStarted.arguments` were stripped/capped by `observer_history` as already
            // covered by the richer disk journal.
            if let events, self.sessionID == sessionID, HostEvent.history(events, covers: history) {
                return false
            }
            self.sessionID = sessionID
            events = history
            return true
        case .sessionState, .sessionMetadata, .sessionContext:
            // Busy, model and session details: no store's history rebuild reads or resets them.
            return true
        default:
            // Anything else may change what a store holds beyond that history.
            events = nil
            return true
        }
    }

    /// Something rebuilt the stores outside `shouldApply` (a debug activity feed).
    mutating func invalidate() {
        events = nil
    }
}

/// Height of the lower interactive chrome (composer tray, Side/Thinking strip, trust or
/// approval notices, and any open bottom shell drawer) that a narrow slide-over inspector
/// overlay leaves uncovered at the bottom of the session pane.
struct InspectorOverlayBottomInsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
