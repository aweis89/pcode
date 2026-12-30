import Combine
import Foundation

/// Per-session store for file diffs across Session, Branch, and Single Edit scopes.
@MainActor
final class SessionChangesStore: ObservableObject {
    typealias HunkParser = @Sendable (String) -> [DiffHunk]

    /// What the session's edit tools reported. `files(for: .session)` has its shell edits too.
    @Published private(set) var sessionFiles: [FileDiff] = [] {
        didSet { sessionScopeFiles = nil }
    }
    /// What pcode recorded from Git of the session's worktrees, as the title counts it.
    @Published private(set) var recorded: RecordedChanges? {
        didSet { sessionScopeFiles = nil }
    }
    /// The patches of `recorded`'s files by absolute path, read while the Files tab shows them.
    @Published private var recordedPatches: [String: FileDiff] = [:] {
        didSet { sessionScopeFiles = nil }
    }
    /// When the edits so far were replayed. They carry that time, not the one they were made at.
    private var replayedAt = Date.distantPast
    private(set) var isTurnRunning = false {
        didSet { sessionScopeFiles = nil }
    }
    /// `files(for: .session)`, kept until one of its inputs changes.
    private var sessionScopeFiles: [FileDiff]?
    /// Append-only chronological stream of individual edits (oldest → newest) for live `Stream` mode.
    @Published private(set) var sessionStreamEdits: [FileDiff] = []
    /// Uncommitted changes (`HEAD` against the working tree), fetched alongside `branchFiles`.
    @Published private(set) var workingTreeFiles: [FileDiff] = []
    /// Changes since the merge base with the base branch, including uncommitted ones.
    @Published private(set) var branchFiles: [FileDiff] = []
    /// Display paths with uncommitted changes, updated before `workingTreeFiles` publishes.
    private(set) var uncommittedPaths: Set<String> = []
    @Published private(set) var isLoadingGit: Bool = false
    @Published private(set) var hasLoadedGit: Bool = false
    @Published private(set) var gitError: String? = nil
    @Published private(set) var hasGitRepo: Bool = false
    @Published private(set) var baseBranchName: String? = nil

    /// The commit last opened by its hash, for `DiffScope.commit`.
    struct CommitChanges: Equatable {
        let hash: String
        let summary: CommitSummary?
        let result: GitDiffResult
    }
    @Published private(set) var commit: CommitChanges?

    private(set) var sessionDirectory: String? {
        didSet { sessionScopeFiles = nil }
    }
    private(set) var activeScope: DiffScope = .session

    private let parseHunks: HunkParser
    private let gitProvider: GitDiffProvider
    private let gitDebounceNanoseconds: UInt64
    /// How long a finished turn's edits stand in for its record: pcode saves that in the
    /// background, and `WorkWatch.followRecord` reads it within two seconds.
    private let recordSettleNanoseconds: UInt64
    private var recordSettleTask: Task<Void, Never>?

    private struct PreviewEntry {
        let callID: String
        /// As the host sent it, so a workspace change can resolve it again.
        let rawPath: String
        var path: String
        var absolutePath: String?
        let text: String
        let receivedAt: Date
        let sequence: Int
        /// Re-keyed under the tool call now running it; only that call's outcome removes it.
        var isHandedOff = false
    }

    private struct CompletedEditEntry {
        let callID: String
        let parentCallID: String
        /// As the host sent it, so a workspace change can resolve it again.
        let rawPath: String
        var path: String
        var absolutePath: String?
        let operation: String
        let kind: FileChangeKind
        let patch: String
        let added: Int
        let removed: Int
        let truncated: Bool
        /// `nil` while `defersHunkParsing` is enabled (Inspector closed); populated lazily when opened.
        var hunks: [DiffHunk]?
        let completedAt: Date
        let sequence: Int
    }

    private struct FileBucket {
        var path: String
        var absolutePath: String?
        var completedEdits: [CompletedEditEntry] = []
        var activePreviews: [String: PreviewEntry] = [:]
        var lastModifiedAt: Date
        var lastSequence: Int
    }

    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var debounceTask: Task<Void, Never>?
        private var debounceToken: UInt64 = 0
        private var cancelRefresh: (@Sendable () -> Void)?

        var hasPendingDebounce: Bool {
            lock.lock()
            let pending = debounceTask != nil
            lock.unlock()
            return pending
        }

        func beginDebounce(_ makeTask: (UInt64) -> Task<Void, Never>) {
            lock.lock()
            let old = debounceTask
            debounceToken &+= 1
            let token = debounceToken
            debounceTask = makeTask(token)
            lock.unlock()
            old?.cancel()
        }

        func replaceDebounce(_ task: Task<Void, Never>?) {
            lock.lock()
            let old = debounceTask
            debounceToken &+= 1
            debounceTask = task
            lock.unlock()
            old?.cancel()
        }

        func clearDebounce(ifMatching token: UInt64) {
            lock.lock()
            if debounceToken == token {
                debounceTask = nil
            }
            lock.unlock()
        }

        func replaceRefresh(_ cancel: (@Sendable () -> Void)?) {
            lock.lock()
            let old = cancelRefresh
            cancelRefresh = cancel
            lock.unlock()
            old?()
        }

