import AppKit
import SwiftUI

/// What the schedule sheet is editing: a new schedule (`schedule` nil) or an existing one.
/// `sessionID` set means its runs send the prompt to that session.
struct PCodeScheduleEditTarget: Identifiable, Equatable {
    let projectPath: String
    let schedule: PCodeSchedule?
    var sessionID: String = ""
    var sessionTitle: String = ""
    var id: String { "\(projectPath)::\(schedule?.id ?? "new")::\(sessionID)" }
}

// MARK: - Sidebar Group

/// The "Scheduled" list inside a sidebar project folder that has scheduled prompts.
struct PCodeSidebarScheduleSection: View {
    @ObservedObject var workspace: PCodeWorkspace
    let projectPath: String
    let now: Date

    @State private var hoveredID: String?

    var body: some View {
        let schedules = workspace.resources.taskBoard.schedules(for: projectPath)
        if !schedules.isEmpty {
            let collapsed = workspace.isScheduleGroupCollapsed(projectPath)
            VStack(alignment: .leading, spacing: 2) {
                // The same quiet footer line as Backlog: a toggle, then an add button trailing.
                HStack(spacing: 5) {
                    Button {
                        workspace.toggleScheduleGroupCollapsed(projectPath)
                    } label: {
                        HStack(spacing: 4) {
                            Text("Scheduled")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(schedules.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 7, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Scheduled, \(schedules.count)")
                    .accessibilityValue(collapsed ? "Collapsed" : "Expanded")

                    Spacer(minLength: 4)

                    Button {
                        workspace.presentNewSchedule(projectPath: projectPath)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Schedule a prompt in this project")
                    .accessibilityLabel("New Schedule")
                }
                .padding(.leading, PCodeSidebarLayout.rowTitleInset)
                .padding(.trailing, 8)
                .padding(.top, 4)
                .padding(.bottom, 2)

                if !collapsed {
                    ForEach(schedules) { schedule in
                        row(schedule)
                    }
                }
            }
        }
    }

    @ViewBuilder private func row(_ schedule: PCodeSchedule) -> some View {
        let isHovered = hoveredID == schedule.id
        let label = PCodeScheduleStore.nextRunLabel(schedule, now: now)
        Button {
            workspace.presentSchedule(schedule, projectPath: projectPath)
        } label: {
            HStack(spacing: PCodeSidebarLayout.rowStatusGap) {
                statusMark(schedule)
                    .frame(width: PCodeSidebarLayout.rowStatusSlot, height: PCodeSidebarLayout.rowStatusSlot)
                Text(schedule.title)
                    .font(.system(size: 12))
                    .foregroundStyle(isHovered ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !label.isEmpty {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(Color.secondary.opacity(0.78))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.leading, PCodeSidebarLayout.rowPadding)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .opacity(schedule.enabled ? 1 : 0.55)
            .background(
                isHovered ? Color.primary.opacity(0.06) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PCodeSidebarRowButtonStyle())
        .focusable(false)
        .onHover { hovering in
            if hovering { hoveredID = schedule.id } else if hoveredID == schedule.id { hoveredID = nil }
        }
        .onDisappear {
            if hoveredID == schedule.id { hoveredID = nil }
        }
        .help(PCodeScheduleStore.detail(schedule, now: now))
        .accessibilityLabel("Schedule: \(schedule.title)")
        .accessibilityValue(Self.accessibilityState(schedule, label: label))
        .contextMenu { menu(schedule) }
    }

    static func accessibilityState(_ schedule: PCodeSchedule, label: String) -> String {
        var parts = [label]
        switch schedule.runState {
        case .running: parts.append("running now")
        case .problem(let detail): parts.append("last run failed: \(detail)")
        case .completed, .none: break
        }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// The last run in the row's status slot: the usual activity mark while it runs, the
    /// warning colour when it failed, a quiet mark otherwise.
    @ViewBuilder private func statusMark(_ schedule: PCodeSchedule) -> some View {
        switch schedule.runState {
        case .running:
            PCodeActivityIndicator(activity: .running)
        case .problem(let detail):
            Circle().fill(Color.orange).frame(width: 6, height: 6)
                .help(detail)
        case .completed:
            Circle().fill(Color.green.opacity(0.75)).frame(width: 6, height: 6)
                .help("The last run completed")
        case .none:
            Image(systemName: "clock")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private func menu(_ schedule: PCodeSchedule) -> some View {
        if schedule.isWorkWake {
            Button("Open Session") {
                workspace.presentSchedule(schedule, projectPath: projectPath)
            }
        } else {
            promptActions(schedule)
        }
        Divider()
        Button("Delete", role: .destructive) {
            workspace.confirmDeleteSchedule(schedule, projectPath: projectPath)
        }
    }

    @ViewBuilder private func promptActions(_ schedule: PCodeSchedule) -> some View {
        Button("Run Now") {
            workspace.scheduleAction("run", schedule: schedule, projectPath: projectPath)
        }
        .disabled(schedule.runState == .running)
        Button("Edit…") {
            workspace.presentSchedule(schedule, projectPath: projectPath)
        }
        if schedule.enabled {
            Button("Pause") {
                workspace.scheduleAction("pause", schedule: schedule, projectPath: projectPath)
            }
        } else if !schedule.hasEnded(now: now) {
            Button("Resume") {
                workspace.scheduleAction("resume", schedule: schedule, projectPath: projectPath)
            }
        }
        let last = schedule.lastSessionID
        if !last.isEmpty, workspace.savedSession(last) != nil || workspace.panes.contains(where: { $0.sessionID == last }) {
            Button("Open Last Run") {
                workspace.openSessionByID(last)
            }
        }
    }
}

// MARK: - Add / Edit Sheet

/// Add or edit a scheduled prompt. It composes the canonical rule text and hands everything
/// to `pcode schedules add|update`; a refusal (too frequent, already past) is shown here.
struct PCodeScheduleSheet: View {
    @ObservedObject var workspace: PCodeWorkspace
    let target: PCodeScheduleEditTarget
    let onDismiss: () -> Void

    @State private var draft: PCodeScheduleDraft
    private let initial: PCodeScheduleDraft
    @State private var showAdvanced: Bool
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var promptFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let labelWidth: CGFloat = 64

    init(workspace: PCodeWorkspace, target: PCodeScheduleEditTarget, onDismiss: @escaping () -> Void) {
        self.workspace = workspace
        self.target = target
        self.onDismiss = onDismiss
        let draft = target.schedule.map { PCodeScheduleDraft($0) } ?? PCodeScheduleDraft(sessionID: target.sessionID)
        initial = draft
        _draft = State(initialValue: draft)
        _showAdvanced = State(initialValue: draft.maxMinutes != PCodeScheduleStore.defaultMaxMinutes)
    }

    private var isNew: Bool { target.schedule == nil }
    private var sendsToSession: Bool { !target.sessionID.isEmpty }
    private var projectName: String {
        let name = (target.projectPath as NSString).lastPathComponent
        return name.isEmpty ? target.projectPath : name
    }

    /// The zone the rule's times are in, named when it is not this Mac's.
    private var foreignZone: String? {
        guard let zone = target.schedule?.timezone, !zone.isEmpty, zone != TimeZone.current.identifier else {
            return nil
        }
        return zone
    }

    private var wallClock: Binding<Date> {
        Binding(get: { draft.rule.wallClock() }, set: { draft.rule.setWallClock($0) })
    }

    private var endDate: Binding<Date> {
        Binding(
            get: { draft.expires.flatMap { PCodeScheduleDraft.date(forDay: $0) } ?? Date() },
            set: { draft.expires = PCodeScheduleDraft.dayText($0, zone: .current) }
        )
    }

    private var hasEndDate: Binding<Bool> {
        Binding(
            get: { draft.expires != nil },
            set: { on in
                let inAMonth = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
                draft.expires = on ? PCodeScheduleDraft.dayText(inAMonth, zone: .current) : nil
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            TextField(isNew ? "Title (optional)" : "Title", text: $draft.title)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityLabel("Title")

            VStack(alignment: .leading, spacing: 4) {
                Text("Prompt")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $draft.prompt)
                    .font(.system(size: 12.5))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 96, maxHeight: 180)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    .focused($promptFocused)
                    .accessibilityLabel("Prompt")
            }

            Divider()

            repeatControls

            Divider()

            options

            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Could not save: \(failure)")
            }

            Divider()

            footer
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            DispatchQueue.main.async { promptFocused = draft.prompt.isEmpty }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .foregroundStyle(Color.accentColor)
            Text(isNew ? "New Schedule" : "Edit Schedule")
                .font(.headline)
            Spacer()
            if sendsToSession {
                Label(target.sessionTitle.isEmpty ? String(target.sessionID.prefix(8)) : target.sessionTitle,
                      systemImage: "arrow.turn.down.right")
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .frame(maxWidth: 240, alignment: .trailing)
                    .help("Each run sends the prompt to this session")
            } else {
                Text(projectName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .help("Each run starts a new session in \(target.projectPath)")
            }
        }
    }

    private func labeled<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: Self.labelWidth, alignment: .trailing)
            content()
            Spacer(minLength: 0)
        }
    }

    private var repeatControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            labeled("Repeat") {
                Picker("Repeat", selection: $draft.rule.kind) {
                    ForEach(PCodeScheduleRule.Kind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 300, alignment: .leading)
            }

            switch draft.rule.kind {
            case .once:
                labeled("At") {
                    DatePicker("Date and time", selection: wallClock, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
            case .every:
                labeled("Every") {
                    TextField("Interval", value: $draft.rule.count, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 52)
                        .multilineTextAlignment(.trailing)
                    Stepper("Interval", value: $draft.rule.count, in: 1...999)
                        .labelsHidden()
                    Picker("Unit", selection: $draft.rule.unit) {
                        ForEach(PCodeScheduleRule.Unit.allCases) { unit in
                            Text(unit.label).tag(unit)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            case .daily:
                labeled("At") { timePicker }
            case .weekly:
                labeled("On") {
                    HStack(spacing: 4) {
                        ForEach(0..<7, id: \.self) { day in
                            dayToggle(day)
                        }
                    }
                }
                labeled("At") { timePicker }
            }

            if let zone = foreignZone, draft.rule.kind != .every {
                labeled("") {
                    Text("Times are in \(zone).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var timePicker: some View {
        DatePicker("Time", selection: wallClock, displayedComponents: .hourAndMinute)
            .labelsHidden()
    }

    private func dayToggle(_ day: Int) -> some View {
        let on = draft.rule.days.contains(day)
        return Button {
            if on { draft.rule.days.remove(day) } else { draft.rule.days.insert(day) }
        } label: {
            Text(PCodeScheduleRule.dayLabels[day])
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(on ? Color.white : Color.secondary)
                .frame(width: 36, height: 22)
                .background(
                    on ? Color.accentColor : Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PCodeScheduleRule.dayLabels[day])
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !sendsToSession {
                labeled("Model") {
                    HStack(spacing: 8) {
                        PCodeTaskModelPill(model: $draft.model, projectPath: target.projectPath)
                        PCodeTaskEffortPill(effort: $draft.effort, model: draft.model, projectPath: target.projectPath)
                    }
                }
                labeled("Runs in") {
                    Toggle("A new git worktree for each run", isOn: $draft.worktree)
                        .toggleStyle(.checkbox)
                }
            }
            labeled(sendsToSession ? "Shell" : "") {
                Toggle("Force the shell sandbox on", isOn: $draft.sandbox)
                    .toggleStyle(.checkbox)
            }
            labeled("Ends") {
                Toggle(isOn: hasEndDate) {
                    if draft.expires == nil {
                        Text("Never")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("On")
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel("End date")
                if draft.expires != nil {
                    DatePicker("End date", selection: endDate, displayedComponents: .date)
                        .labelsHidden()
                }
            }

            Button {
                withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) { showAdvanced.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showAdvanced ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("Advanced")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showAdvanced {
                labeled("Limit") {
                    TextField("Minutes", value: $draft.maxMinutes, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 52)
                        .multilineTextAlignment(.trailing)
                    Text("minutes per run (0 for no limit)")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size: 12.5))
    }

    private var footer: some View {
        let validationProblem = draft.problem(requiresTitle: !isNew)
        return HStack(spacing: 10) {
            if let schedule = target.schedule {
                Button("Delete", role: .destructive) {
                    workspace.confirmDeleteSchedule(schedule, projectPath: target.projectPath)
                }
                .disabled(saving)
            }
            Spacer()
            if saving {
                ProgressView()
                    .controlSize(.small)
            } else if let problem = validationProblem, failure == nil {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("Cancel") { onDismiss() }
                .keyboardShortcut(.cancelAction)
            Button(isNew ? "Add Schedule" : "Save") { save() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(saving || validationProblem != nil || (!isNew && !draft.hasChanges(from: initial)))
        }
    }

    private func save() {
        guard !saving, draft.problem(requiresTitle: !isNew) == nil else { return }
        var sending = draft
        sending.maxMinutes = max(0, sending.maxMinutes)
        let arguments = PCodeScheduleStore.saveArguments(
            sending, editing: target.schedule.map { ($0, initial) }, projectPath: target.projectPath)
        saving = true
        failure = nil
        workspace.resources.taskBoard.runScheduleCommand(arguments, projectPath: target.projectPath) { status, output in
            saving = false
            if status == 0 {
                onDismiss()
            } else {
                failure = PCodeScheduleStore.failureReason(output)
            }
        }
    }
}
