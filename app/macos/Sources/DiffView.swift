import AppKit
import Foundation
import SwiftUI

// MARK: - Syntax Highlighting Cache for Diff Views

/// Per-view cache that tokenizes diff lines asynchronously via `SyntaxHighlighter`
/// and splits token streams cleanly per line so multi-line constructs stay highlighted.
@MainActor
final class DiffSyntaxStore: ObservableObject {
    static let maxCacheEntries = 256

    private let highlighter: any SyntaxHighlighter
    private var tokensByKey: [String: [[SyntaxToken]]] = [:]
    private var keyOrder: [String] = []
    private var inFlight: Set<String> = []
    private var tokensReadyObservers: [UUID: @MainActor (String) -> Void] = [:]

    init(highlighter: any SyntaxHighlighter = PrismSyntaxHighlighter.shared) {
        self.highlighter = highlighter
    }

    /// Register a targeted callback invoked when a hunk finishes async tokenization.
    /// Native AppKit views use this to redraw only the affected mounted rows without
    /// triggering a full SwiftUI view-tree invalidation.
    @discardableResult
    func addTokensReadyObserver(_ handler: @escaping @MainActor (String) -> Void) -> UUID {
        let id = UUID()
        tokensReadyObservers[id] = handler
        return id
    }

    func removeTokensReadyObserver(_ id: UUID) {
        tokensReadyObservers.removeValue(forKey: id)
    }

    /// Returns cached per-line tokens if available, or kicks off an async tokenization pass.
    func lineTokens(for lines: [String], language: String?) -> [[SyntaxToken]]? {
        guard !lines.isEmpty else { return [] }
        let lang = PrismSyntaxHighlighter.normalizeLanguage(language)
        guard lang != "plain" else { return nil }
        let joined = lines.joined(separator: "\n")
        let key = "\(lang)\u{0}\(joined)"
        return lineTokens(forPrecomputedKey: key, joinedCode: joined, lineCount: lines.count, normalizedLanguage: lang)
    }

    /// Fast-path lookup using a precomputed `(key, joinedCode)` built once per hunk, avoiding
    /// per-line string joins and hashing during 120fps scrolling.
    func lineTokens(
        forPrecomputedKey key: String,
        joinedCode: String,
        lineCount: Int,
        normalizedLanguage lang: String
    ) -> [[SyntaxToken]]? {
        guard lineCount > 0, lang != "plain" else { return nil }
        if let cached = tokensByKey[key] {
            return cached
        }

        if let syncTokens = highlighter.cachedTokens(code: joinedCode, language: lang) {
            let split = Self.splitTokensByLine(syncTokens, lineCount: lineCount)
            storeTokens(split, forKey: key)
            return split
        }

        if !inFlight.contains(key) {
            inFlight.insert(key)
            let hl = highlighter
            let expectedCount = lineCount
            Task { [weak self] in
                let raw = await hl.tokenize(code: joinedCode, language: lang)
                let split = Self.splitTokensByLine(raw, lineCount: expectedCount)
                await MainActor.run {
                    guard let self else { return }
                    self.inFlight.remove(key)
                    self.storeTokens(split, forKey: key)
                    if self.tokensReadyObservers.isEmpty {
                        self.objectWillChange.send()
                    } else {
                        for observer in self.tokensReadyObservers.values {
                            observer(key)
                        }
                    }
                }
            }
        }
        return nil
    }

    private func storeTokens(_ tokens: [[SyntaxToken]], forKey key: String) {
        let isNew = tokensByKey[key] == nil
        tokensByKey[key] = tokens
        if isNew {
            keyOrder.append(key)
        }
        while tokensByKey.count > Self.maxCacheEntries, !keyOrder.isEmpty {
            let oldest = keyOrder.removeFirst()
            tokensByKey.removeValue(forKey: oldest)
        }
    }

