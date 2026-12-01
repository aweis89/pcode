import AppKit
import SwiftUI

// MARK: - Fork Target & Request

/// Identifies a session (and optionally a specific turn inside it) to fork into a new parallel session.
struct PCodeForkTarget: Equatable {
    let sourceSessionID: String
    let sourceTitle: String
    let directory: String
    let projectPath: String
    /// When set (e.g. "Fork from this turn" in Conversation Tree), the forked session
    /// selects this turn ID as its active branch tip (`--fork-turn`).
    let turnID: String?
    /// Optional 1-based turn number for display in the Fork sheet.
    let turnNumber: Int?
    /// Optional short excerpt of the target turn's prompt for display in the Fork sheet.
    let turnPromptExcerpt: String?

    init(
        sourceSessionID: String,
        sourceTitle: String,
        directory: String,
        projectPath: String,
        turnID: String? = nil,
        turnNumber: Int? = nil,
        turnPromptExcerpt: String? = nil
    ) {
        self.sourceSessionID = sourceSessionID
        self.sourceTitle = sourceTitle
        self.directory = directory
        self.projectPath = projectPath
        self.turnID = turnID
        self.turnNumber = turnNumber
        self.turnPromptExcerpt = turnPromptExcerpt
    }

    var isTurnFork: Bool {
        if let turnID, !turnID.isEmpty { return true }
        return false
    }
}

/// Parameters passed to `PCodeComposerSession` when spawning a forked session host.
struct PCodeForkSpawnOptions: Equatable {
    let sourceSessionID: String
    let turnID: String?
    let worktree: Bool

    init(sourceSessionID: String, turnID: String? = nil, worktree: Bool = true) {
        self.sourceSessionID = sourceSessionID
        self.turnID = turnID
        self.worktree = worktree
    }
}

/// Submitted fork action from the Fork sheet or `/fork`.
struct PCodeForkRequest: Equatable {
    let target: PCodeForkTarget
    let prompt: String
    let switchToFork: Bool
}

// MARK: - Git Workspace Probe

/// Git state of the source session's directory, shown as a calm notice or warning in the Fork sheet.
enum PCodeForkWorkspaceStatus: Equatable {
    case checking
    case cleanGit
    case dirtyGit(changedFiles: Int)
    case noCommits
    case notGit

    var icon: String {
        switch self {
        case .checking: return "arrow.triangle.branch"
        case .cleanGit: return "arrow.triangle.branch"
        case .dirtyGit: return "exclamationmark.triangle.fill"
        case .noCommits, .notGit: return "folder"
        }
    }

    var isWarning: Bool {
        if case .dirtyGit = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .checking:
            return "Checking workspace git status…"
        case .cleanGit:
            return "Starts in a new git worktree branched from HEAD."
        case .dirtyGit(let count):
            let files = count == 1 ? "1 uncommitted change" : "\(count) uncommitted changes"
            return "Uncommitted changes stay behind (\(files)) — fork starts from HEAD."
        case .noCommits:
            return "No commits to branch from — fork shares this directory."
        case .notGit:
            return "Not a git checkout — fork shares this directory."
        }
    }
}

enum PCodeForkWorkspaceProbe {
    private static let queue = DispatchQueue(label: "com.pcode.fork-probe", qos: .userInitiated)

    /// Count non-empty status lines from `git status --porcelain`.
    static func parsePorcelainCount(_ output: String) -> Int {
        output.split(whereSeparator: \.isNewline).filter { !$0.isEmpty }.count
    }

    static func inspect(
        directory: String,
        fallbackDirectory: String? = nil,
        completion: @escaping @MainActor (PCodeForkWorkspaceStatus) -> Void
    ) {
        queue.async {
            let resolved = resolveExistingDirectory(directory, fallback: fallbackDirectory)
            let status = inspectSync(directory: resolved)
            Task { @MainActor in completion(status) }
        }
    }

