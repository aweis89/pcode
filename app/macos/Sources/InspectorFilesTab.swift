import AppKit
import CodeEditSourceEditor
import ObjectiveC
import SwiftUI

/// The Session Inspector's Files tab: one file list beside one viewer.
///
/// - The list is the session's edits, the branch's git changes, or the whole workspace tree
///   (`Session | Branch | All`).
/// - The viewer shows what the list selects as a diff or as source (`Diff | Source`).
///   Under `Changed`, Diff is every changed file in one scroll and the list jumps within it.
/// - Too narrow for both, the list folds into a dropdown under the toolbar.
struct InspectorFilesTabView: View {
    @ObservedObject var state: InspectorState
    @ObservedObject var changesStore: SessionChangesStore
    @ObservedObject var filesStore: InspectorFilesStore
    /// The session the tab belongs to.
    @ObservedObject var pane: SessionPane
    let actions: InspectorActions
    let typography: TypographySnapshot
    let codeFont: NSFont
    let surfaceBackground: Color
    let foregroundColor: NSColor
    let dividerColor: Color

    /// The file list's own header, under the panel's row.
    static let listHeaderHeight: CGFloat = 30

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedPath = false
    @State private var suppressModeSync = false

    /// When the recorded files' patches are read again: with a new record, and as a turn ends.
    private struct RecordedLoad: Equatable {
        let recorded: RecordedChanges?
        let isRunning: Bool
    }

    private var isDark: Bool { colorScheme == .dark }

    // MARK: - Derived state

    private var scopeFiles: [FileDiff] {
        changesStore.files(for: state.diffScope, uncommittedOnly: effectiveUncommittedOnly)
    }

    private var rows: [ChangedFileRow] {
        InspectorFiles.changedRows(from: scopeFiles)
    }

    private var sourceDiff: FileDiff? {
        InspectorFiles.diff(
            forSourcePath: filesStore.activeFilePath, in: scopeFiles,
            sessionDirectory: changesStore.sessionDirectory ?? filesStore.sessionDirectory)
    }

    private var isEditStream: Bool {
        state.fileListFilter == .changed
            && InspectorFiles.isEditStream(scope: state.diffScope, sessionMode: state.sessionDiffViewMode)
    }

    private var viewerDiffs: [FileDiff] {
        InspectorFiles.viewerDiffs(
            filter: state.fileListFilter,
            scope: state.diffScope,
            sessionMode: state.sessionDiffViewMode,
            scopeFiles: scopeFiles,
            streamEdits: changesStore.sessionStreamEdits,
            sourcePath: filesStore.activeFilePath,
            sessionDirectory: changesStore.sessionDirectory ?? filesStore.sessionDirectory)
    }

    private var isDiffAvailable: Bool {
        InspectorFiles.isDiffAvailable(filter: state.fileListFilter, selectedFileHasDiff: sourceDiff != nil)
    }

    private var viewerMode: FileViewerMode {
        InspectorFiles.effectiveViewerMode(
            requested: state.viewerMode, filter: state.fileListFilter, selectedFileHasDiff: sourceDiff != nil)
    }

    private var isGitScope: Bool {
        state.diffScope == .branch
    }

    private var branchState: BranchViewState {
        BranchViewState.resolve(
            hasLoadedGit: changesStore.hasLoadedGit,
            isLoadingGit: changesStore.isLoadingGit,
            hasGitRepo: changesStore.hasGitRepo,
            baseBranchName: changesStore.baseBranchName,
            gitError: changesStore.gitError,
            requestedUncommittedOnly: state.uncommittedOnly
        )
    }

    private var effectiveUncommittedOnly: Bool {
        branchState.effectiveUncommittedOnly
    }

    private var isLoading: Bool {
        (isGitScope && branchState.isLoading) || (commitHash != nil && commitHash != changesStore.commit?.hash)
    }

    /// The commit on show, if one is.
    private var commitHash: String? {
        guard case .commit(let hash) = state.diffScope else { return nil }
        return hash
    }

    /// The changed row the viewer is on, whichever mode it is in.
    private var selectedChangedPath: String? {
        switch viewerMode {
        case .source:
            return sourceDiff?.path
        case .diff:
            guard let focused = state.focusedFilePath else { return nil }
            // The edit stream's entries have their own ids; the list is by file.
            return viewerDiffs.last { $0.id == focused || $0.path == focused }?.path ?? focused
        }
    }