    /// Split a flat `[SyntaxToken]` array (representing `\n`-joined lines) into per-line token arrays.
    static func splitTokensByLine(_ tokens: [SyntaxToken], lineCount: Int) -> [[SyntaxToken]] {
        var result: [[SyntaxToken]] = [[]]
        result.reserveCapacity(max(1, lineCount))

        for token in tokens {
            let pieces = token.content.split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, piece) in pieces.enumerated() {
                if idx > 0 {
                    result.append([])
                }
                if !piece.isEmpty {
                    result[result.count - 1].append(SyntaxToken(content: String(piece), kind: token.kind))
                }
            }
        }

        while result.count < lineCount {
            result.append([])
        }
        return result
    }

    /// Build a styled SwiftUI `AttributedString` combining syntax tokens with intraline word-diff tints.
    static func renderedLine(
        text: String,
        tokens: [SyntaxToken]?,
        intralineSpans: [IntralineSpan],
        lineKind: DiffLine.Kind,
        font: NSFont,
        palette: SyntaxPalette,
        isDark: Bool
    ) -> AttributedString {
        let mutable = NSMutableAttributedString()
        mutable.beginEditing()

        if let tokens, !tokens.isEmpty {
            for token in tokens {
                mutable.append(NSAttributedString(
                    string: token.content,
                    attributes: [
                        .font: font,
                        .foregroundColor: palette.color(for: token.kind),
                    ]
                ))
            }
        } else {
            let fallbackColor: NSColor = (lineKind == .meta) ? palette.comment : palette.plain
            mutable.append(NSAttributedString(
                string: text,
                attributes: [
                    .font: font,
                    .foregroundColor: fallbackColor,
                ]
            ))
        }

        // Overlay intraline word-diff background tints using exact UTF-16 ranges.
        if !intralineSpans.isEmpty && (lineKind == .added || lineKind == .deleted) {
            let totalUTF16 = mutable.length
            let tint: NSColor = lineKind == .added
                ? NSColor.systemGreen.withAlphaComponent(isDark ? 0.34 : 0.28)
                : NSColor.systemRed.withAlphaComponent(isDark ? 0.34 : 0.28)

            for span in intralineSpans where span.emphasized {
                let start = max(0, min(span.range.lowerBound, totalUTF16))
                let end = max(start, min(span.range.upperBound, totalUTF16))
                let length = end - start
                if length > 0 {
                    mutable.addAttribute(.backgroundColor, value: tint, range: NSRange(location: start, length: length))
                }
            }
        }

        mutable.endEditing()
        return AttributedString(mutable)
    }
}

// MARK: - Diff Viewer

/// The Files tab's diff viewer: every diff it is given in one continuous scroll with sticky
/// file headers, live session edits, line selection and expandable context. The toolbar that
/// drives it (scope, Follow, layout) belongs to `InspectorFilesTabView`, which reaches
/// it through `InspectorState`.
struct DiffViewer: View {
    @ObservedObject var state: InspectorState
    let diffs: [FileDiff]
    let actions: InspectorActions
    /// The diffs are the session's edits one by one, oldest first: Follow pins the bottom
    /// instead of scrolling to the latest file.
    let followsBottom: Bool
    let isLoading: Bool
    let notAGitRepo: Bool
    let lacksBaseBranch: Bool
    let emptyMessage: String?
    let codeFont: NSFont?
    let surfaceBackground: Color
    let foregroundColor: NSColor?
    /// An immutable single-file review supplies its own navigation, not live checkout actions.
    let showsFileHeaders: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var syntaxStore: DiffSyntaxStore

    @State private var selection: DiffSelection?
    @State private var selectionAnchor: (path: String, line: Int)?
    @State private var expandedGaps: [DiffExpandedGapKey: [DiffLine]] = [:]
    @State private var updates = DiffUpdateTracker()
    @State private var copiedPath: String?
    @State private var containerWidth: CGFloat = 460
    @State private var scrollToBottomToken: Int = 0
    @State private var scrollToFileRequest: (id: String, token: Int, animated: Bool)?
    @State private var suppressNextFocusScroll: Bool = false

    /// Minimum pane width before Side-by-Side layout is enabled without expanding the Inspector.
    static let sideBySideMinWidth: CGFloat = 640