    static func resolveExistingDirectory(_ directory: String, fallback: String? = nil) -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !directory.isEmpty, fm.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue {
            return directory
        }
        if let fallback, !fallback.isEmpty, fm.fileExists(atPath: fallback, isDirectory: &isDir), isDir.boolValue {
            return fallback
        }
        return directory
    }

    static func inspectSync(directory: String) -> PCodeForkWorkspaceStatus {
        guard !directory.isEmpty else { return .notGit }
        let inside = runGit(["rev-parse", "--is-inside-work-tree"], in: directory)
        guard inside.status == 0, inside.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true" else {
            return .notGit
        }
        let head = runGit(["rev-parse", "--verify", "HEAD"], in: directory)
        guard head.status == 0 else {
            return .noCommits
        }
        let porcelain = runGit(["status", "--porcelain"], in: directory)
        guard porcelain.status == 0 else {
            return .cleanGit
        }
        let count = parsePorcelainCount(porcelain.stdout)
        return count > 0 ? .dirtyGit(changedFiles: count) : .cleanGit
    }

    private static func runGit(_ args: [String], in directory: String) -> (status: Int32, stdout: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (-1, "")
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}

// MARK: - Sidebar Fork Tree Layout

/// Pure layout engine that nests forked sessions directly beneath their parent inside a folder section.
///
/// Nesting rules:
/// - Preserves top-level root order (drafts, starred, open, hosted, recent).
/// - A child nests beneath its parent when the parent is present in the folder, would not form a cycle,
///   and sits in the same or higher priority tier (`tier(parent) <= tier(child)`). That way, a live
///   open fork of a closed recent session stays visible in the open section (marked with a branch icon)
///   rather than sinking into Recent, and starring a fork floats it to the starred section.
/// - Visual indentation caps at `maxVisualDepth` (2) so titles stay readable in narrow sidebars.
enum PCodeSidebarForkTree {
    static let maxVisualDepth = 2

    struct Item<ID: Hashable> {
        let id: ID
        let sessionID: String?
        let forkedFrom: String?
        let tier: Int
        let title: String
    }

    struct LaidOut<ID: Hashable>: Equatable {
        let id: ID
        let depth: Int
        let isFork: Bool
        let isLastSibling: Bool
        let ancestorHasMoreSiblings: [Bool]
        let directChildCount: Int
        let totalDescendantCount: Int
        let isCollapsed: Bool
        let parentTitle: String?

        var isNested: Bool { depth > 0 }
    }

    struct Entry: Identifiable {
        let row: PCodeSidebarRow
        let depth: Int
        let isFork: Bool
        let isLastSibling: Bool
        let ancestorHasMoreSiblings: [Bool]
        let directChildCount: Int
        let totalDescendantCount: Int
        let isCollapsed: Bool
        let parentTitle: String?

        var id: String { row.id }
        var isNested: Bool { depth > 0 }
    }

    /// Pure generic layout over sidebar items (directly unit-testable without constructing panes).
    static func layout<ID: Hashable>(
        items: [Item<ID>],
        collapsedParents: Set<String> = [],
        externalParentTitles: [String: String] = [:]
    ) -> [LaidOut<ID>] {
        guard !items.isEmpty else { return [] }

        var indexBySessionID: [String: Int] = [:]
        var titleBySessionID: [String: String] = externalParentTitles
        for (idx, item) in items.enumerated() {
            if let sid = item.sessionID, !sid.isEmpty {
                if indexBySessionID[sid] == nil {
                    indexBySessionID[sid] = idx
                }
                titleBySessionID[sid] = item.title
            }
        }

        // Resolve parent index for each item, rejecting missing parents, lower-priority parents, and cycles.
        var parentIndex: [Int?] = Array(repeating: nil, count: items.count)
        for (idx, item) in items.enumerated() {
            guard let parentSID = item.forkedFrom, !parentSID.isEmpty,
                  let pIdx = indexBySessionID[parentSID],
                  pIdx != idx,
                  items[pIdx].tier <= item.tier
            else { continue }
            parentIndex[idx] = pIdx
        }

        // Break any cycles deterministically (shouldn't happen in real data, guarded anyway).
        for idx in items.indices {
            var seen: Set<Int> = [idx]
            var cur = parentIndex[idx]
            while let p = cur {
                if !seen.insert(p).inserted {
                    parentIndex[idx] = nil
                    break
                }
                cur = parentIndex[p]
            }
        }

        var children: [Int: [Int]] = [:]
        var roots: [Int] = []
        for idx in items.indices {
            if let p = parentIndex[idx] {
                children[p, default: []].append(idx)
            } else {
                roots.append(idx)
            }
        }

        // Precompute total descendant counts for collapsed badges.
        var descendantCounts = Array(repeating: 0, count: items.count)
        func countDescendants(_ idx: Int) -> Int {
            let direct = children[idx] ?? []
            var total = 0
            for child in direct {
                total += 1 + countDescendants(child)
            }
            descendantCounts[idx] = total
            return total
        }
        for root in roots {
            _ = countDescendants(root)
        }

        var result: [LaidOut<ID>] = []
        result.reserveCapacity(items.count)

        func visit(_ idx: Int, logicalDepth: Int, isLast: Bool, ancestorRails: [Bool]) {
            let item = items[idx]
            let direct = children[idx] ?? []
            let sid = item.sessionID
            let collapsed = !direct.isEmpty && (sid.map(collapsedParents.contains) ?? false)
            let visualDepth = min(logicalDepth, maxVisualDepth)
            let clampedRails: [Bool]
            if visualDepth <= 1 {
                clampedRails = []
            } else {
                clampedRails = Array(ancestorRails.prefix(visualDepth - 1))
            }
            let parentTitle = item.forkedFrom.flatMap { titleBySessionID[$0] }
            result.append(LaidOut(
                id: item.id,
                depth: visualDepth,
                isFork: item.forkedFrom != nil && !(item.forkedFrom?.isEmpty ?? true),
                isLastSibling: isLast,
                ancestorHasMoreSiblings: clampedRails,
                directChildCount: direct.count,
                totalDescendantCount: descendantCounts[idx],
                isCollapsed: collapsed,
                parentTitle: parentTitle
            ))
            guard !collapsed else { return }
            let nextRails = logicalDepth == 0 ? [] : (ancestorRails + [!isLast])
            for (childOffset, childIdx) in direct.enumerated() {
                visit(
                    childIdx,
                    logicalDepth: logicalDepth + 1,
                    isLast: childOffset == direct.count - 1,
                    ancestorRails: nextRails
                )
            }
        }

        for (rootOffset, rootIdx) in roots.enumerated() {
            visit(
                rootIdx,
                logicalDepth: 0,
                isLast: rootOffset == roots.count - 1,
                ancestorRails: []
            )
        }

        return result
    }
}

