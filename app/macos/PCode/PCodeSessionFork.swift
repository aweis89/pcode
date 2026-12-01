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

// MARK: - Fork Sheet UI

/// Compact macOS sheet for forking a session (or a specific turn from the Conversation Tree).
///
/// - Return with an empty prompt: **Fork & Switch** (2-keystroke bare fork).
/// - Return with a prompt: **Fork in Background** (keeps current pane focused, matching CLI `/fork <prompt>`).
/// - ⌘Return with a prompt: **Fork & Switch**.
/// - ⇧Return / ⌥Return: inserts a newline.
/// - Esc: cancels.
struct PCodeForkSheetView: View {
    let target: PCodeForkTarget
    let onSubmit: (PCodeForkRequest) -> Void
    let onCancel: () -> Void

    @State private var prompt: String = ""
    @State private var workspaceStatus: PCodeForkWorkspaceStatus = .checking
    @Environment(\.colorScheme) private var colorScheme

    private var trimmedPrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasPrompt: Bool { !trimmedPrompt.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            workspaceNotice
            promptSection
            footer
        }
        .padding(16)
        .frame(width: 470)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            PCodeForkWorkspaceProbe.inspect(
                directory: target.directory,
                fallbackDirectory: target.projectPath
            ) { status in
                workspaceStatus = status
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(target.isTurnFork ? "Fork Session from Turn" : "Fork Session")
                    .font(.headline)
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("Cancel (Esc)")
            }

            HStack(spacing: 5) {
                Text("From")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(target.sourceTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if target.isTurnFork {
                HStack(spacing: 6) {
                    if let num = target.turnNumber {
                        Text("Turn #\(num)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.14))
                            )
                    }
                    if let excerpt = target.turnPromptExcerpt, !excerpt.isEmpty {
                        Text("“\(excerpt)”")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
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

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                PCodeForkPromptTextView(
                    text: $prompt,
                    onReturn: { submitDefault() },
                    onCommandReturn: { submit(switchToFork: true) },
                    onEscape: onCancel
                )
                .frame(minHeight: 74, maxHeight: 130)

                if prompt.isEmpty {
                    Text("Optional prompt… leave blank to fork & switch, or type to run in background")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.14), lineWidth: 1)
            )

            Text(
                hasPrompt
                    ? "↩ runs in background · ⌘↩ forks & switches · ⇧↩ newline"
                    : "↩ forks & switches immediately · type a prompt to run in background"
            )
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button("Cancel", action: onCancel)
                .controlSize(.regular)

            Spacer()

            if hasPrompt {
                Button {
                    submit(switchToFork: true)
                } label: {
                    Text("Fork & Switch")
                }
                .buttonStyle(.bordered)
                .help("Fork, send prompt, and switch to the new session (⌘↩)")

                Button {
                    submit(switchToFork: false)
                } label: {
                    Label("Fork in Background", systemImage: "arrow.triangle.branch")
                }
                .buttonStyle(.borderedProminent)
                .help("Fork and run this prompt in the background while staying here (↩)")
            } else {
                Button {
                    submit(switchToFork: true)
                } label: {
                    Label("Fork & Switch", systemImage: "arrow.triangle.branch")
                }
                .buttonStyle(.borderedProminent)
                .help("Create a forked copy and switch to it (↩)")
            }
        }
        .padding(.top, 2)
    }

    private func submitDefault() {
        submit(switchToFork: !hasPrompt)
    }

    private func submit(switchToFork: Bool) {
        onSubmit(PCodeForkRequest(
            target: target,
            prompt: trimmedPrompt,
            switchToFork: switchToFork
        ))
    }
}

/// Auto-focused multiline prompt input for the Fork sheet with Return / ⌘Return / Shift+Return / Esc handling.
private struct PCodeForkPromptTextView: NSViewRepresentable {
    @Binding var text: String
    let onReturn: () -> Void
    let onCommandReturn: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let tv = ForkKeyTextView()
        tv.delegate = context.coordinator
        tv.onReturn = { context.coordinator.parent.onReturn() }
        tv.onCommandReturn = { context.coordinator.parent.onCommandReturn() }
        tv.onEscape = { context.coordinator.parent.onEscape() }
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.font = .systemFont(ofSize: 12.5)
        tv.textColor = .labelColor
        tv.insertionPointColor = .labelColor
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 5, height: 7)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.string = text

        scroll.documentView = tv

        DispatchQueue.main.async {
            tv.window?.makeFirstResponder(tv)
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = nsView.documentView as? ForkKeyTextView else { return }
        if tv.string != text {
            tv.string = text
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PCodeForkPromptTextView

        init(_ parent: PCodeForkPromptTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
        }
    }

    private final class ForkKeyTextView: NSTextView {
        var onReturn: (() -> Void)?
        var onCommandReturn: (() -> Void)?
        var onEscape: (() -> Void)?

        private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown,
                  window?.firstResponder === self,
                  !hasMarkedText()
            else {
                return super.performKeyEquivalent(with: event)
            }
            let mods = event.modifierFlags.intersection(Self.relevantModifiers)
            if (event.keyCode == 36 || event.keyCode == 76), mods == .command {
                onCommandReturn?()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override func keyDown(with event: NSEvent) {
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            let mods = event.modifierFlags.intersection(Self.relevantModifiers)
            if event.keyCode == 53, mods.isEmpty { // Escape
                onEscape?()
                return
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Keypad Enter
                if mods == .command {
                    onCommandReturn?()
                    return
                }
                if mods == .shift || mods == .option {
                    insertNewline(nil)
                    return
                }
                if mods.isEmpty {
                    onReturn?()
                    return
                }
            }
            super.keyDown(with: event)
        }
    }
}

// MARK: - Fork Sheet Presenter

enum PCodeForkSheetPresenter {
    static let sheetIdentifier = NSUserInterfaceItemIdentifier("PCodeForkSessionSheet")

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

        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 260),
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

        let root = PCodeForkSheetView(
            target: target,
            onSubmit: { request in
                guard !finished else { return }
                finished = true
                dismiss()
                onSubmit(request)
            },
            onCancel: {
                guard !finished else { return }
                finished = true
                dismiss()
            }
        )
        let host = NSHostingController(rootView: root)
        sheet.contentViewController = host
        let fitting = host.sizeThatFits(in: CGSize(width: 470, height: 420))
        sheet.setContentSize(NSSize(width: 470, height: max(230, ceil(fitting.height))))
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