    private var workspaceName: String? {
        let dir = changesStore.sessionDirectory ?? filesStore.sessionDirectory
        let name = (dir as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// What the diff needs beside the list to show its code instead of clipping it; 0
    /// when the viewer isn't a diff.
    private func minDiffViewerWidth(tabWidth: CGFloat) -> CGFloat {
        typealias Files = InspectorFiles
        guard tabWidth >= Files.listCollapseWidth, viewerMode == .diff else { return 0 }
        let advance = max(6, ("M" as NSString).size(withAttributes: [.font: codeFont]).width)
        // No need to scan a patch when even the widest line we accommodate fits.
        let available = tabWidth - Files.listWidth(tabWidth: tabWidth) - 1 - Files.diffGutterAllowance
        let capacity = Int(available / advance)
        guard capacity < (state.wrapDiffLines ? Files.diffWrappedColumns : Files.diffReadableColumns) else { return 0 }
        return Files.minDiffViewerWidth(
            codeColumns: Files.widestCodeColumns(in: viewerDiffs, cap: capacity + 1),
            charAdvance: advance,
            wrapsLines: state.wrapDiffLines)
    }

    /// Names the one edit or commit on show.
    private var openedLabel: String? {
        guard state.fileListFilter == .changed else { return nil }
        if let commitHash {
            let loaded = changesStore.commit.flatMap { $0.hash == commitHash ? $0.summary : nil }
            return [String(commitHash.prefix(8)), loaded?.subject].compactMap { $0 }.joined(separator: " ")
        }
        guard case .singleEdit(let callID) = state.diffScope else { return nil }
        return changesStore.singleEdit(for: callID)?.basename ?? state.diffScope.displayTitle
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let minViewerWidth = minDiffViewerWidth(tabWidth: width)
            let collapses = InspectorFiles.collapsesList(tabWidth: width, minViewerWidth: minViewerWidth)
            let hasOpenFile = filesStore.activeBuffer != nil
            let showsColumn = InspectorFiles.showsListColumn(
                tabWidth: width,
                showFileList: state.showFileList,
                viewerMode: viewerMode,
                hasOpenFile: hasOpenFile,
                showFileListInSource: state.showFileListInSource,
                minViewerWidth: minViewerWidth
            )
            let listWidth = InspectorFiles.listWidth(tabWidth: width)
            let viewerWidth = showsColumn ? width - listWidth - 1 : width

            ZStack(alignment: .topLeading) {
                // The list goes on the outer edge, so the code sits beside the conversation and
                // stays put as the list comes and goes.
                VStack(spacing: 0) {
                    toolbar(
                        collapses: collapses,
                        showsColumn: showsColumn,
                        hasOpenFile: hasOpenFile,
                        viewerWidth: viewerWidth,
                        width: width - PanelControls.width
                    )
                    .panelControlsInset()
                    Rectangle()
                        .fill(Color.primary.opacity(isDark ? 0.07 : 0.08))
                        .frame(height: 1)
                    HStack(spacing: 0) {
                        // With no room for the list and nothing open, the list is the page.
                        if !showsColumn, viewerMode == .source, !hasOpenFile {
                            fileList
                        } else {
                            viewer
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }

                        if showsColumn {
                            Rectangle()
                                .fill(Color.primary.opacity(isDark ? 0.07 : 0.08))
                                .frame(width: 1)
                            fileList
                                .frame(width: listWidth)
                                .background(Color.primary.opacity(isDark ? 0.018 : 0.015))
                                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                }
                .animation(Motion.panel(reduceMotion: reduceMotion), value: showsColumn)

                let dropdownOpen = collapses && state.isFileListDropdownPresented
                ZStack(alignment: .topTrailing) {
                    if dropdownOpen {
                        Color.black.opacity(isDark ? 0.28 : 0.12)
                            .onTapGesture { state.isFileListDropdownPresented = false }
                            .accessibilityHidden(true)
                            .transition(.opacity)

                        listDropdownCard(tabSize: geometry.size)
                            .transition(Motion.popoverTransition(anchor: .topTrailing, upward: false, reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .allowsHitTesting(dropdownOpen)
                .animation(
                    Motion.popover(isOpen: dropdownOpen, reduceMotion: reduceMotion),
                    value: dropdownOpen)

                ZStack(alignment: .top) {
                    if state.isQuickOpenPresented {
                        Color.black.opacity(isDark ? 0.35 : 0.18)
                            .onTapGesture { state.isQuickOpenPresented = false }
                            .accessibilityHidden(true)
                            .transition(.opacity)

                        QuickOpenOverlay(
                            state: state, store: filesStore, surfaceBackground: surfaceBackground,
                            onOpen: { path in openSource(path) }
                        )
                        .transition(Motion.modalTransition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(state.isQuickOpenPresented)
                .animation(
                    Motion.overlay(isOpen: state.isQuickOpenPresented, reduceMotion: reduceMotion),
                    value: state.isQuickOpenPresented)
            }
            .onChange(of: collapses) { collapsed in
                if !collapsed { state.isFileListDropdownPresented = false }
            }
        }
        .background(surfaceBackground)
        .onChange(of: state.viewerMode) { mode in
            if suppressModeSync {
                suppressModeSync = false
                return
            }
            syncSelection(enteringMode: mode)
        }
        .onChange(of: state.fileListFilter) { filter in
            if filter == .all, let active = filesStore.activeFilePath {
                filesStore.revealInTree(active)
            }
        }
        .onChange(of: filesStore.activeFilePath) { path in
            if state.fileListFilter == .all, let path {
                filesStore.revealInTree(path)
            }
        }
        .task(id: RecordedLoad(
            recorded: state.diffScope == .session ? changesStore.recorded : nil, isRunning: pane.isTurnInFlight)
        ) { await changesStore.loadRecordedPatches() }
        // The directory too: the session moving to another drops what was read in the last.
        .task(id: [commitHash, changesStore.sessionDirectory]) {
            if let commitHash { await changesStore.loadCommit(commitHash) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if isGitScope && changesStore.activeScope == .branch {
                changesStore.scheduleGitRefresh(for: .branch)
            }
        }
    }

    // MARK: - List

    private var fileList: some View {
        InspectorFileListView(
            state: state,
            filesStore: filesStore,
            rows: rows,
            marks: InspectorFiles.treeMarks(
                for: scopeFiles, sessionDirectory: changesStore.sessionDirectory ?? filesStore.sessionDirectory),
            selectedChangedPath: selectedChangedPath,
            isLoading: isLoading,
            sessionFileCount: changesStore.files(for: .session).count,
            uncommittedPaths: isGitScope && !effectiveUncommittedOnly ? changesStore.uncommittedPaths : [],
            branchState: branchState,
            onSelectScope: { setScope($0) },
            onSelectChanged: { select($0) },
            onSelectTreeFile: { openSource($0) },
            onRefresh: { refresh() }
        )
    }

    private func listDropdownCard(tabSize: CGSize) -> some View {
        fileList
            .frame(width: min(320, max(240, tabSize.width - 16)))
            .frame(height: min(440, max(200, tabSize.height * 0.72)))
            .pcodeCardSurface(.appOrDefault)
            .padding(.trailing, 8)
            .padding(.top, PanelControls.rowHeight + FloatingCard.gap)
    }

    // MARK: - Toolbar

    private func toolbar(
        collapses: Bool,
        showsColumn: Bool,
        hasOpenFile: Bool,
        viewerWidth: CGFloat,
        width: CGFloat
    ) -> some View {
        // Room for every button beside an unsaved Markdown file's Reader and Save.
        let tight = width < 350
        let isSourceWithFile = viewerMode == .source && hasOpenFile
        return HStack(spacing: 6) {
            if let openedLabel {
                openedPill(openedLabel)
            } else {
                title
            }

            Spacer(minLength: 2)

            if isLoading && !showsColumn {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: 16, height: 16)
            }

            if viewerMode == .source, let status = filesStore.statusMessage, width > 440 {
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .transition(.opacity)
            }

            if viewerMode == .source, filesStore.openBuffers.count <= 1 {
                LSPStatusBadge(lsp: filesStore.lsp, path: filesStore.activeFilePath)
            }

            if viewerMode == .source, let buffer = filesStore.activeBuffer, buffer.isMarkdown, buffer.canEdit,
               !(tight && buffer.isDirty) {  // Save needs the room; the options menu has this too.
                markdownModeToggleButton(iconOnly: tight)
            }

            if viewerMode == .source, let buffer = filesStore.activeBuffer,
               WebPage.isPage(URL(fileURLWithPath: buffer.path)) {
                InspectorIconButton(
                    systemImage: "globe",
                    label: "Show as page",
                    help: buffer.isDirty ? "Show the saved file as a page" : "Show as a page"
                ) {
                    // Its View Source comes back to this editor.
                    if !WebPage.show(URL(fileURLWithPath: buffer.path), from: WebPage.frontView, source: {}) {
                        NSSound.beep()
                    }
                }
            }

            if viewerMode == .source, let buffer = filesStore.activeBuffer, buffer.canEdit, buffer.isDirty {
                Button {
                    _ = filesStore.saveFile(path: buffer.path)
                } label: {
                    Text("Save")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.pcodeOnAccent)
                        .padding(.horizontal, 8)
                        .frame(height: 19)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.accentColor)
                        )
                }
                .buttonStyle(.plain)
                .help("Save file (⌘S)")
                .transition(.opacity)
            }

            if viewerMode == .source, !tight {
                InspectorIconButton(
                    systemImage: "plus",
                    label: "Open file",
                    help: ShortcutAction.quickOpenFile.help("Open file in workspace")
                ) {
                    state.isQuickOpenPresented = true
                }
            }

            InspectorSegments(
                segments: [
                    .init(
                        value: FileViewerMode.diff, title: "Diff", isEnabled: isDiffAvailable,
                        help: isDiffAvailable
                            ? "Show changes"
                            : "This file has no changes in \(state.diffScope.displayTitle)"),
                    .init(value: FileViewerMode.source, title: "Source", help: "Show and edit the file"),
                ],
                selection: Binding(get: { viewerMode }, set: { state.viewerMode = $0 }),
                accessibilityLabel: "Viewer mode")

            if isSourceWithFile, showsSourceWrap, filesStore.activeBuffer?.hasOversizedLine != true,
               width >= (filesStore.activeBuffer?.isMarkdown == true ? 380 : 310) {
                InspectorIconButton(
                    systemImage: InspectorFiles.wrapIcon,
                    label: "Wrap long lines",
                    isOn: filesStore.wrapSourceLines,
                    help: filesStore.wrapSourceLines ? "Stop wrapping lines" : "Wrap lines"
                ) {
                    filesStore.wrapSourceLines.toggle()
                }
            }

            if viewerMode == .diff {
                InspectorIconButton(
                    systemImage: InspectorFiles.wrapIcon,
                    label: "Wrap long lines",
                    isOn: state.wrapDiffLines,
                    help: InspectorFiles.wrapHelp(isOn: state.wrapDiffLines)
                ) {
                    state.wrapDiffLines.toggle()
                }

                InspectorIconButton(
                    systemImage: state.followAgent ? "pin.fill" : "pin",
                    label: "Follow incoming edits",
                    isOn: state.followAgent,
                    help: state.followAgent
                        ? "Following incoming edits (click to pause)"
                        : "Follow incoming edits as the agent makes them"
                ) {
                    state.followAgent.toggle()
                }
            }

            optionsMenu(viewerWidth: viewerWidth)

            if collapses {
                if isSourceWithFile {
                    InspectorIconButton(
                        systemImage: "sidebar.right",
                        label: state.isFileListDropdownPresented ? "Hide file list" : "Show file list",
                        isOn: state.isFileListDropdownPresented
                    ) {
                        state.isFileListDropdownPresented.toggle()
                    }
                } else if viewerMode == .diff {  // With no file open, the list is the page.
                    listDropdownButton
                }
            } else {
                InspectorIconButton(
                    systemImage: "sidebar.right",
                    label: showsColumn ? "Hide file list" : "Show file list",
                    isOn: showsColumn && isSourceWithFile
                ) {
                    if isSourceWithFile {
                        state.showFileListInSource.toggle()
                    } else {
                        state.showFileList.toggle()
                    }
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: viewerMode)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: filesStore.activeBuffer?.isDirty)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: filesStore.markdownReaderMode)
    }

    private func markdownModeToggleButton(iconOnly: Bool) -> some View {
        let isReader = filesStore.markdownReaderMode
        return Button {
            filesStore.markdownReaderMode.toggle()
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: isReader ? "pencil" : "doc.richtext")
                    .font(.system(size: 9.5, weight: .semibold))
                if !iconOnly {
                    Text(isReader ? "Edit" : "Reader")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.11 : 0.07))
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(isReader ? "Edit raw Markdown source" : "Show formatted Markdown Reader view")
        .accessibilityLabel(isReader ? "Edit Markdown source" : "Switch to Markdown Reader")
    }

    /// The collapsed list's handle: names what the viewer is on and opens the list under it.
    private var listDropdownButton: some View {
        Button {
            state.isFileListDropdownPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(collapsedListTitle)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(state.isFileListDropdownPresented ? 180 : 0))
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(
                        state.isFileListDropdownPresented ? (isDark ? 0.14 : 0.10) : (isDark ? 0.07 : 0.05)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show the file list")
        .accessibilityLabel("File list")
        .accessibilityValue(collapsedListTitle)
    }

    private var collapsedListTitle: String {
        if state.fileListFilter == .changed && state.diffScope.isSingleEdit { return "Edit" }
        switch viewerMode {
        case .source:
            return filesStore.activeBuffer?.basename ?? "Files"
        case .diff:
            if state.fileListFilter == .all { return "Files" }
            return rows.isEmpty ? "Files" : (rows.count == 1 ? "1 file" : "\(rows.count) files")
        }
    }

    @ViewBuilder
    private var title: some View {
        switch viewerMode {
        case .source:
            if let buffer = filesStore.activeBuffer {
                pathTitle(buffer.displayPath)
            }
        case .diff:
            if state.fileListFilter == .all, let diff = sourceDiff {
                pathTitle(diff.path)
            } else if !rows.isEmpty {
                let stats = changesStore.totalStats(
                    for: state.diffScope, uncommittedOnly: effectiveUncommittedOnly)
                let onlyEdits = isEditStream && viewerDiffs.count == changesStore.sessionStreamEdits.count
                let counts = DiffStatText(added: stats.added, removed: stats.removed)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text(onlyEdits ? editCountTitle : "All changes")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        counts
                    }
                    counts
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(rows.count) changed files, \(stats.added) added, \(stats.removed) removed")
            }
        }
    }

    private var editCountTitle: String {
        let count = changesStore.sessionStreamEdits.count
        return count == 1 ? "1 edit" : "\(count) edits"
    }

    private func pathTitle(_ path: String) -> some View {
        let crumb = InspectorFiles.pathBreadcrumb(forDisplayPath: path, workspaceName: workspaceName)
        let icon = InspectorFiles.fileIcon(forFilename: crumb.filename)
        return ViewThatFits(in: .horizontal) {
            breadcrumbRow(directories: crumb.directories, filename: crumb.filename, icon: icon)
            if crumb.directories.count >= 3,
               let first = crumb.directories.first,
               let last = crumb.directories.last
            {
                breadcrumbRow(directories: [first, "…", last], filename: crumb.filename, icon: icon)
            }
            if let last = crumb.directories.last {
                breadcrumbRow(directories: [last], filename: crumb.filename, icon: icon)
            }
            breadcrumbFilename(crumb.filename, icon: icon)
        }
        .help(path)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(path)
    }

    private func breadcrumbRow(
        directories: [String],
        filename: String,
        icon: (systemImage: String, tint: Color?)
    ) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(directories.enumerated()), id: \.offset) { _, segment in
                Text(segment)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.72))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.right")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.tertiary.opacity(0.75))
            }
            breadcrumbFilename(filename, icon: icon)
        }
    }

    private func breadcrumbFilename(
        _ filename: String,
        icon: (systemImage: String, tint: Color?)
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon.systemImage)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(icon.tint ?? Color.secondary.opacity(0.8))
            Text(filename)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .layoutPriority(1)
    }

