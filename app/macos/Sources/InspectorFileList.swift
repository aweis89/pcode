import AppKit
import SwiftUI

// The Files tab's list: the decisions (what it holds, in what order, when it folds away)
// as pure functions, then the column that draws them.

// MARK: - Decisions

/// One row of the `Changed` list.
struct ChangedFileRow: Identifiable, Equatable, Sendable {
    /// The file's display path, which is also what `focusedFilePath` holds.
    let id: String
    let absolutePath: String?
    let kind: FileChangeKind
    let basename: String
    /// The parent directory, only when another row has the same basename.
    let parentLabel: String?
    let added: Int
    let removed: Int
    let isStreaming: Bool

    var path: String { id }

    /// Spoken form: "Auth.swift, modified, 30 added, 8 removed".
    var accessibilityLabel: String {
        var parts = [parentLabel.map { "\(basename) in \($0)" } ?? basename, kind.accessibilityName]
        if added > 0 { parts.append("\(added) added") }
        if removed > 0 { parts.append("\(removed) removed") }
        if isStreaming { parts.append("being edited") }
        return parts.joined(separator: ", ")
    }
}

extension FileChangeKind {
    var accessibilityName: String {
        switch self {
        case .added: return "added"
        case .modified: return "modified"
        case .deleted: return "deleted"
        case .renamed: return "renamed"
        }
    }

    var tint: Color {
        switch self {
        case .added: return .green
        case .modified: return .orange
        case .deleted: return .red
        case .renamed: return .blue
        }
    }
}

/// Which tree rows carry a change mark in the `All` list.
struct FileTreeMarks: Equatable, Sendable {
    /// Changed files by absolute path.
    var kinds: [String: FileChangeKind] = [:]
    /// Every directory above a changed file, so a folded folder still shows it holds one.
    var directories: Set<String> = []

    static let none = FileTreeMarks()
}

enum InspectorFiles {
    // MARK: Layout

    /// Narrower than this, the tab can't hold the list and a readable viewer side by side,
    /// so the list becomes a dropdown under the toolbar.
    static let listCollapseWidth: CGFloat = 440
    static let minListWidth: CGFloat = 168
    static let maxListWidth: CGFloat = 264

    /// Code columns the diff tries to keep visible beside the list: a long line past this
    /// scrolls sideways anyway, so it shouldn't push the list away.
    static let diffReadableColumns = 100
    /// With lines wrapped nothing is clipped, but a column narrower than this wraps most lines.
    static let diffWrappedColumns = 60
    /// The diff's line-number gutter and +/- marker, plus the wrap margin, at a typical size.
    static let diffGutterAllowance: CGFloat = 56

    /// Narrower than `listCollapseWidth`, or too narrow to leave the viewer `minViewerWidth`
    /// beside the list: the list folds into the toolbar's dropdown.
    static func collapsesList(tabWidth: CGFloat, minViewerWidth: CGFloat = 0) -> Bool {
        tabWidth < listCollapseWidth || tabWidth - listWidth(tabWidth: tabWidth) - 1 < minViewerWidth
    }

    /// The widest diff line in columns (tabs as 4), stopping at `cap`.
    static func widestCodeColumns(in diffs: [FileDiff], cap: Int = diffReadableColumns) -> Int {
        var widest = 0
        for diff in diffs {
            for hunk in diff.hunks {
                for line in hunk.lines where line.kind != .meta {
                    var columns = 0
                    for byte in line.text.utf8 where byte & 0xC0 != 0x80 {  // one per character start
                        columns += byte == 9 ? 4 : 1
                        if columns >= cap { return cap }
                    }
                    widest = max(widest, columns)
                }
            }
        }
        return widest
    }

    /// How wide the diff viewer wants to be to show its code: the widest line up to
    /// `diffReadableColumns`, or up to `diffWrappedColumns` once lines wrap.
    static func minDiffViewerWidth(codeColumns: Int, charAdvance: CGFloat, wrapsLines: Bool) -> CGFloat {
        guard codeColumns > 0 else { return 0 }
        let columns = min(codeColumns, wrapsLines ? diffWrappedColumns : diffReadableColumns)
        return diffGutterAllowance + CGFloat(columns) * charAdvance
    }

    static let wrapIcon = "text.line.first.and.arrowtriangle.forward"

