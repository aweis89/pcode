import AppKit
import SwiftUI

/// Identifiable wrapper for presenting the Task Detail / Edit sheet.
struct PCodeTaskEditTarget: Identifiable, Equatable {
    let projectPath: String
    let task: PCodeTask
    var id: String { "\(projectPath)::\(task.id)" }
}

// MARK: - Quick Add Overlay (⌘⇧T)

/// Compact, zero-latency task capture overlay (`⌘⇧T`): type a title, hit Enter, land in Backlog.
struct PCodeQuickAddTaskOverlay: View {
    @ObservedObject var workspace: PCodeWorkspace
    let initialProjectPath: String
    let onDismiss: () -> Void

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @State private var showNotes: Bool = false
    @State private var markReady: Bool = false
    @State private var selectedProject: String
    @FocusState private var titleFocused: Bool

    init(
        workspace: PCodeWorkspace,
        initialProjectPath: String,
        initialReady: Bool = false,
        onDismiss: @escaping () -> Void
    ) {
        self.workspace = workspace
        self.initialProjectPath = initialProjectPath
        self.onDismiss = onDismiss
        _selectedProject = State(initialValue: initialProjectPath)
        _markReady = State(initialValue: initialReady)
    }

    private var projectChoices: [(name: String, path: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        let add: (String) -> Void = { raw in
            let norm = PCodeWorkspace.normalizePath(raw)
            guard !norm.isEmpty, seen.insert(norm).inserted else { return }
            let name = (norm as NSString).lastPathComponent
            result.append((name.isEmpty ? norm : name, norm))
        }
        add(initialProjectPath)
        for group in workspace.projectGroups {
            add(group.path)
        }
        return result
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "plus.square.on.square")
                        .foregroundStyle(Color.accentColor)
                    Text("New Task")
                        .font(.headline)
                    Spacer()
                    if projectChoices.count > 1 {
                        Picker("", selection: $selectedProject) {
                            ForEach(projectChoices, id: \.path) { item in
                                Text(item.name).tag(item.path)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: 180)
                    } else if let only = projectChoices.first {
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

                HStack(spacing: 10) {
                    Button {
                        withAnimation(.easeOut(duration: 0.12)) { showNotes.toggle() }
                    } label: {
                        Label(showNotes ? "Hide notes" : "Add notes", systemImage: "text.alignleft")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)

                    Toggle("Ready for pickup", isOn: $markReady)
                        .toggleStyle(.checkbox)
                        .font(.caption)

                    Spacer()

                    Text("⏎ Add")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)

                    Button("Add Task") {
                        submit()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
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
        }
        .onAppear {
            DispatchQueue.main.async {
                titleFocused = true
            }
        }
    }

    private func submit() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = workspace.addTask(
            title: trimmed,
            body: bodyText,
            ready: markReady,
            projectPath: selectedProject
        )
        onDismiss()
    }
}

// MARK: - Task Detail / Edit Sheet

struct PCodeTaskDetailSheet: View {
    @ObservedObject var workspace: PCodeWorkspace
    let projectPath: String
    let original: PCodeTask
    let onDismiss: () -> Void

    @State private var title: String
    @State private var bodyText: String
    @State private var ready: Bool
    @State private var done: Bool
    @State private var blockedBy: Set<String>

    init(
        workspace: PCodeWorkspace,
        projectPath: String,
        task: PCodeTask,
        onDismiss: @escaping () -> Void
    ) {
        self.workspace = workspace
        self.projectPath = projectPath
        self.original = task
        self.onDismiss = onDismiss
        _title = State(initialValue: task.title)
        _bodyText = State(initialValue: task.body)
        _ready = State(initialValue: task.ready)
        _done = State(initialValue: task.done)
        _blockedBy = State(initialValue: Set(task.blockedBy))
    }

    private var candidateBlockers: [PCodeTask] {
        workspace.tasks(for: projectPath).filter { $0.id != original.id && !$0.done }
    }

