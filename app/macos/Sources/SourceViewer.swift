import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import SwiftUI

/// The Files tab's source viewer, powered by `CodeEditSourceEditor` (AppKit + Tree-sitter):
/// open-file tabs over the editor, live disk-change sync with a conflict banner, and the
/// `⌘S` / `⌘L` / `⌘O` keys while the editor has focus. The list beside it, the toolbar and
/// `⌘P` quick open belong to `InspectorFilesTabView`.
struct SourceViewer: View {
    @ObservedObject var state: InspectorState
    @ObservedObject var store: InspectorFilesStore
    let actions: InspectorActions
    let typography: TypographySnapshot
    let codeFont: NSFont
    let surfaceBackground: Color
    let foregroundColor: NSColor

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editorStatesByPath: [String: SourceEditorState] = [:]
    @State private var jumpCoordinator = SourceEditorJumpCoordinator()
    @State private var clipCoordinator = SourceEditorClipCoordinator()
    /// Each file's last jump. Coming back to a file keeps the reader's place instead of jumping again.
    @State private var appliedJumpTokens: [String: UUID] = [:]
    @State private var hasTrailingOverflow = false

    private var isDark: Bool {
        colorScheme == .dark
    }

    private var activeBuffer: OpenFileBuffer? {
        store.activeBuffer
    }

    /// Whether the horizontal open-file tab strip should render. Hidden when 0 or 1 files
    /// are open because the compact toolbar breadcrumb already shows the active file.
    static func showsOpenTabsStrip(openBufferCount: Int) -> Bool {
        openBufferCount > 1
    }