// MARK: - Sidebar Fork Guide Rail

/// Subtle git-tree connector rails drawn to the left of nested fork rows in the sidebar.
struct PCodeSidebarForkRail: View {
    let depth: Int
    let isLastSibling: Bool
    let ancestorHasMoreSiblings: [Bool]

    static let indentPerLevel: CGFloat = 14

    var body: some View {
        let totalWidth = CGFloat(depth) * Self.indentPerLevel
        Canvas { context, size in
            let stroke = Color.secondary.opacity(0.28)
            let lineWidth: CGFloat = 1.0
            let midY = size.height * 0.5

            // Vertical continuation lines for ancestor levels that still have siblings below.
            for (level, hasMore) in ancestorHasMoreSiblings.enumerated() where hasMore {
                let x = CGFloat(level) * Self.indentPerLevel + Self.indentPerLevel * 0.5
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(path, with: .color(stroke), lineWidth: lineWidth)
            }

            // Current level vertical + horizontal elbow.
            let x = CGFloat(depth - 1) * Self.indentPerLevel + Self.indentPerLevel * 0.5
            let endX = totalWidth - 2
            let radius: CGFloat = 4

            var vertical = Path()
            vertical.move(to: CGPoint(x: x, y: 0))
            if isLastSibling {
                vertical.addLine(to: CGPoint(x: x, y: max(0, midY - radius)))
                vertical.addQuadCurve(
                    to: CGPoint(x: min(endX, x + radius), y: midY),
                    control: CGPoint(x: x, y: midY)
                )
                vertical.addLine(to: CGPoint(x: endX, y: midY))
            } else {
                vertical.addLine(to: CGPoint(x: x, y: size.height))
                var branch = Path()
                branch.move(to: CGPoint(x: x, y: midY))
                branch.addLine(to: CGPoint(x: endX, y: midY))
                context.stroke(branch, with: .color(stroke), lineWidth: lineWidth)
            }
            context.stroke(vertical, with: .color(stroke), lineWidth: lineWidth)
        }
        .frame(width: totalWidth)
        .allowsHitTesting(false)
    }
}

// MARK: - Fork Turn Picker Model

/// One selectable fork point in the Fork Session sheet.
struct PCodeForkPointOption: Identifiable, Equatable {
    static let latestPlaceholderID = "__latest__"