    private var activeBlockerTitles: [String] {
        let all = Dictionary(workspace.tasks(for: projectPath).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return blockedBy.compactMap { id in
            guard let t = all[id], !t.done else { return nil }
            return t.title
        }.sorted()
    }

    private var canStart: Bool {
        original.sessionID.isEmpty && !done && activeBlockerTitles.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Task \(original.id)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())

                if !original.discoveredFrom.isEmpty {
                    Button {
                        workspace.openSessionByID(original.discoveredFrom)
                        onDismiss()
                    } label: {
                        Label("From \(String(original.discoveredFrom.prefix(8)))", systemImage: "sparkle")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help("Open the session that filed this task")
                }

                if !original.sessionID.isEmpty {
                    Button {
                        workspace.openSessionByID(original.sessionID)
                        onDismiss()
                    } label: {
                        Label("Session \(String(original.sessionID.prefix(8)))", systemImage: "bubble.left.and.bubble.right")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }

                Spacer()
                Button("Close", action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Title")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("Task title", text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Details (Markdown)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextEditor(text: $bodyText)
                    .font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 130, maxHeight: 220)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                    )
            }

            HStack(spacing: 16) {
                Toggle("Ready for pickup", isOn: $ready)
                    .disabled(!original.sessionID.isEmpty || done)
                Toggle("Done", isOn: $done)
            }
            .font(.callout)

            if !candidateBlockers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Blocked by")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(candidateBlockers) { candidate in
                                Toggle(isOn: Binding(
                                    get: { blockedBy.contains(candidate.id) },
                                    set: { isOn in
                                        if isOn { blockedBy.insert(candidate.id) }
                                        else { blockedBy.remove(candidate.id) }
                                    }
                                )) {
                                    HStack(spacing: 6) {
                                        Text(candidate.id)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Text(candidate.title)
                                            .font(.caption)
                                            .lineLimit(1)
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                    }
                    .frame(maxHeight: 96)
                }
            }

            Divider()

            HStack {
                Button("Delete", role: .destructive) {
                    workspace.deleteTask(id: original.id, projectPath: projectPath)
                    onDismiss()
                }
                .controlSize(.small)

                Spacer()

                if original.sessionID.isEmpty && !done {
                    Button {
                        let saved = persist()
                        workspace.startTask(saved, projectPath: projectPath)
                        onDismiss()
                    } label: {
                        Label("Start Session", systemImage: "play.fill")
                    }
                    .controlSize(.small)
                    .disabled(!canStart)
                    .help(
                        activeBlockerTitles.isEmpty
                            ? "Start this task in a new worktree session"
                            : "Blocked by: \(activeBlockerTitles.joined(separator: ", "))"
                    )
                }

                Button("Save") {
                    _ = persist()
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 520)
    }

    private func persist() -> PCodeTask {
        // Re-read the latest file on disk so concurrent session bindings or extra fields are preserved.
        var updated = PCodeTaskStore.get(id: original.id, projectPath: projectPath) ?? original
        updated.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.body = bodyText
        updated.ready = ready
        updated.done = done
        updated.blockedBy = Array(blockedBy).sorted()
        workspace.saveTask(updated, projectPath: projectPath)
        return updated
    }
}

// MARK: - Native `/todo` Picker Sheet

struct PCodeTodoPickerSheet: View {
    @ObservedObject var workspace: PCodeWorkspace
    let projectPath: String
    let currentPane: PCodeSessionPane?
    let onDismiss: () -> Void

    @State private var query: String = ""
    @State private var quickTitle: String = ""

    private var allTasks: [PCodeTask] {
        workspace.tasks(for: projectPath)
    }

    private var pendingTasks: [PCodeTask] {
        let base = allTasks.filter { !$0.done && $0.sessionID.isEmpty }
        let ordered = base.filter(\.ready) + base.filter { !$0.ready }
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
                    Label("Open Board", systemImage: "rectangle.3.group")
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
                    Text(query.isEmpty ? "No backlog or ready tasks yet." : "No tasks match \"\(query)\".")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if query.isEmpty {
                        Text("Add one above, press ⌘⇧T anytime, or run `/todo <text>`.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(pendingTasks) { task in
                            let blockers = PCodeTaskBoard.activeBlockers(for: task, in: tasksByID)
                            let isBlocked = !blockers.isEmpty
                            HStack(alignment: .center, spacing: 8) {
                                Circle()
                                    .fill(isBlocked ? Color.orange : (task.ready ? Color.green : Color.secondary.opacity(0.45)))
                                    .frame(width: 7, height: 7)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(task.title)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        if isBlocked {
                                            Text("Blocked")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.orange)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.14), in: Capsule())
                                        } else if task.ready {
                                            Text("Ready")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.green)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.green.opacity(0.14), in: Capsule())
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

                                Button(task.ready ? "Backlog" : "Ready") {
                                    workspace.setTaskReady(!task.ready, id: task.id, projectPath: projectPath)
                                }
                                .controlSize(.mini)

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
        _ = workspace.addTask(title: trimmed, projectPath: projectPath)
        quickTitle = ""
    }
}