    var body: some View {
        VStack(spacing: 0) {
            if Self.showsOpenTabsStrip(openBufferCount: store.openBuffers.count) {
                HStack(spacing: 0) {
                    openTabsStrip
                    LSPStatusBadge(lsp: store.lsp, path: store.activeFilePath)
                }
                Rectangle()
                    .fill(Color.primary.opacity(isDark ? 0.07 : 0.08))
                    .frame(height: 1)
            }

            if let buffer = activeBuffer, buffer.isMissingOnDisk || buffer.diskChangedConflict {
                conflictBanner(for: buffer)
                Divider().opacity(0.5)
            }

            if let scopePath = store.untrustedLSPScopePath {
                untrustedLSPBanner(scopePath: scopePath)
                Divider().opacity(0.5)
            }

            LSPHintStrip(lsp: store.lsp, path: store.activeFilePath)

            editorArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(surfaceBackground)
        .background(
            FilesShortcutMonitor(
                enabled: activeBuffer != nil && !state.isQuickOpenPresented,
                onSave: { _ = store.saveActiveFile() },
                onReference: { Self.referenceActiveFile(in: store, actions: actions) },
                onOpenExternal: { Self.openActiveFileExternally(in: store, actions: actions) }
            )
        )
        .onAppear {
            clipCoordinator.onOverflowChanged = { hasTrailingOverflow = $0 }
            hasTrailingOverflow = clipCoordinator.hasTrailingOverflow
            clipCoordinator.scheduleOverflowSync(forceNotify: true)
            syncJumpIfNeeded()
        }
        .onDisappear {
            LSPCompletionPopup.dismiss()
        }
        .onChange(of: store.activeFilePath) { _ in
            LSPCompletionPopup.dismiss()
            hasTrailingOverflow = false
            syncJumpIfNeeded()
            clipCoordinator.scheduleOverflowSync(forceNotify: true, resetTrackedWidth: true)
        }
        .onChange(of: store.effectiveSourceWrap) { _ in
            clipCoordinator.syncOverflow(forceNotify: true, resetTrackedWidth: true)
            clipCoordinator.scheduleOverflowSync(forceNotify: true, resetTrackedWidth: true)
        }
        .onChange(of: store.reloadGeneration) { _ in
            LSPCompletionPopup.dismiss()
            hasTrailingOverflow = false
            clipCoordinator.scheduleOverflowSync(forceNotify: true, resetTrackedWidth: true)
        }
        .onChange(of: store.showsMarkdownReader) { isReader in
            LSPCompletionPopup.dismiss()
            if isReader {
                hasTrailingOverflow = false
            } else {
                syncJumpIfNeeded()
                clipCoordinator.scheduleOverflowSync(forceNotify: true, resetTrackedWidth: true)
            }
        }
        .onChange(of: store.pagePaths) { _ in
            LSPCompletionPopup.dismiss()
            syncJumpIfNeeded()
            clipCoordinator.scheduleOverflowSync(forceNotify: true, resetTrackedWidth: true)
        }
        .onChange(of: store.openBuffers.map(\.path)) { openPaths in
            let openSet = Set(openPaths)
            editorStatesByPath = editorStatesByPath.filter { openSet.contains($0.key) }
            appliedJumpTokens = appliedJumpTokens.filter { openSet.contains($0.key) }
        }
        .onChange(of: activeBuffer?.pendingJumpToken) { _ in
            syncJumpIfNeeded()
        }
    }

    // MARK: - Open File Tabs Strip

    private var openTabsStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(store.openBuffers) { buffer in
                        SourceTab(
                            buffer: buffer,
                            isSelected: buffer.path == store.activeFilePath,
                            onSelect: { store.selectFile(path: buffer.path) },
                            onClose: { store.requestCloseFile(path: buffer.path) }
                        )
                        .id(buffer.path)
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(height: 24)
            .onChange(of: store.activeFilePath) { path in
                guard let path else { return }
                withAnimation(Motion.scroll(reduceMotion: reduceMotion)) { proxy.scrollTo(path) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Open files")
    }

    // MARK: - Disk Conflict Banner

    private func conflictBanner(for buffer: OpenFileBuffer) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(
                buffer.isMissingOnDisk
                    ? "File was removed or moved on disk."
                    : "Changed on disk while you have unsaved edits."
            )
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .lineLimit(1)
            Spacer(minLength: 4)
            if buffer.isMissingOnDisk {
                Button("Save Copy") {
                    _ = store.saveFile(path: buffer.path)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Close") {
                    store.requestCloseFile(path: buffer.path)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            } else {
                Button("Reload") {
                    store.reloadFile(path: buffer.path)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Keep Mine") {
                    store.dismissConflict(for: buffer.path)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(isDark ? 0.14 : 0.10))
    }

    // MARK: - Untrusted Folder LSP Banner

    private func untrustedLSPBanner(scopePath: String) -> some View {
        UntrustedLSPBanner(scopePath: scopePath, isDark: isDark) {
            _ = store.trustLSPFolder(scopePath: scopePath)
        }
    }

    // MARK: - Editor Area

    @ViewBuilder
    private var editorArea: some View {
        if let buffer = activeBuffer {
            if let error = buffer.errorMessage {
                unavailableFileView(
                    icon: "exclamationmark.circle",
                    title: buffer.basename,
                    message: error,
                    path: buffer.path
                )
            } else if buffer.isBinary {
                unavailableFileView(
                    icon: "doc.zipper",
                    title: buffer.basename,
                    message: "Binary file (\(ByteCountFormatter.string(fromByteCount: buffer.fileSize, countStyle: .file))).",
                    path: buffer.path
                )
            } else if buffer.isTooLarge {
                unavailableFileView(
                    icon: "doc.badge.ellipsis",
                    title: buffer.basename,
                    message: "File is too large for inline editing (\(ByteCountFormatter.string(fromByteCount: buffer.fileSize, countStyle: .file))).",
                    path: buffer.path
                )
            } else if store.pagePaths.contains(buffer.path) {
                PagePreview(file: URL(fileURLWithPath: buffer.path), html: buffer.diskText, ask: actions.addQuote) {
                    store.showsPage(false, for: buffer.path)
                }
                    .id("page:\(buffer.path)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.showsMarkdownReader {
                let currentText = store.openBuffers.first(where: { $0.path == buffer.path })?.text ?? buffer.text
                MarkdownReaderView(
                    markdown: currentText,
                    typography: typography,
                    surfaceBackground: surfaceBackground,
                    foregroundColor: foregroundColor,
                    isDark: isDark,
                    onCopyCode: { code in
                        actions.copyToClipboard(code)
                    },
                    onOpenFileLink: { path, startLine, endLine in
                        actions.openSource(path, startLine, endLine)
                    },
                    pathBaseDirectories: Self.markdownPathBases(
                        filePath: buffer.path, sessionDirectory: store.sessionDirectory)
                )
                .id("reader:\(buffer.path)#\(store.reloadGeneration)")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let textBinding = Binding<String>(
                    get: { store.openBuffers.first(where: { $0.path == buffer.path })?.text ?? buffer.text },
                    set: { store.updateText($0, for: buffer.path) }
                )
                let stateBinding = Binding<SourceEditorState>(
                    get: { editorStatesByPath[buffer.path] ?? SourceEditorState() },
                    set: { newValue in
                        editorStatesByPath[buffer.path] = newValue
                        reportSelectionToStore(newValue.cursorPositions, for: buffer.path)
                    }
                )
                let language = CodeLanguage.detectLanguageFrom(url: URL(fileURLWithPath: buffer.path))
                let config = makeEditorConfiguration(forPath: buffer.path)
                let editorID = editorID(for: buffer)
                let _ = jumpCoordinator.mountingEditorID = editorID

                SourceEditor(
                    textBinding,
                    language: language,
                    configuration: config,
                    state: stateBinding,
                    coordinators: [jumpCoordinator, clipCoordinator],
                    // Owned by the store's LSP manager; the editor holds them weakly.
                    completionDelegate: store.lsp.completionProvider(forPath: buffer.path),
                    jumpToDefinitionDelegate: store.lsp.definitionProvider(forPath: buffer.path)
                )
                .id(editorID)
                .overlay(alignment: .trailing) {
                    if hasTrailingOverflow {
                        LinearGradient(
                            colors: [surfaceBackground.opacity(0), surfaceBackground.opacity(0.92)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 24)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            emptyStateView
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)

            Text("No file open")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)

            Text(ShortcutAction.quickOpenFile.hint.map { "Pick a file from the list, or press \($0) to find one by name." }
                ?? "Pick a file from the list.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 240)

            Button {
                state.isQuickOpenPresented = true
            } label: {
                Text("Open File…")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func unavailableFileView(icon: String, title: String, message: String, path: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
            Button {
                actions.openInEditor(path, nil)
            } label: {
                Text("Open in External Editor")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Editor Configuration & Theme

    private var resolvedBackgroundColor: NSColor {
        let raw = NSColor(surfaceBackground)
        return raw.usingColorSpace(.sRGB) ?? raw
    }

    private func makeEditorConfiguration(forPath path: String) -> SourceEditorConfiguration {
        let bgNSColor = resolvedBackgroundColor
        clipCoordinator.backgroundColor = bgNSColor
        let palette = SyntaxPalette.make(background: bgNSColor, foreground: foregroundColor)
        let lineHighlight = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.035 : 0.03)
        let selectionColor = NSColor.selectedTextBackgroundColor.withAlphaComponent(isDark ? 0.42 : 0.32)
        let invisiblesColor = foregroundColor.withAlphaComponent(0.24)

        let theme = EditorTheme(
            text: .init(color: palette.plain),
            insertionPoint: foregroundColor,
            invisibles: .init(color: invisiblesColor),
            background: bgNSColor,
            lineHighlight: lineHighlight,
            selection: selectionColor,
            keywords: .init(color: palette.keyword),
            commands: .init(color: palette.function),
            types: .init(color: palette.type),
            attributes: .init(color: palette.attribute),
            variables: .init(color: palette.variable),
            values: .init(color: palette.constant),
            numbers: .init(color: palette.number),
            strings: .init(color: palette.string),
            characters: .init(color: palette.string),
            comments: .init(color: palette.comment)
        )

        let appearance = SourceEditorConfiguration.Appearance(
            theme: theme,
            useThemeBackground: true,
            font: codeFont,
            lineHeightMultiple: 1.38,
            wrapLines: store.effectiveSourceWrap,
            tabWidth: 4,
            bracketPairEmphasis: .flash
        )

        let peripherals = SourceEditorConfiguration.Peripherals(
            showGutter: true,
            showMinimap: state.isExpanded,
            showReformattingGuide: false,
            showFoldingRibbon: false,
            codeSuggestionTriggerCharacters: store.lsp.completionTriggerCharacters(forPath: path)
        )

        return SourceEditorConfiguration(
            appearance: appearance,
            peripherals: peripherals
        )
    }

    // MARK: - Actions & Selection Sync

    /// A file gets a new editor whenever its text is reloaded from disk.
    private func editorID(for buffer: OpenFileBuffer) -> String {
        "\(buffer.path)#\(store.reloadGeneration)"
    }

    private func syncJumpIfNeeded() {
        guard let buffer = activeBuffer,
              let jumpLine = buffer.pendingJumpLine,
              buffer.pendingJumpToken != appliedJumpTokens[buffer.path]
        else { return }
        if store.pagePaths.contains(buffer.path) || store.showsMarkdownReader {
            // Defer jump until SourceEditor is mounted (e.g. when switching back to Source).
            return
        }
        appliedJumpTokens[buffer.path] = buffer.pendingJumpToken
        let positions: [CursorPosition]
        if let range = buffer.highlightedLineRange, range.upperBound > range.lowerBound {
            positions = [
                CursorPosition(
                    start: CursorPosition.Position(line: range.lowerBound, column: 1),
                    end: CursorPosition.Position(line: range.upperBound, column: 1)
                )
            ]
        } else {
            positions = [CursorPosition(line: jumpLine, column: 1)]
        }
        var currentState = editorStatesByPath[buffer.path] ?? SourceEditorState()
        currentState.cursorPositions = positions
        // The editor scrolls back to a saved position on its next update, undoing the jump.
        currentState.scrollPosition = nil
        editorStatesByPath[buffer.path] = currentState
        jumpCoordinator.jump(to: positions, in: editorID(for: buffer))
    }

    private func reportSelectionToStore(_ positions: [CursorPosition]?, for path: String) {
        guard let first = positions?.first,
              first.start.line > 0
        else { return }
        let startLine = first.start.line
        let endLine = max(startLine, first.end?.line ?? startLine)
        store.updateSelection(startLine...endLine, for: path)
    }

    /// A Markdown file's relative paths resolve against its own folder first (as links in it
    /// would), then the session root (as paths the model wrote into it usually are).
    nonisolated static func markdownPathBases(filePath: String, sessionDirectory: String) -> [String] {
        let absolute = filePath.hasPrefix("/")
            ? filePath
            : (sessionDirectory as NSString).appendingPathComponent(filePath)
        let folder = (absolute as NSString).deletingLastPathComponent
        return folder == sessionDirectory ? [folder] : [folder, sessionDirectory]
    }

    /// `⌘L`: the open file, or its selected lines, as an `@path` reference in the composer.
    @MainActor
    static func referenceActiveFile(in store: InspectorFilesStore, actions: InspectorActions) {
        guard let buffer = store.activeBuffer else { return }
        if let lines = buffer.lineReference {
            // Unsaved edits are what the user sees, though not yet what is in the file.
            actions.referenceLines(lines, buffer.isDirty ? LineSnippet(lines.lines, of: buffer.text) : nil)
        } else {
            actions.insertIntoComposer("@\(buffer.displayPath) ")
        }
    }

    /// `⌘O`: the open file in the external editor, at the caret's line. Markdown with
    /// no GUI editor stays here instead: `⌘O` leaves the reader view for the editor.
    @MainActor
    static func openActiveFileExternally(in store: InspectorFilesStore, actions: InspectorActions) {
        guard let buffer = store.activeBuffer else { return }
        if buffer.canEdit, ExternalEditor.prefersBuiltInEditor(atPath: buffer.path) {
            store.markdownReaderMode = false
            return
        }
        actions.openInEditor(buffer.path, buffer.preferredExternalEditorLine)
    }
}

/// Banner shown over a source file whose workspace folder is not yet trusted for LSPs.
/// Wraps up to 2 lines so "untrusted" remains visible in a 320pt Inspector.
struct UntrustedLSPBanner: View {
    let scopePath: String
    let isDark: Bool
    let onTrust: () -> Void

    static let message = "Code intelligence paused in untrusted folder"

    var body: some View {
        let displayScope = (scopePath as NSString).abbreviatingWithTildeInPath
        HStack(spacing: 8) {
            Image(systemName: "lock.shield")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(Self.message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("Language servers are paused until \(displayScope) is trusted.")
            Button("Trust Folder", action: onTrust)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("Trust \(displayScope) and enable language servers")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(isDark ? 0.05 : 0.035))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.message)
    }
}

/// One open file in the source viewer's tab strip.
private struct SourceTab: View {
    let buffer: OpenFileBuffer
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let icon = InspectorFiles.fileIcon(forFilename: buffer.basename)
        OpenOnPressButton(action: onSelect) {
            HStack(spacing: 4) {
                Image(systemName: icon.systemImage)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(icon.tint ?? Color.secondary.opacity(0.75))
                Text(buffer.basename)
                    .font(.system(size: 11, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? Color.primary.opacity(0.92) : Color.secondary.opacity(0.8))
                    .lineLimit(1)

                // The close button takes the unsaved dot's place on hover, as editor tabs do.
                ZStack {
                    if buffer.isDirty && !hovered {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6, height: 6)
                    } else {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 7.5, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 14, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(hovered || isSelected ? 1 : 0)
                        .accessibilityLabel("Close \(buffer.basename)")
                    }
                }
                .frame(width: 14, height: 14)
            }
            .padding(.leading, 7)
            .padding(.trailing, 4)
            .frame(height: 19)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(isSelected ? (isDark ? 0.09 : 0.07) : (hovered ? 0.045 : 0)))
            )
        }
        .focusable(false)
        .onHover { hovered = $0 }
        .help(buffer.displayPath)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(buffer.isDirty ? "\(buffer.basename), unsaved" : buffer.basename)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
    }
}

/// `⌘P`: find a workspace file by name, over the whole Files tab.
struct QuickOpenOverlay: View {
    @ObservedObject var state: InspectorState
    @ObservedObject var store: InspectorFilesStore
    let surfaceBackground: Color
    let onOpen: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query: String = ""
    @State private var selectionIndex: Int = 0
    @State private var matches: [String] = []

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    ZStack(alignment: .leading) {
                        if query.isEmpty {
                            Text("Open file in workspace…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .allowsHitTesting(false)
                        }
                        QuickOpenSearchField(
                            text: $query,
                            onMoveUp: {
                                if !matches.isEmpty {
                                    selectionIndex = max(0, selectionIndex - 1)
                                }
                            },
                            onMoveDown: {
                                if !matches.isEmpty {
                                    selectionIndex = min(matches.count - 1, selectionIndex + 1)
                                }
                            },
                            onSubmit: {
                                let idx = min(selectionIndex, max(0, matches.count - 1))
                                if matches.indices.contains(idx) {
                                    open(matches[idx])
                                }
                            },
                            onCancel: {
                                state.isQuickOpenPresented = false
                            }
                        )
                        .frame(height: 20)
                    }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

                Divider().opacity(0.4)

                if matches.isEmpty {
                    Text(store.isIndexingFiles ? "Indexing workspace files…" : "No matching files")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .padding(16)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical) {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(Array(matches.enumerated()), id: \.element) { idx, relPath in
                                    let isHighlighted = idx == min(selectionIndex, matches.count - 1)
                                    let basename = (relPath as NSString).lastPathComponent
                                    let dir = (relPath as NSString).deletingLastPathComponent
                                    // No `.id(idx)`: a nested index id makes the lazy stack reuse cells
                                    // 0…n with the content they first showed while `matches` changes.
                                    OpenOnPressButton { open(relPath) } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "doc")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(isHighlighted ? Color.accentColor : .secondary)
                                            Text(basename)
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if !dir.isEmpty && dir != "." {
                                                Text(dir)
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.head)
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 8)
                                        .frame(height: 24)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .fill(isHighlighted ? Color.accentColor.opacity(isDark ? 0.24 : 0.15) : Color.clear)
                                        )
                                    }
                                    .focusable(false)
                                }
                            }
                            .padding(5)
                        }
                        .frame(maxHeight: 280)
                        .onChange(of: selectionIndex) { newIndex in
                            if matches.indices.contains(newIndex) {
                                proxy.scrollTo(matches[newIndex], anchor: .center)
                            }
                        }
                        // A new query resets the selection to 0, which may not change
                        // `selectionIndex`; bring the first row back into view.
                        .onChange(of: matches) { newMatches in
                            if let first = newMatches.first {
                                proxy.scrollTo(first, anchor: .top)
                            }
                        }
                    }
                }
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(surfaceBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.32), radius: 14, y: 6)
        )
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .frame(maxWidth: 460)
        .onAppear {
            store.ensureTreeAndIndexLoaded()
            matches = store.filteredQuickOpenFiles(query: "", limit: 80)
        }
        .onChange(of: query) { newQuery in
            selectionIndex = 0
            matches = store.filteredQuickOpenFiles(query: newQuery, limit: 80)
        }
        .onChange(of: store.allProjectFiles.count) { _ in
            matches = store.filteredQuickOpenFiles(query: query, limit: 80)
        }
    }

