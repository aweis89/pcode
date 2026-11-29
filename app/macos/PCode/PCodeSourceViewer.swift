import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import SwiftUI

/// The Files tab's source viewer, powered by `CodeEditSourceEditor` (AppKit + Tree-sitter):
/// open-file tabs over the editor, live disk-change sync with a conflict banner, and the
/// `⌘S` / `⌘L` / `⌘O` keys while the editor has focus. The list beside it, the toolbar and
/// `⌘P` quick open belong to `PCodeInspectorFilesTabView`.
struct PCodeSourceViewer: View {
    @ObservedObject var state: PCodeInspectorState
    @ObservedObject var store: PCodeInspectorFilesStore
    let actions: PCodeInspectorActions
    let codeFont: NSFont
    let surfaceBackground: Color
    let foregroundColor: NSColor

    @Environment(\.colorScheme) private var colorScheme
    @State private var editorStatesByPath: [String: SourceEditorState] = [:]
    @State private var jumpCoordinator = PCodeSourceEditorJumpCoordinator()
    @State private var lastAppliedJumpToken: UUID?

    private var isDark: Bool {
        colorScheme == .dark
    }

    private var activeBuffer: PCodeOpenFileBuffer? {
        store.activeBuffer
    }

    var body: some View {
        VStack(spacing: 0) {
            if !store.openBuffers.isEmpty {
                openTabsStrip
                Divider().opacity(0.5)
            }

            if let buffer = activeBuffer, buffer.isMissingOnDisk || buffer.diskChangedConflict {
                conflictBanner(for: buffer)
                Divider().opacity(0.5)
            }

            editorArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(surfaceBackground)
        .background(
            PCodeFilesShortcutMonitor(
                enabled: activeBuffer != nil && !state.isQuickOpenPresented,
                onSave: { _ = store.saveActiveFile() },
                onReference: { Self.referenceActiveFile(in: store, actions: actions) },
                onOpenExternal: { Self.openActiveFileExternally(in: store, actions: actions) }
            )
        )
        .onAppear {
            syncJumpIfNeeded()
        }
        .onChange(of: store.activeFilePath) { _ in
            syncJumpIfNeeded()
        }
        .onChange(of: store.openBuffers.map(\.path)) { openPaths in
            let openSet = Set(openPaths)
            editorStatesByPath = editorStatesByPath.filter { openSet.contains($0.key) }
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
                        PCodeSourceTab(
                            buffer: buffer,
                            isSelected: buffer.path == store.activeFilePath,
                            onSelect: { store.selectFile(path: buffer.path) },
                            onClose: { store.closeFile(path: buffer.path) }
                        )
                        .id(buffer.path)
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(height: 26)
            .onChange(of: store.activeFilePath) { path in
                guard let path else { return }
                withAnimation(.easeOut(duration: 0.14)) { proxy.scrollTo(path) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Open files")
    }

    // MARK: - Disk Conflict Banner

    private func conflictBanner(for buffer: PCodeOpenFileBuffer) -> some View {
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
                    store.closeFile(path: buffer.path)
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
                let config = makeEditorConfiguration()

                SourceEditor(
                    textBinding,
                    language: language,
                    configuration: config,
                    state: stateBinding,
                    coordinators: [jumpCoordinator]
                )
                .id("\(buffer.path)#\(store.reloadGeneration)")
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

            Text("Pick a file from the list, or press ⌘P to find one by name.")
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

    private func makeEditorConfiguration() -> SourceEditorConfiguration {
        let bgNSColor = NSColor(surfaceBackground)
        let palette = PCodeSyntaxPalette.make(isDark: isDark, foreground: foregroundColor)
        let lineHighlight = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.05 : 0.04)
        let selectionColor = NSColor.selectedTextBackgroundColor.withAlphaComponent(isDark ? 0.45 : 0.35)
        let invisiblesColor = foregroundColor.withAlphaComponent(0.28)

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
            lineHeightMultiple: 1.32,
            wrapLines: false,
            tabWidth: 4,
            bracketPairEmphasis: .flash
        )

        let peripherals = SourceEditorConfiguration.Peripherals(
            showGutter: true,
            showMinimap: state.isExpanded,
            showReformattingGuide: false,
            showFoldingRibbon: true
        )

        return SourceEditorConfiguration(
            appearance: appearance,
            peripherals: peripherals
        )
    }

    // MARK: - Actions & Selection Sync

    private func syncJumpIfNeeded() {
        guard let buffer = activeBuffer,
              let jumpLine = buffer.pendingJumpLine,
              buffer.pendingJumpToken != lastAppliedJumpToken
        else { return }
        lastAppliedJumpToken = buffer.pendingJumpToken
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
        editorStatesByPath[buffer.path] = currentState
        jumpCoordinator.jump(to: positions)
    }

    private func reportSelectionToStore(_ positions: [CursorPosition]?, for path: String) {
        guard let first = positions?.first,
              first.start.line > 0
        else { return }
        let startLine = first.start.line
        let endLine = max(startLine, first.end?.line ?? startLine)
        store.updateSelection(startLine...endLine, for: path)
    }

    /// `⌘L`: the open file, or its selected lines, as an `@path` reference in the composer.
    @MainActor
    static func referenceActiveFile(in store: PCodeInspectorFilesStore, actions: PCodeInspectorActions) {
        guard let buffer = store.activeBuffer else { return }
        actions.insertIntoComposer(buffer.composerReference())
    }

    /// `⌘O`: the open file in the external editor, at the caret's line.
    @MainActor
    static func openActiveFileExternally(in store: PCodeInspectorFilesStore, actions: PCodeInspectorActions) {
        guard let buffer = store.activeBuffer else { return }
        actions.openInEditor(buffer.path, buffer.preferredExternalEditorLine)
    }
}

/// One open file in the source viewer's tab strip.
private struct PCodeSourceTab: View {
    let buffer: PCodeOpenFileBuffer
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 4) {
            Text(buffer.basename)
                .font(.system(size: 11, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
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
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 20)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(isSelected ? (isDark ? 0.12 : 0.08) : (hovered ? 0.05 : 0)))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovered = $0 }
        .help(buffer.displayPath)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(buffer.isDirty ? "\(buffer.basename), unsaved" : buffer.basename)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
    }
}

/// `⌘P`: find a workspace file by name, over the whole Files tab.
struct PCodeQuickOpenOverlay: View {
    @ObservedObject var state: PCodeInspectorState
    @ObservedObject var store: PCodeInspectorFilesStore
    let surfaceBackground: Color
    let onOpen: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var selectionIndex: Int = 0
    @State private var matches: [String] = []

