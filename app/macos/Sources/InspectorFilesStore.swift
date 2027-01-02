import AppKit
import Combine
import Darwin
import Foundation

/// Parsed target from a `read_file` (or similar file-reading) tool call detail string.
struct ReadFileReference: Equatable, Hashable, Sendable {
    let path: String
    let startLine: Int?
    let endLine: Int?

    static func isReadFileTool(_ name: String) -> Bool {
        switch name.lowercased() {
        case "read_file", "view_file", "read":
            return true
        default:
            return false
        }
    }

    static func isWriteFileTool(_ name: String) -> Bool {
        switch name.lowercased() {
        case "write_file", "write", "create", "save_file":
            return true
        default:
            return false
        }
    }

    /// Tools whose transcript card detail refers to a workspace file that can be opened
    /// directly in the Inspector's Files viewer.
    static func isInspectableFileTool(_ name: String) -> Bool {
        if isReadFileTool(name) || isWriteFileTool(name) {
            return true
        }
        switch name.lowercased() {
        case "edit_file", "edit":
            return true
        default:
            return false
        }
    }

    /// Parses strings such as:
    /// - `src/pcode/app.py`
    /// - `src/pcode/app.py:42`
    /// - `src/pcode/app.py:42-80`
    /// - `src/pcode/app.py:L42-L80`
    /// - `src/pcode/app.py (lines 10-20)`
    /// - `docs/plan.md → 42 lines written · 1234 chars`
    /// - `src/app.py → lines 1–50 · 50 lines`
    static func parse(detail: String) -> ReadFileReference? {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Settled ToolSummary details append `" → <result summary>"` after the path.
        let pathSegment: String
        let summarySuffix: String?
        if let arrowRange = trimmed.range(of: " → ") {
            pathSegment = String(trimmed[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            summarySuffix = String(trimmed[arrowRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            pathSegment = trimmed
            summarySuffix = nil
        }

        guard !pathSegment.isEmpty, pathSegment != "path unavailable" else { return nil }

        // Handle trailing `(lines 10-20)` or `(line 10)`.
        if let parenRange = pathSegment.range(of: #"\s*\(lines?\s+(\d+)(?:\s*[-–]\s*(\d+))?\)$"#, options: .regularExpression) {
            let pathPart = String(pathSegment[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let suffix = String(pathSegment[parenRange])
            let nums = suffix.components(separatedBy: CharacterSet.decimalDigits.inverted)
                .compactMap { Int($0) }
            guard !pathPart.isEmpty else { return nil }
            let start = nums.first
            let end = nums.count >= 2 ? nums[1] : start
            return ReadFileReference(path: pathPart, startLine: start, endLine: end)
        }

        // Handle `:L10-L20`, `:10-20`, `:L10`, `:10`.
        if let colonRange = pathSegment.range(of: #":L?(\d+)(?:-L?(\d+))?$"#, options: .regularExpression) {
            let pathPart = String(pathSegment[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let suffix = String(pathSegment[colonRange])
            let nums = suffix.components(separatedBy: CharacterSet.decimalDigits.inverted)
                .compactMap { Int($0) }
            guard !pathPart.isEmpty else { return nil }
            let start = nums.first
            let end = nums.count >= 2 ? nums[1] : start
            return ReadFileReference(path: pathPart, startLine: start, endLine: end)
        }

        // Check settled summary suffix for `lines 10–25` / `line 10` (e.g. `read_file` summary).
        if let summarySuffix,
           let linesRange = summarySuffix.range(of: #"\blines?\s+(\d+)(?:\s*[-–]\s*(\d+))?"#, options: .regularExpression)
        {
            let matched = String(summarySuffix[linesRange])
            let nums = matched.components(separatedBy: CharacterSet.decimalDigits.inverted)
                .compactMap { Int($0) }
            if let start = nums.first, start >= 1 {
                let end = nums.count >= 2 ? max(start, nums[1]) : start
                return ReadFileReference(path: pathSegment, startLine: start, endLine: end)
            }
        }

        return ReadFileReference(path: pathSegment, startLine: nil, endLine: nil)
    }
}

/// One open file buffer in the Inspector's Files tab.
struct OpenFileBuffer: Identifiable, Equatable {
    let id: String
    /// Standardized absolute path on disk.
    let path: String
    /// Relative display path inside the session directory (or full path if outside).
    var displayPath: String
    var basename: String
    var text: String
    var diskText: String {
        didSet { hasOversizedLine = Self.hasOversizedLine(in: diskText) }
    }
    // CodeEdit mounts a view for every wrapped fragment of a visible line. A single
    // data URL can create tens of thousands. Scan on load/save, not on every redraw.
    var hasOversizedLine = false

    static func hasOversizedLine(in text: String) -> Bool {
        let limit = 64 * 1024
        guard text.utf8.count > limit else { return false }
        var length = 0
        for byte in text.utf8 {
            length = byte == 10 || byte == 13 ? 0 : length + 1
            if length > limit { return true }
        }
        return false
    }
    var diskChangedConflict: Bool = false
    var isMissingOnDisk: Bool = false
    var errorMessage: String?
    var isBinary: Bool = false
    var isTooLarge: Bool = false
    var fileSize: Int64 = 0
    var lastLoadedAt: Date = Date()
    /// 1-based line range to highlight (e.g. from a `read_file` tool call).
    var highlightedLineRange: ClosedRange<Int>?
    /// 1-based line number the editor should scroll to when `pendingJumpToken` changes.
    var pendingJumpLine: Int?
    var pendingJumpToken: UUID = UUID()
    /// Current 1-based selection / cursor line range reported by the editor.
    var selectedLineRange: ClosedRange<Int>?

    var isDirty: Bool {
        errorMessage == nil && !isBinary && !isTooLarge && text != diskText
    }

    var canEdit: Bool {
        errorMessage == nil && !isBinary && !isTooLarge
    }

    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mdx"]

    var isMarkdown: Bool {
        Self.isMarkdownPath(path)
    }

    static func isMarkdownPath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return markdownExtensions.contains(ext)
    }

    /// Best 1-based line to pass to an external editor (`⌘O`).
    var preferredExternalEditorLine: Int? {
        selectedLineRange?.lowerBound ?? highlightedLineRange?.lowerBound ?? pendingJumpLine
    }

    /// The lines Back and Forward return to.
    var historyLines: ClosedRange<Int>? {
        highlightedLineRange ?? selectedLineRange
    }

    /// The lines `⌘L` names, or nil to name the whole file.
    var lineReference: LineReference? {
        (selectedLineRange ?? highlightedLineRange).map { LineReference(path: displayPath, lines: $0) }
    }
}

/// Flattened row in the Inspector's workspace file tree.
struct FileTreeEntry: Identifiable, Equatable, Hashable {
    let id: String
    let path: String
    let relativePath: String
    let name: String
    let isDirectory: Bool
    let depth: Int
}

/// Per-session store managing open file buffers, workspace directory browsing,
/// `⌘P` file indexing, live disk-change watching, and `read_file` tracking.
@MainActor
final class InspectorFilesStore: ObservableObject {
    nonisolated static let maxEditableFileBytes: Int64 = 5 * 1024 * 1024 // 5 MB
    static let maxOpenBuffers: Int = 24
    static let maxRecentlyRead: Int = 30
    static let maxQuickOpenFiles: Int = 20_000

    static let followReadsKey = "PCodeInspectorFollowReads"
    static let markdownReaderModeKey = "PCodeInspectorMarkdownReaderMode"

    static let ignoredDirectoryNames: Set<String> = [
        ".git",
        ".hg",
        ".svn",
        ".venv",
        "venv",
        "node_modules",
        ".build",
        "DerivedData",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        ".ruff_cache",
        ".next",
        ".nuxt",
        "dist",
        "target",
        ".worktrees",
    ]

    static let ignoredFileNames: Set<String> = [
        ".DS_Store",
        ".git",
    ]

    @Published private(set) var sessionDirectory: String
    @Published private(set) var openBuffers: [OpenFileBuffer] = [] {
        didSet {
            // Every open, edit, reload from disk and close passes through here.
            lsp.syncOpenBuffers(openBuffers)
        }
    }
    @Published var activeFilePath: String? {
        didSet {
            if oldValue != activeFilePath {
                armWatcherForActiveFile()
            }
        }
    }
    @Published private(set) var recentlyReadPaths: [String] = []
    /// The paths behind `recentlyReadPaths` as the host sent them, including ones not found,
    /// so a workspace change can resolve them again.
    private var recentReadReferences: [String] = []
    @Published private(set) var treeEntries: [FileTreeEntry] = []
    @Published private(set) var expandedDirectories: Set<String> = []
    @Published private(set) var allProjectFiles: [String] = []
    @Published private(set) var isIndexingFiles: Bool = false
    @Published private(set) var statusMessage: String?
    /// Last save failure message surfaced until the user saves, reloads, closes, or dismisses it.
    @Published private(set) var lastSaveError: String?

    /// User decision when closing a buffer with unsaved edits.
    enum DirtyCloseChoice: Equatable, Sendable {
        case saveAndClose
        case discard
        case cancel
    }

    /// Confirmation hook used by `requestCloseFile(path:)` when the buffer is dirty.
    /// Defaults to a native `NSAlert` sheet; tests can override to simulate user choices.
    var confirmCloseDirtyFile: @MainActor (OpenFileBuffer, @escaping @MainActor (DirtyCloseChoice) -> Void) -> Void = {
        buffer, completion in
        InspectorFilesStore.presentDirtyCloseAlert(for: buffer, completion: completion)
    }

    @Published var followReads: Bool = UserDefaults.standard.bool(forKey: InspectorFilesStore.followReadsKey) {
        didSet {
            UserDefaults.standard.set(followReads, forKey: Self.followReadsKey)
            // Turning it on asks to move on from the file that is open now.
            if followReads, let activeFilePath { followedPaths.insert(activeFilePath) }
        }
    }

    /// Open files that following the agent's reads put there. It moves on only from one of
    /// these, never from a file the user opened or picked (`isHeldByUser`).
    private var followedPaths: Set<String> = []

    private var isHeldByUser: Bool {
        activeBuffer.map { !followedPaths.contains($0.path) } ?? false
    }

    /// Share wrapping across open files without changing the default for future sessions.
    @Published var wrapSourceLines = false

    /// HTML files shown as working pages, not as their source.
    @Published private(set) var pagePaths: Set<String> = []

    func showsPage(_ isShown: Bool, for path: String) {
        guard isShown != pagePaths.contains(path) else { return }
        if isShown { pagePaths.insert(path) } else { pagePaths.remove(path) }
    }

    static func defaultMarkdownReaderMode(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: markdownReaderModeKey) == nil {
            return true
        }
        return defaults.bool(forKey: markdownReaderModeKey)
    }

    /// Markdown files opened at a line, shown as source whatever the mode: the reader has no lines.
    @Published private var markdownSourcePaths: Set<String> = []

    /// Whether the active file shows as rendered Markdown.
    var showsMarkdownReader: Bool {
        guard let buffer = activeBuffer, buffer.isMarkdown else { return false }
        return markdownReaderMode && !markdownSourcePaths.contains(buffer.path)
    }

    @Published var markdownReaderMode: Bool = InspectorFilesStore.defaultMarkdownReaderMode() {
        didSet {
            // Choosing a mode applies to every file.
            markdownSourcePaths.removeAll()
            UserDefaults.standard.set(markdownReaderMode, forKey: Self.markdownReaderModeKey)
        }
    }

    /// Monotonically incremented when disk content reloads cleanly so the editor view can sync.
    @Published private(set) var reloadGeneration: Int = 0

    private var fileWatcher: DispatchSourceFileSystemObject?
    private var watcherDebounceWork: DispatchWorkItem?
    private var indexTask: Task<Void, Never>?
    private var indexGeneration: Int = 0
    private var statusClearWork: DispatchWorkItem?
    private var hasLoadedInitialTree = false
    private var lspStatusSubscription: AnyCancellable?

    enum Destination {
        case source(String, line: Int? = nil, endLine: Int? = nil)
        case diff(String, scope: DiffScope)
        case commit(String)

        @MainActor
        func isVisible(in pane: SessionPane) -> Bool {
            let state = pane.inspectorState
            guard state.isOpen, state.activeTab == .files else { return false }
            switch self {
            case let .diff(path, scope):
                return state.viewerMode == .diff && state.focusedFilePath == path && state.diffScope == scope
            case let .commit(hash):
                return state.viewerMode == .diff && state.fileListFilter == .changed && state.diffScope == .commit(hash: hash)
            case let .source(path, line, endLine):
                guard state.viewerMode == .source, let buffer = pane.filesStore.activeBuffer,
                      buffer.path == pane.filesStore.resolvePath(path) else { return false }
                return line.map { buffer.highlightedLineRange == $0...max($0, endLine ?? $0) } ?? true
            }
        }
    }

    /// Only user gestures call this; automatic read_file previews use openFile directly.
    var willNavigate: ((Destination) -> Void)?

    /// Language servers for the open buffers (jump to definition, completion).
    let lsp: LSPManager

    init(sessionDirectory: String, lsp: LSPManager? = nil) {
        let standardized = Self.standardizeDirectory(sessionDirectory)
        self.sessionDirectory = standardized
        self.lsp = lsp ?? LSPManager(sessionDirectory: standardized)
        self.lsp.openLocation = { [weak self] path, line in
            self?.willNavigate?(.source(path, line: line))
            _ = self?.openFile(path: path, line: line)
        }
        // Views observing the store re-render when a server comes up, pauses, or goes away
        // (the editor's jump-to-definition delegate and untrusted banner depend on it).
        lspStatusSubscription = self.lsp.$statusesByKey
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    deinit {
        watcherDebounceWork?.cancel()
        statusClearWork?.cancel()
        fileWatcher?.cancel()
        fileWatcher = nil
        indexTask?.cancel()
    }

    var effectiveSourceWrap: Bool {
        wrapSourceLines && activeBuffer?.hasOversizedLine != true
    }

    var activeBuffer: OpenFileBuffer? {
        guard let activeFilePath else { return nil }
        return openBuffers.first(where: { $0.path == activeFilePath })
    }

    var dirtyBufferCount: Int {
        openBuffers.filter(\.isDirty).count
    }

    /// Trust scope pausing code intelligence for the active buffer (or any open editable
    /// buffer with a matching language server), or nil when none are paused for trust.
    var untrustedLSPScopePath: String? {
        if let active = activeFilePath,
           let scope = lsp.status(forPath: active)?.untrustedScopePath {
            return scope
        }
        for buffer in openBuffers where buffer.canEdit {
            if let scope = lsp.status(forPath: buffer.path)?.untrustedScopePath {
                return scope
            }
        }
        return nil
    }

    /// Trusts `scopePath` via `FolderTrust` and immediately starts any paused
    /// language servers for open buffers in that scope.
    @discardableResult
    func trustLSPFolder(scopePath: String) -> FolderTrustStatus {
        lsp.trustFolder(scopePath: scopePath)
    }

    /// Follow the session to another workspace. Open buffers stay open (they may hold
    /// unsaved edits); an unopened tree or index stays unloaded until it is needed.
    func updateSessionDirectory(_ directory: String) {
        let standardized = Self.standardizeDirectory(directory)
        guard !standardized.isEmpty, standardized != sessionDirectory else { return }
        sessionDirectory = standardized
        lsp.updateSessionDirectory(standardized)
        expandedDirectories.removeAll()
        let hadIndex = isIndexingFiles || !allProjectFiles.isEmpty
        indexTask?.cancel()
        indexTask = nil
        indexGeneration &+= 1
        isIndexingFiles = false
        allProjectFiles = []
        var relocated = openBuffers
        for index in relocated.indices {
            relocated[index].displayPath = displayPath(for: relocated[index].path)
        }
        openBuffers = relocated
        recentlyReadPaths = []
        for reference in recentReadReferences.reversed() {
            if let path = existingFile(reference) { recordRecentlyRead(path) }
        }
        if hasLoadedInitialTree { refreshTree() }
        if hadIndex { refreshFileIndex() }
    }

    func ensureTreeAndIndexLoaded() {
        if !hasLoadedInitialTree {
            refreshTree()
        }
        if allProjectFiles.isEmpty && !isIndexingFiles {
            refreshFileIndex()
        }
    }

    // MARK: - Host Event Integration

    func apply(_ event: HostEvent) {
        apply(event, isHistoryReplay: false)
    }

    private func apply(_ event: HostEvent, isHistoryReplay: Bool) {
        switch event {
        case .toolStarted(_, _, let name, let detail, _, _, _, _, _, _, _, _, _, _):
            handlePossibleReadFileTool(name: name, detail: detail, allowAutoFollow: !isHistoryReplay)
        case .toolSummary(_, _, let name, let detail, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            handlePossibleReadFileTool(name: name, detail: detail, allowAutoFollow: false)
            if !isHistoryReplay {
                recheckActiveFileOnDisk()
            }
        case .editCompleted:
            if !isHistoryReplay {
                recheckAllOpenFilesOnDisk()
            }
        case .sessionState, .sessionChanged, .turnEnded, .note:
            if !isHistoryReplay {
                lsp.recheckTrustAndSync()
            }
        case .history(let events):
            for nested in events {
                apply(nested, isHistoryReplay: true)
            }
        default:
            break
        }
    }

    private func handlePossibleReadFileTool(name: String, detail: String, allowAutoFollow: Bool) {
        guard ReadFileReference.isReadFileTool(name),
              let ref = ReadFileReference.parse(detail: detail)
        else { return }

        recentReadReferences.removeAll { $0 == ref.path }
        recentReadReferences.insert(ref.path, at: 0)
        if recentReadReferences.count > Self.maxRecentlyRead { recentReadReferences.removeLast() }
        guard let resolved = existingFile(ref.path) else { return }

        recordRecentlyRead(resolved)

        if allowAutoFollow && followReads {
            // Never yank away from a file the user opened, or one with unsaved edits.
            if !isHeldByUser, activeBuffer?.isDirty != true {
                openFile(path: resolved, line: ref.startLine, endLine: ref.endLine)
                followedPaths.insert(resolved)
                // The agent's line, not one the user asked for: keep their choice of view.
                markdownSourcePaths.remove(resolved)
            }
        }
    }

    private func existingFile(_ rawPath: String) -> String? {
        let resolved = resolvePath(rawPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return resolved
    }

    private func recordRecentlyRead(_ absolutePath: String) {
        recentlyReadPaths.removeAll(where: { $0 == absolutePath })
        recentlyReadPaths.insert(absolutePath, at: 0)
        if recentlyReadPaths.count > Self.maxRecentlyRead {
            recentlyReadPaths.removeLast(recentlyReadPaths.count - Self.maxRecentlyRead)
        }
    }

    // MARK: - Opening, Editing, Saving & Reloading

    @discardableResult
    func openFile(path rawPath: String, line: Int? = nil, endLine: Int? = nil) -> OpenFileBuffer? {
        let resolved = resolvePath(rawPath)
        guard !resolved.isEmpty else { return nil }
        followedPaths.remove(resolved)
        // A line is one of the source.
        if line != nil {
            showsPage(false, for: resolved)
            if OpenFileBuffer.isMarkdownPath(resolved) { markdownSourcePaths.insert(resolved) }
        } else {
            markdownSourcePaths.remove(resolved)
        }

        let normalizedLine = line.map { max(1, $0) }
        let highlightRange: ClosedRange<Int>? = {
            guard let start = normalizedLine else { return nil }
            let end = max(start, endLine ?? start)
            return start...end
        }()

        if let idx = openBuffers.firstIndex(where: { $0.path == resolved }) {
            openBuffers[idx].highlightedLineRange = highlightRange
            if let normalizedLine {
                openBuffers[idx].pendingJumpLine = normalizedLine
                openBuffers[idx].pendingJumpToken = UUID()
            }
            activeFilePath = resolved
            recheckFileOnDisk(path: resolved)
            return openBuffers[idx]
        }

        let buffer = loadBufferFromDisk(
            absolutePath: resolved,
            highlightedLineRange: highlightRange,
            pendingJumpLine: normalizedLine
        )
        openBuffers.append(buffer)
        if openBuffers.count > Self.maxOpenBuffers {
            // Evict the oldest clean non-active buffer.
            if let evictIdx = openBuffers.firstIndex(where: { $0.path != resolved && !$0.isDirty }) {
                openBuffers.remove(at: evictIdx)
            }
        }
        activeFilePath = resolved
        return buffer
    }

    /// Back or Forward to a file. One still open at the same lines is shown where the reader
    /// left it, rather than scrolled to them again.
    func restoreFile(path rawPath: String, lines: ClosedRange<Int>?, asReader: Bool) {
        let resolved = resolvePath(rawPath)
        if let lines, let buffer = openBuffers.first(where: { $0.path == resolved }),
           buffer.historyLines == lines
        {
            followedPaths.remove(resolved)
            showsPage(false, for: resolved)
            activeFilePath = resolved
            recheckFileOnDisk(path: resolved)
        } else {
            openFile(path: resolved, line: lines?.lowerBound, endLine: lines?.upperBound)
        }
        guard OpenFileBuffer.isMarkdownPath(resolved) else { return }
        if asReader { markdownSourcePaths.remove(resolved) } else { markdownSourcePaths.insert(resolved) }
    }

    func updateText(_ newText: String, for path: String) {
        guard let idx = openBuffers.firstIndex(where: { $0.path == path }) else { return }
        guard openBuffers[idx].text != newText else { return }
        openBuffers[idx].text = newText
        followedPaths.remove(path)  // Edited, it is the user's.
        if activeFilePath == path, lastSaveError != nil {
            lastSaveError = nil
        }
    }

    func updateSelection(_ lineRange: ClosedRange<Int>?, for path: String) {
        guard let idx = openBuffers.firstIndex(where: { $0.path == path }) else { return }
        if openBuffers[idx].selectedLineRange != lineRange {
            openBuffers[idx].selectedLineRange = lineRange
        }
    }

    @discardableResult
    func saveActiveFile() -> Bool {
        guard let activeFilePath else { return false }
        return saveFile(path: activeFilePath)
    }

    @discardableResult
    func saveFile(path: String) -> Bool {
        guard let idx = openBuffers.firstIndex(where: { $0.path == path }),
              openBuffers[idx].canEdit
        else { return false }

        let textToWrite = openBuffers[idx].text
        do {
            try textToWrite.write(toFile: path, atomically: true, encoding: .utf8)
            openBuffers[idx].diskText = textToWrite
            openBuffers[idx].diskChangedConflict = false
            openBuffers[idx].isMissingOnDisk = false
            openBuffers[idx].lastLoadedAt = Date()
            openBuffers[idx].fileSize = Int64(textToWrite.utf8.count)
            lsp.didSave(path: path)
            // Atomic writes replace the inode; re-arm the watcher on the new descriptor.
            if activeFilePath == path {
                armWatcherForActiveFile()
            }
            lastSaveError = nil
            showTransientStatus("Saved \(openBuffers[idx].basename)")
            return true
        } catch {
            let message = "Save failed: \(error.localizedDescription)"
            lastSaveError = message
            showTransientStatus(message)
            return false
        }
    }

    func dismissSaveError() {
        lastSaveError = nil
    }

    func reloadFile(path: String) {
        guard let idx = openBuffers.firstIndex(where: { $0.path == path }) else { return }
        let preservedHighlight = openBuffers[idx].highlightedLineRange
        let fresh = loadBufferFromDisk(
            absolutePath: path,
            highlightedLineRange: preservedHighlight,
            pendingJumpLine: nil
        )
        openBuffers[idx] = fresh
        reloadGeneration &+= 1
        if activeFilePath == path {
            armWatcherForActiveFile()
        }
        lastSaveError = nil
        showTransientStatus("Reloaded \(fresh.basename)")
    }

    func dismissConflict(for path: String) {
        guard let idx = openBuffers.firstIndex(where: { $0.path == path }) else { return }
        openBuffers[idx].diskChangedConflict = false
    }

    func selectFile(path: String) {
        guard openBuffers.contains(where: { $0.path == path }) else { return }
        if activeFilePath != path {
            lastSaveError = nil
        }
        willNavigate?(.source(path))
        followedPaths.remove(path)
        activeFilePath = path
        recheckFileOnDisk(path: path)
    }

    /// Prevents stacking multiple dirty-close confirmation sheets on rapid clicks.
    private var pendingDirtyClosePath: String?

    /// Closes `path` immediately when clean, or asks to Save & Close / Discard / Cancel when dirty.
    func requestCloseFile(path: String) {
        guard let buffer = openBuffers.first(where: { $0.path == path }) else { return }
        guard buffer.isDirty else {
            closeFile(path: path)
            return
        }
        guard pendingDirtyClosePath == nil else { return }
        pendingDirtyClosePath = path
        confirmCloseDirtyFile(buffer) { [weak self] choice in
            guard let self else { return }
            self.pendingDirtyClosePath = nil
            self.completeDirtyClose(path: path, choice: choice)
        }
    }

    /// Resolves a dirty-close confirmation choice. Returns `true` when the buffer was closed.
    @discardableResult
    func completeDirtyClose(path: String, choice: DirtyCloseChoice) -> Bool {
        guard openBuffers.contains(where: { $0.path == path }) else { return false }
        switch choice {
        case .saveAndClose:
            guard saveFile(path: path) else {
                // Keep the buffer open so unsaved edits are never lost; focus it so the error is visible.
                activeFilePath = path
                return false
            }
            closeFile(path: path)
            return true
        case .discard:
            closeFile(path: path)
            return true
        case .cancel:
            return false
        }
    }

    nonisolated static func dirtyCloseChoice(for response: NSApplication.ModalResponse) -> DirtyCloseChoice {
        switch response {
        case .alertFirstButtonReturn: return .saveAndClose
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    private static func presentDirtyCloseAlert(
        for buffer: OpenFileBuffer,
        completion: @escaping @MainActor (DirtyCloseChoice) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes to \"\(buffer.basename)\" before closing?"
        alert.informativeText = "Your unsaved edits will be lost if you don't save them."
        alert.addButton(withTitle: "Save & Close")
        let discardButton = alert.addButton(withTitle: "Discard Changes")
        discardButton.hasDestructiveAction = true
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"

        if let window = NSApp?.keyWindow ?? NSApp?.mainWindow, window.attachedSheet == nil {
            alert.beginSheetModal(for: window) { response in
                let choice = dirtyCloseChoice(for: response)
                Task { @MainActor in
                    completion(choice)
                }
            }
        } else {
            completion(dirtyCloseChoice(for: alert.runModalOnUserScreen()))
        }
    }

    func closeFile(path: String) {
        guard let idx = openBuffers.firstIndex(where: { $0.path == path }) else { return }
        openBuffers.remove(at: idx)
        followedPaths.remove(path)
        showsPage(false, for: path)
        if activeFilePath == path {
            lastSaveError = nil
            if openBuffers.isEmpty {
                activeFilePath = nil
            } else {
                let nextIdx = min(idx, openBuffers.count - 1)
                let nextPath = openBuffers[nextIdx].path
                activeFilePath = nextPath
                // Closing their file lets go of it, whoever opened the one behind it.
                if followReads { followedPaths.insert(nextPath) }
                recheckFileOnDisk(path: nextPath)
            }
        }
    }

    // MARK: - Directory Tree

    func refreshTree() {
        hasLoadedInitialTree = true
        var result: [FileTreeEntry] = []
        buildTreeEntries(directory: sessionDirectory, depth: 0, into: &result)
        treeEntries = result
    }

    /// Unfold the directories above `path` so its row is in the tree.
    func revealInTree(_ path: String) {
        let ancestors = InspectorFiles.directoriesToReveal(resolvePath(path), under: sessionDirectory)
        guard !ancestors.allSatisfy(expandedDirectories.contains) || !hasLoadedInitialTree else { return }
        expandedDirectories.formUnion(ancestors)
        refreshTree()
    }

    func toggleDirectory(_ path: String) {
        if expandedDirectories.contains(path) {
            expandedDirectories.remove(path)
        } else {
            expandedDirectories.insert(path)
        }
        refreshTree()
    }

    private func buildTreeEntries(directory: String, depth: Int, into result: inout [FileTreeEntry]) {
        guard depth < 12 else { return }
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: directory, isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return }

        struct RawItem {
            let path: String
            let name: String
            let isDir: Bool
        }

        var items: [RawItem] = []
        items.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            if Self.ignoredFileNames.contains(name) { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDir = values?.isDirectory ?? false
            if isDir && Self.ignoredDirectoryNames.contains(name) { continue }
            items.append(RawItem(path: url.standardizedFileURL.path, name: name, isDir: isDir))
        }

        items.sort { lhs, rhs in
            if lhs.isDir != rhs.isDir {
                return lhs.isDir
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        for item in items {
            let rel = displayPath(for: item.path)
            result.append(FileTreeEntry(
                id: item.path,
                path: item.path,
                relativePath: rel,
                name: item.name,
                isDirectory: item.isDir,
                depth: depth
            ))
            if item.isDir && expandedDirectories.contains(item.path) {
                buildTreeEntries(directory: item.path, depth: depth + 1, into: &result)
            }
        }
    }

    // MARK: - Quick Open File Index

    func refreshFileIndex() {
        indexTask?.cancel()
        let root = sessionDirectory
        guard !root.isEmpty else {
            isIndexingFiles = false
            return
        }
        indexGeneration &+= 1
        let gen = indexGeneration
        isIndexingFiles = true
        indexTask = Task.detached(priority: .utility) { [weak self] in
            let files = Self.collectProjectFiles(in: root)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.sessionDirectory == root, self.indexGeneration == gen else { return }
                self.allProjectFiles = files
                self.isIndexingFiles = false
            }
        }
    }

    func filteredQuickOpenFiles(query: String, limit: Int = 80) -> [String] {
        let terms = PickMatch.terms(query)
        guard !terms.isEmpty else {
            // Show recently read + open files first when query is empty.
            var prioritized: [String] = []
            var seen = Set<String>()
            for path in openBuffers.map(\.displayPath) + recentlyReadPaths.map({ displayPath(for: $0) }) {
                if seen.insert(path).inserted {
                    prioritized.append(path)
                }
            }
            for file in allProjectFiles {
                if prioritized.count >= limit { break }
                if seen.insert(file).inserted {
                    prioritized.append(file)
                }
            }
            return Array(prioritized.prefix(limit))
        }

        var basenameHits: [String] = []
        var pathHits: [String] = []
        for file in allProjectFiles {
            let foldedPath = PickMatch.casefold(file)
            let basename = (file as NSString).lastPathComponent
            let foldedBase = PickMatch.casefold(basename)
            if PickMatch.matches([foldedBase], terms: terms, fuzzy: true) {
                basenameHits.append(file)
            } else if PickMatch.matches([foldedPath], terms: terms, fuzzy: true) {
                pathHits.append(file)
            }
            if basenameHits.count >= limit && pathHits.count >= limit {
                break
            }
        }
        return Array((basenameHits + pathHits).prefix(limit))
    }

    nonisolated private static func collectProjectFiles(in root: String) -> [String] {
        if let gitFiles = collectGitFiles(in: root), !gitFiles.isEmpty {
            return Array(gitFiles.prefix(maxQuickOpenFiles))
        }
        return collectFileManagerFiles(in: root)
    }

    nonisolated private static func collectGitFiles(in root: String) -> [String]? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root, "ls-files", "--cached", "--others", "--exclude-standard", "-z"]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        if Task.isCancelled {
            if process.isRunning { process.terminate() }
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        // An unmerged path is listed once per stage; quick open keys rows by path,
        // so keep the first of each.
        var seen = Set<String>()
        var files: [String] = []
        data.split(separator: 0).forEach { slice in
            if let path = String(data: Data(slice), encoding: .utf8), !path.isEmpty, seen.insert(path).inserted {
                files.append(path)
            }
        }
        return files
    }

    nonisolated private static func collectFileManagerFiles(in root: String) -> [String] {
        guard !Task.isCancelled else { return [] }
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        var files: [String] = []
        let prefix = root.hasSuffix("/") ? root : root + "/"
        while let url = enumerator.nextObject() as? URL {
            if Task.isCancelled { return [] }
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                if ignoredDirectoryNames.contains(name) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if ignoredFileNames.contains(name) { continue }
            let full = url.standardizedFileURL.path
            let rel = full.hasPrefix(prefix) ? String(full.dropFirst(prefix.count)) : full
            files.append(rel)
            if files.count >= maxQuickOpenFiles { break }
        }
        return files.sorted()
    }

    // MARK: - File Watching & Disk Sync

    private func teardownWatcher() {
        watcherDebounceWork?.cancel()
        watcherDebounceWork = nil
        // Descriptor is closed asynchronously inside the source's cancel handler.
        fileWatcher?.cancel()
        fileWatcher = nil
    }

    private func armWatcherForActiveFile() {
        teardownWatcher()
        guard let path = activeFilePath, !path.isEmpty else { return }

        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            let inodeChanged = flags.contains(.rename) || flags.contains(.delete)
            Task { @MainActor [weak self] in
                self?.scheduleDiskRecheck(for: path, rearmWatcher: inodeChanged)
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        fileWatcher = source
        source.resume()
    }

    private func scheduleDiskRecheck(for path: String, rearmWatcher: Bool) {
        watcherDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.recheckFileOnDisk(path: path, rearmWatcher: rearmWatcher)
            }
        }
        watcherDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func recheckActiveFileOnDisk() {
        guard let activeFilePath else { return }
        recheckFileOnDisk(path: activeFilePath)
    }

    func recheckAllOpenFilesOnDisk() {
        let paths = openBuffers.map(\.path)
        for path in paths {
            recheckFileOnDisk(path: path)
        }
    }

    func recheckFileOnDisk(path: String, rearmWatcher: Bool = false) {
        guard let idx = openBuffers.firstIndex(where: { $0.path == path }) else { return }
        let current = openBuffers[idx]
        guard current.canEdit else { return }

        guard FileManager.default.fileExists(atPath: path) else {
            openBuffers[idx].isMissingOnDisk = true
            if current.isDirty {
                openBuffers[idx].diskChangedConflict = true
            }
            return
        }

        if openBuffers[idx].isMissingOnDisk {
            openBuffers[idx].isMissingOnDisk = false
        }

        let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let resolvedSize = (try? resolvedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard resolvedSize <= Self.maxEditableFileBytes,
              let data = try? Data(contentsOf: resolvedURL),
              Int64(data.count) <= Self.maxEditableFileBytes,
              !Self.looksBinary(data),
              let freshText = Self.decodeText(data)
        else {
            if rearmWatcher && activeFilePath == path {
                armWatcherForActiveFile()
            }
            return
        }

        if freshText == current.diskText {
            if rearmWatcher && activeFilePath == path {
                armWatcherForActiveFile()
            }
            return
        }

        if current.isDirty {
            openBuffers[idx].diskChangedConflict = true
        } else {
            openBuffers[idx].text = freshText
            openBuffers[idx].diskText = freshText
            openBuffers[idx].diskChangedConflict = false
            openBuffers[idx].isMissingOnDisk = false
            openBuffers[idx].lastLoadedAt = Date()
            openBuffers[idx].fileSize = Int64(data.count)
            reloadGeneration &+= 1
        }
        if activeFilePath == path {
            armWatcherForActiveFile()
        }
    }

    // MARK: - Path & File Loading Helpers

    func resolvePath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if (expanded as NSString).isAbsolutePath {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        return URL(fileURLWithPath: sessionDirectory, isDirectory: true)
            .appendingPathComponent(expanded)
            .standardizedFileURL
            .path
    }

    func displayPath(for absolutePath: String) -> String {
        let prefix = sessionDirectory.hasSuffix("/") ? sessionDirectory : sessionDirectory + "/"
        if absolutePath.hasPrefix(prefix) {
            return String(absolutePath.dropFirst(prefix.count))
        }
        return absolutePath
    }

    private func loadBufferFromDisk(
        absolutePath: String,
        highlightedLineRange: ClosedRange<Int>?,
        pendingJumpLine: Int?
    ) -> OpenFileBuffer {
        let display = displayPath(for: absolutePath)
        let basename = (absolutePath as NSString).lastPathComponent
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: absolutePath, isDirectory: &isDir) else {
            return OpenFileBuffer(
                id: absolutePath,
                path: absolutePath,
                displayPath: display,
                basename: basename,
                text: "",
                diskText: "",
                errorMessage: "File does not exist on disk."
            )
        }
        if isDir.boolValue {
            return OpenFileBuffer(
                id: absolutePath,
                path: absolutePath,
                displayPath: display,
                basename: basename,
                text: "",
                diskText: "",
                errorMessage: "Cannot open a directory in the editor."
            )
        }

        let resolvedURL = URL(fileURLWithPath: absolutePath).resolvingSymlinksInPath()
        let size = (try? resolvedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            ?? ((try? fm.attributesOfItem(atPath: resolvedURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        if size > Self.maxEditableFileBytes {
            return OpenFileBuffer(
                id: absolutePath,
                path: absolutePath,
                displayPath: display,
                basename: basename,
                text: "",
                diskText: "",
                isTooLarge: true,
                fileSize: size
            )
        }

        guard let data = try? Data(contentsOf: resolvedURL) else {
            return OpenFileBuffer(
                id: absolutePath,
                path: absolutePath,
                displayPath: display,
                basename: basename,
                text: "",
                diskText: "",
                errorMessage: "Could not read file contents.",
                fileSize: size
            )
        }

        if Int64(data.count) > Self.maxEditableFileBytes {
            return OpenFileBuffer(
                id: absolutePath,
                path: absolutePath,
                displayPath: display,
                basename: basename,
                text: "",
                diskText: "",
                isTooLarge: true,
                fileSize: Int64(data.count)
            )
        }

        if Self.looksBinary(data) {
            return OpenFileBuffer(
                id: absolutePath,
                path: absolutePath,
                displayPath: display,
                basename: basename,
                text: "",
                diskText: "",
                isBinary: true,
                fileSize: Int64(data.count)
            )
        }

        guard let text = Self.decodeText(data) else {
            return OpenFileBuffer(
                id: absolutePath,
                path: absolutePath,
                displayPath: display,
                basename: basename,
                text: "",
                diskText: "",
                isBinary: true,
                fileSize: Int64(data.count)
            )
        }

        return OpenFileBuffer(
            id: absolutePath,
            path: absolutePath,
            displayPath: display,
            basename: basename,
            text: text,
            diskText: text,
            hasOversizedLine: OpenFileBuffer.hasOversizedLine(in: text),
            fileSize: Int64(data.count),
            lastLoadedAt: Date(),
            highlightedLineRange: highlightedLineRange,
            pendingJumpLine: pendingJumpLine
        )
    }

    private func showTransientStatus(_ message: String) {
        statusClearWork?.cancel()
        statusMessage = message
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                if self?.statusMessage == message {
                    self?.statusMessage = nil
                }
            }
        }
        statusClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private static func decodeText(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func looksBinary(_ data: Data) -> Bool {
        let sample = data.prefix(8192)
        return sample.contains(0)
    }

    private static func standardizeDirectory(_ directory: String) -> String {
        guard !directory.isEmpty else { return "" }
        return URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.path
    }
}
