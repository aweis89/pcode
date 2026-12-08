import AppKit
import SwiftUI

/// What the Files tab's viewer shows for a session with no edits, in place of an empty
/// diff: what the session is doing until its first edit lands.
///
/// - Before anything is sent: backlog tasks to start on, and what the session loaded.
/// - While the agent reads: the files it has read, newest first.
/// - Either way, a working tree that already has changes says so.
///
/// Pure rules, so they can be tested apart from the view.
enum PCodeSessionStart {
    static let backlogLimit = 5
    static let readLimit = 12
    static let namesLimit = 6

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
        return readCount > 0 ? "Reading" : "No edits yet"
    }

    static func subtitle(isBlank: Bool, readCount: Int) -> String {
        if isBlank { return "Edits the agent makes will show here as diffs." }
        return readCount > 0
            ? "No edits yet. These are the files the agent has read so far."
            : "Edits the agent makes will show here as diffs."
    }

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

    /// The first few names, then how many are left: `a, b, c +4`.
    static func nameSummary(_ names: [String], limit: Int = namesLimit) -> String {
        let shown = names.prefix(limit).joined(separator: ", ")
        return names.count > limit ? "\(shown) +\(names.count - limit)" : shown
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

    static let columnWidth: CGFloat = 460

    private var readPaths: [String] { filesStore.recentlyReadPaths }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                header
                if !readPaths.isEmpty {
                    readSection
                }
                if pane.isBlank, let workspace {
                    PCodeSessionStartBacklog(workspace: workspace, pane: pane)
                }
                workingTreeSection
                contextSection
            }
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .topLeading)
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
        VStack(alignment: .leading, spacing: 3) {
            Text(PCodeSessionStart.title(isBlank: pane.isBlank, readCount: readPaths.count))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text(PCodeSessionStart.subtitle(isBlank: pane.isBlank, readCount: readPaths.count))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var readSection: some View {
        PCodeSessionStartSection(title: "Read by the agent") {
            ForEach(readPaths.prefix(PCodeSessionStart.readLimit), id: \.self) { path in
                let display = filesStore.displayPath(for: path)
                let directory = (display as NSString).deletingLastPathComponent
                PCodeSessionStartRow(
                    icon: "eye",
                    title: (display as NSString).lastPathComponent,
                    detail: directory.isEmpty || directory == "." ? nil : directory,
                    help: display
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
            PCodeSessionStartSection(title: "Already changed") {
                PCodeSessionStartRow(
                    icon: "arrow.triangle.branch", title: summary, detail: nil,
                    help: "Show the branch's changes", trailing: "Show", action: onShowBranch)
            }
        }
    }

    @ViewBuilder
    private var contextSection: some View {
        let context = pane.sessionContext
        let model = PCodeSessionStart.modelSummary(model: pane.modelName, effort: pane.modelEffort)
        if model != nil || !context.isEmpty {
            PCodeSessionStartSection(title: "This session") {
                if let model {
                    PCodeSessionStartFact(label: "Model", value: model)
                }
                if !context.sandbox.isEmpty {
                    PCodeSessionStartFact(label: "Sandbox", value: context.sandbox == "on" ? "On" : "Off")
                }
                if !context.skills.isEmpty {
                    PCodeSessionStartFact(
                        label: context.skills.count == 1 ? "1 skill" : "\(context.skills.count) skills",
                        value: PCodeSessionStart.nameSummary(context.skills),
                        help: context.skills.joined(separator: "\n"))
                }
                if !context.mcpServers.isEmpty {
                    let enabled = context.mcpServers.filter(\.isEnabled).map(\.name)
                    let disabled = context.mcpServers.filter { !$0.isEnabled }.map(\.name)
                    PCodeSessionStartFact(
                        label: "MCP",
                        value: enabled.isEmpty ? "None enabled" : PCodeSessionStart.nameSummary(enabled),
                        help: (enabled + disabled.map { "\($0) (off)" }).joined(separator: "\n"))
                }
                ForEach(context.instructionFiles, id: \.self) { path in
                    PCodeSessionStartRow(
                        icon: "text.alignleft",
                        title: PCodeSessionStart.displayPath(path, sessionDirectory: filesStore.sessionDirectory),
                        detail: nil,
                        help: "Instructions in this session's prompt: \(path)"
                    ) {
                        onOpenFile(path)
                    }
                }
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
            PCodeSessionStartSection(title: "Start on a backlog task") {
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
                        workspace.showingBoard = true
                    }
                }
            }
        }
    }
}

// MARK: - Pieces

private struct PCodeSessionStartSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .kerning(0.4)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isQuiet ? HierarchicalShapeStyle.secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 10.5))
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
            .padding(.horizontal, 6)
            .frame(height: 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? (colorScheme == .dark ? 0.06 : 0.045) : 0))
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
        // Rows' text lines up with the section title; their hover fill reaches past it.
        .padding(.horizontal, -6)
    }
}

/// A label and its value, not clickable: `Model   opus · high`.
private struct PCodeSessionStartFact: View {
    let label: String
    let value: String
    var help: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(height: 22)
        .help(help ?? value)
        .accessibilityElement(children: .combine)
    }
}

private struct PCodeSessionStartNote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .frame(height: 20)
    }
}