    init(
        state: InspectorState,
        diffs: [FileDiff],
        actions: InspectorActions = .noop,
        followsBottom: Bool = false,
        isLoading: Bool = false,
        notAGitRepo: Bool = false,
        lacksBaseBranch: Bool = false,
        emptyMessage: String? = nil,
        highlighter: any SyntaxHighlighter = PrismSyntaxHighlighter.shared,
        codeFont: NSFont? = nil,
        surfaceBackground: Color = Color(nsColor: .textBackgroundColor),
        foregroundColor: NSColor? = nil,
        showsFileHeaders: Bool = true
    ) {
        self.state = state
        self.diffs = diffs
        self.actions = actions
        self.followsBottom = followsBottom
        self.isLoading = isLoading
        self.notAGitRepo = notAGitRepo
        self.lacksBaseBranch = lacksBaseBranch
        self.emptyMessage = emptyMessage
        self.codeFont = codeFont
        self.surfaceBackground = surfaceBackground
        self.foregroundColor = foregroundColor
        self.showsFileHeaders = showsFileHeaders
        self._syntaxStore = StateObject(wrappedValue: DiffSyntaxStore(highlighter: highlighter))
    }

    private var isDark: Bool { colorScheme == .dark }

    private var resolvedCodeFont: NSFont {
        if let codeFont { return codeFont }
        if let jb = NSFont(name: "JetBrainsMono-Regular", size: 11) {
            return jb
        }
        return NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    }

    /// Side by side needs the room: an expanded inspector, or a viewer this wide.
    static func canUseSideBySide(viewerWidth: CGFloat, isExpanded: Bool) -> Bool {
        isExpanded || viewerWidth >= sideBySideMinWidth
    }

    private var canUseSideBySide: Bool {
        Self.canUseSideBySide(viewerWidth: containerWidth, isExpanded: state.isExpanded)
    }

    private var effectiveLayout: DiffLayout {
        (state.diffLayout == .sideBySide && canUseSideBySide) ? .sideBySide : .unified
    }

    var body: some View {
        GeometryReader { geo in
            contentArea
            .onAppear {
                containerWidth = geo.size.width
                updates = DiffUpdateTracker(showing: diffs)
            }
            .onChange(of: geo.size.width) { newWidth in
                containerWidth = newWidth
            }
        }
        .background(surfaceBackground)
    }

    // MARK: - Main Scrollable Content (Native AppKit NSScrollView)

    private var resolvedDiffTheme: DiffTheme {
        DiffTheme.make(
            isDark: isDark,
            surfaceBackground: NSColor(surfaceBackground),
            foreground: foregroundColor,
            codeFont: resolvedCodeFont,
            maxLineNumber: DiffTheme.maxLineNumber(in: diffs, expandedGaps: expandedGaps)
        )
    }