    /// The diff toolbar's wrap toggle tooltip, naming its key so it can be found and used
    /// without the mouse.
    static func wrapHelp(isOn: Bool) -> String {
        let key = DiffDocumentView.wrapShortcutLabel
        return isOn
            ? "Wrapping long lines (\(key) in the diff). Click to scroll sideways instead"
            : "Wrap long lines instead of scrolling sideways (\(key) in the diff)"
    }

    /// The options menu's entry for the inspector's full-width toggle, with its key.
    static func expandMenuTitle(isExpanded: Bool, shortcut: String?) -> String {
        let title = isExpanded ? "Restore Split" : "Expand to Full Width"
        return shortcut.map { "\(title) (\($0))" } ?? title
    }

    /// The list column's width beside the viewer: about a third, within readable bounds.
    static func listWidth(tabWidth: CGFloat) -> CGFloat {
        min(maxListWidth, max(minListWidth, (tabWidth * 0.34).rounded()))
    }

    /// Whether the list is drawn as a column: wide enough, and not hidden by the user.
    static func showsListColumn(tabWidth: CGFloat, showFileList: Bool, minViewerWidth: CGFloat = 0) -> Bool {
        showFileList && !collapsesList(tabWidth: tabWidth, minViewerWidth: minViewerWidth)
    }

    /// Whether the list is drawn as a column beside the viewer, auto-collapsing in Source
    /// mode when a file is open unless the user explicitly popped it open (`showFileListInSource`).
    static func showsListColumn(
        tabWidth: CGFloat,
        showFileList: Bool,
        viewerMode: FileViewerMode,
        hasOpenFile: Bool,
        showFileListInSource: Bool,
        minViewerWidth: CGFloat = 0
    ) -> Bool {
        guard !collapsesList(tabWidth: tabWidth, minViewerWidth: minViewerWidth) else { return false }
        if viewerMode == .source && hasOpenFile {
            return showFileListInSource
        }
        return showFileList
    }

    /// Structured breadcrumb components (`project > dir > file.swift`) for a file's display path.
    struct PathBreadcrumb: Equatable, Sendable {
        let directories: [String]
        let filename: String
    }