    /// Stable row identity (`node.id` for real nodes, or `latestPlaceholderID` before/without turns).
    let id: String
    /// Passed as `--fork-turn` when non-nil; `nil` forks from the session's active tip.
    let turnID: String?
    /// 1-based turn number for normal turns (nil for compactions, asides, or placeholder).
    let turnNumber: Int?
    let title: String
    let subtitle: String
    let isLatest: Bool
    let isActiveBranch: Bool
    let kind: PCodeConversationTurnNode.Kind
    let status: PCodeConversationTurnNode.Status
    let toolCount: Int
    let editCount: Int

    /// Placeholder option shown immediately while `transcript.jsonl` loads (or when a session has no turns).
    static func placeholder(for target: PCodeForkTarget) -> PCodeForkPointOption {
        if let turnID = target.turnID, !turnID.isEmpty {
            return PCodeForkPointOption(
                id: turnID,
                turnID: turnID,
                turnNumber: target.turnNumber,
                title: target.turnPromptExcerpt?.isEmpty == false ? target.turnPromptExcerpt! : "Selected turn",
                subtitle: "",
                isLatest: false,
                isActiveBranch: true,
                kind: .turn,
                status: .completed,
                toolCount: 0,
                editCount: 0
            )
        }
        return PCodeForkPointOption(
            id: latestPlaceholderID,
            turnID: nil,
            turnNumber: nil,
            title: "Latest (active tip)",
            subtitle: "Current conversation state",
            isLatest: true,
            isActiveBranch: true,
            kind: .turn,
            status: .completed,
            toolCount: 0,
            editCount: 0
        )
    }
}

/// Pure builder + filter for the Fork Session sheet's "Fork from" turn list.
enum PCodeForkTurnList {
    private static let loadQueue = DispatchQueue(label: "com.pcode.fork-turns", qos: .userInitiated)

    struct Snapshot: Equatable {
        let options: [PCodeForkPointOption]
        let hasInactiveBranches: Bool
        let pinnedIsInactive: Bool
    }

    static func load(
        sessionID: String,
        completion: @escaping @MainActor (PCodeConversationTree?) -> Void
    ) {
        loadQueue.async {
            let tree = PCodeConversationTree.loadFromDisk(sessionID: sessionID)
            Task { @MainActor in completion(tree) }
        }
    }

    /// Build newest-first fork points from `tree`.
    ///
    /// - The active tip appears first with `isLatest = true` and `turnID = nil` (standard bare fork).
    /// - Other active-branch turns follow newest-first (`#N-1` down to `#1`) so recent turns are one
    ///   arrow press away.
    /// - `/btw` asides are excluded unless explicitly targeted via `pinnedNodeID`.
    static func snapshot(
        from tree: PCodeConversationTree,
        includeInactiveBranches: Bool = false,
        pinnedNodeID: String? = nil,
        query: String = ""
    ) -> Snapshot {
        let rows = tree.flattenedRows(
            includeAsides: pinnedNodeID != nil,
            includeCompactions: true,
            activeBranchOnly: false,
            searchQuery: ""
        )

        var activeBranchOptions: [PCodeForkPointOption] = []
        var inactiveBranchOptions: [PCodeForkPointOption] = []
        var hasInactiveBranches = false
        var pinnedIsInactive = false

        for row in rows {
            let node = row.node
            guard !node.isSyntheticLive else { continue }
            let isPinned = pinnedNodeID != nil && node.id == pinnedNodeID
            if node.kind == .aside && !isPinned { continue }

            if !row.isOnActivePath && node.kind != .aside {
                hasInactiveBranches = true
            }
            if isPinned && !row.isOnActivePath && node.kind != .aside {
                pinnedIsInactive = true
            }
            if !row.isOnActivePath && !includeInactiveBranches && !isPinned {
                continue
            }

            let isLatest = row.isActiveHead
            let title: String
            switch node.kind {
            case .compaction:
                title = "Compacted checkpoint"
            case .aside:
                title = node.promptExcerpt.isEmpty ? "Side question (/btw)" : node.promptExcerpt
            case .turn:
                title = node.promptExcerpt.isEmpty ? "Turn #\(row.turnNumber)" : node.promptExcerpt
            }

            let option = PCodeForkPointOption(
                id: node.id,
                turnID: isLatest ? nil : node.id,
                turnNumber: node.kind == .turn ? row.turnNumber : nil,
                title: title,
                subtitle: node.responseExcerpt,
                isLatest: isLatest,
                isActiveBranch: row.isOnActivePath,
                kind: node.kind,
                status: node.status,
                toolCount: node.toolCount,
                editCount: node.editCount
            )
            if row.isOnActivePath {
                activeBranchOptions.append(option)
            } else {
                inactiveBranchOptions.append(option)
            }
        }

        // Order: active head first, then remaining nodes newest-first (by journal insertion order).
        let orderByID = Dictionary(
            uniqueKeysWithValues: tree.nodesByID.values.map { ($0.id, $0.order) }
        )
        let combined = activeBranchOptions + inactiveBranchOptions
        let sorted = combined.sorted { lhs, rhs in
            if lhs.isLatest != rhs.isLatest { return lhs.isLatest }
            return (orderByID[lhs.id] ?? 0) > (orderByID[rhs.id] ?? 0)
        }

        let filtered = filter(sorted, query: query)
        return Snapshot(
            options: filtered,
            hasInactiveBranches: hasInactiveBranches,
            pinnedIsInactive: pinnedIsInactive
        )
    }