    private var contentArea: some View {
        Group {
            if diffs.isEmpty {
                emptyStateView
            } else {
                ZStack(alignment: .bottomTrailing) {
                    NativeDiffScrollView(
                        diffs: diffs,
                        layout: effectiveLayout,
                        wrapLines: state.wrapDiffLines,
                        viewportWidth: containerWidth,
                        collapsedFiles: state.collapsedFiles,
                        expandedGaps: expandedGaps,
                        focusedFilePath: state.focusedFilePath,
                        updatedUnseenFiles: state.unseenUpdatedFiles,
                        copiedPath: copiedPath,
                        selection: selection,
                        followBottom: followsBottom && state.followAgent,
                        scrollToBottomToken: scrollToBottomToken,
                        scrollToFileRequest: scrollToFileRequest,
                        theme: resolvedDiffTheme,
                        syntaxStore: syntaxStore,
                        onToggleCollapse: { diffID, diffPath in
                            state.toggleCollapsed(filePath: diffID)
                            state.unseenUpdatedFiles.remove(diffPath)
                        },
                        onEditInFilesTab: { diff in
                            let targetPath = diff.absolutePath ?? diff.path
                            let line = (selection?.path == diff.path ? selection?.startLine : nil) ?? diff.firstChangedLine
                            actions.openSource(targetPath, line, line)
                        },
                        onOpenInEditor: { diff in
                            let targetPath = diff.absolutePath ?? diff.path
                            let line = (selection?.path == diff.path ? selection?.startLine : nil) ?? diff.firstChangedLine
                            actions.openInEditor(targetPath, line)
                        },
                        onCopyPath: { path in
                            actions.copyToClipboard(path)
                            copiedPath = path
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                if copiedPath == path {
                                    copiedPath = nil
                                }
                            }
                        },
                        onExpandGap: { payload in
                            expandContextGap(payload)
                        },
                        onLineClick: { line, filePath, modifierFlags in
                            handleLineTap(line, filePath: filePath, isShiftHeld: modifierFlags.contains(.shift))
                        },
                        onPrevFile: {
                            navigateFile(direction: -1)
                        },
                        onNextFile: {
                            navigateFile(direction: 1)
                        },
                        onEscape: {
                            guard selection != nil else { return false }
                            clearSelection()
                            return true
                        },
                        onReferenceSelection: {
                            guard selection != nil else { return false }
                            referenceCurrentSelection()
                            return true
                        },
                        onOpenFocusedInEditor: {
                            guard showsFileHeaders, !diffs.isEmpty else { return false }
                            openFocusedOrSelectedInEditor()
                            return true
                        },
                        onUserScrolledAwayFromBottom: {
                            if followsBottom { state.pauseFollowing() }
                        },
                        onUserScrolled: {
                            // The edit stream keeps following near its end (above).
                            if !followsBottom { state.pauseFollowing() }
                        },
                        onToggleWrap: { state.wrapDiffLines.toggle() },
                        showsFileHeaders: showsFileHeaders
                    )
                    .onAppear {
                        if let focused = state.focusedFilePath {
                            requestScrollToFocusedFile(focused, animated: false)
                        } else if followsBottom && state.followAgent {
                            scrollToBottomToken += 1
                        }
                    }
                    .onChange(of: state.focusedFilePath) { _, targetPath in
                        if suppressNextFocusScroll {
                            suppressNextFocusScroll = false
                            return
                        }
                        requestScrollToFocusedFile(targetPath, animated: true)
                    }

                    if let selection {
                        floatingSelectionBar(for: selection)
                            .padding(.trailing, 14)
                            .padding(.bottom, 12)
                            .transition(Motion.toastTransition(reduceMotion: reduceMotion))
                    }
                }
                .animation(
                    Motion.toast(isVisible: selection != nil, reduceMotion: reduceMotion),
                    value: selection)
            }
        }
        .onChange(of: state.diffScope) {
            resetTransientDiffState()
        }
        .onChange(of: state.uncommittedOnly) {
            resetTransientDiffState()
        }
        .onChange(of: state.fileScrollToken) {
            requestScrollToFocusedFile(state.focusedFilePath, animated: true)
        }
        .onChange(of: state.sessionDiffViewMode) {
            resetTransientDiffState()
            if followsBottom && state.followAgent {
                scrollToBottomToken += 1
            }
        }
        .onChange(of: state.followAgent) { _, following in
            guard following else { return }
            state.unseenUpdatedFiles.removeAll()
            if followsBottom {
                scrollToBottomToken += 1
            } else if let latest = diffs.max(by: { $0.lastModifiedAt < $1.lastModifiedAt }) {
                if state.focusedFilePath == latest.path {
                    requestScrollToFocusedFile(latest.id, animated: true)
                } else {
                    state.focusedFilePath = latest.path
                }
            }
        }
        .onChange(of: diffTrackingFingerprint) {
            handleDiffUpdates()
        }
    }

    private func resetTransientDiffState() {
        selection = nil
        selectionAnchor = nil
        expandedGaps.removeAll()
        state.unseenUpdatedFiles.removeAll()
        updates = DiffUpdateTracker()
    }

    private func expandContextGap(_ payload: DiffExpandGapPayload) {
        state.pauseFollowing()
        let key = DiffExpandedGapKey(fileID: payload.fileID, gapID: payload.gapID)
        let loaded = expandedGaps[key] ?? []
        let newlyLoaded = DiffParser.expandContext(
            filePath: payload.filePath,
            afterLine: payload.afterLine,
            beforeLine: payload.beforeLine,
            limit: payload.step,
            fromBottom: payload.fromBottom,
            oldLineOffset: payload.oldLineOffset
        )
        guard !newlyLoaded.isEmpty else { return }
        if payload.fromBottom {
            expandedGaps[key] = newlyLoaded + loaded
        } else {
            expandedGaps[key] = loaded + newlyLoaded
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Image(systemName: isLoading ? "hourglass" : "doc.text.magnifyingglass")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            Text(emptyStateTitle)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
            Text(emptyMessage ?? defaultEmptySubtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var emptyStateTitle: String {
        if isLoading { return "Loading diffs…" }
        if emptyMessage != nil { return "Couldn't load diffs" }
        switch state.diffScope {
        case .session: return "No edits in this session yet"
        case .branch:
            if notAGitRepo { return "Not a git repository" }
            if lacksBaseBranch { return "Working tree is clean" }
            return state.uncommittedOnly ? "Everything is committed" : "No branch changes"
        case .singleEdit: return "Edit diff unavailable"
        case .commit: return "No changes in this commit"
        }
    }

    private var defaultEmptySubtitle: String {
        switch state.diffScope {
        case .session: return "File edits made by the agent will stream in here automatically."
        case .branch:
            if notAGitRepo {
                return "Git diffs aren't available in this folder."
            }
            if lacksBaseBranch {
                return "No base branch detected. Uncommitted changes and untracked files will appear here."
            }
            return state.uncommittedOnly
                ? "Uncommitted changes and untracked files will appear here."
                : "Commits ahead of the merge base and uncommitted edits appear here."
        case .singleEdit: return "Go back to This Session to see all of its edits."
        case .commit: return "It changed no files."
        }
    }

    // MARK: - Selection & Floating Reference Action

    private func handleLineTap(_ line: DiffLine, filePath: String, isShiftHeld: Bool) {
        guard let lineNum = line.referenceLineNumber else { return }

        if state.focusedFilePath != filePath {
            suppressNextFocusScroll = true
            state.focusedFilePath = filePath
        }
        state.pauseFollowing()
        state.unseenUpdatedFiles.remove(filePath)

        if isShiftHeld, let anchor = selectionAnchor, anchor.path == filePath {
            selection = DiffSelection(path: filePath, startLine: anchor.line, endLine: lineNum)
        } else if let current = selection,
                  current.path == filePath,
                  current.startLine == lineNum && current.endLine == lineNum
        {
            clearSelection()
        } else {
            selectionAnchor = (path: filePath, line: lineNum)
            selection = DiffSelection(path: filePath, startLine: lineNum, endLine: lineNum)
        }
    }

    private func clearSelection() {
        selection = nil
        selectionAnchor = nil
    }

    private func referenceCurrentSelection() {
        guard let selection else { return }
        let diff = diffs.first { $0.path == selection.path }
        actions.referenceLines(selection.reference, diff.flatMap { LineSnippet(selection, in: $0) })
    }

    private func openFocusedOrSelectedInEditor() {
        if let selection {
            let match = diffs.first { $0.path == selection.path }
            actions.openInEditor(match?.absolutePath ?? selection.path, selection.startLine)
            return
        }
        if let focused = state.focusedFilePath, let match = diffs.first(where: { $0.path == focused }) {
            actions.openInEditor(match.absolutePath ?? match.path, match.firstChangedLine)
            return
        }
        if let first = diffs.first {
            actions.openInEditor(first.absolutePath ?? first.path, first.firstChangedLine)
        }
    }

    private func floatingSelectionBar(for selection: DiffSelection) -> some View {
        HStack(spacing: 8) {
            Text(selection.promptReference)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: 200, alignment: .leading)

            Button {
                referenceCurrentSelection()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 10.5))
                    Text("Reference (⌘L)")
                        .font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor)
                )
                .foregroundStyle(.pcodeOnAccent)
            }
            .buttonStyle(.plain)

            if showsFileHeaders {
                Button {
                    openFocusedOrSelectedInEditor()
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Open selected line in Editor (⌘O)")
            }

            Button {
                clearSelection()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Clear selection (Esc)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 8, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(isDark ? 0.16 : 0.10), lineWidth: 0.75)
        )
    }

    // MARK: - Navigation & Streaming Update Tracking

    private func requestScrollToFocusedFile(_ targetPath: String?, animated: Bool) {
        guard let targetPath,
              let match = diffs.last(where: { $0.id == targetPath || $0.path == targetPath })
        else { return }
        state.unseenUpdatedFiles.remove(match.path)
        let nextToken = (scrollToFileRequest?.token ?? 0) + 1
        scrollToFileRequest = (id: match.id, token: nextToken, animated: animated)
    }

    private func navigateFile(direction: Int) {
        let previous = state.focusedFilePath
        let next: String? = direction >= 0
            ? DiffNavigation.selectNextFile(in: diffs, state: state)
            : DiffNavigation.selectPreviousFile(in: diffs, state: state)
        guard let next,
              let match = diffs.last(where: { $0.id == next || $0.path == next })
        else { return }
        state.unseenUpdatedFiles.remove(match.path)
        // If focusedFilePath didn't change (e.g. single file), still scroll explicitly;
        // otherwise `.onChange(of: state.focusedFilePath)` triggers the scroll once.
        if previous == state.focusedFilePath {
            requestScrollToFocusedFile(match.id, animated: true)
        }
    }

    /// Lightweight fingerprint capturing incoming hunks, streaming flags, and file modification timestamps.
    private var diffTrackingFingerprint: String {
        diffs.map { diff in
            let hunkCount = diff.hunks.count
            let lineCount = diff.hunks.reduce(0) { $0 + $1.lines.count }
            return "\(diff.id)|\(diff.lastModifiedAt.timeIntervalSinceReferenceDate)|\(diff.isStreaming)|\(hunkCount)|\(lineCount)"
        }.joined(separator: ";")
    }

    private func handleDiffUpdates() {
        let touchedFiles = updates.touched(in: diffs, isFollowing: state.followAgent)
        guard let latest = touchedFiles.max(by: { $0.lastModifiedAt < $1.lastModifiedAt }) else {
            return
        }

        if state.followAgent {
            // One commit or edit, or the file picked in the tree, has nothing to follow.
            guard !state.diffScope.isOpenedFromTranscript, state.fileListFilter == .changed else { return }
            state.collapsedFiles.remove(latest.id)
            state.unseenUpdatedFiles.remove(latest.path)
            if !followsBottom {
                if state.focusedFilePath == latest.path {
                    requestScrollToFocusedFile(latest.id, animated: true)
                } else {
                    state.focusedFilePath = latest.path
                }
            }
        } else {
            // Do NOT yank scroll when Follow is off — mark updated files with a subtle indicator dot.
            for file in touchedFiles {
                state.unseenUpdatedFiles.insert(file.path)
            }
        }
    }
}

/// Tells an edit landing in the diff from files that are only being listed for the first time.
struct DiffUpdateTracker {
    private var lastModified: [String: Date]
    private let since: Date

    init(showing diffs: [FileDiff] = [], since: Date = Date()) {
        lastModified = Dictionary(diffs.map { ($0.id, $0.lastModifiedAt) }, uniquingKeysWith: { $1 })
        self.since = since
    }

    /// The files edited since the last call. While following, a file seen for the first time
    /// counts whatever its age, so a list that loads late still opens on its newest file; while
    /// paused it would only be marked as changed when it isn't.
    mutating func touched(in diffs: [FileDiff], isFollowing: Bool) -> [FileDiff] {
        diffs.filter { diff in
            let previous = lastModified.updateValue(diff.lastModifiedAt, forKey: diff.id)
            if diff.isStreaming { return true }
            guard let previous else { return isFollowing || diff.lastModifiedAt > since }
            return diff.lastModifiedAt > previous
        }
    }
}