    private func openedPill(_ label: String) -> some View {
        Button {
            setScope(.session)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 9, weight: .bold))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(commitHash == nil ? .middle : .tail)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Capsule().fill(Color.accentColor.opacity(isDark ? 0.22 : 0.13)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(commitHash == nil ? "Showing one edit. Back to This Session" : "\(label)\nBack to This Session")
        .accessibilityLabel("\(commitHash == nil ? "Single edit" : "Commit"): \(label). Back to This Session")
    }

    private var showsSourceWrap: Bool {
        guard let buffer = filesStore.activeBuffer, buffer.canEdit else { return false }
        return !(buffer.isMarkdown && filesStore.markdownReaderMode)
    }

    private func optionsMenu(viewerWidth: CGFloat) -> some View {
        Menu {
            switch viewerMode {
            case .diff:
                if state.diffScope == .session && state.fileListFilter == .changed {
                    Section("Session Edits") {
                        ForEach(SessionDiffViewMode.allCases, id: \.self) { mode in
                            Toggle(mode.title, isOn: Binding(
                                get: { state.sessionDiffViewMode == mode },
                                set: { if $0 { setSessionMode(mode) } }
                            ))
                        }
                    }
                }
                Section {
                    Toggle("Wrap Lines (\(DiffDocumentView.wrapShortcutLabel))", isOn: $state.wrapDiffLines)
                    Toggle("Side by Side", isOn: Binding(
                        get: { state.diffLayout == .sideBySide },
                        set: { state.diffLayout = $0 ? .sideBySide : .unified }
                    ))
                    .disabled(!DiffViewer.canUseSideBySide(viewerWidth: viewerWidth, isExpanded: state.isExpanded))
                }
                Section {
                    Button("Open File…") { state.isQuickOpenPresented = true }
                }
                Section {
                    Button("Expand All") { state.collapsedFiles.removeAll() }
                    Button("Collapse All") { state.collapsedFiles = Set(viewerDiffs.map(\.id)) }
                }
                .disabled(viewerDiffs.isEmpty)
            case .source:
                Section {
                    Button("Open File…") { state.isQuickOpenPresented = true }
                    if let buffer = filesStore.activeBuffer, buffer.isMarkdown && buffer.canEdit {
                        Toggle("Markdown Reader View", isOn: $filesStore.markdownReaderMode)
                    }
                    if showsSourceWrap {
                        if filesStore.activeBuffer?.hasOversizedLine == true {
                            Text("Wrapping off for very long lines")
                        } else {
                            Toggle("Wrap Lines", isOn: $filesStore.wrapSourceLines)
                        }
                    }
                    Toggle("Follow Files the Agent Reads", isOn: $filesStore.followReads)
                }
                if let buffer = filesStore.activeBuffer {
                    Section {
                        Button("Reference in Prompt") {
                            SourceViewer.referenceActiveFile(in: filesStore, actions: actions)
                        }
                        if !(buffer.canEdit && ExternalEditor.prefersBuiltInEditor(atPath: buffer.path)) {
                            Button("Open in External Editor") {
                                SourceViewer.openActiveFileExternally(in: filesStore, actions: actions)
                            }
                        }
                        Button(copiedPath ? "Copied" : "Copy Path") {
                            actions.copyToClipboard(buffer.displayPath)
                            copiedPath = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedPath = false }
                        }
                    }
                    Section {
                        Button("Save") { _ = filesStore.saveFile(path: buffer.path) }
                            .disabled(!buffer.canEdit || !buffer.isDirty)
                        Button("Close File") { filesStore.requestCloseFile(path: buffer.path) }
                    }
                }
            }
            Section {
                Button(InspectorFiles.expandMenuTitle(
                    isExpanded: state.isExpanded, shortcut: ShortcutAction.expandInspector.hint)
                ) {
                    state.toggleExpanded()
                }
                Button("Refresh") { refresh() }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.78))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("View options")
        .accessibilityLabel("View options")
    }

    // MARK: - Viewer

    @ViewBuilder
    private var viewer: some View {
        VStack(spacing: 0) {
            if let saveError = filesStore.lastSaveError {
                saveErrorBanner(saveError)
                Divider().opacity(0.5)
            }
            switch viewerMode {
            case .diff:
                DiffViewer(
                    state: state,
                    diffs: viewerDiffs,
                    actions: actions,
                    followsBottom: isEditStream,
                    isLoading: isLoading,
                    notAGitRepo: isGitScope && branchState.isNotAGitRepo,
                    lacksBaseBranch: isGitScope && branchState.lacksBaseBranch,
                    emptyMessage: isGitScope ? branchState.gitError
                        : commitHash != nil ? changesStore.commit?.result.error : nil,
                    codeFont: codeFont,
                    surfaceBackground: surfaceBackground,
                    foregroundColor: foregroundColor
                )
            case .source:
                SourceViewer(
                    state: state,
                    store: filesStore,
                    actions: actions,
                    typography: typography,
                    codeFont: codeFont,
                    surfaceBackground: surfaceBackground,
                    foregroundColor: foregroundColor
                )
            }
        }
    }

    private func saveErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                filesStore.dismissSaveError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss save error")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.red.opacity(isDark ? 0.16 : 0.10))
    }

    // MARK: - Actions

    private func setScope(_ scope: DiffScope) {
        guard state.diffScope != scope else { return }
        state.diffScope = scope
        state.focusedFilePath = nil
        changesStore.setActiveScope(scope, triggerRefresh: true)
    }

    private func setSessionMode(_ mode: SessionDiffViewMode) {
        guard state.sessionDiffViewMode != mode else { return }
        state.focusedFilePath = nil
        state.sessionDiffViewMode = mode
    }

    private func refresh() {
        if isGitScope {
            let scope = state.diffScope
            Task { await changesStore.refreshGit(for: scope) }
        } else {
            Task { await changesStore.loadRecordedPatches() }
        }
        filesStore.refreshTree()
        filesStore.refreshFileIndex()
        filesStore.recheckAllOpenFilesOnDisk()
    }

    /// Remove `path` and every diff card ID belonging to it from `collapsedFiles`
    /// (Stream mode cards use `"stream-edit:..."` IDs, Single Edit uses the call ID).
    private func uncollapse(path: String) {
        state.collapsedFiles.remove(path)
        for diff in viewerDiffs where diff.path == path {
            state.collapsedFiles.remove(diff.id)
        }
    }

    /// A changed row was picked: scroll the diff to it, or open it as source.
    private func select(_ row: ChangedFileRow) {
        let mode = row.kind == .deleted ? FileViewerMode.diff : state.viewerMode
        filesStore.willNavigate?(mode == .diff
            ? .diff(row.path, scope: state.diffScope)
            : .source(row.absolutePath ?? row.path))
        state.isFileListDropdownPresented = false
        state.unseenUpdatedFiles.remove(row.path)
        // A deleted file has no source to show; its diff is the file.
        if row.kind == .deleted && state.viewerMode == .source {
            suppressModeSync = true
            state.viewerMode = .diff
        }
        switch state.viewerMode {
        case .diff:
            state.pauseFollowing()
            uncollapse(path: row.path)
            if state.focusedFilePath == row.path {
                state.fileScrollToken &+= 1
            } else {
                state.focusedFilePath = row.path
            }
        case .source:
            state.focusedFilePath = row.path
            _ = filesStore.openFile(path: row.absolutePath ?? row.path)
        }
    }

    /// A file was picked from the tree or quick open: it opens as source.
    private func openSource(_ path: String) {
        filesStore.willNavigate?(.source(path))
        state.isFileListDropdownPresented = false
        _ = filesStore.openFile(path: path)
        state.viewerMode = .source
    }

    /// Keep the two viewers on the same file when the mode flips under `Changed`.
    private func syncSelection(enteringMode mode: FileViewerMode) {
        guard state.fileListFilter == .changed else { return }
        switch mode {
        case .source:
            let focused = state.focusedFilePath
            let target = rows.first { $0.path == focused }
                ?? viewerDiffs.last { $0.id == focused }.flatMap { diff in rows.first { $0.path == diff.path } }
                ?? (filesStore.activeBuffer == nil ? rows.first { $0.kind != .deleted } : nil)
            if let target, target.kind != .deleted {
                _ = filesStore.openFile(path: target.absolutePath ?? target.path)
            }
        case .diff:
            guard let path = sourceDiff?.path else { return }
            state.pauseFollowing()
            if state.focusedFilePath != path {
                uncollapse(path: path)
                state.focusedFilePath = path
            }
        }
    }
}