    static func filter(_ options: [PCodeForkPointOption], query: String) -> [PCodeForkPointOption] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return options }
        let terms = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var exactNumberTargets: Set<Int> = []
        let parsedTerms: [(term: String, exactTurnNumber: Int?)] = terms.map { term in
            if term.hasPrefix("#"), term.count > 1, let num = Int(term.dropFirst()), num > 0 {
                exactNumberTargets.insert(num)
                return (term, num)
            }
            return (term, nil)
        }
        let matched = options.filter { option in
            let latestToken = option.isLatest ? "latest tip head" : ""
            let kindToken = option.kind == .compaction ? "compacted checkpoint" : ""
            let textHaystack = "\(latestToken) \(kindToken) \(option.title) \(option.subtitle)".lowercased()
            let plainNumber = option.turnNumber.map(String.init) ?? ""
            return parsedTerms.allSatisfy { item in
                if let exactNum = item.exactTurnNumber {
                    return option.turnNumber == exactNum || textHaystack.contains(item.term)
                }
                return plainNumber == item.term || textHaystack.contains(item.term)
            }
        }
        guard !exactNumberTargets.isEmpty else { return matched }
        return matched.sorted { lhs, rhs in
            let lExact = lhs.turnNumber.map(exactNumberTargets.contains) ?? false
            let rExact = rhs.turnNumber.map(exactNumberTargets.contains) ?? false
            if lExact != rExact { return lExact }
            return false
        }
    }
}

// MARK: - Fork Sheet UI

/// Compact macOS sheet for forking a session from any turn straight into a new session's composer.
///
/// - Defaults to the active tip (`Latest`), so `⌘⇧B` → `↩` is a 2-keystroke fork.
/// - `↑` / `↓` selects an earlier turn; typing filters turns; `↩` (or double-click) forks from it.
/// - `Esc` clears an active filter first, then cancels the sheet.
struct PCodeForkSheetView: View {
    let target: PCodeForkTarget
    let onSubmit: (PCodeForkRequest) -> Void
    let onCancel: () -> Void

    @State private var tree: PCodeConversationTree?
    @State private var loaded = false
    @State private var includeInactiveBranches = false
    @State private var suppressFocusBumpOnBranchToggle = false
    @State private var query = ""
    @State private var selectedID: String
    @State private var cachedSnapshot: PCodeForkTurnList.Snapshot
    @State private var focusTrigger = 0
    @State private var workspaceStatus: PCodeForkWorkspaceStatus = .checking
    @Environment(\.colorScheme) private var colorScheme

    init(
        target: PCodeForkTarget,
        onSubmit: @escaping (PCodeForkRequest) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.target = target
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        let placeholder = PCodeForkPointOption.placeholder(for: target)
        _selectedID = State(initialValue: placeholder.id)
        _cachedSnapshot = State(initialValue: PCodeForkTurnList.Snapshot(
            options: [placeholder],
            hasInactiveBranches: false,
            pinnedIsInactive: false
        ))
    }

    private var options: [PCodeForkPointOption] { cachedSnapshot.options }

    private var selectedOption: PCodeForkPointOption? {
        options.first(where: { $0.id == selectedID }) ?? options.first
    }

    private var forkButtonTitle: String {
        guard let opt = selectedOption else { return "Fork" }
        if opt.isLatest { return "Fork" }
        if let n = opt.turnNumber { return "Fork from #\(n)" }
        return "Fork from Point"
    }