    /// Splits a file's display path into breadcrumb directory segments and filename,
    /// prefixing the workspace folder name for relative paths (matching Antigravity's
    /// `project > dir > file.swift` breadcrumb).
    static func pathBreadcrumb(forDisplayPath path: String, workspaceName: String? = nil) -> PathBreadcrumb {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PathBreadcrumb(directories: [], filename: "")
        }
        let isAbsolute = trimmed.hasPrefix("/") || trimmed.hasPrefix("~")
        let normalized = trimmed.hasPrefix("./") ? String(trimmed.dropFirst(2)) : trimmed
        let rawParts = normalized.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        guard let filename = rawParts.last else {
            return PathBreadcrumb(directories: [], filename: trimmed)
        }
        var directories = Array(rawParts.dropLast())
        if !isAbsolute, let workspaceName, !workspaceName.isEmpty, directories.first != workspaceName {
            directories.insert(workspaceName, at: 0)
        }
        return PathBreadcrumb(directories: directories, filename: filename)
    }

    /// Subtle SF Symbol and accent tint for a filename in breadcrumbs and editor tabs.
    static func fileIcon(forFilename filename: String) -> (systemImage: String, tint: Color?) {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "swift":
            return ("swift", Color.orange.opacity(0.85))
        case "py", "pyi":
            return ("chevron.left.forwardslash.chevron.right", Color.blue.opacity(0.80))
        case "ts", "tsx", "mts", "cts":
            return ("chevron.left.forwardslash.chevron.right", Color.cyan.opacity(0.80))
        case "js", "jsx", "mjs", "cjs":
            return ("chevron.left.forwardslash.chevron.right", Color.yellow.opacity(0.80))
        case "rs":
            return ("gearshape", Color.orange.opacity(0.75))
        case "go":
            return ("chevron.left.forwardslash.chevron.right", Color.teal.opacity(0.80))
        case "md", "markdown":
            return ("doc.richtext", Color.secondary)
        case "json", "jsonc", "yaml", "yml", "toml":
            return ("curlybraces", Color.secondary)
        case "sh", "bash", "zsh":
            return ("terminal", Color.green.opacity(0.75))
        default:
            return ("doc.text", nil)
        }
    }

    // MARK: Changed list

    /// `diffs` as list rows, most recently modified first. A file that appears more than
    /// once (the session's edit stream has one entry per edit) is listed once, with its
    /// counts summed and the newest entry's status. The parent directory is kept only for
    /// basenames that collide.
    static func changedRows(from diffs: [FileDiff]) -> [ChangedFileRow] {
        struct Merged {
            var latest: FileDiff
            var added: Int
            var removed: Int
            var isStreaming: Bool
            var firstIndex: Int
        }
        var merged: [String: Merged] = [:]
        for (index, diff) in diffs.enumerated() {
            if var entry = merged[diff.path] {
                entry.added += diff.added
                entry.removed += diff.removed
                entry.isStreaming = entry.isStreaming || diff.isStreaming
                if diff.lastModifiedAt >= entry.latest.lastModifiedAt { entry.latest = diff }
                merged[diff.path] = entry
            } else {
                merged[diff.path] = Merged(
                    latest: diff, added: diff.added, removed: diff.removed,
                    isStreaming: diff.isStreaming, firstIndex: index)
            }
        }
        let ordered = merged.values.sorted { lhs, rhs in
            if lhs.latest.lastModifiedAt != rhs.latest.lastModifiedAt {
                return lhs.latest.lastModifiedAt > rhs.latest.lastModifiedAt
            }
            return lhs.firstIndex < rhs.firstIndex
        }
        var basenameCounts: [String: Int] = [:]
        for entry in ordered { basenameCounts[entry.latest.basename, default: 0] += 1 }
        return ordered.map { entry in
            let diff = entry.latest
            let collides = (basenameCounts[diff.basename] ?? 0) > 1
            return ChangedFileRow(
                id: diff.path,
                absolutePath: diff.absolutePath,
                kind: diff.kind,
                basename: diff.basename,
                parentLabel: collides && !diff.parentDirectory.isEmpty ? diff.parentDirectory : nil,
                added: entry.added,
                removed: entry.removed,
                isStreaming: entry.isStreaming)
        }
    }

    /// The scope's files in list order, for a viewer that should read top to bottom as the
    /// list beside it does.
    static func mostRecentFirst(_ diffs: [FileDiff]) -> [FileDiff] {
        diffs.enumerated().sorted { lhs, rhs in
            if lhs.element.lastModifiedAt != rhs.element.lastModifiedAt {
                return lhs.element.lastModifiedAt > rhs.element.lastModifiedAt
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    // MARK: All list

    static func absolutePath(of diff: FileDiff, sessionDirectory: String?) -> String? {
        if let absolute = diff.absolutePath, !absolute.isEmpty {
            return URL(fileURLWithPath: absolute).standardizedFileURL.path
        }
        if (diff.path as NSString).isAbsolutePath {
            return URL(fileURLWithPath: diff.path).standardizedFileURL.path
        }
        guard let sessionDirectory, !sessionDirectory.isEmpty else { return nil }
        return URL(fileURLWithPath: sessionDirectory, isDirectory: true)
            .appendingPathComponent(diff.path).standardizedFileURL.path
    }

    /// The change marks the directory tree shows for `diffs`: each changed file, and every
    /// directory between it and `sessionDirectory`.
    static func treeMarks(for diffs: [FileDiff], sessionDirectory: String?) -> FileTreeMarks {
        var marks = FileTreeMarks()
        let root = sessionDirectory.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path }
        for diff in diffs {
            guard let path = absolutePath(of: diff, sessionDirectory: sessionDirectory) else { continue }
            marks.kinds[path] = diff.kind
            var directory = (path as NSString).deletingLastPathComponent
            while directory.count > 1, directory != root, !marks.directories.contains(directory) {
                marks.directories.insert(directory)
                directory = (directory as NSString).deletingLastPathComponent
            }
        }
        return marks
    }

    /// The directories to unfold so `path` is visible in the tree under `root`, outermost first.
    static func directoriesToReveal(_ path: String, under root: String) -> [String] {
        let rootPath = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
        let filePath = URL(fileURLWithPath: path).standardizedFileURL.path
        guard filePath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") else { return [] }
        var result: [String] = []
        var directory = (filePath as NSString).deletingLastPathComponent
        while directory.count > rootPath.count {
            result.append(directory)
            directory = (directory as NSString).deletingLastPathComponent
        }
        return result.reversed()
    }

    // MARK: Viewer

    /// The scope's diff of the file the source editor has open, if it has one.
    static func diff(
        forSourcePath sourcePath: String?, in diffs: [FileDiff], sessionDirectory: String?
    ) -> FileDiff? {
        guard let sourcePath, !sourcePath.isEmpty else { return nil }
        let wanted = URL(fileURLWithPath: sourcePath).standardizedFileURL.path
        return diffs.first { absolutePath(of: $0, sessionDirectory: sessionDirectory) == wanted }
    }

    /// The diffs the viewer scrolls through.
    /// - `Changed`: every changed file in the scope, in list order; or the session's edits
    ///   one by one, oldest first, when it is set to stream them.
    /// - `All`: only the selected file's diff, since the list beside it is the whole tree.
    static func viewerDiffs(
        filter: FileListFilter,
        scope: DiffScope,
        sessionMode: SessionDiffViewMode,
        scopeFiles: [FileDiff],
        streamEdits: [FileDiff],
        sourcePath: String?,
        sessionDirectory: String?
    ) -> [FileDiff] {
        switch filter {
        case .changed:
            if isEditStream(scope: scope, sessionMode: sessionMode) {
                return editStream(streamEdits, files: scopeFiles)
            }
            return mostRecentFirst(scopeFiles)
        case .all:
            return diff(forSourcePath: sourcePath, in: scopeFiles, sessionDirectory: sessionDirectory)
                .map { [$0] } ?? []
        }
    }

    /// The session's edits, oldest first, with the files only shell commands changed among them
    /// at the time they were last written.
    static func editStream(_ edits: [FileDiff], files: [FileDiff]) -> [FileDiff] {
        let edited = Set(edits.map(\.path))
        let others = files.filter { !edited.contains($0.path) && !$0.rawPatch.isEmpty }
            .sorted { $0.lastModifiedAt < $1.lastModifiedAt }
        guard !others.isEmpty else { return edits }
        var stream: [FileDiff] = []
        var rest = others[...]
        for edit in edits {
            while let file = rest.first, file.lastModifiedAt < edit.lastModifiedAt {
                stream.append(file)
                rest.removeFirst()
            }
            stream.append(edit)
        }
        return stream + rest
    }

    /// The list header's segment for a filter and scope. A single edit opened from the
    /// transcript belongs to the session.
    static func listSegment(filter: FileListFilter, scope: DiffScope) -> FileListSegment {
        if filter == .all { return .all }
        return scope == .branch ? .branch : .session
    }

    /// The session's edits shown one by one as they land, pinned to the newest at the bottom.
    static func isEditStream(scope: DiffScope, sessionMode: SessionDiffViewMode) -> Bool {
        scope == .session && sessionMode == .stream
    }

    /// `Diff` is always there for the changed list; in the tree it needs the selected file
    /// to have a diff in the scope.
    static func isDiffAvailable(filter: FileListFilter, selectedFileHasDiff: Bool) -> Bool {
        filter == .changed || selectedFileHasDiff
    }

    /// What the viewer shows: the mode asked for, or Source when there is no diff to show.
    static func effectiveViewerMode(
        requested: FileViewerMode, filter: FileListFilter, selectedFileHasDiff: Bool
    ) -> FileViewerMode {
        isDiffAvailable(filter: filter, selectedFileHasDiff: selectedFileHasDiff) ? requested : .source
    }

    /// Foreground opacity for segmented tab count badges (selected uses `Color.primary`,
    /// unselected uses `Color.secondary` — never `.tertiary`, which nearly vanishes on dark chrome).
    static func segmentBadgeOpacity(selected: Bool, isDark: Bool) -> Double {
        if selected {
            return isDark ? 0.78 : 0.65
        }
        return isDark ? 0.90 : 0.78
    }

    static func segmentBadgeColor(selected: Bool, isDark: Bool) -> Color {
        let opacity = segmentBadgeOpacity(selected: selected, isDark: isDark)
        return (selected ? Color.primary : Color.secondary).opacity(opacity)
    }
}

// MARK: - Shared controls

/// A compact segmented control in the inspector's own style: quieter than `Picker(.segmented)`
/// and sized to sit in a 28pt toolbar row.
struct InspectorSegments<Value: Hashable>: View {
    struct Segment: Identifiable {
        let value: Value
        let title: String
        var badge: String?
        var isEnabled: Bool = true
        var help: String = ""
        var id: Value { value }
    }

    let segments: [Segment]
    @Binding var selection: Value
    let accessibilityLabel: String
    var onReselect: ((Value) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 1) {
            ForEach(segments) { segment in
                let selected = segment.value == selection
                Button {
                    guard segment.isEnabled else { return }
                    if selected {
                        onReselect?(segment.value)
                        return
                    }
                    withAnimation(Motion.selectionGlide(reduceMotion: reduceMotion)) { selection = segment.value }
                } label: {
                    HStack(spacing: 4) {
                        Text(segment.title)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                        if let badge = segment.badge {
                            Text(badge)
                                .font(.system(size: 9.5, weight: selected ? .semibold : .medium).monospacedDigit())
                                .foregroundStyle(InspectorFiles.segmentBadgeColor(selected: selected, isDark: isDark))
                        }
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(selected ? Color.primary : Color.secondary.opacity(isDark ? 0.95 : 0.85))
                    .opacity(segment.isEnabled ? 1 : 0.4)
                    .padding(.horizontal, 7.5)
                    .frame(height: 19)
                    .background(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(selected ? Color.primary.opacity(isDark ? 0.13 : 0.0) : .clear)
                            .background(
                                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                    .fill(selected && !isDark ? Color.white : .clear)
                                    .shadow(color: .black.opacity(selected && !isDark ? 0.14 : 0), radius: 0.8, y: 0.5)
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!segment.isEnabled)
                .help(segment.help)
                .accessibilityLabel(segment.badge.map { "\(segment.title), \($0)" } ?? segment.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.055 : 0.055))
        )
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// A 24pt icon button for inspector toolbars, tinted while its toggle is on.
struct InspectorIconButton: View {
    let systemImage: String
    let label: String
    var isOn: Bool = false
    var help: String?
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isOn ? Color.accentColor : Color.secondary.opacity(hovered ? 1.0 : 0.78))
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            isOn
                                ? Color.accentColor.opacity(isDark ? 0.18 : 0.12)
                                : Color.primary.opacity(hovered ? (isDark ? 0.08 : 0.06) : 0)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help ?? label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }
}

// MARK: - List column

/// The Files tab's list: `Session | Branch | All` over the session's edits, the branch's git
/// changes, or the workspace tree. Drawn as a column beside the viewer, or inside the
/// toolbar's dropdown when the tab is too narrow for both.
struct InspectorFileListView: View {
    @ObservedObject var state: InspectorState
    @ObservedObject var filesStore: InspectorFilesStore
    let rows: [ChangedFileRow]
    let marks: FileTreeMarks
    /// The path the viewer is on: a changed row's display path, or the source editor's file.
    let selectedChangedPath: String?
    let isLoading: Bool
    /// The `Session` segment's count, live even while another segment is selected.
    let sessionFileCount: Int
    /// Rows to mark as uncommitted; empty outside the full branch list.
    let uncommittedPaths: Set<String>
    let branchState: BranchViewState
    let onSelectScope: (DiffScope) -> Void
    let onSelectChanged: (ChangedFileRow) -> Void
    let onSelectTreeFile: (String) -> Void
    let onRefresh: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredRow: String?

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        VStack(spacing: 0) {
            header
                .frame(height: InspectorFilesTabView.listHeaderHeight)
            Divider().opacity(0.6)
            switch state.fileListFilter {
            case .changed: changedList
            case .all: treeList
            }
        }
        .onChange(of: state.fileListFilter) { filter in
            if filter == .all { filesStore.ensureTreeAndIndexLoaded() }
        }
        .onAppear {
            if state.fileListFilter == .all { filesStore.ensureTreeAndIndexLoaded() }
        }
    }

    // MARK: Header

    private var header: some View {
        // The counts are the first thing to go in a narrow column.
        ViewThatFits(in: .horizontal) {
            listSegments(showsCounts: true)
            listSegments(showsCounts: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 8)
        .padding(.trailing, 6)
    }

    private func listSegments(showsCounts: Bool) -> some View {
        let branchCount = state.fileListFilter == .changed && state.diffScope == .branch && !rows.isEmpty
            ? rows.count : nil
        return InspectorSegments(
            segments: [
                .init(
                    value: FileListSegment.session, title: "Session",
                    badge: showsCounts && sessionFileCount > 0 ? "\(sessionFileCount)" : nil,
                    help: "Files this session changed, merged or not"),
                .init(
                    value: FileListSegment.branch, title: "Branch",
                    badge: showsCounts ? branchCount.map { "\($0)" } : nil,
                    help: branchState.baseBranchName.map { "Git changes since \($0), including uncommitted ones" }
                        ?? "Git changes on this branch, including uncommitted ones"),
                .init(value: FileListSegment.all, title: "All", help: "Every file in the workspace"),
            ],
            selection: Binding(
                get: { InspectorFiles.listSegment(filter: state.fileListFilter, scope: state.diffScope) },
                set: { selectSegment($0) }),
            accessibilityLabel: "File list",
            onReselect: { segment in
                if segment == .session && state.diffScope.isOpenedFromTranscript {
                    onSelectScope(.session)
                }
            })
    }

    private func selectSegment(_ segment: FileListSegment) {
        switch segment {
        case .session:
            state.fileListFilter = .changed
            onSelectScope(.session)
        case .branch:
            state.fileListFilter = .changed
            onSelectScope(.branch)
        case .all:
            if state.diffScope.isOpenedFromTranscript {
                onSelectScope(.session)
            }
            state.fileListFilter = .all
        }
    }

    /// Over the branch list: narrow it to uncommitted changes, see the base, refresh.
    private var branchBar: some View {
        let toggleDisabled = branchState.isLoading || branchState.isNotAGitRepo || branchState.lacksBaseBranch
        let toggleOn = !branchState.isNotAGitRepo && branchState.effectiveUncommittedOnly
        let toggleHelp: String = {
            if branchState.isNotAGitRepo {
                return "Not a git repository"
            }
            if branchState.lacksBaseBranch {
                return "No base branch detected — showing uncommitted changes against HEAD"
            }
            return state.uncommittedOnly
                ? "Showing uncommitted changes against HEAD. Click to show the whole branch"
                : "Show only uncommitted changes, diffed against HEAD"
        }()
        let baseRef = branchState.effectiveUncommittedOnly ? nil : branchState.baseBranchName

        return HStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    uncommittedTogglePill(
                        title: "Uncommitted only", isOn: toggleOn, isDisabled: toggleDisabled, help: toggleHelp)
                    Spacer(minLength: 0)
                    if let baseRef {
                        baseBranchLabel(baseRef)
                    }
                }
                HStack(spacing: 0) {
                    uncommittedTogglePill(
                        title: "Uncommitted only", isOn: toggleOn, isDisabled: toggleDisabled, help: toggleHelp)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 0) {
                    uncommittedTogglePill(
                        title: "Uncommitted", isOn: toggleOn, isDisabled: toggleDisabled, help: toggleHelp)
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
                    .frame(width: 18, height: 18)
                    .accessibilityLabel("Loading git changes")
            } else {
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Refresh git changes")
                .accessibilityLabel("Refresh")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
    }

    private func uncommittedTogglePill(
        title: String, isOn: Bool, isDisabled: Bool, help: String
    ) -> some View {
        // Wrap the disabled button so `.help(...)` still displays hover tooltips on macOS.
        HStack(spacing: 0) {
            Button {
                state.uncommittedOnly.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(title)
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background(
                    Capsule().fill(
                        isOn
                            ? Color.accentColor.opacity(isDark ? 0.22 : 0.13)
                            : Color.primary.opacity(isDark ? 0.07 : 0.05)))
                .opacity(isDisabled ? (branchState.isNotAGitRepo ? 0.45 : 0.65) : 1)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .accessibilityLabel("Uncommitted only")
            .accessibilityHint(help)
            .accessibilityAddTraits(isOn ? [.isSelected] : [])
        }
        .contentShape(Capsule())
        .help(help)
    }

    private func baseBranchLabel(_ baseBranchName: String) -> some View {
        Text("vs \(baseBranchName)")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .help("Compared with the merge base of \(baseBranchName)")
    }

    /// Over the list while showing one edit or commit clicked in the transcript: dismiss back
    /// to Session.
    private var openedFromTranscriptBar: some View {
        HStack(spacing: 6) {
            Text(state.diffScope.isSingleEdit ? "Single edit" : state.diffScope.displayTitle)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 2)

            Button {
                onSelectScope(.session)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Back to all session edits")
            .accessibilityLabel("Show all session edits")
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
    }

    // MARK: Changed

    @ViewBuilder
    private var changedList: some View {
        if state.diffScope == .branch {
            branchBar
            Divider().opacity(0.4)
        } else if state.diffScope.isOpenedFromTranscript {
            openedFromTranscriptBar
            Divider().opacity(0.4)
        }
        if rows.isEmpty {
            if isLoading {
                listEmptyState(title: "Loading…", detail: nil)
            } else {
                changedEmptyState
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { row in
                            changedRow(row)
                                .id(row.id)
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 5)
                }
                .onChange(of: selectedChangedPath) { path in
                    guard let path else { return }
                    withAnimation(Motion.scroll(reduceMotion: reduceMotion)) { proxy.scrollTo(path) }
                }
            }
        }
    }

    /// Empty, each list points at the one most likely to have something.
    @ViewBuilder
    private var changedEmptyState: some View {
        switch state.diffScope {
        case .session:
            listEmptyState(
                title: "No edits by this session",
                detail: "Changes already in the working tree are under Branch.",
                action: ("Show branch changes", { selectSegment(.branch) }))
        case .branch where branchState.gitError != nil:
            listEmptyState(
                title: "Couldn't load git diffs", detail: branchState.gitError,
                action: ("Retry", onRefresh))
        case .branch where branchState.isNotAGitRepo:
            listEmptyState(
                title: "Not a git repository", detail: "Git diffs aren't available in this folder.")
        case .branch where branchState.lacksBaseBranch:
            listEmptyState(
                title: "Working tree is clean", detail: "No base branch to compare against.")
        case .branch where state.uncommittedOnly:
            listEmptyState(
                title: "Everything is committed", detail: nil,
                action: ("Show all branch changes", { state.uncommittedOnly = false }))
        case .branch:
            listEmptyState(
                title: "No branch changes",
                detail: branchState.baseBranchName.map {
                    "Nothing differs from \($0)." + (sessionFileCount > 0 ? " Merged work stays under Session." : "")
                },
                action: sessionFileCount > 0 ? ("Show session changes", { selectSegment(.session) }) : nil)
        case .singleEdit:
            listEmptyState(title: "Edit unavailable", detail: nil)
        case .commit:
            listEmptyState(title: "No changes in this commit", detail: nil)
        }
    }

    private func changedRow(_ row: ChangedFileRow) -> some View {
        let selected = row.path == selectedChangedPath
        let unseen = state.unseenUpdatedFiles.contains(row.path)
        let uncommitted = uncommittedPaths.contains(row.path)
        return Button {
            onSelectChanged(row)
        } label: {
            HStack(spacing: 6) {
                statusBadge(row.kind)

                HStack(spacing: 5) {
                    Text(row.basename)
                        .font(.system(size: 11.5, weight: selected ? .medium : .regular))
                        .foregroundStyle(row.kind == .deleted ? .secondary : .primary)
                        .strikethrough(row.kind == .deleted, color: .secondary.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    if let parent = row.parentLabel {
                        Text(parent)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    if row.isStreaming || unseen {
                        InspectorPulseDot(pulsing: row.isStreaming)
                    }
                    if uncommitted {
                        Circle()
                            .fill(Color.orange.opacity(isDark ? 0.9 : 0.8))
                            .frame(width: 5, height: 5)
                            .help("Uncommitted changes")
                            .accessibilityHidden(true)
                    }
                }

                Spacer(minLength: 4)

                DiffStatText(added: row.added, removed: row.removed)
            }
            .padding(.leading, 6)
            .padding(.trailing, 7)
            .frame(height: 24)
            .background(rowBackground(selected: selected, hovered: hoveredRow == row.id))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredRow = $0 ? row.id : (hoveredRow == row.id ? nil : hoveredRow) }
        .help(uncommitted ? "\(row.path) (uncommitted)" : row.path)
        .accessibilityLabel(uncommitted ? "\(row.accessibilityLabel), uncommitted" : row.accessibilityLabel)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func statusBadge(_ kind: FileChangeKind) -> some View {
        Text(kind.badge)
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .foregroundStyle(kind.tint.opacity(isDark ? 0.95 : 0.9))
            .frame(width: 14, height: 14)
            .background(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(kind.tint.opacity(isDark ? 0.18 : 0.13))
            )
            .accessibilityHidden(true)
    }

    private func rowBackground(selected: Bool, hovered: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(
                selected
                    ? Color.accentColor.opacity(isDark ? 0.24 : 0.15)
                    : Color.primary.opacity(hovered ? (isDark ? 0.06 : 0.045) : 0)
            )
    }

    // MARK: All

    private var treeList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if !filesStore.recentlyReadPaths.isEmpty {
                        sectionLabel("Recently Read")
                        ForEach(filesStore.recentlyReadPaths.prefix(5), id: \.self) { path in
                            treeFileRow(
                                id: "recent:\(path)", path: path,
                                name: (path as NSString).lastPathComponent,
                                depth: 0, icon: "eye", help: filesStore.displayPath(for: path))
                        }
                        sectionLabel((filesStore.sessionDirectory as NSString).lastPathComponent)
                    }

                    ForEach(filesStore.treeEntries) { entry in
                        if entry.isDirectory {
                            treeDirectoryRow(entry)
                        } else {
                            treeFileRow(
                                id: entry.id, path: entry.path, name: entry.name,
                                depth: entry.depth, icon: nil, help: entry.relativePath)
                                .id(entry.path)
                        }
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 5)
            }
            .onChange(of: filesStore.activeFilePath) { path in
                guard let path else { return }
                withAnimation(Motion.scroll(reduceMotion: reduceMotion)) { proxy.scrollTo(path) }
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 9.5, weight: .semibold))
            .kerning(0.4)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .padding(.leading, 6)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func treeDirectoryRow(_ entry: FileTreeEntry) -> some View {
        let expanded = filesStore.expandedDirectories.contains(entry.path)
        let holdsChange = marks.directories.contains(entry.path)
        return Button {
            filesStore.toggleDirectory(entry.path)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 10)
                Image(systemName: expanded ? "folder.fill" : "folder")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 15)
                Text(entry.name)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if holdsChange && !expanded {
                    Circle()
                        .fill(Color.orange.opacity(0.85))
                        .frame(width: 5, height: 5)
                        .padding(.trailing, 4)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, CGFloat(entry.depth) * 12 + 4)
            .padding(.trailing, 7)
            .frame(height: 24)
            .background(rowBackground(selected: false, hovered: hoveredRow == entry.id))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredRow = $0 ? entry.id : (hoveredRow == entry.id ? nil : hoveredRow) }
        .help(entry.relativePath)
        .accessibilityLabel("\(entry.name), folder\(holdsChange ? ", contains changes" : "")")
        .accessibilityValue(expanded ? "expanded" : "collapsed")
    }

    private func treeFileRow(
        id: String, path: String, name: String, depth: Int, icon: String?, help: String
    ) -> some View {
        let selected = path == filesStore.activeFilePath
        let kind = marks.kinds[path]
        return Button {
            onSelectTreeFile(path)
        } label: {
            HStack(spacing: 4) {
                Color.clear.frame(width: 10, height: 1)
                Image(systemName: icon ?? "doc")
                    .font(.system(size: 10.5))
                    .foregroundStyle(kind.map { $0.tint.opacity(0.9) } ?? Color.secondary.opacity(0.8))
                    .frame(width: 15)
                Text(name)
                    .font(.system(size: 11.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let kind {
                    Text(kind.badge)
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(kind.tint.opacity(isDark ? 0.95 : 0.9))
                        .frame(width: 14)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, CGFloat(depth) * 12 + 4)
            .padding(.trailing, 7)
            .frame(height: 24)
            .background(rowBackground(selected: selected, hovered: hoveredRow == id))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredRow = $0 ? id : (hoveredRow == id ? nil : hoveredRow) }
        .help(help)
        .accessibilityLabel(kind.map { "\(name), \($0.accessibilityName)" } ?? name)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func listEmptyState(
        title: String, detail: String?, action: (title: String, run: () -> Void)? = nil
    ) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            if let action {
                Button(action.title, action: action.run)
                    .buttonStyle(.link)
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// `+N −M` in the diff's green and red, right-aligned in a list row.
struct DiffStatText: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: 4) {
            if added > 0 {
                Text("+\(added)").foregroundStyle(Color.green.opacity(0.9))
            }
            if removed > 0 {
                Text("−\(removed)").foregroundStyle(Color.red.opacity(0.9))
            }
        }
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// The accent dot for "an edit is landing here" (pulsing) or "landed while you were
/// elsewhere" (steady). Driven by Core Animation so it never ticks the root SwiftUI graph.
struct InspectorPulseDot: View {
    let pulsing: Bool
    @Environment(\.pcodeWindowOnScreen) private var onScreen

    var body: some View {
        PulseDotRepresentable(
            pulsing: pulsing,
            diameter: 5.5,
            minOpacity: 0.35,
            duration: Motion.scaled(Motion.pulseDuration),
            environmentOnScreen: onScreen
        )
        .frame(width: 5.5, height: 5.5)
        .accessibilityHidden(true)
    }
}