extension DiffScope {
    var isSingleEdit: Bool {
        if case .singleEdit = self { return true }
        return false
    }

    /// One edit or commit clicked in the transcript, rather than a list of its own.
    var isOpenedFromTranscript: Bool {
        if case .commit = self { return true }
        return isSingleEdit
    }
}

/// Works around CodeEditTextView 0.12.1's `TextLayoutManager.layoutLine` shadowing its
/// `inout maxFoundLineWidth` parameter: `maxLineWidth` stays 0, so `TextView.updateFrameIfNeeded()`
/// shrinks unwrapped `documentView.frame.size.width` back to the viewport width on every scroll
/// notification and snaps horizontal scrolling back to 0.
@MainActor
private enum TextViewUnwrappedWidthFloor {
    private static var key: UInt8 = 0
    private static var installedClasses: Set<ObjectIdentifier> = []
    private typealias SetFrameSizeIMP = @convention(c) (AnyObject, Selector, NSSize) -> Void
    private static var originalIMPs: [ObjectIdentifier: SetFrameSizeIMP] = [:]

    static func current(for view: NSView) -> CGFloat? {
        objc_getAssociatedObject(view, &key) as? CGFloat
    }

    static func set(_ width: CGFloat?, on view: NSView) {
        if let width, width > 0 {
            installIfNeeded(on: view)
            objc_setAssociatedObject(view, &key, width, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        } else {
            objc_setAssociatedObject(view, &key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    private static func installIfNeeded(on view: NSView) {
        let cls: AnyClass = type(of: view)
        guard cls != NSView.self else { return }
        let classID = ObjectIdentifier(cls)
        guard !installedClasses.contains(classID) else { return }
        let sel = #selector(NSView.setFrameSize(_:))
        guard let method = class_getInstanceMethod(cls, sel),
              let encoding = method_getTypeEncoding(method)
        else { return }

        let inherited = method_getImplementation(method)
        originalIMPs[classID] = unsafeBitCast(inherited, to: SetFrameSizeIMP.self)
        installedClasses.insert(classID)

        let block: @convention(block) (AnyObject, NSSize) -> Void = { obj, newSize in
            MainActor.assumeIsolated {
                var adjusted = newSize
                if let floor = objc_getAssociatedObject(obj, &Self.key) as? CGFloat,
                   floor > adjusted.width
                {
                    adjusted.width = floor
                }
                Self.originalIMPs[classID]?(obj, sel, adjusted)
            }
        }
        let imp = imp_implementationWithBlock(block)
        if !class_addMethod(cls, sel, imp, encoding) {
            let previous = method_setImplementation(method, imp)
            originalIMPs[classID] = unsafeBitCast(previous, to: SetFrameSizeIMP.self)
        }
    }
}

/// Clips the source editor's scroll view, keeps horizontal scrolling configured for unwrapped
/// lines, and tracks trailing horizontal overflow so `SourceViewer` can draw a subtle edge cue.
@MainActor
final class SourceEditorClipCoordinator: TextViewCoordinator {
    static let unwrappedTrailingPadding: CGFloat = 16

    var backgroundColor: NSColor? {
        didSet {
            guard backgroundColor != oldValue,
                  let scrollView = controller?.scrollView,
                  let backgroundColor
            else { return }
            scrollView.drawsBackground = true
            scrollView.backgroundColor = backgroundColor
        }
    }
    var onOverflowChanged: ((Bool) -> Void)?
    private(set) var hasTrailingOverflow = false

    private weak var controller: TextViewController?
    private var observers: [NSObjectProtocol] = []
    private var flashedForCurrentController = false
    private var trackedUnwrappedContentWidth: CGFloat = 0
    private var isSyncingOverflow = false
    private var pendingSyncScheduled = false
    private var pendingForceNotify = false
    private var pendingResetTrackedWidth = false

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    static func hasHorizontalOverflow(
        documentWidth: CGFloat,
        visibleMaxX: CGFloat,
        wrapLines: Bool,
        tolerance: CGFloat = 2
    ) -> Bool {
        !wrapLines && documentWidth > visibleMaxX + tolerance
    }

    /// Measures the actual horizontal extent of `documentView`'s laid-out lines.
    /// In CodeEditTextView 0.12.1, `documentView.frame.width` is clamped to the viewport while
    /// its visible `LineFragmentView` subviews retain their true unwrapped widths.
    static func measuredContentWidth(of documentView: NSView?) -> CGFloat {
        guard let documentView else { return 0 }
        var maxSubviewX: CGFloat = 0
        for subview in documentView.subviews where !subview.isHidden && subview.frame.width > 0 {
            maxSubviewX = max(maxSubviewX, subview.frame.maxX)
        }
        if maxSubviewX > 0 {
            return maxSubviewX
        }
        if TextViewUnwrappedWidthFloor.current(for: documentView) != nil {
            return 0
        }
        return documentView.frame.width
    }

    static func configureScrollView(
        _ scrollView: NSScrollView,
        wrapLines: Bool,
        backgroundColor: NSColor?
    ) {
        scrollView.clipsToBounds = true
        scrollView.hasHorizontalScroller = !wrapLines
        scrollView.autohidesScrollers = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.documentView?.postsFrameChangedNotifications = true
        if let backgroundColor {
            scrollView.drawsBackground = true
            scrollView.backgroundColor = backgroundColor
        }
    }

    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
    }

    func controllerDidAppear(controller: TextViewController) {
        self.controller = controller
        flashedForCurrentController = false
        trackedUnwrappedContentWidth = 0
        if let scrollView = controller.scrollView {
            Self.configureScrollView(
                scrollView,
                wrapLines: controller.wrapLines,
                backgroundColor: backgroundColor
            )
            installObservers(for: scrollView)
        }
        syncOverflow(forceNotify: true, resetTrackedWidth: true)
        scheduleOverflowSync(forceNotify: true, resetTrackedWidth: true)
    }

    func controllerDidDisappear(controller: TextViewController) {
        guard self.controller === controller else { return }
        if let documentView = controller.scrollView?.documentView {
            TextViewUnwrappedWidthFloor.set(nil, on: documentView)
        }
        clearObservers()
        self.controller = nil
        flashedForCurrentController = false
        trackedUnwrappedContentWidth = 0
        updateTrailingOverflow(false)
    }

    func textViewDidChangeText(controller: TextViewController) {
        scheduleOverflowSync(resetTrackedWidth: true)
    }

    func scheduleOverflowSync(forceNotify: Bool = false, resetTrackedWidth: Bool = false) {
        pendingForceNotify = pendingForceNotify || forceNotify
        pendingResetTrackedWidth = pendingResetTrackedWidth || resetTrackedWidth
        guard !pendingSyncScheduled else { return }
        pendingSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let force = self.pendingForceNotify
            let reset = self.pendingResetTrackedWidth
            self.pendingSyncScheduled = false
            self.pendingForceNotify = false
            self.pendingResetTrackedWidth = false
            if let documentView = self.controller?.scrollView?.documentView,
               documentView.subviews.isEmpty,
               documentView.window != nil
            {
                documentView.layoutSubtreeIfNeeded()
            }
            self.syncOverflow(forceNotify: force, resetTrackedWidth: reset)
        }
    }

    func syncOverflow(forceNotify: Bool = false, resetTrackedWidth: Bool = false) {
        guard let controller, let scrollView = controller.scrollView else { return }
        syncOverflow(
            in: scrollView,
            wrapLines: controller.wrapLines,
            forceNotify: forceNotify,
            resetTrackedWidth: resetTrackedWidth
        )
    }

    func syncOverflow(
        in scrollView: NSScrollView,
        wrapLines: Bool,
        forceNotify: Bool = false,
        resetTrackedWidth: Bool = false
    ) {
        guard !isSyncingOverflow else { return }
        isSyncingOverflow = true
        defer { isSyncingOverflow = false }

        if scrollView.hasHorizontalScroller != !wrapLines {
            scrollView.hasHorizontalScroller = !wrapLines
        }

        let viewportWidth = scrollView.contentSize.width
        let documentView = scrollView.documentView
        let measuredWidth = Self.measuredContentWidth(of: documentView)

        let effectiveContentWidth: CGFloat
        if wrapLines {
            trackedUnwrappedContentWidth = 0
            effectiveContentWidth = viewportWidth
            if let documentView {
                TextViewUnwrappedWidthFloor.set(nil, on: documentView)
                if viewportWidth > 0, abs(documentView.frame.size.width - viewportWidth) > 0.5 {
                    documentView.frame.size.width = viewportWidth
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
        } else {
            let hasVisibleSubviews = documentView?.subviews.contains(where: { !$0.isHidden && $0.frame.width > 0 }) == true
            let hasFloor = documentView.map { TextViewUnwrappedWidthFloor.current(for: $0) != nil } ?? false
            if resetTrackedWidth || (!hasVisibleSubviews && !hasFloor) {
                trackedUnwrappedContentWidth = measuredWidth
            } else {
                trackedUnwrappedContentWidth = max(trackedUnwrappedContentWidth, measuredWidth)
            }
            effectiveContentWidth = trackedUnwrappedContentWidth

            if let documentView, type(of: documentView) != NSView.self, viewportWidth > 0 {
                let overflowsViewport = effectiveContentWidth > viewportWidth + 2
                let desiredWidth = overflowsViewport
                    ? ceil(effectiveContentWidth + Self.unwrappedTrailingPadding)
                    : viewportWidth
                TextViewUnwrappedWidthFloor.set(overflowsViewport ? desiredWidth : nil, on: documentView)
                if abs(documentView.frame.size.width - desiredWidth) > 0.5 {
                    documentView.frame.size.width = desiredWidth
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
        }

        let next = Self.hasHorizontalOverflow(
            documentWidth: effectiveContentWidth,
            visibleMaxX: scrollView.contentView.bounds.maxX,
            wrapLines: wrapLines
        )
        if next, !flashedForCurrentController, scrollView.window != nil {
            flashedForCurrentController = true
            scrollView.flashScrollers()
        }
        updateTrailingOverflow(next, forceNotify: forceNotify)
    }

    private func updateTrailingOverflow(_ next: Bool, forceNotify: Bool = false) {
        guard forceNotify || next != hasTrailingOverflow else { return }
        hasTrailingOverflow = next
        onOverflowChanged?(next)
    }

    private func installObservers(for scrollView: NSScrollView) {
        clearObservers()
        let nc = NotificationCenter.default
        let clipView = scrollView.contentView
        observers.append(nc.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncOverflow() }
        })
        observers.append(nc.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncOverflow() }
        })
        if let documentView = scrollView.documentView {
            observers.append(nc.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: documentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncOverflow() }
            })
        }
    }

    private func clearObservers() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    func destroy() {
        // An older TextViewController can deinit after a replacement controller has already
        // attached to this shared coordinator; only tear down when no live controller remains.
        guard controller == nil else { return }
        clearObservers()
        flashedForCurrentController = false
        trackedUnwrappedContentWidth = 0
        updateTrailingOverflow(false)
    }
}