    var body: some View {
        let activeSelectionID = selectedOption?.id
        VStack(alignment: .leading, spacing: 11) {
            header
            workspaceNotice
            turnPickerSection(activeSelectionID: activeSelectionID)
            footer
        }
        .padding(16)
        .frame(width: 490)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            PCodeForkWorkspaceProbe.inspect(
                directory: target.directory,
                fallbackDirectory: target.projectPath
            ) { status in
                workspaceStatus = status
            }
            PCodeForkTurnList.load(sessionID: target.sourceSessionID) { loadedTree in
                loaded = true
                tree = loadedTree
                guard let loadedTree else { return }
                let probe = PCodeForkTurnList.snapshot(
                    from: loadedTree,
                    includeInactiveBranches: false,
                    pinnedNodeID: target.turnID
                )
                if probe.pinnedIsInactive && !includeInactiveBranches {
                    suppressFocusBumpOnBranchToggle = true
                    includeInactiveBranches = true
                }
                rebuildSnapshot()
                if let pinned = target.turnID, !pinned.isEmpty,
                   cachedSnapshot.options.contains(where: { $0.id == pinned }) {
                    selectedID = pinned
                } else {
                    reconcileSelection()
                }
            }
        }
        .onChange(of: query) { _ in
            rebuildSnapshot()
            reconcileSelection()
        }
        .onChange(of: includeInactiveBranches) { _ in
            rebuildSnapshot()
            reconcileSelection()
            if suppressFocusBumpOnBranchToggle {
                suppressFocusBumpOnBranchToggle = false
            } else {
                focusTrigger += 1
            }
        }
    }

    private func rebuildSnapshot() {
        guard let tree else {
            cachedSnapshot = PCodeForkTurnList.Snapshot(
                options: [PCodeForkPointOption.placeholder(for: target)],
                hasInactiveBranches: false,
                pinnedIsInactive: false
            )
            return
        }
        let snap = PCodeForkTurnList.snapshot(
            from: tree,
            includeInactiveBranches: includeInactiveBranches,
            pinnedNodeID: target.turnID,
            query: query
        )
        if snap.options.isEmpty && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cachedSnapshot = PCodeForkTurnList.Snapshot(
                options: [PCodeForkPointOption.placeholder(for: target)],
                hasInactiveBranches: snap.hasInactiveBranches,
                pinnedIsInactive: snap.pinnedIsInactive
            )
        } else {
            cachedSnapshot = snap
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("Fork Session")
                    .font(.headline)
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Cancel (Esc)")
            }

            HStack(spacing: 5) {
                Text("Source")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(target.sourceTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var workspaceNotice: some View {
        HStack(alignment: .center, spacing: 7) {
            Image(systemName: workspaceStatus.icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(workspaceStatus.isWarning ? Color.orange : Color.secondary)
            Text(workspaceStatus.message)
                .font(.system(size: 11.5))
                .foregroundStyle(workspaceStatus.isWarning ? Color.primary : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    workspaceStatus.isWarning
                        ? Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.11)
                        : Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    workspaceStatus.isWarning
                        ? Color.orange.opacity(0.35)
                        : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    private func turnPickerSection(activeSelectionID: String?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("Fork from")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if cachedSnapshot.hasInactiveBranches {
                    Toggle("All branches", isOn: $includeInactiveBranches)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            // Keyboard-first search field: handles ↑/↓ selection, ↩ submit, Esc clear/cancel (IME-safe).
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                PCodeForkSearchField(
                    text: $query,
                    focusTrigger: focusTrigger,
                    placeholder: "Filter turns by prompt, response, or #number…",
                    onMoveUp: { moveSelection(delta: -1) },
                    onMoveDown: { moveSelection(delta: 1) },
                    onReturn: { submitSelected() },
                    onEscape: {
                        if !query.isEmpty {
                            query = ""
                        } else {
                            onCancel()
                        }
                    }
                )
                .frame(height: 18)
                if !query.isEmpty {
                    Button {
                        query = ""
                        focusTrigger += 1
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear filter")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12), lineWidth: 1)
            )

            // Turn list
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    if options.isEmpty {
                        VStack(spacing: 4) {
                            Text("No matching turns")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text("Clear the filter to see all turns.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(options) { option in
                                turnRow(option, isSelected: activeSelectionID == option.id)
                                    .id(option.id)
                            }
                        }
                        .padding(4)
                    }
                }
                .frame(height: 210)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(colorScheme == .dark ? 0.6 : 0.85))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.1), lineWidth: 1)
                )
                .onChange(of: selectedID) { id in
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
                .onChange(of: loaded) { _ in
                    DispatchQueue.main.async {
                        proxy.scrollTo(selectedID, anchor: .center)
                    }
                }
            }
        }
    }

    private func turnRow(_ option: PCodeForkPointOption, isSelected: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            turnBadge(option, isSelected: isSelected)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(option.title)
                        .font(.system(size: 12, weight: isSelected || option.isLatest ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if option.isLatest {
                        Text("Latest")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(Color.accentColor.opacity(0.15))
                            )
                    } else if !option.isActiveBranch {
                        Text("Other branch")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(Color.primary.opacity(0.08))
                            )
                    }
                }

                if !option.subtitle.isEmpty || option.toolCount > 0 || option.editCount > 0 {
                    HStack(spacing: 6) {
                        if !option.subtitle.isEmpty {
                            Text(option.subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 4)
                        if option.toolCount > 0 {
                            Label("\(option.toolCount)", systemImage: "wrench")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .labelStyle(.titleAndIcon)
                        }
                        if option.editCount > 0 {
                            Label("\(option.editCount)", systemImage: "doc.badge.plus")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .labelStyle(.titleAndIcon)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.16) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            selectedID = option.id
            submit(option)
        }
        .onTapGesture(count: 1) {
            selectedID = option.id
            focusTrigger += 1
        }
    }

    @ViewBuilder
    private func turnBadge(_ option: PCodeForkPointOption, isSelected: Bool) -> some View {
        if let n = option.turnNumber {
            Text("#\(n)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(minWidth: 26, alignment: .trailing)
                .padding(.top, 1)
        } else if option.kind == .compaction {
            Image(systemName: "arrow.triangle.merge")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 26, alignment: .trailing)
                .padding(.top, 2)
        } else if option.kind == .aside {
            Text("/btw")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.purple)
                .frame(minWidth: 26, alignment: .trailing)
                .padding(.top, 2)
        } else {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(minWidth: 26, alignment: .trailing)
                .padding(.top, 2)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("↑↓ choose turn · ↩ fork · Esc cancel")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)

            Spacer()

            Button("Cancel", action: onCancel)
                .controlSize(.regular)

            Button {
                submitSelected()
            } label: {
                Label(forkButtonTitle, systemImage: "arrow.triangle.branch")
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedOption == nil)
            .help("Create forked session and open it in the composer (↩)")
        }
        .padding(.top, 2)
    }

    private func moveSelection(delta: Int) {
        let list = options
        guard !list.isEmpty else { return }
        let currentIndex = list.firstIndex(where: { $0.id == selectedID }) ?? 0
        let nextIndex = min(max(0, currentIndex + delta), list.count - 1)
        selectedID = list[nextIndex].id
    }

    private func reconcileSelection() {
        if !options.contains(where: { $0.id == selectedID }), let first = options.first {
            selectedID = first.id
        }
    }

    private func submitSelected() {
        guard let option = selectedOption else { return }
        submit(option)
    }

    private func submit(_ option: PCodeForkPointOption) {
        let resolvedTarget = PCodeForkTarget(
            sourceSessionID: target.sourceSessionID,
            sourceTitle: target.sourceTitle,
            directory: target.directory,
            projectPath: target.projectPath,
            turnID: option.turnID,
            turnNumber: option.turnNumber,
            turnPromptExcerpt: option.title
        )
        onSubmit(PCodeForkRequest(
            target: resolvedTarget,
            prompt: "",
            switchToFork: true
        ))
    }
}