    private func open(_ path: String) {
        state.isQuickOpenPresented = false
        onOpen(path)
    }
}

// MARK: - Markdown Reader View

/// Formatted Markdown reader powered by `TranscriptMarkdown` (`apple/swift-markdown`),
/// TextKit 2 (`TextKit2BlockView` for inline-code pills, blockquote bars, hanging list
/// indents, and exact line heights), and `PrismSyntaxHighlighter`.
///
/// Used by the Inspector Files tab (`.md` Reader view), the Task Detail sheet, and sub-agent
/// reports in the Activity tab.
struct MarkdownReaderView: View {
    @Environment(\.pcodePalette) private var pcodePalette
    @Environment(\.openURL) private var openURL
    let markdown: String
    let typography: TypographySnapshot
    let surfaceBackground: Color
    let foregroundColor: NSColor
    let isDark: Bool
    var embedInScrollView: Bool = true
    var maxContentWidth: CGFloat? = 760
    var contentPadding: EdgeInsets = EdgeInsets(top: 16, leading: 20, bottom: 16, trailing: 20)
    var emptyMessage: String = "Empty Markdown file"
    let onCopyCode: (String) -> Void
    var onOpenFileLink: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil
    /// Runs after a link opened another session, so a sheet can get out of its way.
    var onOpenedSession: () -> Void = {}
    /// Directories that relative paths written as text resolve against, in order.
    var pathBaseDirectories: [String] = []
    var previewsAnswerImages = false

