import AppKit
import Combine
import SwiftUI

/// What the Files tab's viewer shows for a session with no edits, in place of an empty
/// diff: what the session is doing until its first edit lands.
///
/// - Before anything is sent: backlog tasks to start on, and what the session loaded.
/// - Once the agent has a plan: its steps, first on the page.
/// - While the agent reads: the files it has read, newest first.
/// - Either way, a working tree that already has changes says so.
///
/// Pure rules, so they can be tested apart from the view.
enum PCodeSessionStart {
    static let backlogLimit = 5
    static let readLimit = 12

    /// Whether the viewer shows this instead of what it would otherwise: the session has no
    /// edits, the list isn't on the branch's changes, and no file is open to read.
    static func showsInViewer(
        hasSessionEdits: Bool,
        filter: PCodeFileListFilter,
        scope: PCodeDiffScope,
        viewerMode: PCodeFileViewerMode,
        hasOpenFile: Bool
    ) -> Bool {
        guard !hasSessionEdits else { return false }
        guard filter == .all || scope == .session else { return false }
        return viewerMode == .diff || !hasOpenFile
    }

    static func title(isBlank: Bool, readCount: Int) -> String {
        if isBlank { return "New session" }
        return readCount > 0 ? "Reading" : "No edits by this session yet"
    }

    /// The header's symbol, following the title.
    static func symbol(isBlank: Bool, readCount: Int) -> String {
        if isBlank { return "sparkles" }
        return readCount > 0 ? "eye" : "pencil.line"
    }

    static func subtitle(isBlank: Bool, readCount: Int) -> String {
        if isBlank { return "Edits this session makes will show here as diffs." }
        return readCount > 0
            ? "This session hasn't edited anything yet. These are the files the agent has read so far."
            : "Edits this session makes will show here as diffs."
    }

    /// The card for a tree that was already dirty: named for where the changes are, and
    /// said outright not to be this session's, so they don't read as its edits.
    static let workingTreeTitle = "Existing working-tree changes"
    static let workingTreeDetail = "Made before or outside this session"

    /// Backlog tasks a new session could start on, in board order: not done, not started
    /// or starting, and not blocked. `more` counts the ones past `limit`.
    static func backlog(
        tasks: [PCodeTask], startingIDs: Set<String>, limit: Int = backlogLimit
    ) -> (shown: [PCodeTask], more: Int) {
        let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let open = tasks.filter { task in
            !task.done && !task.archived && task.sessionID.isEmpty && !startingIDs.contains(task.id)
                && PCodeTaskBoard.activeBlockers(for: task, in: byID).isEmpty
        }
        return (Array(open.prefix(limit)), max(0, open.count - limit))
    }