/// Auto-focused single-line search field for the Fork sheet using AppKit's IME-safe
/// `control(_:textView:doCommandBy:)` for `↑`, `↓`, `↩`, `Tab`, and `Esc`.
private struct PCodeForkSearchField: NSViewRepresentable {
    @Binding var text: String
    let focusTrigger: Int
    let placeholder: String
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onReturn: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> ForkSearchNSTextField {
        let field = ForkSearchNSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.stringValue = text
        context.coordinator.lastFocusTrigger = focusTrigger
        return field
    }

    func updateNSView(_ nsView: ForkSearchNSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async { [weak nsView] in
                nsView?.focusWithoutSelectingAll()
            }
        }
    }

    final class ForkSearchNSTextField: NSTextField {
        private var didInitialFocus = false

        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !didInitialFocus else { return }
            didInitialFocus = true
            DispatchQueue.main.async { [weak self] in
                self?.focusWithoutSelectingAll()
            }
        }

        func focusWithoutSelectingAll() {
            guard let window, currentEditor() == nil else { return }
            if window.makeFirstResponder(self) {
                let end = stringValue.utf16.count
                currentEditor()?.selectedRange = NSRange(location: end, length: 0)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PCodeForkSearchField
        var lastFocusTrigger = 0

        init(_ parent: PCodeForkSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onReturn()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            case #selector(NSResponder.insertTab(_:)),
                 #selector(NSResponder.insertBacktab(_:)):
                return true
            default:
                return false
            }
        }
    }
}