    @State private var imagePreviews = MarkdownImage.Previews()
    @State private var cachedMarkdown: String = ""
    @State private var cachedBlocks: [MarkdownBlock] = []
    /// `blockSpacing` for each of `cachedBlocks`: it parses heading blocks, so keep it out of `body`.
    @State private var cachedSpacings: [CGFloat] = []

    private var theme: TranscriptTheme {
        TranscriptTheme.make(
            background: NSColor(surfaceBackground),
            foreground: foregroundColor,
            palette: pcodePalette
        )
    }

    private var blocks: (blocks: [MarkdownBlock], spacings: [CGFloat]) {
        if cachedMarkdown == markdown { return (cachedBlocks, cachedSpacings) }
        let parsed = Self.parseReaderBlocks(markdown)
        return (parsed, Self.blockSpacings(parsed))
    }

    static func blockSpacings(_ blocks: [MarkdownBlock]) -> [CGFloat] {
        blocks.indices.map { index in
            blockSpacing(after: blocks[index], before: index + 1 < blocks.count ? blocks[index + 1] : nil)
        }
    }

    /// Block gaps are tuned for the default size; scale them so a denser reader (sub-agent
    /// reports) or a zoomed one keeps the same rhythm relative to its text.
    private var spacingScale: CGFloat {
        CGFloat(typography.size / Typography.defaultSize)
    }

    private func cacheBlocks(for markdown: String) {
        cachedMarkdown = markdown
        cachedBlocks = Self.parseReaderBlocks(markdown)
        cachedSpacings = Self.blockSpacings(cachedBlocks)
    }

    /// Coalesce chunked code blocks back into single cards so long fenced blocks stay contiguous.
    static func parseReaderBlocks(_ markdown: String) -> [MarkdownBlock] {
        TranscriptMarkdown.parseBlocks(markdown, recoverDrawing: false).filter { block in
            if case .codeBlock(_, _, _, let chunkIndex, _, _) = block {
                return chunkIndex == 0
            }
            return true
        }
    }

    /// Vertical gap after `block` before `next`, matching the main transcript's typographic rhythm
    /// (headings sit closer to their own section than to the paragraph above).
    static func blockSpacing(after block: MarkdownBlock, before next: MarkdownBlock?) -> CGFloat {
        guard let next else { return 0 }
        let after: CGFloat
        switch block {
        case .prose:
            after = TranscriptMarkdown.rowSpacingAfter(block)
        case .codeBlock, .table:
            after = 12
        }
        if let headingBefore = TranscriptMarkdown.rowSpacingBefore(next) {
            return max(after, headingBefore)
        }
        return after
    }