    var body: some View {
        let isDark = colorScheme == .dark
        ZStack(alignment: .top) {
            Color.black.opacity(isDark ? 0.35 : 0.18)
                .onTapGesture {
                    state.isQuickOpenPresented = false
                }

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
                        PCodeQuickOpenSearchField(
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
                                    .contentShape(Rectangle())
                                    .id(idx)
                                    .onTapGesture {
                                        open(relPath)
                                    }
                                }
                            }
                            .padding(5)
                        }
                        .frame(maxHeight: 280)
                        .onChange(of: selectionIndex) { newIndex in
                            if matches.indices.contains(newIndex) {
                                proxy.scrollTo(newIndex, anchor: .center)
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
        }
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

/// AppKit-backed search field for Quick Open (`⌘P`) that immediately grabs first responder
/// from the Ghostty terminal surface and handles ↑/↓/Enter/Esc natively.
private struct PCodeQuickOpenSearchField: NSViewRepresentable {
    @Binding var text: String
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(frame: .zero)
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
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PCodeQuickOpenSearchField

        init(_ parent: PCodeQuickOpenSearchField) {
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
/// scrolling the target line range into view immediately on attach or update.
@MainActor
private final class PCodeSourceEditorJumpCoordinator: TextViewCoordinator {
    private weak var controller: TextViewController?
    private var pendingPositions: [CursorPosition]?

    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
        if let pendingPositions {
            self.pendingPositions = nil
            DispatchQueue.main.async { [weak controller] in
                controller?.setCursorPositions(pendingPositions, scrollToVisible: true)
            }
        }
    }

    func destroy() {
        controller = nil
    }

    func jump(to positions: [CursorPosition]) {
        if let controller {
            controller.setCursorPositions(positions, scrollToVisible: true)
        } else {
            pendingPositions = positions
        }
    }
}

/// Scoped key monitor for `⌘S`, `⌘L`, and `⌘O` that only intercepts events when
/// the window's first responder is inside the Files inspector view hierarchy.
private struct PCodeFilesShortcutMonitor: NSViewRepresentable {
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