// MARK: - Fork Sheet Presenter

enum PCodeForkSheetPresenter {
    static let sheetIdentifier = NSUserInterfaceItemIdentifier("PCodeForkSessionSheet")

    /// Sheet window whose `cancelOperation(_:)` still dismisses on `Esc` even if focus leaves the search field.
    private final class ForkSheetWindow: NSWindow {
        var onCancel: (() -> Void)?

        override func cancelOperation(_ sender: Any?) {
            onCancel?()
        }
    }

    @MainActor
    static func present(
        target: PCodeForkTarget,
        in window: NSWindow?,
        ghostty: Ghostty.App?,
        onSubmit: @escaping @MainActor (PCodeForkRequest) -> Void
    ) {
        guard let window else { return }
        if let open = window.attachedSheet,
           open.identifier == sheetIdentifier || open.identifier == PCodeNativeSheetPresenter.sheetIdentifier {
            window.endSheet(open)
        }

        let sheet = ForkSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 420),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        sheet.identifier = sheetIdentifier
        sheet.titlebarAppearsTransparent = true
        sheet.titleVisibility = .hidden
        sheet.isReleasedWhenClosed = false
        if let ghostty {
            sheet.appearance = NSAppearance(
                named: NSColor(ghostty.config.backgroundColor).isLightColor ? .aqua : .darkAqua
            )
        }

        var finished = false
        let dismiss: () -> Void = { [weak window, weak sheet] in
            guard let sheet else { return }
            if let window, window.attachedSheet === sheet {
                window.endSheet(sheet)
            } else {
                sheet.orderOut(nil)
            }
        }
        let cancelOnce: () -> Void = {
            guard !finished else { return }
            finished = true
            dismiss()
        }
        sheet.onCancel = cancelOnce

        let root = PCodeForkSheetView(
            target: target,
            onSubmit: { request in
                guard !finished else { return }
                finished = true
                dismiss()
                onSubmit(request)
            },
            onCancel: cancelOnce
        )
        let host = NSHostingController(rootView: root)
        sheet.contentViewController = host
        let fitting = host.sizeThatFits(in: CGSize(width: 490, height: 520))
        sheet.setContentSize(NSSize(width: 490, height: max(360, ceil(fitting.height))))
        window.beginSheet(sheet)
    }
}

// MARK: - File Menu Item (⌘⇧B)

/// File > Fork Session… (⌘⇧B). Targets this object rather than the responder chain,
/// so it works whichever view has the keyboard.
final class PCodeForkMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeForkMenu()
    static let title = "Fork Session…"

    /// Add the item after Find Session… (or New Session), once.
    func install(in fileMenu: NSMenu) {
        guard !fileMenu.items.contains(where: { $0.action == #selector(forkSession(_:)) }) else { return }
        // ⌘⇧B: free in the app's menus and in Ghostty's default bindings.
        let item = NSMenuItem(title: Self.title, action: #selector(forkSession(_:)), keyEquivalent: "b")
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = self
        let afterSearch = fileMenu.items.firstIndex { $0.title == PCodeSessionSearchMenu.title }
        let afterNew = fileMenu.items.firstIndex { $0.action == Selector(("newTab:")) }
        let insertAt = (afterSearch ?? afterNew).map { $0 + 1 } ?? fileMenu.items.count
        fileMenu.insertItem(item, at: insertAt)
    }

    private var workspace: PCodeWorkspace? { PCodeWorkspaceController.existing?.workspace }

    @objc func forkSession(_ sender: Any?) {
        MainActor.assumeIsolated {
            workspace?.presentForkSheetForSelectedPane()
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let pane = workspace?.selectedPane else { return false }
        return pane.sessionID != nil
    }
}
