import AppKit
import SwiftUI

/// Identifiable wrapper for presenting the Task Detail / Edit sheet.
struct TaskEditTarget: Identifiable, Equatable {
    let projectPath: String
    let task: BoardTask
    var startInEditMode: Bool = false
    var id: String { "\(projectPath)::\(task.id)" }
}

// MARK: - Quick Add Overlay (⌘⇧T)

/// Compact, zero-latency task capture overlay (`⌘⇧T`): type a title, hit Enter, land in Backlog.
struct QuickAddTaskOverlay: View {
    @ObservedObject var workspace: Workspace
    let initialProjectPath: String
    let onDismiss: () -> Void

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @State private var showNotes: Bool = false
    @State private var model: String = ""
    @State private var selectedProject: String
    @FocusState private var titleFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        workspace: Workspace,
        initialProjectPath: String,
        onDismiss: @escaping () -> Void
    ) {
        self.workspace = workspace
        self.initialProjectPath = initialProjectPath
        self.onDismiss = onDismiss
        _selectedProject = State(initialValue: Paths.normalize(initialProjectPath))
    }

    private var projectChoices: [(name: String, path: String)] {
        Self.projectChoices(
            initial: initialProjectPath,
            scopedPaths: workspace.sidebarList.projectGroups.map(\.path),
            includesProject: { workspace.includesProject($0) }
        )
    }

    static func projectChoices(
        initial: String, scopedPaths: [String], includesProject: (String) -> Bool
    ) -> [(name: String, path: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        let add: (String) -> Void = { raw in
            let norm = Paths.normalize(raw)
            guard !norm.isEmpty, seen.insert(norm).inserted else { return }
            let name = (norm as NSString).lastPathComponent
            result.append((name.isEmpty ? norm : name, norm))
        }
        // Quick Add can default to home even when the Space contains no projects.
        if !initial.isEmpty, includesProject(initial) { add(initial) }
        for path in scopedPaths { add(path) }
        return result
    }

    var body: some View {
        let choices = projectChoices
        let validSelection = choices.contains { $0.path == selectedProject }
        VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "plus.square.on.square")
                        .foregroundStyle(Color.accentColor)
                    Text("New Task")
                        .font(.headline)
                    Spacer()
                    if choices.isEmpty {
                        Text("No projects in this Space").foregroundStyle(.secondary)
                    } else if choices.count > 1 || !validSelection {
                        Picker("", selection: $selectedProject) {
                            if !validSelection {
                                Text("Choose Project…").tag(selectedProject)
                            }
                            ForEach(choices, id: \.path) { item in
                                Text(item.name).tag(item.path)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: 180)
                    } else if let only = choices.first {
                        Text(only.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }

                TextField("What needs doing?", text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                    .focused($titleFocused)
                    .onSubmit {
                        submit()
                    }

                if showNotes {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Notes (Markdown)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $bodyText)
                            .font(.system(size: 12.5, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(minHeight: 84, maxHeight: 160)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                }

                QuickAddTaskFooter(
                    showNotes: $showNotes,
                    model: $model,
                    projectPath: validSelection ? selectedProject : "",
                    canSubmit: validSelection && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    onToggleNotes: {
                        withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) { showNotes.toggle() }
                    },
                    onSubmit: submit
                )
            }
            .padding(16)
            .frame(width: 480)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
            )
        .shadow(color: .black.opacity(0.28), radius: 22, y: 10)
        .padding(.top, 76)
        .onAppear {
            DispatchQueue.main.async {
                titleFocused = true
            }
        }
    }

    private func submit() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, projectChoices.contains(where: { $0.path == selectedProject }) else { return }
        _ = workspace.resources.taskBoard.addTask(
            title: trimmed,
            body: bodyText,
            model: model,
            projectPath: selectedProject
        )
        onDismiss()
    }
}

/// Footer row of `QuickAddTaskOverlay`, factored out so layout tests can verify
/// the model pill does not truncate `"Default model"` while still shrinking long model IDs.
struct QuickAddTaskFooter: View {
    @Binding var showNotes: Bool
    @Binding var model: String
    let projectPath: String
    let canSubmit: Bool
    var loadDefaultModel: (() -> String)? = nil
    var onPillWidthChange: ((CGFloat) -> Void)? = nil
    let onToggleNotes: () -> Void
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: onToggleNotes) {
                    Label(showNotes ? "Hide notes" : "Add notes", systemImage: "text.alignleft")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .fixedSize()

                if !projectPath.isEmpty {
                    TaskModelPill(
                        model: $model,
                        projectPath: projectPath,
                        showsProvider: false,
                        loadDefaultModel: loadDefaultModel
                    )
                    .id(projectPath)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { onPillWidthChange?($0) }
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 10) {
                Text("⏎ Add")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize()

                Button("Add Task", action: onSubmit)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!canSubmit)
            }
            .fixedSize()
        }
    }
}

// MARK: - Task Detail / Edit Sheet