    /// `3 uncommitted files · 12 changed since main`, or nil for a clean tree on a branch
    /// with nothing on it.
    static func workingTreeSummary(uncommitted: Int, branchChanged: Int, baseBranch: String?) -> String? {
        var parts: [String] = []
        if uncommitted > 0 {
            parts.append(uncommitted == 1 ? "1 uncommitted file" : "\(uncommitted) uncommitted files")
        }
        // Without a base branch the branch list is the working tree again.
        if let baseBranch, branchChanged > uncommitted {
            parts.append("\(branchChanged) changed since \(baseBranch)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// `opus · high`: the model with its effort, when it has one.
    static func modelSummary(model: String, effort: String) -> String? {
        guard !model.isEmpty else { return nil }
        return effort.isEmpty ? model : "\(model) · \(effort)"
    }

    /// An instruction file's path as the session sees it: relative to its directory when
    /// inside, `~`-shortened otherwise.
    static func displayPath(_ path: String, sessionDirectory: String, home: String = NSHomeDirectory()) -> String {
        let root = sessionDirectory.hasSuffix("/") ? sessionDirectory : sessionDirectory + "/"
        if !sessionDirectory.isEmpty, path.hasPrefix(root) {
            return String(path.dropFirst(root.count))
        }
        let homeRoot = home.hasSuffix("/") ? home : home + "/"
        if path.hasPrefix(homeRoot) {
            return "~/" + path.dropFirst(homeRoot.count)
        }
        return path
    }
}

struct PCodeSessionStartView: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var changesStore: PCodeSessionChangesStore
    @ObservedObject var filesStore: PCodeInspectorFilesStore
    /// Nil outside the workspace's own detail pane (a peek): no backlog there.
    let workspace: PCodeWorkspace?
    let surfaceBackground: Color
    let onOpenFile: (String) -> Void
    let onShowBranch: () -> Void

    static let columnWidth: CGFloat = 560

    private var readPaths: [String] { filesStore.recentlyReadPaths }

    var body: some View {
        ScrollViewReader { proxy in
            content
                // A publisher, not `onChange`: this view watches the pane, not its inspector.
                .onReceive(pane.inspectorState.$planRevealToken.dropFirst()) { _ in
                    withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(PCodeSessionStartPlan.scrollID, anchor: .top)
                    }
                }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var content: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                header
                    .padding(.bottom, 4)
                if let composer = pane.composer {
                    PCodeSessionStartPlan(session: composer, inspector: pane.inspectorState)
                        .id(PCodeSessionStartPlan.scrollID)
                }
                if !readPaths.isEmpty {
                    readSection
                }
                if pane.isBlank, let workspace {
                    PCodeSessionStartBacklog(workspace: workspace, pane: pane)
                }
                workingTreeSection
                contextSection
            }
            // One column down the middle of a wide viewer, the full width of a narrow one.
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(surfaceBackground)
        // One look at git when this first appears, so a tree that already has changes says
        // so; the Branch list keeps it fresh from then on. Tried again while it hasn't
        // loaded: closing the inspector or opening `/btw` mid-run discards the result.
        .task(id: changesStore.sessionDirectory) {
            for _ in 0..<3 where !changesStore.hasLoadedGit {
                await changesStore.refreshGit(for: .branch)
                if Task.isCancelled { return }
            }
        }
    }

    // MARK: Sections

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: PCodeSessionStart.symbol(isBlank: pane.isBlank, readCount: readPaths.count))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.13))
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(PCodeSessionStart.title(isBlank: pane.isBlank, readCount: readPaths.count))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(PCodeSessionStart.subtitle(isBlank: pane.isBlank, readCount: readPaths.count))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var readSection: some View {
        PCodeSessionStartSection(icon: "eye", title: "Read by the agent", trailing: "\(readPaths.count)") {
            ForEach(readPaths.prefix(PCodeSessionStart.readLimit), id: \.self) { path in
                let display = filesStore.displayPath(for: path)
                let directory = (display as NSString).deletingLastPathComponent
                PCodeSessionStartRow(
                    icon: "doc.text",
                    title: (display as NSString).lastPathComponent,
                    detail: directory.isEmpty || directory == "." ? nil : directory,
                    help: display, trailing: "Open"
                ) {
                    onOpenFile(path)
                }
            }
            if readPaths.count > PCodeSessionStart.readLimit {
                PCodeSessionStartNote("\(readPaths.count - PCodeSessionStart.readLimit) more")
            }
        }
    }

    @ViewBuilder
    private var workingTreeSection: some View {
        if changesStore.hasLoadedGit, changesStore.hasGitRepo, changesStore.gitError == nil,
           let summary = PCodeSessionStart.workingTreeSummary(
               uncommitted: changesStore.uncommittedPaths.count,
               branchChanged: changesStore.branchFiles.count,
               baseBranch: changesStore.baseBranchName)
        {
            PCodeSessionStartSection(icon: "arrow.triangle.branch", title: PCodeSessionStart.workingTreeTitle) {
                PCodeSessionStartRow(
                    icon: "plusminus", title: summary, detail: nil,
                    help: "Show these changes in the Branch list", trailing: "Show", action: onShowBranch)
                PCodeSessionStartNote(PCodeSessionStart.workingTreeDetail)
            }
        }
    }

    @ViewBuilder
    private var contextSection: some View {
        let context = pane.sessionContext
        let model = PCodeSessionStart.modelSummary(model: pane.modelName, effort: pane.modelEffort)
        if model != nil || !context.isEmpty {
            PCodeSessionStartSection(icon: "info.circle", title: "This session") {
                if let model {
                    PCodeSessionStartFact(label: "Model") { PCodeSessionStartValue(model) }
                }
                if !context.sandbox.isEmpty {
                    PCodeSessionStartFact(label: "Sandbox") {
                        PCodeSessionStartValue(context.sandbox == "on" ? "On" : "Off")
                    }
                }
                if !context.skills.isEmpty {
                    PCodeSessionStartFact(label: "Skills") {
                        PCodeSessionStartChips(names: context.skills)
                    }
                }
                if !context.mcpServers.isEmpty {
                    let enabled = context.mcpServers.filter(\.isEnabled).map(\.name)
                    let disabled = context.mcpServers.filter { !$0.isEnabled }.map(\.name)
                    let off = disabled.isEmpty ? "" : "Off: " + disabled.joined(separator: ", ")
                    PCodeSessionStartFact(label: "MCP") {
                        if enabled.isEmpty {
                            PCodeSessionStartValue("None enabled", isQuiet: true, help: off)
                        } else {
                            PCodeSessionStartChips(names: enabled)
                        }
                    }
                    .help(off)
                }
                if !context.instructionFiles.isEmpty {
                    Divider()
                        .opacity(0.5)
                        .padding(.horizontal, PCodeSessionStartMetrics.rowInset)
                        .padding(.vertical, 4)
                    ForEach(context.instructionFiles, id: \.self) { path in
                        PCodeSessionStartRow(
                            icon: "text.alignleft",
                            title: PCodeSessionStart.displayPath(path, sessionDirectory: filesStore.sessionDirectory),
                            detail: nil,
                            help: "Instructions in this session's prompt: \(path)", trailing: "Open"
                        ) {
                            onOpenFile(path)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Plan

/// The agent's plan, when it has one: what it means to do before (and after) the first
/// edit. Its own view so only this part follows the session's plan.
private struct PCodeSessionStartPlan: View {
    @ObservedObject var session: PCodeComposerSession
    /// Told when this plan is on the page, so the composer doesn't float a second copy,
    /// and asks it to come into view (`planRevealToken`).
    let inspector: PCodeInspectorState

    static let scrollID = "session-start-plan"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var highlighted = false

    var body: some View {
        let items = session.state.plan
        if PCodePlanProgress.isVisible(items) {
            PCodeSessionStartSection(
                icon: "checklist", title: "Plan", trailing: PCodePlanProgress.countLabel(items)
            ) {
                PCodePlanProgressBar(
                    fraction: PCodePlanProgress.fraction(items) ?? 0,
                    tint: PCodePlanProgress.isComplete(items) ? Color.green.opacity(0.9) : .accentColor)
                    .frame(height: 2)
                    .padding(.horizontal, PCodeSessionStartMetrics.rowInset)
                    .padding(.bottom, 6)
                    .accessibilityHidden(true)
                // Every step, unscrolled: the page scrolls. Padded onto the other rows' edge.
                PCodePlanStepRows(items: items, lineLimit: 2)
                    .environment(\.pcodePlanTurnRunning, session.state.hasActiveTurn)
                    .padding(.horizontal, 2)
            }
            .overlay(PCodePlanRevealHighlight(isOn: highlighted, cornerRadius: 9))
            .accessibilityLabel(PCodeTaskStripSummary.accessibilityLabel(items))
            .onAppear { inspector.setPlanSurface(.files, mounted: true) }
            .onDisappear { inspector.setPlanSurface(.files, mounted: false) }
            .onReceive(inspector.$planRevealToken.dropFirst()) { _ in
                PCodePlanRevealHighlight.flash($highlighted, reduceMotion: reduceMotion)
            }
        }
    }
}

// MARK: - Backlog

/// The project's unstarted tasks, each a click away from being this session's prompt.
/// Its own view so only this part follows the workspace's task list.
private struct PCodeSessionStartBacklog: View {
    @ObservedObject var workspace: PCodeWorkspace
    let pane: PCodeSessionPane

    var body: some View {
        let project = workspace.projectPath(for: pane)
        let backlog = PCodeSessionStart.backlog(
            tasks: workspace.tasks(for: project),
            startingIDs: workspace.startingTaskIDs(in: project))
        if !backlog.shown.isEmpty {
            PCodeSessionStartSection(icon: "tray", title: "Start on a backlog task") {
                ForEach(backlog.shown) { task in
                    PCodeSessionStartRow(
                        icon: "circle.dashed", title: task.title, detail: nil,
                        help: task.bodyPreview ?? task.title, trailing: "Start"
                    ) {
                        workspace.takeTask(task, in: pane)
                    }
                }
                if backlog.more > 0 {
                    PCodeSessionStartRow(
                        icon: "rectangle.split.3x1", title: "\(backlog.more) more on the board",
                        detail: nil, help: "Open the task board", isQuiet: true
                    ) {
                        workspace.openBoard(for: workspace.projectPath(for: pane))
                    }
                }
            }
        }
    }
}

// MARK: - Pieces

private enum PCodeSessionStartMetrics {
    /// A card's padding, and a row's inside it: together they put every row's text and
    /// the card's title on one left edge, with the hover fill reaching past it.
    static let cardInset: CGFloat = 6
    static let rowInset: CGFloat = 6
    static let labelWidth: CGFloat = 60
}

/// A titled card: an icon and a title, an optional count on the right, then its rows.
private struct PCodeSessionStartSection<Content: View>: View {
    let icon: String
    let title: String
    var trailing: String? = nil
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        // A bare number says nothing spoken; the rows say it.
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, PCodeSessionStartMetrics.rowInset)
            .frame(height: 28)
            content()
        }
        .padding(.horizontal, PCodeSessionStartMetrics.cardInset)
        .padding(.top, 2)
        .padding(.bottom, PCodeSessionStartMetrics.cardInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.045 : 0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(isDark ? 0.09 : 0.07), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }
}

/// A full-width row that acts on click and highlights on hover. `trailing` names the
/// action, shown while hovered.
private struct PCodeSessionStartRow: View {
    let icon: String
    let title: String
    let detail: String?
    let help: String
    var trailing: String? = nil
    var isQuiet = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(isQuiet ? HierarchicalShapeStyle.secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 4)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .opacity(hovering ? 1 : 0)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, PCodeSessionStartMetrics.rowInset)
            .frame(height: 26)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? (colorScheme == .dark ? 0.07 : 0.05) : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A click here must not pull the keyboard off the composer.
        .focusable(false)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
        .accessibilityHint(trailing ?? "")
    }
}

/// A label and its value, not clickable: `Model   opus · high`. The label lines up with
/// the rows' icons, the value with nothing but the other values.
private struct PCodeSessionStartFact<Value: View>: View {
    let label: String
    @ViewBuilder let value: () -> Value

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: PCodeSessionStartMetrics.labelWidth, alignment: .leading)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, PCodeSessionStartMetrics.rowInset)
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}

private struct PCodeSessionStartValue: View {
    let text: String
    var isQuiet = false
    /// The tooltip, when it has more to say than the text.
    var help = ""

    init(_ text: String, isQuiet: Bool = false, help: String = "") {
        self.text = text
        self.isQuiet = isQuiet
        self.help = help
    }

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(isQuiet ? HierarchicalShapeStyle.secondary : .primary)
            // A long model name wraps in a narrow inspector before it loses its middle.
            .lineLimit(2)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .help(help.isEmpty ? text : help)
    }
}

/// Every name, wrapping onto as many lines as they need.
private struct PCodeSessionStartChips: View {
    let names: [String]

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        PCodeChipFlowLayout(spacing: 4) {
            ForEach(names, id: \.self) { name in
                Text(name)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
                    )
                    .help(name)
            }
        }
        // The label beside it sits on the first line of chips, not above it.
        .padding(.top, -2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(names.joined(separator: ", "))
    }
}

private struct PCodeSessionStartNote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, PCodeSessionStartMetrics.rowInset)
            .frame(height: 22)
    }
}