        func cancelAll() {
            lock.lock()
            let oldDebounce = debounceTask
            let oldRefresh = cancelRefresh
            debounceToken &+= 1
            debounceTask = nil
            cancelRefresh = nil
            lock.unlock()
            oldDebounce?.cancel()
            oldRefresh?()
        }
    }

    private var bucketsByPath: [String: FileBucket] = [:]
    private var singleEditsByCallID: [String: FileDiff] = [:]
    private var previewPathByCallID: [String: String] = [:]
    private var normalizedPathByRawPath: [String: (displayPath: String, absolutePath: String?)] = [:]
    private var sequence: Int = 0
    private struct PendingToolEdit {
        let name: String
        let parentCallID: String
        let detail: String
        let arguments: String
    }

    private var pendingToolEditsByCallID: [String: PendingToolEdit] = [:]
    private var completedEditCallIDs: Set<String> = []
    private var syntheticEditCounter: Int = 0
    private var gitRefreshGeneration: Int = 0
    private let tasks = TaskBox()
    /// When true (Inspector closed), skips `parseHunks` and hunk uniquification during event
    /// replay while still maintaining exact file paths and `+added / -removed` stats.
    private(set) var defersHunkParsing: Bool = false
    /// True when `sessionFiles` / `sessionStreamEdits` were last built while hunk parsing was deferred.
    private var sessionFilesHaveDeferredHunks: Bool = false

    init(
        sessionDirectory: String? = nil,
        parseHunks: @escaping HunkParser = { DiffParser.parseHunks($0) },
        gitProvider: GitDiffProvider? = nil,
        gitDebounceNanoseconds: UInt64 = 300_000_000,
        recordSettleNanoseconds: UInt64 = 8_000_000_000
    ) {
        self.sessionDirectory = sessionDirectory
        self.parseHunks = parseHunks
        self.gitProvider = gitProvider ?? GitDiffProvider(parseHunks: parseHunks)
        self.gitDebounceNanoseconds = gitDebounceNanoseconds
        self.recordSettleNanoseconds = recordSettleNanoseconds
    }

    deinit {
        tasks.cancelAll()
        recordSettleTask?.cancel()
    }

    // MARK: - Configuration

    private func setWorkingTreeFiles(_ files: [FileDiff]) {
        uncommittedPaths = Set(files.map(\.path))
        workingTreeFiles = files
    }

    /// Follow the session to another workspace: git state is refetched there, and edits
    /// already recorded resolve against it, as they would on a history replay.
    func setSessionDirectory(_ directory: String?) {
        guard sessionDirectory != directory else { return }
        sessionDirectory = directory
        normalizedPathByRawPath.removeAll()
        relocateSessionEdits()
        tasks.cancelAll()
        gitRefreshGeneration += 1
        isLoadingGit = false
        hasLoadedGit = false
        hasGitRepo = false
        setWorkingTreeFiles([])
        branchFiles = []
        commit = nil
        baseBranchName = nil
        gitError = nil
        if activeScope == .branch {
            scheduleGitRefresh(for: activeScope, immediate: true)
        }
    }

    func setDefersHunkParsing(_ deferParsing: Bool) {
        guard defersHunkParsing != deferParsing else { return }
        defersHunkParsing = deferParsing
        if !deferParsing {
            ensureHunksParsed()
        }
    }

    func ensureHunksParsed() {
        var didParseAny = false
        for path in Array(bucketsByPath.keys) {
            guard var bucket = bucketsByPath[path] else { continue }
            var bucketChanged = false
            for idx in bucket.completedEdits.indices {
                if bucket.completedEdits[idx].hunks == nil {
                    let edit = bucket.completedEdits[idx]
                    let parsed = parseHunks(edit.patch)
                    bucket.completedEdits[idx].hunks = parsed
                    if let existingSingle = singleEditsByCallID[edit.callID] {
                        singleEditsByCallID[edit.callID] = FileDiff(
                            id: existingSingle.id,
                            path: existingSingle.path,
                            absolutePath: existingSingle.absolutePath,
                            kind: existingSingle.kind,
                            added: existingSingle.added,
                            removed: existingSingle.removed,
                            hunks: parsed,
                            rawPatch: existingSingle.rawPatch,
                            lastModifiedAt: existingSingle.lastModifiedAt,
                            editCount: existingSingle.editCount,
                            isStreaming: existingSingle.isStreaming,
                            truncated: existingSingle.truncated,
                            callIDs: existingSingle.callIDs)
                    }
                    bucketChanged = true
                    didParseAny = true
                }
            }
            if bucketChanged {
                bucketsByPath[path] = bucket
            }
        }
        if didParseAny || sessionFilesHaveDeferredHunks {
            rebuildSessionFiles()
        }
    }

    func setActiveScope(_ scope: DiffScope, triggerRefresh: Bool = true) {
        let wasActive = activeScope == scope
        activeScope = scope
        if triggerRefresh && scope == .branch {
            if !wasActive {
                scheduleGitRefresh(for: scope, immediate: !hasLoadedGit)
            } else if !hasLoadedGit && !isLoadingGit && !tasks.hasPendingDebounce {
                scheduleGitRefresh(for: scope, immediate: true)
            }
        }
    }

    // MARK: - Event ingestion

    private var rebuildBatchDepth = 0
    private var rebuildPending = false

    /// Apply a burst of live events (a host's catch-up on connect) with one rebuild of
    /// `sessionFiles` at the end instead of one per edit.
    func coalescingRebuilds(_ body: () -> Void) {
        rebuildBatchDepth += 1
        defer {
            rebuildBatchDepth -= 1
            if rebuildBatchDepth == 0, rebuildPending {
                rebuildPending = false
                rebuildSessionFiles()
            }
        }
        body()
    }

    // A composer can report a new ID before the transcript replaces the old files.
    private(set) var editSessionID: String?

    func apply(_ event: HostEvent, now: Date = Date(), sessionID: String? = nil) {
        switch event {
        case .history, .conversationReset: editSessionID = sessionID
        default: if editSessionID == nil { editSessionID = sessionID }
        }
        applyInternal(event, now: now, replayingHistory: false)
    }

    private func applyInternal(_ event: HostEvent, now: Date, replayingHistory: Bool) {
        switch event {
        case .toolStarted(let callID, let parentCallID, let name, let detail, _, _, let arguments, _, _, _, _, _, _, _):
            if !callID.isEmpty, Self.isSynthesizableEditTool(name) {
                pendingToolEditsByCallID[callID] = PendingToolEdit(
                    name: name,
                    parentCallID: parentCallID,
                    detail: detail,
                    arguments: arguments
                )
            }

        case .editPreview(let callID, let path, let text, let kind, let successor):
            handleEditPreview(callID: callID, path: path, text: text, kind: kind, successor: successor, now: now)
            if !replayingHistory {
                rebuildSessionFiles()
            }

        case .editCompleted(
            let callID,
            let parentCallID,
            let path,
            let operation,
            let patch,
            let added,
            let removed,
            let truncated
        ):
            if !callID.isEmpty {
                completedEditCallIDs.insert(callID)
                pendingToolEditsByCallID.removeValue(forKey: callID)
            }
            handleEditCompleted(
                callID: callID,
                parentCallID: parentCallID,
                path: path,
                operation: operation,
                patch: patch,
                added: added,
                removed: removed,
                truncated: truncated,
                now: now
            )
            if !replayingHistory {
                rebuildSessionFiles()
            }

        case .history(let events):
            resetSessionState()
            replayedAt = now
            for historicalEvent in events {
                applyInternal(historicalEvent, now: now, replayingHistory: true)
            }
            settleStreamingPreviews()
            rebuildSessionFiles()

        case .conversationReset:
            resetSessionState()
            rebuildSessionFiles()

        case .toolSummary(let callID, let parentCallID, let name, let detail, _, let failed, _, _, let result, _, _, _, _, _, _, _, _, _):
            if !callID.isEmpty,
               let pending = pendingToolEditsByCallID.removeValue(forKey: callID),
               !failed,
               !completedEditCallIDs.contains(callID),
               let synth = Self.synthesizeEditFromToolCall(
                   name: name.isEmpty ? pending.name : name,
                   detail: detail.isEmpty ? pending.detail : detail,
                   argumentsJSON: pending.arguments,
                   resultText: result
               )
            {
                completedEditCallIDs.insert(callID)
                handleEditCompleted(
                    callID: callID,
                    parentCallID: parentCallID.isEmpty ? pending.parentCallID : parentCallID,
                    path: synth.path,
                    operation: synth.operation,
                    patch: synth.patch,
                    added: synth.added,
                    removed: synth.removed,
                    truncated: synth.truncated,
                    now: now
                )
                if !replayingHistory {
                    rebuildSessionFiles()
                }
            } else if previewPathByCallID[callID] != nil {
                // Any edit this call made has landed by its summary, so a preview still
                // handed off to it (the call failed, or succeeded without editing) is done.
                removePreview(callID: callID)
                if !replayingHistory {
                    rebuildSessionFiles()
                }
            }
            if !replayingHistory && activeScope == .branch {
                scheduleGitRefresh(for: activeScope)
            }

        case .turnEnded:
            let settled = settleStreamingPreviews()
            if settled && !replayingHistory {
                rebuildSessionFiles()
            }
            if !replayingHistory && activeScope == .branch {
                scheduleGitRefresh(for: activeScope)
            }

        default:
            break
        }
    }

    // MARK: - Queries

    func files(for scope: DiffScope, uncommittedOnly: Bool = false) -> [FileDiff] {
        switch scope {
        case .session:
            if let sessionScopeFiles { return sessionScopeFiles }
            let files = buildSessionScopeFiles()
            sessionScopeFiles = files
            return files
        case .branch:
            return uncommittedOnly ? workingTreeFiles : branchFiles
        case .singleEdit(let callID):
            if let edit = singleEdit(for: callID) {
                return [edit]
            }
            return []
        case .commit(let hash):
            return commit?.hash == hash ? commit?.result.files ?? [] : []
        }
    }

    /// The session's changes as its title counts them: Git's record of its worktree, with the
    /// files shell commands changed, and its edits elsewhere. A file edited since the record
    /// was saved shows that edit until the next one.
    private func buildSessionScopeFiles() -> [FileDiff] {
        guard let recorded, let directory = sessionDirectory else { return sessionFiles }
        let edits = Dictionary(
            sessionFiles.map { ($0.resolvedPath(in: directory), $0) }, uniquingKeysWith: { _, last in last })
        let countedUntil = max(recorded.savedAt, replayedAt)
        let others = recorded.unrecorded(sessionFiles, in: directory, isRunning: isTurnRunning)
        // Edited in the main checkout too, besides what a worktree that is gone did to it.
        let separate = Set(others.map { $0.resolvedPath(in: directory) })
        let files = recorded.rows.map { file in
            let absolutePath = file.absolutePath
            let isSeparate = separate.contains(absolutePath)
            let edit = isSeparate ? nil : edits[absolutePath]
            let patch = recordedPatches[absolutePath]
            if let edit, patch == nil || (isTurnRunning && (edit.isStreaming || edit.lastModifiedAt > countedUntil)) {
                return edit
            }
            return FileDiff(
                id: isSeparate ? RecordedChanges.idPrefix + absolutePath : nil,
                path: normalizedPath(for: absolutePath).displayPath, absolutePath: absolutePath,
                kind: file.kind,
                added: patch?.added ?? file.added, removed: patch?.removed ?? file.removed,
                hunks: patch?.hunks ?? [], rawPatch: patch?.rawPatch ?? "",
                lastModifiedAt: edit?.lastModifiedAt ?? patch?.lastModifiedAt ?? .distantPast,
                editCount: edit?.editCount ?? 1, callIDs: edit?.callIDs ?? [])
        }
        return files + others
    }

    /// Follow the record the title reads, so the two count the same files.
    func setRecordedChanges(_ latest: RecordedChanges?, isRunning: Bool) {
        if isRunning {
            recordSettleTask?.cancel()
            recordSettleTask = nil
            if !isTurnRunning {
                objectWillChange.send()
                isTurnRunning = true
            }
        } else if isTurnRunning, recordSettleTask == nil {
            recordSettleTask = Task { [weak self, recordSettleNanoseconds] in
                try? await Task.sleep(nanoseconds: recordSettleNanoseconds)
                guard !Task.isCancelled, let self else { return }
                self.recordSettleTask = nil
                self.objectWillChange.send()
                self.isTurnRunning = false
            }
        }
        guard latest != recorded else { return }
        if latest?.worktrees.map(\.root) != recorded?.worktrees.map(\.root) { recordedPatches = [:] }
        recorded = latest
    }

    func loadRecordedPatches() async {
        guard let recorded else { return }
        guard let patches = await gitProvider.recordedPatches(of: recorded),
              !Task.isCancelled, recorded == self.recorded, patches != recordedPatches else { return }
        recordedPatches = patches
    }

    func singleEdit(for callID: String) -> FileDiff? {
        if let completed = singleEditsByCallID[callID] {
            if defersHunkParsing,
               var bucket = bucketsByPath[completed.path],
               let idx = bucket.completedEdits.firstIndex(where: { $0.callID == callID }),
               bucket.completedEdits[idx].hunks == nil
            {
                let parsed = parseHunks(completed.rawPatch)
                bucket.completedEdits[idx].hunks = parsed
                bucketsByPath[completed.path] = bucket
                let hydrated = FileDiff(
                    id: completed.id,
                    path: completed.path,
                    absolutePath: completed.absolutePath,
                    kind: completed.kind,
                    added: completed.added,
                    removed: completed.removed,
                    hunks: parsed,
                    rawPatch: completed.rawPatch,
                    lastModifiedAt: completed.lastModifiedAt,
                    editCount: completed.editCount,
                    isStreaming: completed.isStreaming,
                    truncated: completed.truncated,
                    callIDs: completed.callIDs)
                singleEditsByCallID[callID] = hydrated
                return hydrated
            }
            return completed
        }
        if let previewPath = previewPathByCallID[callID],
           let preview = bucketsByPath[previewPath]?.activePreviews[callID]
        {
            return makePreviewOnlyDiff(from: preview)
        }
        return nil
    }

    var sessionStats: (added: Int, removed: Int) {
        totalStats(for: .session)
    }

    func totalStats(
        for scope: DiffScope = .session, uncommittedOnly: Bool = false
    ) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for file in files(for: scope, uncommittedOnly: uncommittedOnly) {
            added += file.added
            removed += file.removed
        }
        return (added, removed)
    }

    // MARK: - Async Git Refresh

    func cancelPendingGitRefresh() {
        gitRefreshGeneration += 1
        tasks.cancelAll()
        isLoadingGit = false
    }

    func scheduleGitRefresh(for scope: DiffScope? = nil, immediate: Bool = false) {
        let targetScope = scope ?? activeScope
        guard targetScope == .branch else { return }

        let delay = immediate ? 0 : gitDebounceNanoseconds
        tasks.beginDebounce { token in
            Task { [weak self] in
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard !Task.isCancelled, let self else { return }
                self.tasks.clearDebounce(ifMatching: token)
                await self.refreshGit(for: targetScope, cancelPendingDebounce: false)
            }
        }
    }

    /// Read a commit's changes, unless they are already here: a commit never changes.
    func loadCommit(_ hash: String) async {
        guard let directory = sessionDirectory, commit?.hash != hash || commit?.result.error != nil else { return }
        async let summary = gitProvider.commitSummary(hash, in: directory)
        async let result = gitProvider.fetchCommit(hash, in: directory)
        let loaded = CommitChanges(hash: hash, summary: await summary, result: await result)
        guard !Task.isCancelled, sessionDirectory == directory else { return }
        commit = loaded
    }

    func refreshGit(for scope: DiffScope? = nil) async {
        await refreshGit(for: scope, cancelPendingDebounce: true)
    }

    private func refreshGit(for scope: DiffScope?, cancelPendingDebounce: Bool) async {
        let targetScope = scope ?? activeScope
        guard targetScope == .branch else { return }
        guard !Task.isCancelled else { return }

        if cancelPendingDebounce {
            tasks.replaceDebounce(nil)
        }

        guard let directory = sessionDirectory, !directory.isEmpty else {
            hasLoadedGit = true
            hasGitRepo = false
            gitError = nil
            setWorkingTreeFiles([])
            branchFiles = []
            baseBranchName = nil
            isLoadingGit = false
            return
        }

        gitRefreshGeneration += 1
        let generation = gitRefreshGeneration
        isLoadingGit = true

        let provider = gitProvider
        // Both diffs every time: the working tree marks the branch list's uncommitted rows
        // and is the list itself under "Uncommitted only", so the toggle never waits on git.
        let work = Task<(branch: GitDiffResult, workingTree: GitDiffResult)?, Never> {
            async let branch = provider.fetchBranchDiff(in: directory)
            async let workingTree = provider.fetchWorkingTree(in: directory)
            let results = await (branch: branch, workingTree: workingTree)
            return Task.isCancelled ? nil : results
        }
        tasks.replaceRefresh { work.cancel() }

        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }

        guard generation == gitRefreshGeneration else {
            return
        }

        isLoadingGit = false

        guard !Task.isCancelled, let result else {
            return
        }

        hasLoadedGit = true
        hasGitRepo = result.branch.hasGitRepo
        gitError = result.branch.error ?? result.workingTree.error

        if !result.branch.hasGitRepo {
            setWorkingTreeFiles([])
            branchFiles = []
            baseBranchName = nil
            return
        }

        setWorkingTreeFiles(result.workingTree.files)
        branchFiles = result.branch.files
        baseBranchName = result.branch.baseBranchName
    }

    // MARK: - Session folding internals

    private func resetSessionState() {
        bucketsByPath.removeAll()
        singleEditsByCallID.removeAll()
        previewPathByCallID.removeAll()
        normalizedPathByRawPath.removeAll()
        pendingToolEditsByCallID.removeAll()
        completedEditCallIDs.removeAll()
        sequence = 0
        syntheticEditCounter = 0
    }

    private struct SynthesizedEdit {
        let path: String
        let operation: String
        let patch: String
        let added: Int
        let removed: Int
        let truncated: Bool
    }

    nonisolated static func isSynthesizableEditTool(_ name: String) -> Bool {
        switch name.lowercased() {
        case "edit_file", "write_file", "edit", "write":
            return true
        default:
            return false
        }
    }

    /// Synthesizes a unified diff from `edit_file` / `write_file` `ToolStarted.arguments` JSON
    /// for backends (such as Antigravity) that record `ToolStarted`/`ToolSummary` without emitting
    /// `EditCompleted` events.
    private static func synthesizeEditFromToolCall(
        name: String,
        detail: String,
        argumentsJSON: String,
        resultText: String?
    ) -> SynthesizedEdit? {
        guard !argumentsJSON.isEmpty,
              let data = argumentsJSON.data(using: .utf8),
              let rawObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        var lowerMap: [String: Any] = [:]
        lowerMap.reserveCapacity(rawObj.count)
        for (k, v) in rawObj {
            lowerMap[k.lowercased()] = v
        }

        func str(_ keys: String...) -> String? {
            for key in keys {
                if let value = lowerMap[key] as? String {
                    return value
                }
            }
            return nil
        }

        let path = (str("path", "file_path", "target_file") ?? detail)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }

        let loweredName = name.lowercased()
        if loweredName == "write_file" || loweredName == "write" {
            guard let content = str("content", "contents", "text") else { return nil }
            let isAppend = (lowerMap["append"] as? Bool) == true
            let isOverwrite = (lowerMap["overwrite"] as? Bool) == true
            let operation = (isAppend || isOverwrite) ? "edit" : "write"
            let lines = splitLines(content)
            let maxLines = 400
            let truncated = lines.count > maxLines
            let shown = truncated ? Array(lines.prefix(maxLines)) : lines
            var patchLines: [String] = ["@@ -0,0 +1,\(shown.count) @@"]
            patchLines.reserveCapacity(shown.count + 1)
            for line in shown {
                patchLines.append("+" + line)
            }
            return SynthesizedEdit(
                path: path,
                operation: operation,
                patch: patchLines.joined(separator: "\n"),
                added: lines.count,
                removed: 0,
                truncated: truncated
            )
        }

        // `edit_file` / `edit`
        let target = str("target", "old_string", "old_text") ?? ""
        let replacement = str("replacement", "new_string", "new_text") ?? ""
        guard !target.isEmpty || !replacement.isEmpty else { return nil }

        let oldLines = splitLines(target)
        let newLines = splitLines(replacement)
        let startLine = parseStartingLine(from: resultText) ?? 1

        var prefix = 0
        while prefix < oldLines.count && prefix < newLines.count && oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (oldLines.count - prefix)
                && suffix < (newLines.count - prefix)
                && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix]
        {
            suffix += 1
        }

        let context = 3
        let ctxBefore = min(prefix, context)
        let ctxAfter = min(suffix, context)
        let hunkStartIdx = prefix - ctxBefore
        let oldChangedCount = oldLines.count - prefix - suffix
        let newChangedCount = newLines.count - prefix - suffix
        let oldHunkCount = ctxBefore + oldChangedCount + ctxAfter
        let newHunkCount = ctxBefore + newChangedCount + ctxAfter
        let hunkStartLine = max(1, startLine + hunkStartIdx)

        var patchLines: [String] = ["@@ -\(hunkStartLine),\(oldHunkCount) +\(hunkStartLine),\(newHunkCount) @@"]
        if ctxBefore > 0 {
            for i in hunkStartIdx..<prefix {
                patchLines.append(" " + oldLines[i])
            }
        }
        if oldChangedCount > 0 {
            for i in prefix..<(oldLines.count - suffix) {
                patchLines.append("-" + oldLines[i])
            }
        }
        if newChangedCount > 0 {
            for i in prefix..<(newLines.count - suffix) {
                patchLines.append("+" + newLines[i])
            }
        }
        if ctxAfter > 0 {
            let afterStart = oldLines.count - suffix
            for i in afterStart..<(afterStart + ctxAfter) {
                patchLines.append(" " + oldLines[i])
            }
        }

        return SynthesizedEdit(
            path: path,
            operation: "edit",
            patch: patchLines.joined(separator: "\n"),
            added: newChangedCount,
            removed: oldChangedCount,
            truncated: false
        )
    }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" && lines.count > 1 {
            lines.removeLast()
        }
        return lines
    }

    private static func parseStartingLine(from resultText: String?) -> Int? {
        guard let resultText, !resultText.isEmpty,
              let range = resultText.range(of: "starting at line ")
        else { return nil }
        let tail = resultText[range.upperBound...]
        let digits = tail.prefix { $0.isNumber }
        return Int(digits)
    }

    private func normalizedPath(for rawPath: String) -> (displayPath: String, absolutePath: String?) {
        if let cached = normalizedPathByRawPath[rawPath] {
            return cached
        }
        let normalized = PathNormalizer.normalize(rawPath: rawPath, sessionDirectory: sessionDirectory)
        normalizedPathByRawPath[rawPath] = normalized
        return normalized
    }

    private func handleEditPreview(
        callID: String,
        path: String,
        text: String,
        kind: String,
        successor: String = "",
        now: Date
    ) {
        guard !callID.isEmpty else { return }

        // Empty path clears a streaming preview for this callID, unless its tool call is
        // starting (`successor`): then the preview waits under that call for its finished
        // edit to replace it in place, instead of vanishing and reappearing at the end.
        if path.isEmpty {
            if successor.isEmpty || !handOffPreview(callID: callID, to: successor) {
                removePreview(callID: callID)
            }
            return
        }

        // Ignore non-file previews such as `run_code` / `run_workflow` snippets (`kind == "code"`).
        guard kind == "edit" else { return }

        let normalized = normalizedPath(for: path)
        guard !normalized.displayPath.isEmpty else { return }

        if let previousPath = previewPathByCallID[callID], previousPath != normalized.displayPath {
            removePreview(callID: callID)
        }

        // Avoid creating an empty preview-only entry before the first diff line arrives.
        if text.isEmpty {
            guard let existing = bucketsByPath[normalized.displayPath], !existing.completedEdits.isEmpty else {
                return
            }
        }

        sequence += 1
        let preview = PreviewEntry(
            callID: callID,
            rawPath: path,
            path: normalized.displayPath,
            absolutePath: normalized.absolutePath,
            text: text,
            receivedAt: now,
            sequence: sequence
        )

        var bucket = bucketsByPath[normalized.displayPath] ?? FileBucket(
            path: normalized.displayPath,
            absolutePath: normalized.absolutePath,
            lastModifiedAt: now,
            lastSequence: sequence
        )
        if let abs = normalized.absolutePath {
            bucket.absolutePath = abs
        }
        bucket.activePreviews[callID] = preview
        bucket.lastModifiedAt = now
        bucket.lastSequence = sequence
        bucketsByPath[normalized.displayPath] = bucket
        previewPathByCallID[callID] = normalized.displayPath
    }

    private func handleEditCompleted(
        callID: String,
        parentCallID: String,
        path: String,
        operation: String,
        patch: String,
        added: Int,
        removed: Int,
        truncated: Bool,
        now: Date
    ) {
        guard !path.isEmpty else { return }

        let normalized = normalizedPath(for: path)
        guard !normalized.displayPath.isEmpty else { return }

        let effectiveCallID: String
        if callID.isEmpty {
            syntheticEditCounter += 1
            effectiveCallID = "edit-\(syntheticEditCounter)"
        } else {
            effectiveCallID = callID
        }

        // A preview handed off to this call keeps its place in the stream.
        let previewSequence = previewPathByCallID[effectiveCallID]
            .flatMap { bucketsByPath[$0]?.activePreviews[effectiveCallID]?.sequence }

        // Clear any matching preview by callID, plus any active preview on the same file
        // (runtime streaming previews use synthetic `edit-preview:<index>` IDs).
        removePreview(callID: effectiveCallID)
        clearPreviews(forPath: normalized.displayPath)

        sequence += 1
        let parsedHunks: [DiffHunk]? = defersHunkParsing ? nil : parseHunks(patch)
        let changeKind = FileChangeKind(operation: operation)

        let entry = CompletedEditEntry(
            callID: effectiveCallID,
            parentCallID: parentCallID,
            rawPath: path,
            path: normalized.displayPath,
            absolutePath: normalized.absolutePath,
            operation: operation,
            kind: changeKind,
            patch: patch,
            added: added,
            removed: removed,
            truncated: truncated,
            hunks: parsedHunks,
            completedAt: now,
            sequence: previewSequence ?? sequence
        )

        let singleDiff = FileDiff(
            id: effectiveCallID,
            path: normalized.displayPath,
            absolutePath: normalized.absolutePath,
            kind: changeKind,
            added: added,
            removed: removed,
            hunks: parsedHunks ?? [],
            rawPatch: patch,
            lastModifiedAt: now,
            editCount: 1,
            isStreaming: false,
            truncated: truncated,
            callIDs: [effectiveCallID]
        )
        singleEditsByCallID[effectiveCallID] = singleDiff

        var bucket = bucketsByPath[normalized.displayPath] ?? FileBucket(
            path: normalized.displayPath,
            absolutePath: normalized.absolutePath,
            lastModifiedAt: now,
            lastSequence: sequence
        )
        if let abs = normalized.absolutePath {
            bucket.absolutePath = abs
        }

        if let existingIndex = bucket.completedEdits.firstIndex(where: { $0.callID == effectiveCallID }) {
            bucket.completedEdits[existingIndex] = entry
        } else {
            bucket.completedEdits.append(entry)
        }
        bucket.lastModifiedAt = now
        bucket.lastSequence = sequence
        bucketsByPath[normalized.displayPath] = bucket
    }

    /// Resolve every recorded edit and preview against the current `sessionDirectory`. The
    /// transcript can replay before the host reports its workspace.
    private func relocateSessionEdits() {
        guard !bucketsByPath.isEmpty else { return }
        let previous = bucketsByPath.values.sorted { $0.lastSequence < $1.lastSequence }
        bucketsByPath.removeAll()
        for old in previous {
            func update(rawPath: String, at date: Date, sequence: Int, _ body: (inout FileBucket) -> Void) {
                let (path, absolutePath) = normalizedPath(for: rawPath)
                var bucket = bucketsByPath[path] ?? FileBucket(
                    path: path, absolutePath: absolutePath,
                    lastModifiedAt: date, lastSequence: sequence)
                bucket.lastModifiedAt = max(bucket.lastModifiedAt, date)
                bucket.lastSequence = max(bucket.lastSequence, sequence)
                body(&bucket)
                bucketsByPath[path] = bucket
            }
            for var edit in old.completedEdits {
                update(rawPath: edit.rawPath, at: edit.completedAt, sequence: edit.sequence) { bucket in
                    edit.path = bucket.path
                    edit.absolutePath = bucket.absolutePath
                    bucket.completedEdits.append(edit)
                }
                if let single = singleEditsByCallID[edit.callID] {
                    singleEditsByCallID[edit.callID] = FileDiff(
                        id: single.id, path: edit.path, absolutePath: edit.absolutePath,
                        kind: single.kind, added: single.added, removed: single.removed,
                        hunks: single.hunks, rawPatch: single.rawPatch,
                        lastModifiedAt: single.lastModifiedAt, editCount: single.editCount,
                        isStreaming: single.isStreaming, truncated: single.truncated,
                        callIDs: single.callIDs)
                }
            }
            for var preview in old.activePreviews.values {
                update(rawPath: preview.rawPath, at: preview.receivedAt, sequence: preview.sequence) { bucket in
                    preview.path = bucket.path
                    preview.absolutePath = bucket.absolutePath
                    bucket.activePreviews[preview.callID] = preview
                }
                previewPathByCallID[preview.callID] = preview.path
            }
        }
        // Two old paths can now name one file.
        for path in Array(bucketsByPath.keys) {
            bucketsByPath[path]?.completedEdits.sort { $0.sequence < $1.sequence }
        }
        rebuildSessionFiles()
    }

    /// Re-key the preview `callID` under the tool call that now runs it, keeping its place.
    private func handOffPreview(callID: String, to successor: String) -> Bool {
        guard let path = previewPathByCallID[callID], bucketsByPath[path]?.activePreviews[callID] != nil else {
            return false
        }
        if successor != callID {
            removePreview(callID: successor)
        }
        guard var bucket = bucketsByPath[path],
              let preview = bucket.activePreviews.removeValue(forKey: callID) else { return false }
        previewPathByCallID.removeValue(forKey: callID)
        bucket.activePreviews[successor] = PreviewEntry(
            callID: successor,
            rawPath: preview.rawPath,
            path: preview.path,
            absolutePath: preview.absolutePath,
            text: preview.text,
            receivedAt: preview.receivedAt,
            sequence: preview.sequence,
            isHandedOff: true
        )
        bucketsByPath[path] = bucket
        previewPathByCallID[successor] = path
        return true
    }

    private func removePreview(callID: String) {
        guard let oldPath = previewPathByCallID.removeValue(forKey: callID) else { return }
        guard var bucket = bucketsByPath[oldPath] else { return }
        bucket.activePreviews.removeValue(forKey: callID)
        if bucket.completedEdits.isEmpty && bucket.activePreviews.isEmpty {
            bucketsByPath.removeValue(forKey: oldPath)
        } else {
            bucketsByPath[oldPath] = bucket
        }
    }

    /// Drop the file's anonymous previews; ones handed off to another running call stay
    /// until that call finishes, so they keep their place in the stream.
    private func clearPreviews(forPath path: String) {
        guard var bucket = bucketsByPath[path], !bucket.activePreviews.isEmpty else { return }
        for (previewCallID, preview) in bucket.activePreviews where !preview.isHandedOff {
            previewPathByCallID.removeValue(forKey: previewCallID)
            bucket.activePreviews.removeValue(forKey: previewCallID)
        }
        if bucket.completedEdits.isEmpty && bucket.activePreviews.isEmpty {
            bucketsByPath.removeValue(forKey: path)
        } else {
            bucketsByPath[path] = bucket
        }
    }

    @discardableResult
    private func settleStreamingPreviews() -> Bool {
        guard !previewPathByCallID.isEmpty else { return false }
        let pathsToTouch = Set(previewPathByCallID.values)
        previewPathByCallID.removeAll()
        for path in pathsToTouch {
            guard var bucket = bucketsByPath[path] else { continue }
            bucket.activePreviews.removeAll()
            if bucket.completedEdits.isEmpty {
                bucketsByPath.removeValue(forKey: path)
            } else {
                bucketsByPath[path] = bucket
            }
        }
        return true
    }

    private func rebuildSessionFiles() {
        guard rebuildBatchDepth == 0 else {
            rebuildPending = true
            return
        }
        sessionFilesHaveDeferredHunks = defersHunkParsing && !bucketsByPath.isEmpty
        let sortedBuckets = bucketsByPath.values.sorted { lhs, rhs in
            if lhs.lastModifiedAt != rhs.lastModifiedAt {
                return lhs.lastModifiedAt > rhs.lastModifiedAt
            }
            return lhs.lastSequence > rhs.lastSequence
        }
        sessionFiles = sortedBuckets.map(buildFileDiff(from:))

        var streamEntries: [(sequence: Int, diff: FileDiff)] = []
        for bucket in bucketsByPath.values {
            for edit in bucket.completedEdits {
                let id = "stream-edit:\(edit.sequence):\(edit.callID)"
                let diff = FileDiff(
                    id: id,
                    path: edit.path,
                    absolutePath: edit.absolutePath,
                    kind: edit.kind,
                    added: edit.added,
                    removed: edit.removed,
                    hunks: edit.hunks.map { uniquifyHunks($0, prefix: "s\(edit.sequence)") } ?? [],
                    rawPatch: edit.patch,
                    lastModifiedAt: edit.completedAt,
                    editCount: 1,
                    isStreaming: false,
                    truncated: edit.truncated,
                    callIDs: [edit.callID]
                )
                streamEntries.append((edit.sequence, diff))
            }
            for preview in bucket.activePreviews.values {
                let previewHunks = FallbackPatchParser.parsePreviewHunks(preview.text, using: parseHunks)
                let stats = FallbackPatchParser.countLineStats(in: previewHunks)
                let diff = FileDiff(
                    id: "stream-preview:\(preview.callID)",
                    path: preview.path,
                    absolutePath: preview.absolutePath,
                    kind: .modified,
                    added: stats.added,
                    removed: stats.removed,
                    hunks: uniquifyHunks(previewHunks, prefix: "sp\(preview.sequence)"),
                    rawPatch: preview.text,
                    lastModifiedAt: preview.receivedAt,
                    editCount: 0,
                    isStreaming: true,
                    truncated: false,
                    callIDs: [preview.callID]
                )
                streamEntries.append((preview.sequence, diff))
            }
        }
        streamEntries.sort { $0.sequence < $1.sequence }
        sessionStreamEdits = streamEntries.map(\.diff)
    }

    private func buildFileDiff(from bucket: FileBucket) -> FileDiff {
        let orderedPreviews = bucket.activePreviews.values.sorted { $0.sequence < $1.sequence }
        let isStreaming = !orderedPreviews.isEmpty

        if bucket.completedEdits.isEmpty, let latestPreview = orderedPreviews.last {
            return makePreviewOnlyDiff(from: latestPreview)
        }

        let aggregatedKind = aggregateChangeKind(bucket.completedEdits)
        var totalAdded = 0
        var totalRemoved = 0
        var anyTruncated = false
        var callIDs: [String] = []
        var patches: [String] = []
        var combinedHunks: [DiffHunk] = []

        for (editIndex, edit) in bucket.completedEdits.enumerated() {
            totalAdded += edit.added
            totalRemoved += edit.removed
            anyTruncated = anyTruncated || edit.truncated
            callIDs.append(edit.callID)
            if !edit.patch.isEmpty {
                patches.append(edit.patch)
            }
            if let editHunks = edit.hunks, !editHunks.isEmpty {
                combinedHunks.append(contentsOf: uniquifyHunks(editHunks, prefix: "e\(editIndex)"))
            }
        }

        if let latestPreview = orderedPreviews.last {
            if !callIDs.contains(latestPreview.callID) {
                callIDs.append(latestPreview.callID)
            }
            if !latestPreview.text.isEmpty {
                patches.append(latestPreview.text)
                let previewHunks = FallbackPatchParser.parsePreviewHunks(
                    latestPreview.text,
                    using: parseHunks
                )
                combinedHunks.append(contentsOf: uniquifyHunks(previewHunks, prefix: "preview"))
            }
        }

        return FileDiff(
            id: bucket.path,
            path: bucket.path,
            absolutePath: bucket.absolutePath,
            kind: aggregatedKind,
            added: totalAdded,
            removed: totalRemoved,
            hunks: combinedHunks,
            rawPatch: patches.joined(separator: "\n"),
            lastModifiedAt: bucket.lastModifiedAt,
            editCount: bucket.completedEdits.count,
            isStreaming: isStreaming,
            truncated: anyTruncated,
            callIDs: callIDs
        )
    }

    private func makePreviewOnlyDiff(from preview: PreviewEntry) -> FileDiff {
        let previewHunks = FallbackPatchParser.parsePreviewHunks(preview.text, using: parseHunks)
        let stats = FallbackPatchParser.countLineStats(in: previewHunks)
        return FileDiff(
            id: preview.path,
            path: preview.path,
            absolutePath: preview.absolutePath,
            kind: .modified,
            added: stats.added,
            removed: stats.removed,
            hunks: previewHunks,
            rawPatch: preview.text,
            lastModifiedAt: preview.receivedAt,
            editCount: 0,
            isStreaming: true,
            truncated: false,
            callIDs: [preview.callID]
        )
    }

    private func aggregateChangeKind(_ edits: [CompletedEditEntry]) -> FileChangeKind {
        guard let first = edits.first, let last = edits.last else { return .modified }
        if last.kind == .deleted {
            return .deleted
        }
        if first.kind == .added {
            return .added
        }
        if last.kind == .renamed {
            return .renamed
        }
        return .modified
    }

    private func uniquifyHunks(_ hunks: [DiffHunk], prefix: String) -> [DiffHunk] {
        hunks.enumerated().map { idx, hunk in
            hunk.prefixingIDs("\(prefix)-\(idx)")
        }
    }
}