enum TaskDateFormatter {
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return isoFractional.date(from: trimmed) ?? isoStandard.date(from: trimmed)
    }

    static func relativeSummary(createdAt: String, updatedAt: String, now: Date = Date()) -> (label: String, tooltip: String)? {
        let updated = parse(updatedAt)
        let created = parse(createdAt)
        guard let primary = updated ?? created else { return nil }
        let prefix = (updated != nil && created != nil && abs(updated!.timeIntervalSince(created!)) >= 60)
            ? "Updated"
            : "Created"

        let relative = relativePhrase(for: primary, now: now)
        let absolute = DateFormatter.localizedString(from: primary, dateStyle: .medium, timeStyle: .short)
        var tooltipParts: [String] = []
        if let created {
            tooltipParts.append("Created \(DateFormatter.localizedString(from: created, dateStyle: .medium, timeStyle: .short))")
        }
        if let updated, created == nil || abs(updated.timeIntervalSince(created!)) >= 60 {
            tooltipParts.append("Updated \(DateFormatter.localizedString(from: updated, dateStyle: .medium, timeStyle: .short))")
        }
        return ("\(prefix) \(relative)", tooltipParts.isEmpty ? absolute : tooltipParts.joined(separator: " · "))
    }

    static func relativePhrase(for date: Date, now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 45 {
            return "just now"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

struct TaskDetailSheet: View {
    let workspace: Workspace
    @ObservedObject private var taskBoard: TaskBoardStore
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject private var typography = Typography.shared

    let projectPath: String
    let original: BoardTask
    let onDismiss: () -> Void

    @State private var savedTask: BoardTask
    @State private var title: String
    @State private var bodyText: String
    @State private var model: String
    @State private var effort: String
    @State private var done: Bool
    @State private var blockedBy: Set<String>
    @State private var isEditing: Bool
    @State private var showBlockersEditor: Bool = false
    @State private var copiedBody: Bool = false
    @State private var transientNotice: String?
    @State private var isRefreshingJira: Bool = false
    @State private var jiraError: String?
    @State private var confirmDiscard: Bool = false
    @State private var confirmDelete: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        workspace: Workspace,
        projectPath: String,
        task: BoardTask,
        startInEditMode: Bool = false,
        onDismiss: @escaping () -> Void
    ) {
        self.workspace = workspace
        taskBoard = workspace.resources.taskBoard
        self.projectPath = projectPath
        self.original = task
        self.onDismiss = onDismiss
        _savedTask = State(initialValue: task)
        _title = State(initialValue: task.title)
        _bodyText = State(initialValue: task.body)
        _model = State(initialValue: task.model)
        _effort = State(initialValue: task.effort)
        _done = State(initialValue: task.done)
        _blockedBy = State(initialValue: Set(task.blockedBy))
        _isEditing = State(initialValue: startInEditMode)
        let candidateIDs = Set(
            workspace.resources.taskBoard.tasks(for: projectPath)
                .filter { $0.id != task.id && !$0.done }
                .map(\.id)
        )
        _showBlockersEditor = State(initialValue: task.blockedBy.contains { candidateIDs.contains($0) })
    }

    private var surfaceBackground: Color {
        surfaceColors.background
    }

    private var foregroundColor: NSColor {
        NSColor(surfaceColors.foreground)
    }

    private var isDark: Bool {
        !NSColor(surfaceBackground).isLightColor
    }

    private var chromeBackground: Color {
        Color.primary.opacity(isDark ? 0.04 : 0.025)
    }

    private var hairlineColor: Color {
        Color.primary.opacity(isDark ? 0.11 : 0.09)
    }

    private var projectDisplayName: String {
        let norm = Paths.normalize(projectPath)
        let last = (norm as NSString).lastPathComponent
        return last.isEmpty ? norm : last
    }

    private var candidateBlockers: [BoardTask] {
        taskBoard.tasks(for: projectPath).filter { $0.id != original.id && !$0.done }
    }

    private var activeBlockedByIDs: Set<String> {
        let candidateIDs = Set(candidateBlockers.map(\.id))
        return blockedBy.intersection(candidateIDs)
    }

    private var liveTask: BoardTask? {
        taskBoard.tasks(for: projectPath).first(where: { $0.id == savedTask.id })
    }

    private var activeBlockerTitles: [String] {
        let all = Dictionary(taskBoard.tasks(for: projectPath).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return blockedBy.compactMap { id in
            guard let t = all[id], !t.done else { return nil }
            return t.title
        }.sorted()
    }

    private var canStart: Bool {
        savedTask.sessionID.isEmpty && !done && activeBlockerTitles.isEmpty
    }

    private var hasUnsavedChanges: Bool {
        TaskDetailSheetGuard.hasUnsavedChanges(
            saved: savedTask,
            title: title,
            body: bodyText,
            model: model,
            effort: effort,
            done: done,
            blockedBy: blockedBy
        )
    }

    private var closeShortcutEnabled: Bool {
        TaskDetailSheetGuard.closeShortcutEnabled(isEditing: isEditing, hasUnsavedChanges: hasUnsavedChanges)
    }

    private var closeHelpText: String {
        TaskDetailSheetGuard.closeHelp(isEditing: isEditing, hasUnsavedChanges: hasUnsavedChanges)
    }

    private func requestClose() {
        switch TaskDetailSheetGuard.closeAction(hasUnsavedChanges: hasUnsavedChanges) {
        case .dismiss:
            onDismiss()
        case .confirmDiscard:
            confirmDiscard = true
        }
    }

    private var statusBadge: (label: String, color: Color, icon: String?) {
        TaskVisuals.statusBadge(
            done: done,
            hasSession: !savedTask.sessionID.isEmpty,
            isBlocked: !activeBlockerTitles.isEmpty
        )
    }

    private var activeJira: JiraIssue? {
        savedTask.jira
    }

    var body: some View {
        let snap = typography.snapshot

        VStack(spacing: 0) {
            headerBar
            Divider().overlay(hairlineColor)

            if let jiraError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(jiraError).font(.caption).textSelection(.enabled)
                    Spacer()
                    Button { self.jiraError = nil } label: { Image(systemName: "xmark").font(.caption2) }.buttonStyle(.plain)
                }
                .padding(.horizontal, 20).padding(.vertical, 6)
                Divider().overlay(hairlineColor)
            }

            if isEditing {
                editBody(snap: snap)
            } else {
                readerBody(snap: snap)
                if savedTask.sessionID.isEmpty && !done && !hasUnsavedChanges {
                    TaskStartBox(
                        workspace: workspace,
                        projectPath: projectPath,
                        task: savedTask,
                        canStart: canStart,
                        startHelp: startHelp,
                        onStarting: onDismiss
                    )
                    .id(savedTask.id)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 14)
                }
            }

            Divider().overlay(hairlineColor)
            footerBar
        }
        .background(surfaceBackground)
        .background(TaskSheetWindowSizer(idealSize: NSSize(width: 780, height: 660), minSize: NSSize(width: 580, height: 460)))
        .preferredColorScheme(isDark ? .dark : .light)
        .interactiveDismissDisabled(hasUnsavedChanges)
        .frame(
            minWidth: 580,
            idealWidth: 780,
            maxWidth: .infinity,
            minHeight: 460,
            idealHeight: 660,
            maxHeight: .infinity
        )
        .onChange(of: liveTask) { updated in
            guard let updated, !isEditing, !hasUnsavedChanges else { return }
            syncFromSavedTask(updated)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        let status = statusBadge

        return HStack(spacing: 8) {
            TaskStatusPill(status: status, isDark: isDark)

            Text(projectDisplayName)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let jira = activeJira {
                JiraChip(jira: jira, showStatus: true)
                Button { refreshJira() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .disabled(isRefreshingJira || isEditing || hasUnsavedChanges)
                .help("Refresh Jira issue without overwriting local edits")
            }

            if !isEditing && !model.isEmpty {
                Label(SessionMetadataDisplay.splitModel(model).name, systemImage: "cpu")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("Starts with \(model)")
            }

            if !savedTask.discoveredFrom.isEmpty {
                TaskSessionName(workspace: workspace, sessionID: savedTask.discoveredFrom) { sourceTitle in
                    Button {
                        workspace.openSessionByID(savedTask.discoveredFrom)
                        onDismiss()
                    } label: {
                        Label(
                            "From \(TaskSourceLabel.text(sessionID: savedTask.discoveredFrom, title: sourceTitle))",
                            systemImage: "sparkle"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 240, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help("Open \(TaskSourceLabel.tooltip(sessionID: savedTask.discoveredFrom, title: sourceTitle)), which filed this task")
                }
            }

            if !savedTask.sessionID.isEmpty {
                TaskSessionName(workspace: workspace, sessionID: savedTask.sessionID) { linkedTitle in
                    let linkedLabel = linkedTitle.map { "Session: \($0)" }
                        ?? "Session \(String(savedTask.sessionID.prefix(8)))"
                    Button {
                        workspace.openSessionByID(savedTask.sessionID)
                        onDismiss()
                    } label: {
                        Label(linkedLabel, systemImage: "bubble.left.and.bubble.right")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 240, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help("Open linked \(TaskSourceLabel.tooltip(sessionID: savedTask.sessionID, title: linkedTitle))")
                }
            }

            Spacer(minLength: 8)

            if let notice = transientNotice {
                Text(notice)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .transition(.opacity)
            }

            Button {
                isEditing.toggle()
            } label: {
                Label(isEditing ? "Preview" : "Edit", systemImage: isEditing ? "doc.richtext" : "pencil")
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        isEditing ? Color.accentColor.opacity(isDark ? 0.20 : 0.14) : Color.primary.opacity(isDark ? 0.08 : 0.06),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .foregroundStyle(isEditing ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("e", modifiers: .command)
            .help(isEditing ? "Preview formatted Markdown (⌘E)" : "Edit task (⌘E)")

            TaskIDMenu(
                taskID: savedTask.id,
                sourceSessionID: savedTask.discoveredFrom,
                linkedSessionID: savedTask.sessionID,
                isDark: isDark,
                onCopied: flashNotice
            )

            Button {
                requestClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(isDark ? 0.07 : 0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .help(closeHelpText)
            .modifier(CancelShortcutIf(enabled: closeShortcutEnabled))
            .alert("Discard unsaved changes?", isPresented: $confirmDiscard) {
                Button("Keep Editing", role: .cancel) {}
                Button("Discard Changes", role: .destructive) {
                    onDismiss()
                }
            } message: {
                Text("Your edits to this task have not been saved.")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(chromeBackground)
    }

    // MARK: - Reader Mode

    private func readerBody(snap: TypographySnapshot) -> some View {
        TaskDocumentBody(
            title: title,
            bodyText: bodyText,
            createdAt: savedTask.createdAt,
            updatedAt: savedTask.updatedAt,
            hasUnsavedChanges: hasUnsavedChanges,
            activeBlockerTitles: activeBlockerTitles,
            typography: snap,
            surfaceBackground: surfaceBackground,
            foregroundColor: foregroundColor,
            isDark: isDark,
            jira: activeJira,
            onAddDetails: { isEditing = true },
            onOpenedSession: requestClose,
            onCopyCode: { code in
                SystemActions.copy(code)
                flashNotice("Code copied")
            }
        )
    }

    // MARK: - Edit Mode

    private var startHelp: String {
        if !savedTask.sessionID.isEmpty { return "Already started" }
        if done { return "Reopen the task to start it" }
        if !activeBlockerTitles.isEmpty { return "Blocked by: \(activeBlockerTitles.joined(separator: ", "))" }
        return "Save and start this task in a new worktree session (⌘↩)"
    }

    private func saveAndStart() {
        guard canStart else { return }
        guard let latest = persist() else {
            flashNotice("Could not save")
            return
        }
        workspace.startTask(latest, projectPath: projectPath)
        onDismiss()
    }

    private func editBody(snap: TypographySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Title")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Task title", text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: CGFloat(snap.size) * 1.24, weight: .semibold))
                    .foregroundStyle(Color(nsColor: foregroundColor))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(isDark ? 0.06 : 0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(isDark ? 0.14 : 0.12), lineWidth: 1)
                    )
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Prompt (Markdown)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("⌘E preview · ⌘S save")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                TaskPromptEditor(
                    text: $bodyText,
                    model: $model,
                    effort: $effort,
                    projectPath: projectPath,
                    canStart: canStart && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    startHelp: startHelp,
                    onStart: saveAndStart
                )
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 18) {
                Toggle("Done", isOn: $done)
                    .toggleStyle(.checkbox)
                Spacer()
                if !candidateBlockers.isEmpty {
                    let activeCount = activeBlockedByIDs.count
                    Button {
                        withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) {
                            showBlockersEditor.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showBlockersEditor ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(activeCount == 0 ? "Blocked by…" : "Blocked by (\(activeCount))")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(activeCount == 0 ? Color.secondary : Color.orange)
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.system(size: 12.5))

            if showBlockersEditor && !candidateBlockers.isEmpty {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(candidateBlockers) { candidate in
                            Toggle(isOn: Binding(
                                get: { blockedBy.contains(candidate.id) },
                                set: { isOn in
                                    if isOn { blockedBy.insert(candidate.id) }
                                    else { blockedBy.remove(candidate.id) }
                                }
                            )) {
                                HStack(spacing: 7) {
                                    Text(candidate.id)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Text(candidate.title)
                                        .font(.system(size: 12))
                                        .lineLimit(1)
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(height: min(116, CGFloat(candidateBlockers.count) * 24 + 22))
                .background(Color.primary.opacity(isDark ? 0.045 : 0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(isDark ? 0.10 : 0.09), lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("Delete", role: .destructive) {
                confirmDelete = true
            }
            .controlSize(.regular)
            .alert("Delete Task?", isPresented: $confirmDelete) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    workspace.deleteTask(id: savedTask.id, projectPath: projectPath)
                    onDismiss()
                }
            } message: {
                let name = savedTask.title.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(name.isEmpty ? "This task will be permanently deleted." : "“\(name)” will be permanently deleted.")
            }

            Button {
                let draft = draftTask
                SystemActions.copy(draft.promptText)
                copiedBody = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    copiedBody = false
                }
            } label: {
                Label(copiedBody ? "Copied" : "Copy", systemImage: copiedBody ? "checkmark" : "doc.on.doc")
            }
            .controlSize(.regular)
            .help("Copy task title and Markdown body")

            Spacer()

            if isEditing || hasUnsavedChanges {
                Button("Cancel") {
                    revertDraft()
                    isEditing = false
                }
                .controlSize(.regular)
                .modifier(CancelShortcutIf(enabled: isEditing && !hasUnsavedChanges))

                Button("Save") {
                    if persist() != nil {
                        isEditing = false
                        flashNotice("Saved")
                    } else {
                        flashNotice("Could not save")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button(done ? "Reopen" : "Mark Done") {
                    workspace.setTaskDone(!savedTask.done, id: savedTask.id, projectPath: projectPath)
                    if let latest = TaskStore.get(id: savedTask.id, projectPath: projectPath) {
                        syncFromSavedTask(latest)
                    }
                }
                .controlSize(.regular)

                if savedTask.sessionID.isEmpty && !done {
                    TaskStartSessionButton(
                        workspace: workspace,
                        projectPath: projectPath,
                        task: savedTask,
                        canStart: canStart,
                        help: canStart ? "Start this task in a new worktree session (⌘↩)" : startHelp,
                        onStarting: onDismiss
                    )
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(chromeBackground)
    }

    // MARK: - Persistence & Draft Helpers

    private var draftTask: BoardTask {
        var copy = savedTask
        copy.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.body = bodyText
        copy.model = model
        copy.effort = effort
        copy.done = done
        copy.blockedBy = Array(blockedBy).sorted()
        return copy
    }

    private func syncFromSavedTask(_ task: BoardTask) {
        savedTask = task
        title = task.title
        bodyText = task.body
        model = task.model
        effort = task.effort
        done = task.done
        blockedBy = Set(task.blockedBy)
    }

    private func revertDraft() {
        syncFromSavedTask(savedTask)
    }

    private func flashNotice(_ message: String) {
        withAnimation(Motion.toast(isVisible: true, reduceMotion: reduceMotion)) {
            transientNotice = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(Motion.toast(isVisible: false, reduceMotion: reduceMotion)) {
                if transientNotice == message {
                    transientNotice = nil
                }
            }
        }
    }

    private func refreshJira() {
        guard !isRefreshingJira, activeJira != nil else { return }
        isRefreshingJira = true
        jiraError = nil
        let project = projectPath, taskID = savedTask.id
        Task { @MainActor in
            defer { isRefreshingJira = false }
            do {
                let fresh = try await Jira.refresh(project: project, taskID: taskID)
                taskBoard.reloadTasks(projectPath: project)
                if let latest = TaskStore.get(id: taskID, projectPath: project) {
                    // Edits may have started while the network request was in flight.
                    if title == savedTask.title { title = latest.title }
                    savedTask = latest
                }
                flashNotice("Refreshed \(fresh.key)")
            } catch {
                jiraError = error.localizedDescription
            }
        }
    }

    @discardableResult
    private func persist() -> BoardTask? {
        // Re-read the latest file on disk so concurrent session bindings or extra fields are preserved.
        var updated = TaskStore.get(id: savedTask.id, projectPath: projectPath) ?? savedTask
        updated.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.body = bodyText
        updated.model = model
        updated.effort = effort
        updated.done = done
        updated.blockedBy = Array(activeBlockedByIDs).sorted()
        guard let saved = taskBoard.saveTask(updated, projectPath: projectPath) else {
            return nil
        }
        let latest = TaskStore.get(id: saved.id, projectPath: projectPath) ?? saved
        syncFromSavedTask(latest)
        return latest
    }
}

/// Pure UI decision helpers for `TaskDetailSheet`'s close/discard/shortcut guards.
enum TaskDetailSheetGuard {
    enum CloseAction: Equatable {
        case dismiss
        case confirmDiscard
    }

    static func hasUnsavedChanges(
        saved: BoardTask,
        title: String,
        body: String,
        model: String,
        effort: String,
        done: Bool,
        blockedBy: Set<String>
    ) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines) != saved.title.trimmingCharacters(in: .whitespacesAndNewlines)
            || body != saved.body
            || model != saved.model
            || effort != saved.effort
            || done != saved.done
            || blockedBy != Set(saved.blockedBy)
    }

    static func closeShortcutEnabled(isEditing: Bool, hasUnsavedChanges: Bool) -> Bool {
        !isEditing && !hasUnsavedChanges
    }

    static func closeHelp(isEditing: Bool, hasUnsavedChanges: Bool) -> String {
        closeShortcutEnabled(isEditing: isEditing, hasUnsavedChanges: hasUnsavedChanges)
            ? "Close (Esc)"
            : "Close"
    }

    static func closeAction(hasUnsavedChanges: Bool) -> CloseAction {
        hasUnsavedChanges ? .confirmDiscard : .dismiss
    }
}

/// Conditionally attaches `.keyboardShortcut(.cancelAction)` so Esc closes in Read mode
/// and cancels the draft in Edit mode without colliding.
private struct CancelShortcutIf: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.keyboardShortcut(.cancelAction)
        } else {
            content
        }
    }
}

// MARK: - Task Model Pill & Prompt Editor

/// The composer's model pill for a task: shows the task's model (or the project's
/// default, dimmed) and opens the same model picker. `model` is empty for the default.
struct TaskModelPill: View {
    @Binding var model: String
    let projectPath: String
    /// Off where width is tight (quick add): the name alone, truncating.
    var showsProvider = true
    /// Runs when the picker opens (a hover Peek pins itself).
    var onOpen: () -> Void = {}
    /// Optional override for loading the project's default model (used by tests to isolate from user prefs).
    var loadDefaultModel: (() -> String)? = nil

    @State private var picker: TerminalPicker?
    @State private var defaultModel: String = ""
    @State private var dismissedAt = Date.distantPast

    private var shown: String { model.isEmpty ? defaultModel : model }

    var body: some View {
        let parts = SessionMetadataDisplay.splitModel(shown)
        HStack(spacing: 3.5) {
            Button(action: open) {
                HStack(spacing: 3.5) {
                    Image(systemName: "cpu")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.7))
                    if showsProvider, let provider = parts.provider {
                        Text(provider)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary.opacity(0.65))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Text(parts.name.isEmpty ? "Default model" : parts.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if model.isEmpty {
                        Text("default")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.5))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.isEmpty ? "Start with the default model; click to choose one" : "Start with \(model)")
            .pickerPopover(picker, dismiss: dismiss) { picker in
                NativePickerView(
                    picker: picker, title: "Model", icon: "cpu", shortcut: nil,
                    placeholder: "Search, or provider:model-id", showsNote: false,
                    rowText: NativePickerView.modelText)
                    .frame(width: 300)
            }

            if !model.isEmpty {
                Button { model = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Use the default model")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.055)))
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            if let loadDefaultModel {
                defaultModel = loadDefaultModel()
            } else {
                let seed = SessionSeed.load(directory: projectPath, projectPath: projectPath)
                defaultModel = seed.team?.spec ?? seed.model
            }
        }
        .onDisappear { picker?.cancel() }
    }

    private func dismiss() {
        guard let open = picker else { return }
        dismissedAt = Date()
        open.cancel()
    }

    private func open() {
        if let open = picker {
            open.cancel()
            return
        }
        // The click that closed the popover also lands here: don't reopen it.
        guard Date().timeIntervalSince(dismissedAt) > 0.3 else { return }
        onOpen()
        let snapshot = CatalogStore().load(workspace: projectPath)
        var models = snapshot?.models ?? []
        let teams = ModelTeamInfo.loadTeamsFromDiskIfPresent() ?? snapshot?.teams ?? []
        models.removeAll { $0.hasPrefix("team:") }
        let teamSpecs = teams.map(\.spec)
        if !teamSpecs.isEmpty {
            models.insert(contentsOf: teamSpecs, at: 0)
        }
        let current = shown.isEmpty ? nil : shown
        if let current, !models.contains(current) {
            models.insert(current, at: 0)
        }
        let next = TerminalPicker(preferModelsFrom: current)
        next.onClosed = { [weak next] in
            if picker === next { picker = nil }
        }
        let list = NativeCommands.modelList(
            models, providers: NativeCommands.modelProviders(models), current: current, teams: teams)
        next.showLocal(list) { id, _ in
            guard let id, !id.isEmpty else { return }
            // Re-picking the default keeps following it rather than pinning today's value.
            model = (model.isEmpty && id == defaultModel) ? "" : id
        }
        guard next.payload != nil else { return }
        picker = next
    }
}

/// A task's thinking effort pill: the task's own level, or the model's saved one (dimmed),
/// opening the composer's effort popover. `effort` is empty for the saved level. Hidden for
/// models without effort control.
struct TaskEffortPill: View {
    @Binding var effort: String
    /// The task's model; empty for the project's default.
    let model: String
    let projectPath: String
    var onOpen: () -> Void = {}

    @State private var effectiveModel: String
    @State private var inherited: String
    @State private var shown = false

    init(effort: Binding<String>, model: String, projectPath: String, onOpen: @escaping () -> Void = {}) {
        _effort = effort
        self.model = model
        self.projectPath = projectPath
        self.onOpen = onOpen
        // Resolved up front: the pill is hidden until it knows the model supports effort.
        let resolved = Self.resolve(model: model, projectPath: projectPath)
        _effectiveModel = State(initialValue: resolved.model)
        _inherited = State(initialValue: resolved.inherited)
    }

    private var label: String {
        let level = SessionMetadataDisplay.normalizedEffort(effort.isEmpty ? inherited : effort) ?? "default"
        // "default default" says nothing; name the control instead.
        return level.lowercased() == "default" ? "Effort" : level
    }

    private var helpText: String {
        if effort.isEmpty {
            return "Start with this model's saved thinking effort; click to choose one"
        }
        if effort.lowercased() == "default" {
            return "Start with this model's provider default thinking effort"
        }
        return "Start with \(label) thinking effort"
    }

    static func showsPill(effectiveModel: String, effort: String) -> Bool {
        SessionSeed.supportsEffort(model: effectiveModel) || !effort.isEmpty
    }

    static func effortAfterModelChange(currentEffort: String, resolvedModel: String) -> String {
        if !resolvedModel.isEmpty, !SessionSeed.supportsEffort(model: resolvedModel) {
            return ""
        }
        return currentEffort
    }

    var body: some View {
        // Not a Group: an empty Group never appears, so it would never re-resolve.
        HStack(spacing: 0) {
            if Self.showsPill(effectiveModel: effectiveModel, effort: effort) {
                pill
            }
        }
        .onAppear { resolve(clearingUnsupported: false) }
        .onChange(of: model) { _, _ in resolve(clearingUnsupported: true) }
    }

    private var pill: some View {
        HStack(spacing: 3.5) {
            Button {
                onOpen()
                shown.toggle()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "brain")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.7))
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if effort.isEmpty {
                        Text("default")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.5))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText)
            .floatingCard(isPresented: $shown) {
                EffortPopover(
                    activeEffort: effort.isEmpty ? inherited : effort,
                    shortcut: nil
                ) { level in
                    shown = false
                    // Re-picking the inherited level keeps following it rather than pinning it.
                    effort = (effort.isEmpty && level == inherited) ? "" : level
                }
            }

            if !effort.isEmpty {
                Button { effort = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Use this model's saved thinking effort")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.055)))
        .fixedSize()
    }

    private static func resolve(model: String, projectPath: String) -> (model: String, inherited: String) {
        let raw = model.isEmpty
            ? SessionSeed.load(directory: projectPath, projectPath: projectPath).model
            : model
        let resolved: String
        if raw.hasPrefix("team:") {
            let name = String(raw.dropFirst("team:".count))
            resolved = ModelTeamInfo.loadTeamsFromDisk().first { $0.name == name }?.lead ?? raw
        } else {
            resolved = raw
        }
        let saved = SessionSeed.effort(forModel: resolved, workspace: projectPath, projectPath: projectPath)
        return (resolved, BoardTask.efforts.contains(saved) ? saved : "default")
    }

    private func resolve(clearingUnsupported: Bool) {
        let resolved = Self.resolve(model: model, projectPath: projectPath)
        effectiveModel = resolved.model
        inherited = resolved.inherited
        // Clear effort only when the user switches models to one without effort control,
        // never on initial appear (so an existing effort on an unqualified/unlisted model
        // stays intact and does not mark an edit sheet dirty before any user action).
        if clearingUnsupported {
            let next = Self.effortAfterModelChange(currentEffort: effort, resolvedModel: resolved.model)
            if next != effort { effort = next }
        }
    }
}

/// Attaches ⌘↩ only while `enabled`, so a Peek's start box never answers ⌘↩ meant for
/// the session composer in the same window.
private struct CommandReturnShortcutIf: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.keyboardShortcut(.return, modifiers: .command)
        } else {
            content
        }
    }
}

/// A task's prompt, edited in a card styled like the session composer: same surface,
/// prose font and toolbar, with the model and effort pills and a Start button in place
/// of the send-mode (steering) pill and Send. ⌘↩ starts.
struct TaskPromptEditor: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject private var typography = Typography.shared

    @Binding var text: String
    @Binding var model: String
    @Binding var effort: String
    let projectPath: String
    let canStart: Bool
    let startHelp: String
    var placeholder = "What should the session do? This is its first prompt, after the title."
    /// Where other ⌘↩ handlers share the window (a Peek over a session), ⌘↩ starts only
    /// while the editor has focus.
    var startShortcutNeedsFocus = false
    /// The user started interacting (typing, a pill), so a hover Peek should stay open.
    var onEngage: () -> Void = {}
    let onStart: () -> Void

    @FocusState private var editorFocused: Bool

    @AppStorage(ComposerStyle.key) private var style = ComposerStyle.classic

    private var theme: TranscriptTheme {
        TranscriptTheme.make(
            background: NSColor(surfaceColors.background),
            foreground: NSColor(surfaceColors.foreground))
    }

    var body: some View {
        let font = typography.snapshot.proseNSFont()
        let placement = ComposerPlacement(style: style, scale: 1, buttonsFit: true)
        ComposerFrame(
            placement: placement,
            surface: ComposerSurface(
                style: style, theme: theme, background: theme.background, focused: editorFocused),
            fillsHeight: true
        ) {
            TaskModelPill(model: $model, projectPath: projectPath, onOpen: onEngage)
            TaskEffortPill(effort: $effort, model: model, projectPath: projectPath, onOpen: onEngage)
            Spacer(minLength: 8)
            if !startShortcutNeedsFocus || editorFocused {
                Text("⌘↩ start")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        } leading: {
        } trailing: {
            startButton
        } editor: {
            ComposerEditorRow(placement: placement, height: .fill, onTap: { editorFocused = true }) {
            } trailing: {
                startButton
            } editor: {
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholder)
                            .font(Font(font))
                            .foregroundStyle(surfaceColors.foreground.opacity(0.38))
                            .padding(.horizontal, 5)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $text)
                        .font(Font(font))
                        .foregroundStyle(surfaceColors.foreground)
                        .lineSpacing(3)
                        .scrollContentBackground(.hidden)
                        .focused($editorFocused)
                }
                .padding(.horizontal, ComposerEditorView.horizontalInset)
                .padding(.vertical, style.verticalInset)
            }
        }
        .onChange(of: editorFocused) { _, focused in
            if focused { onEngage() }
        }
    }

    private var startButton: some View {
        Button(action: onStart) {
            ComposerSendGlyph(filled: canStart, accent: theme.accent)
        }
        .buttonStyle(.plain)
        .modifier(CommandReturnShortcutIf(enabled: !startShortcutNeedsFocus || editorFocused))
        .disabled(!canStart)
        .help(startHelp)
        .accessibilityLabel("Start session")
    }
}

/// The start box under a backlog task's reader (hover Peek and task popup): extra prompt
/// text for this session, appended to the task when it starts, plus the task's model and
/// effort, which save as soon as they're picked.
struct TaskStartBox: View {
    let workspace: Workspace
    let projectPath: String
    let task: BoardTask
    let canStart: Bool
    let startHelp: String
    var startShortcutNeedsFocus = false
    var onEngage: () -> Void = {}
    /// Runs just before the session starts (close the Peek or popup).
    let onStarting: () -> Void

    @State private var addition = ""
    @State private var model: String
    @State private var effort: String

    init(
        workspace: Workspace,
        projectPath: String,
        task: BoardTask,
        canStart: Bool,
        startHelp: String,
        startShortcutNeedsFocus: Bool = false,
        onEngage: @escaping () -> Void = {},
        onStarting: @escaping () -> Void
    ) {
        self.workspace = workspace
        self.projectPath = projectPath
        self.task = task
        self.canStart = canStart
        self.startHelp = startHelp
        self.startShortcutNeedsFocus = startShortcutNeedsFocus
        self.onEngage = onEngage
        self.onStarting = onStarting
        _model = State(initialValue: task.model)
        _effort = State(initialValue: task.effort)
        _addition = State(initialValue: workspace.resources.taskBoard.taskStartDrafts[task.id] ?? "")
    }

    var body: some View {
        TaskPromptEditor(
            text: $addition,
            model: $model,
            effort: $effort,
            projectPath: projectPath,
            canStart: canStart,
            startHelp: startHelp,
            placeholder: "Add to the prompt for this session (optional, appended to the task)",
            startShortcutNeedsFocus: startShortcutNeedsFocus,
            onEngage: onEngage,
            onStart: start
        )
        .frame(height: 132)
        // Kept locally so a pick shows at once; the file catches up via the watcher.
        .onChange(of: model) { _, _ in saveLaunchOptions() }
        .onChange(of: effort) { _, _ in saveLaunchOptions() }
        .onChange(of: task.model) { _, value in if value != model { model = value } }
        .onChange(of: task.effort) { _, value in if value != effort { effort = value } }
        // Kept per task, so Esc or closing the Peek doesn't lose what was typed.
        .onChange(of: addition) { _, value in
            workspace.resources.taskBoard.taskStartDrafts[task.id] = value.isEmpty ? nil : value
        }
    }

    private func saveLaunchOptions() {
        workspace.resources.taskBoard.setTaskLaunchOptions(model: model, effort: effort, id: task.id, projectPath: projectPath)
    }

    private func start() {
        guard canStart else { return }
        saveLaunchOptions()
        // A refused start (startTask shows why) leaves the box open with its text.
        guard workspace.startTask(task, projectPath: projectPath, addingPrompt: addition) != nil else { return }
        workspace.resources.taskBoard.taskStartDrafts[task.id] = nil
        onStarting()
    }

    /// Starts `task` with whatever is drafted in its start box (kept in `taskStartDrafts`),
    /// for start buttons outside the box. False when `startTask` refused.
    @discardableResult
    static func startWithDraft(_ task: BoardTask, projectPath: String, workspace: Workspace) -> Bool {
        let addition = workspace.resources.taskBoard.taskStartDrafts[task.id] ?? ""
        guard workspace.startTask(task, projectPath: projectPath, addingPrompt: addition) != nil else { return false }
        workspace.resources.taskBoard.taskStartDrafts[task.id] = nil
        return true
    }
}

/// The explicit "Start Session" footer button for a backlog task's detail views; the start
/// box's arrow and ⌘↩ do the same thing, but read as "send" rather than "start".
struct TaskStartSessionButton: View {
    let workspace: Workspace
    let projectPath: String
    let task: BoardTask
    let canStart: Bool
    let help: String
    let onStarting: () -> Void

    var body: some View {
        Button {
            guard canStart,
                  TaskStartBox.startWithDraft(task, projectPath: projectPath, workspace: workspace)
            else { return }
            onStarting()
        } label: {
            Label("Start Session", systemImage: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .disabled(!canStart)
        .help(help)
        .accessibilityHint("Starts this task in a new worktree session")
    }
}

/// Task and session IDs, kept behind one small menu so the header leads with names.
struct TaskIDMenu: View {
    let taskID: String
    var sourceSessionID: String = ""
    var linkedSessionID: String = ""
    let isDark: Bool
    let onCopied: (String) -> Void

    var body: some View {
        Menu {
            Button("Copy Task ID (\(taskID))") {
                SystemActions.copy(taskID)
                onCopied("Task ID copied")
            }
            if !sourceSessionID.isEmpty {
                Button("Copy Source Session ID (\(String(sourceSessionID.prefix(8))))") {
                    SystemActions.copy(sourceSessionID)
                    onCopied("Session ID copied")
                }
            }
            if !linkedSessionID.isEmpty {
                Button("Copy Linked Session ID (\(String(linkedSessionID.prefix(8))))") {
                    SystemActions.copy(linkedSessionID)
                    onCopied("Session ID copied")
                }
            }
        } label: {
            Image(systemName: "number")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(Color.primary.opacity(isDark ? 0.08 : 0.06), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Task \(taskID) · copy IDs")
        .accessibilityLabel("Task IDs")
    }
}

/// How a task names the session that filed it: the session's title when it has a real one,
/// else its short ID.
enum TaskSourceLabel {
    private static let placeholderTitles: Set<String> = ["new session", "untitled session", "👻"]

    /// `raw` trimmed, or nil when it is empty or a placeholder rather than a real title.
    static func meaningfulTitle(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !placeholderTitles.contains(trimmed.lowercased())
        else { return nil }
        return trimmed
    }

    static func text(sessionID: String, title: String?) -> String {
        meaningfulTitle(title) ?? String(sessionID.prefix(8))
    }

    /// "session “Fix discounts” (bd52cf2f)", or just "session bd52cf2f" without a title.
    static func tooltip(sessionID: String, title: String?) -> String {
        let shortID = String(sessionID.prefix(8))
        guard let title = meaningfulTitle(title), title != shortID else { return "session \(shortID)" }
        return "session “\(title)” (\(shortID))"
    }
}

extension Workspace {
    /// The human title of session `sessionID` (a full ID or prefix), from its open pane or saved
    /// history; nil when unknown or untitled.
    func sessionTitle(forID sessionID: String) -> String? {
        let needle = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        if let pane = panes.first(where: { $0.sessionID == needle || ($0.sessionID?.hasPrefix(needle) ?? false) }) {
            return TaskSourceLabel.meaningfulTitle(displayTitle(for: pane))
        }
        if let info = resources.sessionHistory.allHistory.first(where: { $0.id == needle || $0.id.hasPrefix(needle) }) {
            return TaskSourceLabel.meaningfulTitle(info.name) ?? TaskSourceLabel.meaningfulTitle(info.title)
        }
        return nil
    }
}

/// Draws the name of a session a task links to. The name can come from any open pane or
/// saved session, so this alone follows the whole workspace, not the task view around it.
private struct TaskSessionName<Content: View>: View {
    @ObservedObject var workspace: Workspace
    let sessionID: String
    @ViewBuilder let content: (_ title: String?) -> Content

    var body: some View {
        content(workspace.sessionTitle(forID: sessionID))
    }
}

// MARK: - Shared Task Reader Components & Hover Peek Card

enum TaskVisuals {
    static func statusBadge(
        done: Bool,
        hasSession: Bool,
        isBlocked: Bool
    ) -> (label: String, color: Color, icon: String?) {
        if done {
            return ("Done", .secondary, "checkmark.circle.fill")
        }
        if hasSession {
            return ("In Session", .accentColor, "bolt.fill")
        }
        if isBlocked {
            return ("Blocked", .orange, "lock.fill")
        }
        return ("Backlog", .secondary, nil)
    }
}

struct TaskStatusPill: View {
    let status: (label: String, color: Color, icon: String?)
    let isDark: Bool

    var body: some View {
        HStack(spacing: 5) {
            if let icon = status.icon {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
            } else {
                Circle()
                    .fill(status.color)
                    .frame(width: 6.5, height: 6.5)
            }
            Text(status.label)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(status.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(status.color.opacity(isDark ? 0.16 : 0.12), in: Capsule())
    }
}

/// Task-body Markdown fixes applied before the shared reader renders it.
enum TaskMarkdown {
    /// Escapes the underscores of Python dunders (`Order.__post_init__`, `__init__.py`) written
    /// as plain prose, which CommonMark would otherwise render as bold `post_init`. A `__word__`
    /// that doesn't look like code (`__Important__`) keeps its deliberate emphasis, and code
    /// spans, fenced blocks and URLs are left exactly as written.
    static func protectingIdentifiers(_ markdown: String) -> String {
        guard markdown.contains("__") else { return markdown }
        var output: [String] = []
        var fence: String?
        for line in markdown.components(separatedBy: "\n") {
            let marker = fenceMarker(line)
            if let open = fence {
                if let marker, marker.hasPrefix(open) { fence = nil }
                output.append(line)
            } else if let marker {
                fence = marker
                output.append(line)
            } else {
                output.append(protectingLine(line))
            }
        }
        return output.joined(separator: "\n")
    }

    private static let knownDunders: Set<String> = [
        "init", "new", "del", "repr", "str", "bytes", "format", "hash", "bool", "call", "len",
        "iter", "next", "getitem", "setitem", "delitem", "contains", "enter", "exit", "aenter",
        "aexit", "aiter", "anext", "await", "eq", "ne", "lt", "le", "gt", "ge", "add", "sub",
        "mul", "name", "main", "file", "doc", "dict", "slots", "all", "module", "qualname",
        "class", "version", "annotations", "getattr", "setattr", "getattribute", "future",
        "builtins", "import", "spec", "path", "package", "loader", "mro", "subclasses", "self",
    ]

    private static let dunderRegex = try! NSRegularExpression(
        pattern: #"(?<!_)__([A-Za-z0-9](?:[A-Za-z0-9_]*[A-Za-z0-9])?)__(?!_)"#)

    /// The opening run (```` ``` ```` or `~~~`, any length) of a fence line, else nil.
    private static func fenceMarker(_ line: String) -> String? {
        let trimmed = line.drop { $0 == " " }
        guard line.count - trimmed.count <= 3, let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }
        let run = trimmed.prefix { $0 == first }
        return run.count >= 3 ? String(run) : nil
    }

    /// Escapes dunders in `line`, outside its inline code spans.
    private static func protectingLine(_ line: String) -> String {
        guard line.contains("__") else { return line }
        var result = ""
        var rest = Substring(line)
        while let tick = rest.firstIndex(of: "`") {
            result += protectingProse(String(rest[..<tick]))
            let run = rest[tick...].prefix { $0 == "`" }
            let afterOpen = rest[run.endIndex...]
            if let close = closingRun(of: run.count, in: afterOpen) {
                result += String(rest[tick..<close])
                rest = rest[close...]
            } else {
                result += String(run)
                rest = afterOpen
            }
        }
        return result + protectingProse(String(rest))
    }

    /// The end of the backtick run of exactly `length` that closes a code span in `text`.
    private static func closingRun(of length: Int, in text: Substring) -> String.Index? {
        var index = text.startIndex
        while let tick = text[index...].firstIndex(of: "`") {
            let run = text[tick...].prefix { $0 == "`" }
            if run.count == length { return run.endIndex }
            index = run.endIndex
        }
        return nil
    }

    private static func protectingProse(_ text: String) -> String {
        guard text.contains("__") else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in dunderRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let inner = ns.substring(with: match.range(at: 1))
            let before = match.range.location > 0
                ? ns.substring(with: NSRange(location: match.range.location - 1, length: 1)) : ""
            let end = NSMaxRange(match.range)
            let after = end < ns.length ? ns.substring(with: NSRange(location: end, length: 1)) : ""
            let afterNext = end + 1 < ns.length ? ns.substring(with: NSRange(location: end + 1, length: 1)) : ""
            let wordStart = ns.substring(to: match.range.location)
                .components(separatedBy: .whitespaces).last ?? ""
            // `.` after counts only as an extension or attribute (`__init__.py`), not a full stop.
            let looksLikeCode = before == "." || isWordCharacter(before)
                || after == "(" || (after == "." && isWordCharacter(afterNext)) || isWordCharacter(after)
                || inner.contains("_")
                || knownDunders.contains(inner)
            guard looksLikeCode, !before.hasSuffix("\\"), !wordStart.contains("://") else { continue }
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += #"\_\_"# + inner + #"\_\_"#
            cursor = end
        }
        return result + ns.substring(from: cursor)
    }

    private static func isWordCharacter(_ character: String) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}

/// Shared formatted task reader body (hero title, timestamp, blocker banner, and TextKit 2
/// Markdown renderer) used by both `TaskDetailSheet` and `TaskPeekCard`.
struct TaskDocumentBody: View {
    let title: String
    let bodyText: String
    let createdAt: String
    let updatedAt: String
    var hasUnsavedChanges: Bool = false
    let activeBlockerTitles: [String]
    let typography: TypographySnapshot
    let surfaceBackground: Color
    let foregroundColor: NSColor
    let isDark: Bool
    var jira: JiraIssue? = nil
    var onAddDetails: (() -> Void)? = nil
    var onOpenedSession: () -> Void = {}
    let onCopyCode: (String) -> Void

    private func dateSummary(now: Date) -> (label: String, tooltip: String)? {
        TaskDateFormatter.relativeSummary(createdAt: createdAt, updatedAt: updatedAt, now: now)
    }

    var body: some View {
        let hasDate = dateSummary(now: Date()) != nil
        let displayTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Untitled task"
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleFont = typography.proseNSFont(scale: 1.48, weight: .semibold)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                Text(displayTitle)
                    .font(Font(titleFont))
                    .foregroundStyle(Color(nsColor: foregroundColor))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                if hasDate || hasUnsavedChanges {
                    HStack(spacing: 10) {
                        if hasDate {
                            // The age moves on while the task stays open.
                            TimelineView(.periodic(from: .now, by: 60)) { context in
                                if let date = dateSummary(now: context.date) {
                                    Text(date.label)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .help(date.tooltip)
                                }
                            }
                        }
                        if hasUnsavedChanges {
                            Text("Unsaved draft")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(isDark ? 0.18 : 0.12), in: Capsule())
                        }
                    }
                    .padding(.top, 8)
                }

                if !activeBlockerTitles.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Blocked by")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.orange)
                            Text(activeBlockerTitles.joined(separator: " · "))
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.88))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(isDark ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.orange.opacity(isDark ? 0.28 : 0.22), lineWidth: 1)
                    )
                    .padding(.top, 14)
                }

                Divider()
                    .opacity(0.45)
                    .padding(.top, 18)
                    .padding(.bottom, 18)

                if trimmedBody.isEmpty {
                    HStack(spacing: 10) {
                        Text("No details yet.")
                            .font(Font(typography.proseNSFont(scale: 0.96)))
                            .foregroundStyle(.secondary)
                        if let onAddDetails {
                            Button("Add details…", action: onAddDetails)
                                .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 8)
                } else {
                    MarkdownReaderView(
                        markdown: TaskMarkdown.protectingIdentifiers(bodyText),
                        typography: typography,
                        surfaceBackground: surfaceBackground,
                        foregroundColor: foregroundColor,
                        isDark: isDark,
                        embedInScrollView: false,
                        maxContentWidth: nil,
                        contentPadding: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0),
                        onCopyCode: onCopyCode,
                        onOpenedSession: onOpenedSession
                    )
                }

                if let jira {
                    let desc = jira.description.trimmingCharacters(in: .whitespacesAndNewlines)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("Imported from Jira (read-only)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            if !jira.priority.isEmpty { Text(jira.priority).font(.caption).foregroundStyle(.tertiary) }
                            Spacer()
                            if !jira.updated.isEmpty { Text(jira.updated).font(.caption2).foregroundStyle(.tertiary) }
                        }
                        Text(desc.isEmpty ? "No Jira description." : jira.description)
                            .foregroundStyle(desc.isEmpty ? .tertiary : .secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(isDark ? 0.045 : 0.03), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 16)
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Floating hover-peek card for sidebar backlog items, mounted inside `PeekOverlay`.
struct TaskPeekCard: View {
    let workspace: Workspace
    @ObservedObject private var taskBoard: TaskBoardStore
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject private var typography = Typography.shared

    let projectPath: String
    let taskID: String
    let fallbackTask: BoardTask
    let onOpenDetail: (_ startInEditMode: Bool) -> Void
    let onDismiss: (_ restoreFocus: Bool) -> Void
    /// Pins the Peek once the user types or opens a picker, so it doesn't close under them.
    var onEngage: () -> Void = {}

    @State private var copiedBody = false
    @State private var transientNotice: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        workspace: Workspace,
        projectPath: String,
        taskID: String,
        fallbackTask: BoardTask,
        onOpenDetail: @escaping (_ startInEditMode: Bool) -> Void,
        onDismiss: @escaping (_ restoreFocus: Bool) -> Void,
        onEngage: @escaping () -> Void = {}
    ) {
        self.workspace = workspace
        taskBoard = workspace.resources.taskBoard
        self.projectPath = projectPath
        self.taskID = taskID
        self.fallbackTask = fallbackTask
        self.onOpenDetail = onOpenDetail
        self.onDismiss = onDismiss
        self.onEngage = onEngage
    }

    private var task: BoardTask {
        taskBoard.tasks(for: projectPath).first(where: { $0.id == taskID }) ?? fallbackTask
    }

    private var surfaceBackground: Color {
        surfaceColors.background
    }

    private var foregroundColor: NSColor {
        NSColor(surfaceColors.foreground)
    }

    private var isDark: Bool {
        !NSColor(surfaceBackground).isLightColor
    }

    private var chromeBackground: Color {
        Color.primary.opacity(isDark ? 0.04 : 0.025)
    }

    private var hairlineColor: Color {
        Color.primary.opacity(isDark ? 0.11 : 0.09)
    }

    private var projectDisplayName: String {
        let norm = Paths.normalize(projectPath)
        let last = (norm as NSString).lastPathComponent
        return last.isEmpty ? norm : last
    }

    private var activeBlockerTitles: [String] {
        let all = Dictionary(taskBoard.tasks(for: projectPath).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return TaskBoard.activeBlockers(for: task, in: all).map(\.title).sorted()
    }

    private var canStart: Bool {
        task.sessionID.isEmpty && !task.done && activeBlockerTitles.isEmpty
    }

    var body: some View {
        let current = task
        let status = TaskVisuals.statusBadge(
            done: current.done,
            hasSession: !current.sessionID.isEmpty,
            isBlocked: !activeBlockerTitles.isEmpty
        )

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TaskStatusPill(status: status, isDark: isDark)

                Text(projectDisplayName)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if !current.discoveredFrom.isEmpty {
                    TaskSessionName(workspace: workspace, sessionID: current.discoveredFrom) { sourceTitle in
                        Button {
                            onDismiss(false)
                            workspace.openSessionByID(current.discoveredFrom)
                        } label: {
                            Label(
                                "From \(TaskSourceLabel.text(sessionID: current.discoveredFrom, title: sourceTitle))",
                                systemImage: "sparkle"
                            )
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 200, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .help("Open \(TaskSourceLabel.tooltip(sessionID: current.discoveredFrom, title: sourceTitle)), which filed this task")
                    }
                }

                Spacer(minLength: 8)

                if let notice = transientNotice {
                    Text(notice)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .transition(.opacity)
                }

                Button {
                    onOpenDetail(true)
                } label: {
                    Label("Edit", systemImage: "pencil")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(isDark ? 0.08 : 0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .foregroundStyle(Color.primary)
                }
                .buttonStyle(.plain)
                .help("Edit task")

                TaskIDMenu(
                    taskID: current.id,
                    sourceSessionID: current.discoveredFrom,
                    linkedSessionID: current.sessionID,
                    isDark: isDark,
                    onCopied: flashNotice
                )

                Button {
                    onDismiss(true)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(isDark ? 0.07 : 0.05), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Close preview (Esc)")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(chromeBackground)

            Divider().overlay(hairlineColor)

            TaskDocumentBody(
                title: current.title,
                bodyText: current.body,
                createdAt: current.createdAt,
                updatedAt: current.updatedAt,
                activeBlockerTitles: activeBlockerTitles,
                typography: typography.snapshot,
                surfaceBackground: surfaceBackground,
                foregroundColor: foregroundColor,
                isDark: isDark,
                onAddDetails: { onOpenDetail(true) },
                onCopyCode: { code in
                    SystemActions.copy(code)
                    flashNotice("Code copied")
                }
            )

            if current.sessionID.isEmpty && !current.done {
                TaskStartBox(
                    workspace: workspace,
                    projectPath: projectPath,
                    task: current,
                    canStart: canStart,
                    startHelp: activeBlockerTitles.isEmpty
                        ? "Start this task in a new worktree session (⌘↩ while typing)"
                        : "Blocked by: \(activeBlockerTitles.joined(separator: ", "))",
                    startShortcutNeedsFocus: true,
                    onEngage: onEngage,
                    onStarting: { onDismiss(false) }
                )
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 12)
            }

            Divider().overlay(hairlineColor)

            HStack(spacing: 10) {
                Button {
                    SystemActions.copy(current.promptText)
                    copiedBody = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copiedBody = false
                    }
                } label: {
                    Label(copiedBody ? "Copied" : "Copy", systemImage: copiedBody ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.regular)

                Spacer()

                Button(current.done ? "Reopen" : "Mark Done") {
                    workspace.setTaskDone(!current.done, id: current.id, projectPath: projectPath)
                }
                .controlSize(.regular)

                if current.sessionID.isEmpty && !current.done {
                    TaskStartSessionButton(
                        workspace: workspace,
                        projectPath: projectPath,
                        task: current,
                        canStart: canStart,
                        help: activeBlockerTitles.isEmpty
                            ? "Start this task in a new worktree session"
                            : "Blocked by: \(activeBlockerTitles.joined(separator: ", "))",
                        onStarting: { onDismiss(false) }
                    )
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(chromeBackground)
        }
        .background(surfaceBackground)
    }

    private func flashNotice(_ message: String) {
        withAnimation(Motion.toast(isVisible: true, reduceMotion: reduceMotion)) {
            transientNotice = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(Motion.toast(isVisible: false, reduceMotion: reduceMotion)) {
                if transientNotice == message {
                    transientNotice = nil
                }
            }
        }
    }
}

/// Configures the SwiftUI sheet window once on attach so it opens at a generous, readable
/// size (clamped to the parent window) and can be drag-resized by the user.
private struct TaskSheetWindowSizer: NSViewRepresentable {
    let idealSize: NSSize
    let minSize: NSSize

    func makeNSView(context: Context) -> SizerView {
        SizerView(idealSize: idealSize, minSize: minSize)
    }

    func updateNSView(_ nsView: SizerView, context: Context) {}

    final class SizerView: NSView {
        private let idealSize: NSSize
        private let minSize: NSSize
        private var configuredWindow: ObjectIdentifier?

        init(idealSize: NSSize, minSize: NSSize) {
            self.idealSize = idealSize
            self.minSize = minSize
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let id = ObjectIdentifier(window)
            guard configuredWindow != id else { return }
            configuredWindow = id
            DispatchQueue.main.async { [weak window, idealSize, minSize] in
                guard let window else { return }
                window.styleMask.insert(.resizable)
                window.contentMinSize = minSize
                var target = idealSize
                if let parent = window.sheetParent {
                    let maxW = max(minSize.width, parent.frame.width - 72)
                    let maxH = max(minSize.height, parent.frame.height - 72)
                    target.width = min(target.width, maxW)
                    target.height = min(target.height, maxH)
                }
                let current = window.contentRect(forFrameRect: window.frame).size
                if abs(current.width - target.width) > 1 || abs(current.height - target.height) > 1 {
                    let oldFrame = window.frame
                    var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: target))
                    if let parent = window.sheetParent {
                        newFrame.origin.x = round(parent.frame.midX - newFrame.width / 2)
                    } else {
                        newFrame.origin.x = round(oldFrame.midX - newFrame.width / 2)
                    }
                    newFrame.origin.y = oldFrame.maxY - newFrame.height
                    window.setFrame(newFrame, display: true)
                }
            }
        }
    }
}

// MARK: - Native `/todo` Picker Sheet

struct TodoPickerSheet: View {
    let workspace: Workspace
    @ObservedObject private var taskBoard: TaskBoardStore
    let projectPath: String
    let currentPane: SessionPane?
    let onDismiss: () -> Void

    @State private var query: String = ""
    @State private var quickTitle: String = ""

    init(
        workspace: Workspace, projectPath: String, currentPane: SessionPane?,
        onDismiss: @escaping () -> Void
    ) {
        self.workspace = workspace
        taskBoard = workspace.resources.taskBoard
        self.projectPath = projectPath
        self.currentPane = currentPane
        self.onDismiss = onDismiss
    }

    private var allTasks: [BoardTask] {
        taskBoard.tasks(for: projectPath)
    }

    private var pendingTasks: [BoardTask] {
        let ordered = allTasks.filter { !$0.done && $0.sessionID.isEmpty }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return ordered }
        return ordered.filter {
            $0.title.lowercased().contains(q)
                || $0.body.lowercased().contains(q)
                || $0.id.lowercased().contains(q)
        }
    }

    var body: some View {
        let tasksByID = Dictionary(allTasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Project Tasks")
                    .font(.headline)
                Text((projectPath as NSString).lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                Spacer()
                Button {
                    onDismiss()
                    workspace.openBoard(for: projectPath)
                } label: {
                    Label("Open Board", systemImage: "rectangle.split.3x1")
                        .font(.caption)
                }
                .controlSize(.small)
                Button("Done", action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField("Quick-add to Backlog…", text: $quickTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addQuick() }
                Button("Add") { addQuick() }
                    .controlSize(.small)
                    .disabled(quickTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !allTasks.filter({ !$0.done && $0.sessionID.isEmpty }).isEmpty {
                TextField("Filter tasks…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            if pendingTasks.isEmpty {
                VStack(spacing: 6) {
                    Text(query.isEmpty ? "No backlog tasks yet." : "No tasks match \"\(query)\".")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if query.isEmpty {
                        // A key, not a String, so the backticks still render as code.
                        Text(LocalizedStringKey(
                            ShortcutAction.quickAddTask.hint.map { "Add one above, press \($0) anytime, or run `/todo <text>`." }
                                ?? "Add one above, or run `/todo <text>`."))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(pendingTasks) { task in
                            let blockers = TaskBoard.activeBlockers(for: task, in: tasksByID)
                            let isBlocked = !blockers.isEmpty
                            HStack(alignment: .center, spacing: 8) {
                                Circle()
                                    .fill(isBlocked ? Color.pcodeAttention : Color.secondary.opacity(0.45))
                                    .frame(width: 7, height: 7)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(task.title)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        if isBlocked {
                                            Text("Blocked")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.pcodeAttention)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    if let preview = task.bodyPreview {
                                        Text(preview)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 8)

                                if let pane = currentPane {
                                    Button("Take here") {
                                        workspace.takeTask(task, in: pane)
                                        onDismiss()
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBlocked)
                                }

                                Button("Start") {
                                    workspace.startTask(task, projectPath: projectPath)
                                    onDismiss()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .disabled(isBlocked)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }
                .frame(minHeight: 160, maxHeight: 340)
            }
        }
        .padding(16)
        .frame(width: 560)
    }

    private func addQuick() {
        let trimmed = quickTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = taskBoard.addTask(title: trimmed, projectPath: projectPath)
        quickTitle = ""
    }
}