    private static func isThematicBreak(_ markdown: String) -> Bool {
        let stripped = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
        guard stripped.count >= 3, let first = stripped.first, "-*_".contains(first) else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private func openFile(_ url: URL) {
        if let onOpenFileLink,
           let target = ExternalEditor.inspectorFileTarget(for: url),
           ExternalEditor.canOpenInInspectorFiles(atPath: target.path)
        {
            onOpenFileLink(target.path, target.startLine, target.endLine)
        } else if !ExternalEditor.open(fileURL: url) {
            NSSound.beep()
        }
    }

    private func handleLinkURL(_ url: URL) {
        guard TranscriptMarkdown.isAllowedLinkURL(url) else { return }
        if let page = WebPage.linked(by: url) {
            return WebPage.follow(page, from: WebPage.frontView) { openFile(url) }
        }
        if url.scheme?.lowercased() == "file" { return openFile(url) }
        if SystemURLHandler.isSessionLink(url) {
            SystemURLHandler.shared.open(url)
            return onOpenedSession()
        }
        openURL(url)
    }

    @ViewBuilder
    private func blockListView(
        resolvedBlocks: [MarkdownBlock], spacings: [CGFloat], resolvedTheme: TranscriptTheme
    ) -> some View {
        let scale = spacingScale
        ForEach(Array(resolvedBlocks.enumerated()), id: \.offset) { index, block in
            let spacing = (spacings.indices.contains(index) ? spacings[index] : 0) * scale
            Group {
                switch block {
                case .prose(let slice, let refDefs, let indent, _):
                    if Self.isThematicBreak(slice) {
                        Divider()
                            .opacity(0.45)
                            .padding(.vertical, 6)
                    } else {
                        proseBlockView(
                            markdown: slice,
                            referenceDefinitions: refDefs,
                            indent: indent,
                            theme: resolvedTheme
                        )
                    }
                case .codeBlock(let language, _, let fullCode, _, _, let indent):
                    if previewsAnswerImages, let figure = TranscriptFigure.of(language: language, code: fullCode) {
                        let rowID = "\(index)\n\(fullCode)"
                        AnswerFigure(
                            figure: figure,
                            sourceLength: (fullCode as NSString).length,
                            rowID: rowID,
                            imagePreviews: imagePreviews,
                            theme: resolvedTheme
                        )
                        .id(rowID)
                        .padding(.leading, indent.leadingInset(typography: typography))
                    } else {
                        MarkdownReaderCodeBlock(
                            language: language,
                            code: fullCode,
                            typography: typography,
                            foregroundColor: foregroundColor,
                            surfaceBackground: NSColor(surfaceBackground),
                            isDark: isDark,
                            onCopy: { onCopyCode(fullCode) }
                        )
                        .padding(.leading, indent.leadingInset(typography: typography))
                    }
                case .table(let table):
                    MarkdownReaderTableBlock(
                        table: table,
                        typography: typography,
                        theme: resolvedTheme
                    )
                }
            }
            .padding(.bottom, spacing)
        }
    }

    @ViewBuilder
    private var readerContent: some View {
        let (resolvedBlocks, spacings) = blocks
        let resolvedTheme = theme

        if resolvedBlocks.isEmpty {
            Text(emptyMessage)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(contentPadding)
        } else if embedInScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                blockListView(resolvedBlocks: resolvedBlocks, spacings: spacings, resolvedTheme: resolvedTheme)
            }
            .textSelection(.enabled)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .leading)
            .padding(contentPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                blockListView(resolvedBlocks: resolvedBlocks, spacings: spacings, resolvedTheme: resolvedTheme)
            }
            .textSelection(.enabled)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .leading)
            .padding(contentPadding)
        }
    }

    var body: some View {
        Group {
            if embedInScrollView {
                ScrollView(.vertical) {
                    readerContent
                }
                .background(surfaceBackground)
            } else {
                readerContent
            }
        }
        .onAppear {
            if cachedMarkdown != markdown {
                cacheBlocks(for: markdown)
            }
        }
        .onChange(of: markdown) { newValue in
            cacheBlocks(for: newValue)
        }
        .environment(\.openURL, OpenURLAction { url in
            guard TranscriptMarkdown.isAllowedLinkURL(url) else {
                return .discarded
            }
            handleLinkURL(url)
            return .handled
        })
    }

    @ViewBuilder
    private func proseBlockView(
        markdown: String,
        referenceDefinitions: String,
        indent: MarkdownIndent,
        theme: TranscriptTheme
    ) -> some View {
        let nsAttr = TranscriptMarkdown.attributedString(
            forProse: markdown,
            referenceDefinitions: referenceDefinitions,
            indent: indent,
            typography: typography,
            theme: theme
        )
        let images = previewsAnswerImages && markdown.contains("![")
            ? imagePreviews(
                MarkdownImage.files(in: nsAttr, directory: pathBaseDirectories.first), row: markdown)
            : []
        VStack(alignment: .leading, spacing: MarkdownImage.gap) {
            if !MarkdownImage.replacesText(nsAttr, with: images) {
                TextKit2ProseView(
                    attributedText: nsAttr,
                    isDark: isDark,
                    pathBaseDirectories: pathBaseDirectories,
                    onOpenURL: handleLinkURL
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(images.indices, id: \.self) { index in
                AnswerImage(preview: images[index], theme: theme).id(images[index])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// SwiftUI wrapper around `TextKit2BlockView` with exact TextKit 2 height sizing,
/// drag/double/triple-click selection, `⌘C`/`⌘A`, and clickable links.
private struct TextKit2ProseView: NSViewRepresentable {
    let attributedText: NSAttributedString
    let isDark: Bool
    var pathBaseDirectories: [String] = []
    let onOpenURL: (URL) -> Void

    func makeNSView(context: Context) -> SelectableProseView {
        let view = SelectableProseView()
        view.pathLinkBaseDirectories = pathBaseDirectories
        view.update(attributedText: attributedText, isDark: isDark, onOpenURL: onOpenURL)
        return view
    }

    func updateNSView(_ nsView: SelectableProseView, context: Context) {
        nsView.pathLinkBaseDirectories = pathBaseDirectories
        nsView.update(attributedText: attributedText, isDark: isDark, onOpenURL: onOpenURL)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectableProseView, context: Context) -> CGSize? {
        let width = proposal.width ?? nsView.bounds.width
        guard width.isFinite, width > 1 else { return nil }
        let height = nsView.measureHeight(forWidth: width)
        return CGSize(width: width, height: max(1, ceil(height)))
    }
}

final class SelectableProseView: NSView, NSUserInterfaceValidations, PathLinkResolving {
    var pathLinkBaseDirectories: [String] = []
    private let blockView = TextKit2BlockView()
    private let measureView = TextKit2BlockView()
    private var attributedText = NSAttributedString()
    private var isDark = true
    private var onOpenURL: ((URL) -> Void)?
    private var selectionAnchor: Int?
    private var pendingLinkURL: URL?
    private var mouseDownPoint: CGPoint = .zero
    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var contextMenuLinkURL: URL?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        blockView.clipsToBounds = false
        blockView.layer?.masksToBounds = false
        addSubview(blockView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { attributedText.string }
    override func accessibilitySelectedText() -> String? { selectedPlainText() }
    override func accessibilitySelectedTextRange() -> NSRange {
        guard let range = blockView.selectedRange,
              range.length > 0,
              NSMaxRange(range) <= attributedText.length
        else { return NSRange(location: 0, length: 0) }
        return range
    }

    private func setSelectedRange(_ newRange: NSRange?) {
        let oldRange = blockView.selectedRange
        blockView.selectedRange = newRange
        if oldRange != newRange, window != nil {
            NSAccessibility.post(element: self, notification: .selectedTextChanged)
        }
    }

    func selectedPlainText() -> String {
        guard let range = blockView.selectedRange,
              range.length > 0,
              NSMaxRange(range) <= attributedText.length
        else { return "" }
        // Markdown hard breaks render as U+2028; pasted text needs `\n` (same UTF-16 length).
        return (attributedText.string as NSString).substring(with: range)
            .replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    func update(attributedText: NSAttributedString, isDark: Bool, onOpenURL: ((URL) -> Void)?) {
        self.onOpenURL = onOpenURL
        let targetAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if self.isDark != isDark || appearance?.name != targetAppearance?.name {
            self.isDark = isDark
            appearance = targetAppearance
            blockView.appearance = targetAppearance
            blockView.needsDisplay = true
        }
        guard !self.attributedText.isEqual(to: attributedText) else { return }
        self.attributedText = (attributedText.copy() as? NSAttributedString) ?? attributedText
        setSelectedRange(nil)
        selectionAnchor = nil
        pendingLinkURL = nil
        contextMenuLinkURL = nil
        if bounds.width > 1 {
            blockView.configure(attributedText: self.attributedText, width: bounds.width)
        }
        invalidateIntrinsicContentSize()
    }

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        guard width > 1 else { return 0 }
        // Keep speculative SwiftUI width probes from mutating the live blockView's container width.
        if bounds.width > 1, abs(width - bounds.width) <= 0.5 {
            return blockView.measureHeight(for: attributedText, width: width)
        }
        return measureView.measureHeight(for: attributedText, width: width)
    }

    override func layout() {
        super.layout()
        blockView.frame = bounds
        if bounds.width > 1 {
            blockView.configure(attributedText: attributedText, width: bounds.width)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, isPointerInside {
            isPointerInside = false
            NSCursor.arrow.set()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func updateCursor(for event: NSEvent) {
        let pt = blockView.convert(event.locationInWindow, from: nil)
        if blockView.linkURL(at: pt) != nil {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.iBeam.set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        updateCursor(for: event)
    }

    override func mouseMoved(with event: NSEvent) {
        isPointerInside = true
        updateCursor(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard isPointerInside else { return }
        isPointerInside = false
        window?.invalidateCursorRects(for: self)
        NSCursor.arrow.set()
    }

    override func pressureChange(with event: NSEvent) {
        if event.stage == 2 && pendingLinkURL != nil { quickLook(with: event) }
        else { super.pressureChange(with: event) }
    }

    override func quickLook(with event: NSEvent) {
        let pt = blockView.convert(event.locationInWindow, from: nil)
        guard let url = blockView.linkURL(at: pt), WorkspacePreview.quickLook(url, from: self)
        else { return super.quickLook(with: event) }
        pendingLinkURL = nil
        selectionAnchor = nil
    }

    override func mouseDown(with event: NSEvent) {
        let pt = blockView.convert(event.locationInWindow, from: nil)
        mouseDownPoint = pt
        let length = attributedText.length
        guard length > 0 else { return }

        let offset = min(max(0, blockView.utf16Offset(at: pt)), length)
        if event.clickCount == 1, let url = blockView.linkURL(at: pt) {
            pendingLinkURL = url
            selectionAnchor = offset
            setSelectedRange(nil)
            window?.makeFirstResponder(self)
            return
        }

        pendingLinkURL = nil
        window?.makeFirstResponder(self)

        if event.clickCount == 2 {
            let clamped = min(offset, length - 1)
            let range = attributedText.doubleClick(at: clamped)
            setSelectedRange(range.length > 0 ? range : nil)
            selectionAnchor = nil
        } else if event.clickCount >= 3 {
            let clamped = min(offset, length - 1)
            let range = (attributedText.string as NSString).paragraphRange(for: NSRange(location: clamped, length: 0))
            setSelectedRange(range.length > 0 ? range : nil)
            selectionAnchor = nil
        } else {
            selectionAnchor = offset
            setSelectedRange(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = selectionAnchor else { return }
        let pt = blockView.convert(event.locationInWindow, from: nil)
        if pendingLinkURL != nil, hypot(pt.x - mouseDownPoint.x, pt.y - mouseDownPoint.y) >= 3 {
            pendingLinkURL = nil
        }
        guard pendingLinkURL == nil else { return }
        let length = attributedText.length
        guard length > 0 else {
            setSelectedRange(nil)
            return
        }
        let clampedAnchor = min(max(0, anchor), length)
        let current = min(max(0, blockView.utf16Offset(at: pt)), length)
        let lo = min(clampedAnchor, current)
        let hi = max(clampedAnchor, current)
        setSelectedRange(hi > lo ? NSRange(location: lo, length: hi - lo) : nil)
    }

    override func mouseUp(with event: NSEvent) {
        if let url = pendingLinkURL {
            pendingLinkURL = nil
            selectionAnchor = nil
            setSelectedRange(nil)
            onOpenURL?(url)
            return
        }
        selectionAnchor = nil
    }

    override func resignFirstResponder() -> Bool {
        setSelectedRange(nil)
        return super.resignFirstResponder()
    }

    @objc func copy(_ sender: Any?) {
        let text = selectedPlainText()
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @objc override func selectAll(_ sender: Any?) {
        guard attributedText.length > 0 else { return }
        window?.makeFirstResponder(self)
        setSelectedRange(NSRange(location: 0, length: attributedText.length))
    }

    @objc private func openContextLink(_ sender: Any?) {
        guard let url = contextMenuLinkURL else { return }
        onOpenURL?(url)
    }

    @objc private func copyContextLink(_ sender: Any?) {
        guard let url = contextMenuLinkURL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.absoluteString, forType: .string)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)):
            guard let range = blockView.selectedRange else { return false }
            return range.length > 0 && NSMaxRange(range) <= attributedText.length
        case #selector(selectAll(_:)):
            return attributedText.length > 0
        case #selector(openContextLink(_:)), #selector(copyContextLink(_:)):
            return contextMenuLinkURL != nil
        default:
            return false
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = blockView.convert(event.locationInWindow, from: nil)
        contextMenuLinkURL = blockView.linkURL(at: pt)
        let menu = NSMenu()
        if let range = blockView.selectedRange, range.length > 0, NSMaxRange(range) <= attributedText.length {
            let item = menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
            item.target = self
        }
        if contextMenuLinkURL != nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let openItem = menu.addItem(withTitle: "Open Link", action: #selector(openContextLink(_:)), keyEquivalent: "")
            openItem.target = self
            let copyLinkItem = menu.addItem(withTitle: "Copy Link", action: #selector(copyContextLink(_:)), keyEquivalent: "")
            copyLinkItem.target = self
        }
        if attributedText.length > 0 {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let selectItem = menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
            selectItem.target = self
        }
        return menu.items.isEmpty ? nil : menu
    }
}

private struct MarkdownReaderCodeBlock: View {
    let language: String?
    let code: String
    let typography: TypographySnapshot
    let foregroundColor: NSColor
    let surfaceBackground: NSColor
    let isDark: Bool
    let onCopy: () -> Void

    @State private var highlighted: AttributedString?
    @State private var highlightedCode: String?
    @State private var copied = false

    private struct HighlightKey: Equatable {
        let language: String?
        let code: String
        let typography: TypographySnapshot
        let isDark: Bool
        let foregroundHex: String
        let backgroundHex: String
    }

    private var highlightKey: HighlightKey {
        func hex(_ color: NSColor) -> String {
            color.usingColorSpace(.sRGB).map {
                String(format: "%02x%02x%02x", Int($0.redComponent * 255), Int($0.greenComponent * 255), Int($0.blueComponent * 255))
            } ?? ""
        }
        return HighlightKey(
            language: language,
            code: code,
            typography: typography,
            isDark: isDark,
            foregroundHex: hex(foregroundColor),
            backgroundHex: hex(surfaceBackground)
        )
    }

    /// The block's fill (`Color.primary` over the surface) as one opaque color.
    private var codeBackground: NSColor {
        surfaceBackground.blended(
            withFraction: isDark ? 0.065 : 0.04,
            of: isDark ? .white : .black) ?? surfaceBackground
    }

    private var codeFont: NSFont {
        typography.codeNSFont(scale: typography.codeBlockScale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(language ?? "code")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button {
                    onCopy()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copied = false
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(copied ? "Copied" : "Copy")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(copied ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(isDark ? 0.05 : 0.035))

            Divider().opacity(0.3)

            ScrollView(.horizontal, showsIndicators: true) {
                if let highlighted, highlightedCode == code {
                    Text(highlighted)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(10)
                } else {
                    Text(code)
                        .font(Font(codeFont))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(10)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.065 : 0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(isDark ? 0.10 : 0.09), lineWidth: 1)
        )
        .task(id: highlightKey) {
            await loadHighlighting()
        }
    }

    private func loadHighlighting() async {
        let normalized = PrismSyntaxHighlighter.normalizeLanguage(language)
        guard normalized != "plain" else {
            highlighted = nil
            highlightedCode = nil
            return
        }
        if highlightedCode != code {
            highlighted = nil
        }
        let palette = SyntaxPalette.make(background: codeBackground, foreground: foregroundColor)
        let lh = typography.lineHeight(scale: typography.codeBlockScale)
        if let cached = PrismSyntaxHighlighter.shared.cachedTokens(code: code, language: language) {
            let ns = PrismSyntaxHighlighter.attributedString(from: cached, font: codeFont, palette: palette, lineHeight: lh)
            highlighted = try? AttributedString(ns, including: \.appKit)
            highlightedCode = code
            return
        }
        let tokens = await PrismSyntaxHighlighter.shared.tokenize(code: code, language: language)
        guard !Task.isCancelled else { return }
        let ns = PrismSyntaxHighlighter.attributedString(from: tokens, font: codeFont, palette: palette, lineHeight: lh)
        highlighted = try? AttributedString(ns, including: \.appKit)
        highlightedCode = code
    }
}

private struct MarkdownReaderTableBlock: View {
    let table: MarkdownTable
    let typography: TypographySnapshot
    let theme: TranscriptTheme

    var body: some View {
        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        if colCount > 0 {
            let alignments = TableBlockView.resolvedAlignments(table, colCount: colCount)
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    if !table.headers.isEmpty {
                        GridRow {
                            ForEach(0..<colCount, id: \.self) { col in
                                let cell = col < table.headers.count ? table.headers[col].markdown : ""
                                tableCell(cell, isHeader: true, columnAlignment: alignments[col])
                            }
                        }
                    }

                    // Same look as transcript tables: no box, a firmer rule under the
                    // header and hairlines between rows.
                    ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                        if rowIdx > 0 || !table.headers.isEmpty {
                            Divider().opacity(rowIdx == 0 && !table.headers.isEmpty ? 0.9 : 0.35)
                        }
                        GridRow {
                            ForEach(0..<colCount, id: \.self) { col in
                                let cell = col < row.count ? row[col].markdown : ""
                                tableCell(cell, isHeader: false, columnAlignment: alignments[col])
                            }
                        }
                    }
                }
            }
        }
    }

    private func swiftUIAlignment(for alignment: MarkdownTable.Alignment) -> Alignment {
        switch alignment {
        case .left, .natural: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    @ViewBuilder
    private func tableCell(
        _ markdown: String,
        isHeader: Bool,
        columnAlignment: MarkdownTable.Alignment
    ) -> some View {
        let scale = isHeader ? TableBlockView.headerScale : TableBlockView.bodyScale
        let rawAttr = PathLink.removingMarkers(from: TranscriptMarkdown.attributedString(
            forInlineCell: markdown,
            typography: typography,
            theme: theme,
            scale: scale,
            weight: isHeader ? typography.weight.nsEmphasisWeight : nil
        ))
        let nsAttr: NSAttributedString = {
            guard columnAlignment == .right else { return rawAttr }
            let mutable = NSMutableAttributedString(attributedString: rawAttr)
            let all = NSRange(location: 0, length: mutable.length)
            mutable.enumerateAttribute(.font, in: all) { font, range, _ in
                guard let font = font as? NSFont else { return }
                mutable.addAttribute(.font, value: TypographySnapshot.monospacedDigits(font), range: range)
            }
            return mutable
        }()
        Group {
            if let swiftAttr = try? AttributedString(nsAttr, including: \.appKit) {
                Text(swiftAttr)
            } else {
                Text(nsAttr.string)
                    .font(.system(size: CGFloat(typography.size) * scale, weight: isHeader ? .semibold : .regular))
            }
        }
        .opacity(isHeader ? 0.72 : 1)
        .padding(.trailing, 20)
        .padding(.vertical, 6)
        .frame(maxWidth: 320, alignment: swiftUIAlignment(for: columnAlignment))
    }
}

/// AppKit-backed search field for Quick Open (`⌘P`) that immediately grabs first responder
/// from the Ghostty terminal surface and handles ↑/↓/Enter/Esc natively.
private struct QuickOpenSearchField: NSViewRepresentable {
    @Binding var text: String
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = QuickOpenTextField(frame: .zero)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 12.5)
        field.placeholderString = nil
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    /// Takes the keyboard once it is in a window. SwiftUI makes the view before
    /// mounting it, so a grab from `makeNSView` could find no window and leave
    /// typing in the composer.
    final class QuickOpenTextField: NSTextField {
        private var tookFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !tookFocus, let window else { return }
            tookFocus = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickOpenSearchField

        init(_ parent: QuickOpenSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}

/// Coordinator that bridges programmatic jump-to-line requests onto `TextViewController`,
/// scrolling the target line into view once the editor it is meant for is on screen.
@MainActor
private final class SourceEditorJumpCoordinator: TextViewCoordinator {
    /// The editor the viewer is building, so a new controller knows which one it belongs to.
    var mountingEditorID: String?
    private weak var controller: TextViewController?
    private var controllerEditorID: String?
    private var pendingJump: (editorID: String, positions: [CursorPosition])?

    private static let layoutRetryDelay: TimeInterval = 0.05
    private static let maxLayoutRetries = 40

    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
        controllerEditorID = mountingEditorID
        schedulePendingJump()
    }

    /// Nothing to drop: an editor goes away after its replacement is prepared, so clearing
    /// `controller` here would lose the new one.
    func destroy() {}

    func jump(to positions: [CursorPosition], in editorID: String) {
        pendingJump = (editorID: editorID, positions: positions)
        schedulePendingJump()
    }

    /// On a later turn, when the editor has its text and SwiftUI has mounted it.
    private func schedulePendingJump() {
        guard pendingJump != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.applyPendingJump(retries: Self.maxLayoutRetries) }
    }

    private func applyPendingJump(retries: Int) {
        // Another file's editor: the right one picks the jump up in `prepareCoordinator`.
        guard let pendingJump, let controller, controllerEditorID == pendingJump.editorID else { return }
        guard let scrollView = controller.scrollView, scrollView.window != nil,
              scrollView.contentView.bounds.height > 0
        else {
            guard retries > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.layoutRetryDelay) { [weak self] in
                self?.applyPendingJump(retries: retries - 1)
            }
            return
        }
        self.pendingJump = nil
        controller.setCursorPositions(pendingJump.positions)
        revealSelectionStart(in: controller, scrollView: scrollView)
    }

    /// The library's own `scrollToVisible` does nothing unless the editor has keyboard focus,
    /// which a click on a link elsewhere leaves where it was.
    private func revealSelectionStart(in controller: TextViewController, scrollView: NSScrollView) {
        guard let textView = controller.textView,
              let start = textView.selectionManager.textSelections.first?.range.location
        else { return }
        let clipView = scrollView.contentView
        // Heights of wrapped lines are estimates until they are laid out, so the line can move
        // as the view gets there.
        for _ in 0..<8 {
            guard let line = textView.layoutManager.rectForOffset(start) else { return }
            let visible = clipView.bounds
            if line.minY >= visible.minY, line.maxY <= visible.maxY { return }
            // A third of the way down, leaving more room for what follows the line.
            var target = visible
            target.origin = CGPoint(x: 0, y: line.minY - visible.height / 3)
            clipView.scroll(to: clipView.constrainBoundsRect(target).origin)
            scrollView.reflectScrolledClipView(clipView)
            textView.layoutManager.layoutLines()
        }
    }
}

/// Scoped key monitor for `⌘S`, `⌘L`, and `⌘O` that only intercepts events when
/// the window's first responder is inside the Files inspector view hierarchy.
private struct FilesShortcutMonitor: NSViewRepresentable {
    let enabled: Bool
    let onSave: () -> Void
    let onReference: () -> Void
    let onOpenExternal: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        update(view)
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        update(view)
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.teardown()
    }

    private func update(_ view: MonitorView) {
        view.enabled = enabled
        view.onSave = onSave
        view.onReference = onReference
        view.onOpenExternal = onOpenExternal
    }

    final class MonitorView: NSView {
        var enabled = false {
            didSet { syncMonitor() }
        }
        var onSave: (() -> Void)?
        var onReference: (() -> Void)?
        var onOpenExternal: (() -> Void)?
        private var monitor: Any?

        deinit {
            teardown()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncMonitor()
        }

        func teardown() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func isResponderInsideFilesView() -> Bool {
            guard let window,
                  let container = superview,
                  let responder = window.firstResponder as? NSView
            else { return false }
            return responder === container || responder.isDescendant(of: container)
        }

        private func syncMonitor() {
            guard enabled, window != nil else {
                teardown()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      self.enabled,
                      let window = self.window,
                      event.window === window,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                      self.isResponderInsideFilesView(),
                      let key = event.charactersIgnoringModifiers?.lowercased()
                else {
                    return event
                }
                switch key {
                case "s":
                    self.onSave?()
                    return nil
                case "l":
                    self.onReference?()
                    return nil
                case "o":
                    self.onOpenExternal?()
                    return nil
                default:
                    return event
                }
            }
        }
    }
}
