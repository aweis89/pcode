import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SwipeActions<Actions: View>: ViewModifier {
    @ViewBuilder var actions: () -> Actions
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!open)
            .overlay(alignment: .trailing) {
                if open {
                    HStack(spacing: 8) {
                        Button { SwipeRegion.dismiss() } label: { Image(systemName: "xmark") }.help("Dismiss")
                        Spacer(minLength: 0)
                        actions()
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 10)
                    .frame(maxHeight: .infinity)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                    .transition(.move(edge: .trailing))
                }
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: open)
            .background(SwipeMarker(kind: .inbox, setOpen: { open = $0 }))
    }
}

// MARK: - Project completion settings

extension Notification.Name {
    static let pcodeCompletionPolicyChanged = Notification.Name("pcodeCompletionPolicyChanged")
}

struct CompletionPolicy: Codable, Equatable, Sendable {
    enum Requirement: String, Codable, Sendable {
        case committed, pushed, pr, merged, manual
    }

    var requirement: Requirement = .merged
    var baseline: String = ""
    var requirePush: Bool = false
    var requireCI: Bool = false
    var readOnly: Bool = true
    // Optional so projects saved before review holds keep their existing gates.
    var review: ReviewMode?
    var overrides: [String: ReviewMode]?
    // Public logins only. The host receives this entire policy.
    var botLogin: String?
    var humanLogin: String?

    func mode(for id: String) -> ReviewMode {
        overrides?[id] ?? review ?? .automatic
    }

    /// Only the project gates and this session's mode affect its reviewed work.
    func effective(for id: String) -> Self {
        var policy = self
        policy.review = mode(for: id)
        policy.overrides = nil
        return policy
    }

    private static func key(for project: String) -> String {
        "pcode.completionPolicy.\(project)"
    }

    private static let cache = SnapshotCache<Data, CompletionPolicy>(limit: 64)

    static func load(project: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey: key(for: project)) else { return Self() }
        return cache.value(project, version: data) { try? JSONDecoder().decode(Self.self, from: data) } ?? Self()
    }

    func save(project: String) throws {
        guard !project.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        guard validReviewLogins else { throw GitHubHumanError.invalidInput }
        let data = try JSONEncoder().encode(self)
        // The host reads this projection on each turn and at automatic exit.
        // Don't tell the UI a hold is active if it never reached the host.
        let directory = TaskStore.projectDirectory(for: project)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(".review-policy.json"), options: .atomic)
        UserDefaults.standard.set(data, forKey: Self.key(for: project))
        NotificationCenter.default.post(name: .pcodeCompletionPolicyChanged, object: project)
    }
}

struct CompletionSettings: View {
    let project: String
    @Environment(\.dismiss) private var dismiss
    @State private var policy: CompletionPolicy
    @State private var saveError: String?
    @State private var managingCredential = false

    init(project: String) {
        self.project = project
        _policy = State(initialValue: .load(project: project))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review & completion").font(.headline)
            Picker("Delivery", selection: Binding(
                get: { policy.review ?? .automatic }, set: { policy.review = $0 }
            )) {
                ForEach(ReviewMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            switch policy.review ?? .automatic {
            case .automatic:
                Text("Let sessions finish. Verified results go straight to Done. This setting never merges on your behalf.")
                    .font(.callout).foregroundStyle(.secondary)
            case .local:
                Text("Ask the session to stop after committing in its worktree. Review the diff before merging locally.")
                    .font(.callout).foregroundStyle(.secondary)
            case .pullRequest:
                Text("Ask the session to stop at a GitHub PR. Merge only when the exact head and repository rules allow it.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            Picker("Automatic target", selection: $policy.requirement) {
                Text("Committed").tag(CompletionPolicy.Requirement.committed)
                Text("Pushed").tag(CompletionPolicy.Requirement.pushed)
                Text("PR opened").tag(CompletionPolicy.Requirement.pr)
                Text("Merged").tag(CompletionPolicy.Requirement.merged)
                Text("Manual").tag(CompletionPolicy.Requirement.manual)
            }
            if policy.requirement == .manual && (policy.review ?? .automatic) == .automatic {
                Text("Cards stay in Inbox until you mark them done or finish their worktree.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                if policy.requirement == .merged || policy.requirement == .pr || (policy.review ?? .automatic) != .automatic {
                    TextField("Baseline branch (auto-detect)", text: $policy.baseline)
                }
                if policy.requirement != .pushed {
                    Toggle("Require push to origin", isOn: $policy.requirePush)
                }
                Toggle("Require passing CI", isOn: $policy.requireCI)
                Toggle("Auto-complete read-only sessions", isOn: $policy.readOnly)
            }
            Text("Applies to open work in \((project as NSString).lastPathComponent). Session overrides take precedence. Agent instructions update on the next turn.")
                .font(.caption).foregroundStyle(.secondary)
            if policy.review == .local && policy.requirement == .pr {
                Text("Local review cannot open a PR. Choose a different target or review GitHub PRs instead.")
                    .font(.callout).foregroundStyle(.pcodeAttention)
            }
            Divider()
            DisclosureGroup("GitHub identities (optional)") {
                HumanReviewSettings(policy: $policy, busy: $managingCredential)
            }
            if let saveError { Text(saveError).font(.caption).foregroundStyle(.pcodeError) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.disabled(managingCredential)
                Button("Save") {
                    policy.baseline = policy.baseline.trimmingCharacters(in: .whitespacesAndNewlines)
                    do {
                        policy.overrides = CompletionPolicy.load(project: project).overrides
                        try policy.save(project: project)
                        dismiss()
                    } catch { saveError = error.localizedDescription }
                }
                .disabled(managingCredential || !policy.validReviewLogins || (policy.review == .local && policy.requirement == .pr))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
        .interactiveDismissDisabled(managingCredential)
    }
}

// MARK: - Main Kanban Board View Mode

/// Per-presentation search. Typing only filters the board, not the workspace.
final class BoardFilter: ObservableObject {
    @Published var search = ""

    func filteredColumns(_ raw: [TaskColumn: [BoardCard]]) -> [TaskColumn: [BoardCard]] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return raw }
        return raw.mapValues { cards in
            cards.filter { card in
                card.title.lowercased().contains(q)
                    || (card.task?.id.lowercased().contains(q) ?? false)
                    || (card.worktreeName?.lowercased().contains(q) ?? false)
                    || (card.task?.body.lowercased().contains(q) ?? false)
                    || (card.task?.jira?.description.lowercased().contains(q) ?? false)
                    || (card.task?.jira?.key.lowercased().contains(q) ?? false)
                    || card.trackedWork.contains { $0.matches(q) }
                    // A phrase can span Markdown markers. Format previews only for
                    // search and Backlog display, never for background Inbox checks.
                    || (card.task?.bodyPreview?.lowercased().contains(q) ?? false)
            }
        }
    }
}

/// Full Kanban board view mode inside the main Pcode.app window (`⌥⌘B`).
///
/// Four columns:
/// - Manual: `Backlog` (backed directly by local task files).
/// - Automatic: `Running`, `Inbox`, and `Done` (derived live from session state).
struct BoardView: View {
    @ObservedObject var filter: BoardFilter
    /// Not observed: the selection's ring and the lanes listen for themselves.
    let keyboard: BoardKeyboard
    @ObservedObject var workspace: Workspace
    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    @State private var showingCompletionSettings = false
    @State private var showingJiraPicker = false
    @State private var dropTargetColumn: TaskColumn?
    @State private var headerWidth: CGFloat = 0
    /// The lane shown when only one fits; nil follows `BoardLaneLayout.defaultLane`.
    @State private var selectedLane: TaskColumn?
    /// A lane to scroll into view (status pill clicks) when lanes scroll horizontally.
    @State private var laneScrollRequest: TaskColumn?
    @FocusState private var filtering: Bool

    private var activeProjectPath: String {
        workspace.effectiveBoardProjectPath
    }

    private var projectChoices: [(name: String, path: String, pendingCount: Int)] {
        var seen = Set<String>()
        var result: [(String, String, Int)] = []
        let add: (String) -> Void = { raw in
            let norm = Paths.normalize(raw)
            guard !norm.isEmpty, seen.insert(norm).inserted else { return }
            let name = norm == Paths.normalize(NSHomeDirectory())
                ? "~"
                : ((norm as NSString).lastPathComponent.isEmpty ? norm : (norm as NSString).lastPathComponent)
            let pending = workspace.resources.taskBoard.tasks(for: norm).filter { !$0.done && $0.sessionID.isEmpty }.count
            result.append((name, norm, pending))
        }
        for group in workspace.sidebarList.projectGroups {
            add(group.path)
        }
        if !activeProjectPath.isEmpty {
            add(activeProjectPath)
        }
        return result
    }

    private var cardBackground: Color {
        let base = NSColor(surfaceColors.background)
        let tint: NSColor = base.isLightColor ? .white : .white
        let fraction: CGFloat = base.isLightColor ? 0.65 : 0.055
        return Color(nsColor: base.blended(withFraction: fraction, of: tint) ?? base)
    }

    private var columnBackground: Color {
        let base = NSColor(surfaceColors.background)
        let tint: NSColor = base.isLightColor ? .black : .white
        let fraction: CGFloat = base.isLightColor ? 0.03 : 0.032
        return Color(nsColor: base.blended(withFraction: fraction, of: tint) ?? base)
    }

    var body: some View {
        let allColumns = workspace.boardColumns(for: activeProjectPath)
        let columns = filter.filteredColumns(allColumns)

        VStack(spacing: 0) {
            // Running/needs-you counts describe the board, not just the cards the filter shows.
            boardHeader(columns: allColumns)
            Divider()
                .overlay(surfaceColors.divider)

            if activeProjectPath.isEmpty {
                emptyNoProject
            } else {
                GeometryReader { proxy in
                    let layout = BoardLaneLayout.plan(
                        width: proxy.size.width,
                        counts: columns.mapValues(\.count),
                        selected: selectedLane
                    )
                    switch layout.mode {
                    case .single(let lane):
                        singleLaneBoard(lane: lane, columns: columns, layout: layout)
                    case .lanes:
                        laneBoard(columns: columns, layout: layout, height: proxy.size.height)
                    }
                }
                BoardKeyLine()
            }
        }
        .background {
            BoardKeyView(
                workspace: workspace, keyboard: keyboard, active: workspace.spaceLayout.focused == .board)
        }
        .onChange(of: Workspace.boardLanes(columns), initial: true) { _, lanes in
            keyboard.cardsChanged(to: lanes, project: activeProjectPath)
        }
        .onReceive(keyboard.$filterRequest.dropFirst()) { _ in filtering = true }
        // The selection can move into a lane that is off screen, or not the one shown.
        .onReceive(keyboard.$selectedID.dropFirst()) { _ in
            DispatchQueue.main.async { if let column = keyboard.column { focusLane(column) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceColors.background, ignoresSafeAreaEdges: [])
        .sheet(isPresented: $showingJiraPicker) {
            JiraPicker(
                projectPath: activeProjectPath,
                onImported: { workspace.resources.taskBoard.reloadTasks(projectPath: activeProjectPath) },
                onDismiss: { showingJiraPicker = false }
            )
            .id(activeProjectPath)
        }
        .onAppear { refreshCompletion() }
        .onChange(of: activeProjectPath) { refreshCompletion() }
    }

    private func refreshCompletion() {
        guard !activeProjectPath.isEmpty else { return }
        workspace.refreshBoardCompletion(project: activeProjectPath)
    }

    private var compactActionLabels: Bool {
        headerWidth > 0 && headerWidth < 520
    }

    /// Below this the New Task label goes icon-only (still labelled for VoiceOver) so the
    /// button never clips off a split-view board.
    private var iconOnlyNewTask: Bool {
        headerWidth > 0 && headerWidth < 400
    }

    private func boardHeader(columns: [TaskColumn: [BoardCard]]) -> some View {
        let runningCount = columns[.running]?.count ?? 0
        let needsYouCount = columns[.needsYou]?.count ?? 0

        return BoardHeaderLayout(horizontalSpacing: 12, verticalSpacing: 8) {
            boardHeaderIdentity(runningCount: runningCount, needsYouCount: needsYouCount)
            boardHeaderControls
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width + 32 } action: { width in
            if abs(headerWidth - width) > 0.5 {
                headerWidth = width
            }
        }
        .paneControlsCorner(workspace, .board)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .paneHandleBackground(workspace, .board)
    }

    private func boardHeaderIdentity(runningCount: Int, needsYouCount: Int) -> some View {
        BoardHeaderLayout(
            horizontalSpacing: 10,
            verticalSpacing: 6,
            alignTrailingToTrailingEdge: false
        ) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.split.3x1")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Board")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .layoutPriority(2)
                .allowsHitTesting(false) // The header's pane handle takes them.

                if !projectChoices.isEmpty {
                    Menu {
                        ForEach(projectChoices, id: \.path) { item in
                            Button {
                                workspace.openBoard(for: item.path)
                            } label: {
                                if item.pendingCount > 0 {
                                    Text("\(item.name) (\(item.pendingCount))")
                                } else {
                                    Text(item.name)
                                }
                            }
                        }
                    } label: {
                        Label {
                            Text(projectDisplayName(activeProjectPath))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 200, alignment: .leading)
                        } icon: {
                            Image(systemName: "folder")
                        }
                        .font(.system(size: 12.5, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .layoutPriority(1)
                }
            }

            if runningCount > 0 || needsYouCount > 0 {
                HStack(spacing: 6) {
                    if runningCount > 0 {
                        statusSummaryPill(text: "\(runningCount) running", color: .pcodeRunning, lane: .running)
                    }
                    if needsYouCount > 0 {
                        statusSummaryPill(text: "\(needsYouCount) in Inbox", color: .pcodeAttention, lane: .needsYou)
                    }
                }
                .fixedSize()
            }
        }
    }

    private var boardHeaderControls: some View {
        HStack(spacing: 0) {
            boardSearchField
            Spacer(minLength: 8)
            boardActionButtons
        }
    }

    private var boardSearchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            ZStack(alignment: .leading) {
                if filter.search.isEmpty {
                    Text("Filter cards…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
                TextField("", text: $filter.search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($filtering)
                    // Done typing: on to the cards that are left.
                    .onSubmit(leaveFilter)
                    .onKeyPress(.downArrow) {
                        leaveFilter()
                        return .handled
                    }
                    .onExitCommand {
                        filter.search = ""
                        leaveFilter()
                    }
            }
            .frame(minWidth: 64, idealWidth: 140, maxWidth: 220)
            if !filter.search.isEmpty {
                Button {
                    filter.search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        .background(BoardFilterAnchor(keyboard: keyboard))
    }

    private var boardActionButtons: some View {
        let compact = compactActionLabels
        return HStack(spacing: 6) {
            Button {
                showingCompletionSettings = true
            } label: {
                Label("Project completion settings", systemImage: "slider.horizontal.3")
                    .labelStyle(.iconOnly)
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(activeProjectPath.isEmpty)
            .help("Choose when cards move to Done for this project")
            .popover(isPresented: $showingCompletionSettings) {
                CompletionSettings(project: activeProjectPath)
                    .id(activeProjectPath)
            }

            Button {
                workspace.summarizeInbox(
                    projectName: projectDisplayName(activeProjectPath),
                    projectPath: activeProjectPath
                )
            } label: {
                if compact {
                    Label("Summarize Inbox", systemImage: Conductor.summarizeInboxSystemImage)
                        .labelStyle(.iconOnly)
                } else {
                    Label("Summarize Inbox", systemImage: Conductor.summarizeInboxSystemImage)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(activeProjectPath.isEmpty || workspace.isConductorRunning)
            .help("Ask Conductor to inspect Inbox sessions and report what is done vs needs you")

            Menu {
                Button("Jira…") { showingJiraPicker = true }
            } label: {
                if compact {
                    Label("Import", systemImage: "square.and.arrow.down")
                        .labelStyle(.iconOnly)
                } else {
                    Label("Import", systemImage: "square.and.arrow.down")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(activeProjectPath.isEmpty)
            .help("Import tasks from Jira")

            Button {
                workspace.openQuickAddTask(for: activeProjectPath)
            } label: {
                if iconOnlyNewTask {
                    Label("New Task", systemImage: "plus")
                        .labelStyle(.iconOnly)
                } else {
                    Label("New Task", systemImage: "plus")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.borderedProminent)
            .layoutPriority(1)
            .controlSize(.small)
            .fixedSize()
            .help(ShortcutAction.quickAddTask.help("Add a task to Backlog"))
        }
    }

    /// A header count that jumps to its lane (selects it on a one-lane board, scrolls to it
    /// when lanes scroll).
    private func statusSummaryPill(text: String, color: Color, lane: TaskColumn) -> some View {
        Button {
            focusLane(lane)
        } label: {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(text)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(1)
            }
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Show \(lane.title)")
        .accessibilityHint("Shows the \(lane.title) lane")
    }

    private func boardColumn(column: TaskColumn, cards: [BoardCard], width: CGFloat) -> some View {
        let isTargeted = dropTargetColumn == column
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(columnAccent(column))
                    .frame(width: 7, height: 7)
                Text(column.title)
                    .font(.system(size: 12, weight: .semibold))
                Text("\(cards.count)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                Spacer()
                if column == .backlog {
                    Button {
                        workspace.openQuickAddTask(for: activeProjectPath)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New Task")
                    .help(ShortcutAction.quickAddTask.help("Quick add task to Backlog"))
                } else if column == .needsYou && !cards.isEmpty {
                    Button {
                        workspace.summarizeInbox(
                            projectName: projectDisplayName(activeProjectPath),
                            projectPath: activeProjectPath
                        )
                    } label: {
                        Image(systemName: Conductor.summarizeInboxSystemImage)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Summarize Inbox")
                    .disabled(workspace.isConductorRunning)
                    .help("Ask Conductor to summarize Inbox and check what is actually done")
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)

            ScrollViewReader { scroller in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if cards.isEmpty {
                        Text(emptyColumnHint(column))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 14)
                    } else {
                        ForEach(cards) { card in
                            BoardCardView(
                                workspace: workspace,
                                projectPath: activeProjectPath,
                                card: card,
                                review: card.sessionID.flatMap { workspace.reviewItems[$0]?.snapshot },
                                canRetry: workspace.canRetryBoardCard(card),
                                sourceTitle: card.task.flatMap { workspace.sessionTitle(forID: $0.discoveredFrom) },
                                background: cardBackground,
                                dividerColor: surfaceColors.divider
                            )
                            .overlay { BoardSelectionRing(keyboard: keyboard, cardID: card.id) }
                            .id(card.id)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
            .onReceive(keyboard.$selectedID.dropFirst()) { id in
                guard let id, cards.contains(where: { $0.id == id }) else { return }
                scroller.scrollTo(id)
            }
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(columnBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    isTargeted ? Color.accentColor.opacity(0.85) : surfaceColors.divider.opacity(0.6),
                    lineWidth: isTargeted ? 1.5 : 1
                )
        )
        .modifier(laneDropTarget(column))
    }

    // MARK: Responsive lanes

    /// Every lane side by side (wide), or only the meaningful ones at full width with empty
    /// lanes folded into narrow strips that still take drops (medium).
    private func laneBoard(
        columns: [TaskColumn: [BoardCard]],
        layout: BoardLaneLayout,
        height: CGFloat
    ) -> some View {
        ScrollViewReader { scroller in
            ScrollView(layout.needsScroll ? .horizontal : [], showsIndicators: true) {
                HStack(alignment: .top, spacing: BoardLaneLayout.spacing) {
                    ForEach(TaskColumn.allCases) { column in
                        Group {
                            if layout.collapsed.contains(column) {
                                collapsedColumn(column: column)
                            } else {
                                boardColumn(
                                    column: column,
                                    cards: columns[column] ?? [],
                                    width: layout.columnWidth
                                )
                            }
                        }
                        .id(column)
                    }
                }
                .padding(BoardLaneLayout.padding)
                .frame(minHeight: height, alignment: .top)
            }
            // Also consume a request made while the single-lane selector was mounted.
            .onChange(of: laneScrollRequest, initial: true) {
                guard let lane = laneScrollRequest else { return }
                laneScrollRequest = nil
                guard layout.needsScroll else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    scroller.scrollTo(lane, anchor: .leading)
                }
            }
        }
    }

    /// One full-width lane under a status selector, for widths where two lanes can't fit.
    private func singleLaneBoard(
        lane: TaskColumn,
        columns: [TaskColumn: [BoardCard]],
        layout: BoardLaneLayout
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            laneSelector(selected: lane, columns: columns)
            boardColumn(column: lane, cards: columns[lane] ?? [], width: layout.columnWidth)
        }
        .padding(BoardLaneLayout.padding)
    }

    /// Status selector with per-lane counts. Each segment is also a drop target, so a card can
    /// still be dragged to Running or Done while only Backlog is on screen.
    private func laneSelector(
        selected: TaskColumn,
        columns: [TaskColumn: [BoardCard]]
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            laneSelectorRow(selected: selected, columns: columns, showAllTitles: true)
            laneSelectorRow(selected: selected, columns: columns, showAllTitles: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Board lane")
    }

    private func laneSelectorRow(
        selected: TaskColumn,
        columns: [TaskColumn: [BoardCard]],
        showAllTitles: Bool
    ) -> some View {
        HStack(spacing: 4) {
            ForEach(TaskColumn.allCases) { column in
                let count = columns[column]?.count ?? 0
                let isSelected = column == selected
                let isTargeted = dropTargetColumn == column
                Button {
                    selectedLane = column
                } label: {
                    HStack(spacing: 4) {
                        // Prefer four readable lane names to four dots. Even the fallback
                        // distinguishes unselected lanes without relying on color alone.
                        if showAllTitles || isSelected {
                            Text(column.title)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                        } else {
                            Image(systemName: column.laneSymbol)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(columnAccent(column))
                        }
                        Text("\(count)")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(isSelected ? .primary : .secondary)
                    }
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .frame(minHeight: 24)
                    .frame(maxWidth: .infinity)
                    .background(
                        isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isTargeted ? Color.accentColor.opacity(0.85) : .clear, lineWidth: 1.5)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(BoardLaneLayout.accessibilityLabel(column, count: count, filtering: isFiltering))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help("Show \(column.title)")
                .modifier(laneDropTarget(column))
            }
        }
    }

    /// An empty lane at medium widths: a narrow labelled strip that keeps its drop behavior.
    private func collapsedColumn(column: TaskColumn) -> some View {
        let isTargeted = dropTargetColumn == column
        return VStack(spacing: 8) {
            Circle()
                .fill(columnAccent(column))
                .frame(width: 7, height: 7)
            Text("0")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(column.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
                .rotationEffect(.degrees(90))
                .frame(width: 20, height: 70)
            Spacer(minLength: 0)
        }
        .padding(.top, 12)
        .frame(width: BoardLaneLayout.collapsedWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(columnBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    isTargeted ? Color.accentColor.opacity(0.85) : surfaceColors.divider.opacity(0.6),
                    lineWidth: isTargeted ? 1.5 : 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .help(isFiltering
            ? "\(column.title): no cards match the filter."
            : "\(column.title) is empty. \(emptyColumnHint(column))")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(BoardLaneLayout.accessibilityLabel(column, count: 0, filtering: isFiltering))
        .modifier(laneDropTarget(column))
    }

    private func laneDropTarget(_ column: TaskColumn) -> BoardLaneDropTarget {
        let enabled = BoardLaneDropTarget.acceptsDrop(on: column)
        return BoardLaneDropTarget(
            enabled: enabled,
            isTargeted: Binding(
                get: { enabled && dropTargetColumn == column },
                set: { targeted in
                    guard enabled else {
                        if dropTargetColumn == column { dropTargetColumn = nil }
                        return
                    }
                    if targeted { dropTargetColumn = column }
                    else if dropTargetColumn == column { dropTargetColumn = nil }
                }
            ),
            onDrop: { handleDrop($0, onto: column) }
        )
    }

    private func leaveFilter() {
        filtering = false
        keyboard.takeFocus()
        if keyboard.selectedID == nil { workspace.moveBoardSelection(.down) }
    }

    /// Brings `lane` into view: selects it when one lane shows, else scrolls to it.
    private func focusLane(_ lane: TaskColumn) {
        selectedLane = lane
        laneScrollRequest = lane
    }

    private func handleDrop(_ providers: [NSItemProvider], onto column: TaskColumn) -> Bool {
        // Only reopening (to Backlog), starting (to Running), and marking Done are valid drops.
        guard BoardLaneDropTarget.acceptsDrop(on: column) else { return false }
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
            return false
        }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? String, raw.hasPrefix("task:") else { return }
            let taskID = String(raw.dropFirst("task:".count))
            DispatchQueue.main.async {
                workspace.moveTask(id: taskID, projectPath: activeProjectPath, to: column)
            }
        }
        return true
    }

    private func columnAccent(_ column: TaskColumn) -> Color {
        switch column {
        case .backlog: return .secondary
        case .running: return .pcodeRunning
        case .needsYou: return .pcodeAttention
        case .done: return .pcodeSuccess
        }
    }

    private func emptyColumnHint(_ column: TaskColumn) -> String {
        Self.emptyColumnHint(column, filtering: isFiltering)
    }

    private var isFiltering: Bool {
        !filter.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A lane emptied by the card filter says so instead of suggesting there is no work.
    static func emptyColumnHint(_ column: TaskColumn, filtering: Bool) -> String {
        if filtering { return "No matching cards." }
        switch column {
        case .backlog: return "Drop ideas here with " + (ShortcutAction.quickAddTask.hint.map { "\($0) or " } ?? "") + "/todo."
        case .running: return "Drag a Backlog card here to start."
        case .needsYou: return "Nothing waiting on you."
        case .done: return "Completed work lands here."
        }
    }

    private var emptyNoProject: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("Open a project folder to use the task board.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Open Project…") {
                workspace.openDirectoryPicker()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func projectDisplayName(_ path: String) -> String {
        if path == Paths.normalize(NSHomeDirectory()) { return "~" }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }
}

// MARK: - Board Card

private struct BoardCardView: View {
    /// Not observed: the board redraws with the workspace and hands each card what it shows.
    let workspace: Workspace
    let projectPath: String
    let card: BoardCard
    let review: WorkSnapshot?
    let canRetry: Bool
    /// The name of the session that filed the card's task.
    let sourceTitle: String?
    let background: Color
    let dividerColor: Color

    @State private var hovered = false
    @State private var showingOutcomes = false

    /// A connection can drop without the board redrawing, so hovering the card asks again.
    private var offersRetry: Bool { canRetry || workspace.canRetryBoardCard(card) }

    private var work: WorkSnapshot? {
        guard card.session?.canAutoComplete == true, !card.isBlocked else { return nil }
        return review
    }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                leadingIndicator
                    .padding(.top, 3)

                Text(card.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !card.trackedWork.isEmpty { trackedSummary }

            if let work, work.showsChange {
                Button {
                    workspace.showReview(sessionID: work.sessionID)
                } label: {
                    Label(work.reason, systemImage: work.status.symbol)
                        .font(.system(size: 11)).lineLimit(2)
                        .foregroundStyle(work.status.tint)
                }.buttonStyle(.plain).help("Inspect · \(work.reason)")
            } else if card.column == .done, let reason = card.completionReason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(reason)
            } else if card.column == .backlog, let preview = card.task?.bodyPreview {
                Text(preview)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if case .attention(_, let message) = card.needsYouReason, !message.isEmpty {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else if case .failed(let message) = card.needsYouReason, let message, !message.isEmpty {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(message)
            }

            if let planLabel = card.planLabel {
                HStack(spacing: 5) {
                    Image(systemName: "checklist")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(planLabel)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if let headline = card.planHeadline, !headline.isEmpty {
                        Text("· \(headline)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            metadataRow

            actionRow
        }
        .padding(10)
        .background(background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    hovered ? Color.accentColor.opacity(0.45) : dividerColor.opacity(0.75),
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onHover { hovered = $0 }
        .onTapGesture { primaryClick() }
        .contextMenu { cardMenu }

        if card.column == .needsYou {
            draggable(content).modifier(SwipeActions {
                if let task = card.task {
                    Button("Edit…") {
                        SwipeRegion.dismiss()
                        editTask(task)
                    }
                    Button(task.done ? "Reopen" : "Done") {
                        SwipeRegion.dismiss()
                        workspace.setTaskDone(!task.done, id: task.id, projectPath: projectPath)
                    }
                    .disabled(!task.done && card.hasOutstandingWork)
                } else {
                    Button("Open") {
                        SwipeRegion.dismiss()
                        workspace.openBoardCard(card)
                    }
                }
                Menu("More") { cardMenu }.fixedSize()
            })
        } else {
            draggable(content)
        }
    }

    @ViewBuilder
    private func draggable(_ content: some View) -> some View {
        if let task = card.task, task.sessionID.isEmpty, card.session == nil, card.column != .running {
            content.onDrag { NSItemProvider(object: "task:\(task.id)" as NSString) }
        } else {
            content
        }
    }

    @ViewBuilder
    private var trackedSummary: some View {
        let items = card.trackedWork
        let remaining = items.filter { $0.status != .done }
        if items.count > 1 {
            Text("\(items.count - remaining.count)/\(items.count) reported done · \(items.filter(\.needsInput).count) questions")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let item = remaining.first(where: \.needsInput) ?? remaining.first ?? items.first {
            Button { showingOutcomes.toggle() } label: {
                HStack(spacing: 4) {
                    Text("\(item.title) · \(item.state)").lineLimit(2).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.right.circle").foregroundStyle(Color.accentColor)
                }
                .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .help("Show tracked work, questions and results")
            .popover(isPresented: $showingOutcomes) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        TrackedWorkList(items: items) { id in
                            showingOutcomes = false
                            DispatchQueue.main.async {
                                workspace.openSessionFromNotification(sessionID: id, allowWorkspaceFallback: false)
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(width: 380, height: 380)
            }
            let detail = item.summary.isEmpty ? item.nextStep : item.summary
            if !detail.isEmpty {
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).help(detail)
            }
        }
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        switch card.column {
        case .backlog:
            Circle()
                .strokeBorder(card.isBlocked ? Color.pcodeAttention : Color.secondary.opacity(0.6), lineWidth: 1.2)
                .frame(width: 8, height: 8)
        case .running:
            if card.session?.isWaitingOnCommands == true {
                Image(systemName: "hourglass").font(.caption).foregroundStyle(Color.accentColor)
            } else if card.hasOutstandingWork && card.session?.activity != .running {
                Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
                    .frame(width: 10, height: 10)
            }
        case .needsYou:
            if case .attention(let kind, _) = card.needsYouReason {
                Image(systemName: SessionAttention.symbolName(forKind: kind))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(needsYouColor)
                    .accessibilityLabel(SessionAttention.label(forKind: kind))
            } else {
                Circle()
                    .fill(needsYouColor)
                    .frame(width: 8, height: 8)
            }
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.pcodeSuccess)
        }
    }

    private var needsYouColor: Color {
        if let status = work?.status, status.needsAction { return status.tint }
        switch card.needsYouReason {
        case .waiting: return .pcodeAttention
        case .attention(let kind, _): return SessionAttention.tintColor(forKind: kind)
        case .failed: return .pcodeError
        case .unread: return .accentColor
        case .review, .none: return .pcodeSuccess
        }
    }

    @ViewBuilder
    private var metadataRow: some View {
        let unreadDone = card.column == .done && card.session?.isUnread == true
        let jira = card.task?.jira
        let commands = card.session?.isWaitingOnCommands == true
            ? SidebarStatus.commandsLabel(card.session?.runningCommands ?? 0) : nil
        let hasChips = unreadDone || commands != nil || card.isBlocked || work?.status.pendingVerification == true
            || jira != nil
            || (card.task?.discoveredFrom.isEmpty == false)
            || card.worktreeName != nil
            || card.needsYouReason != nil
        if hasChips {
            HStack(spacing: 5) {
                if unreadDone {
                    chip(text: "Unread", color: .accentColor)
                } else if let work, work.status != .done {
                    let suffix = work.number > 0 ? " · #\(work.number)" : ""
                    chip(text: work.status.label + suffix, color: work.status.tint)
                } else if let reason = card.needsYouReason {
                    if case .failed(let message) = reason, let message, !message.isEmpty {
                        chip(text: reason.label, color: needsYouColor)
                            .help(message)
                    } else {
                        chip(text: reason.label, color: needsYouColor)
                    }
                }
                if let commands {
                    chip(text: commands, icon: "hourglass", color: .accentColor)
                }
                if let jira {
                    JiraChip(jira: jira)
                }
                if card.isBlocked {
                    chip(
                        text: "Blocked (\(card.blockerIDs.count))",
                        icon: "lock.fill",
                        color: .pcodeAttention
                    )
                    .help("Blocked by: \(card.blockerTitles.joined(separator: ", "))")
                }
                if let wt = card.worktreeName {
                    chip(text: wt, icon: "arrow.triangle.branch", color: .secondary)
                }
                if let from = card.task?.discoveredFrom, !from.isEmpty {
                    let source = TaskSourceLabel.text(
                        sessionID: from,
                        title: sourceTitle
                    )
                    Button {
                        workspace.openSessionByID(from)
                    } label: {
                        chip(text: "from \(source)", icon: "sparkle", color: .accentColor)
                            .frame(maxWidth: 150, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help("Filed during \(TaskSourceLabel.tooltip(sessionID: from, title: source))")
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func chip(text: String, icon: String? = nil, color: Color) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(color.opacity(0.12), in: Capsule())
    }

    private var actionRow: some View {
        HStack(spacing: 6) {
            // Secondary, not tertiary: metadata must stay legible on the lifted card surface.
            if let task = card.task {
                Text(task.id)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            } else if let sid = card.sessionID {
                Text(String(sid.prefix(8)))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            if let date = card.updatedDate, TimeFormat.relative(date) != nil {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(TimeFormat.relative(date, now: context.date) ?? "")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            switch card.column {
            case .backlog:
                if let task = card.task {
                    Button {
                        workspace.startTask(task, projectPath: projectPath)
                    } label: {
                        Label("Start", systemImage: "play.fill")
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .accessibilityHint("Starts \(task.title) in a new worktree session")
                    .disabled(card.isBlocked)
                    .help(
                        card.isBlocked
                            ? "Blocked by: \(card.blockerTitles.joined(separator: ", "))"
                            : "Start in a new worktree session"
                    )
                }
            case .running, .needsYou:
                if let work {
                    Button(work.status == .review ? "Review" : "Inspect") {
                        workspace.showReview(sessionID: work.sessionID)
                    }.controlSize(.small).buttonStyle(.borderedProminent)
                }
                if case .failed = card.needsYouReason, offersRetry {
                    Button("Retry") {
                        workspace.retryBoardCard(card)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                }
                Button("Open") {
                    workspace.openBoardCard(card)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()
            case .done:
                if card.sessionID != nil || card.session?.paneID != nil {
                    Button("Open") {
                        workspace.openBoardCard(card)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(.top, 2)
    }

    private func primaryClick() { workspace.activateBoardCard(card, projectPath: projectPath) }

    private func editTask(_ task: BoardTask) { workspace.editBoardTask(task, projectPath: projectPath) }

    @ViewBuilder
    private var cardMenu: some View {
        if let task = card.task {
            Button("Edit Task…") { editTask(task) }
            if task.sessionID.isEmpty && !task.done && card.session == nil {
                Button("Start in New Worktree Session") {
                    workspace.startTask(task, projectPath: projectPath)
                }
                .disabled(card.isBlocked)
                Button("Start with Prompt…") {
                    workspace.peek.dismiss(restoreFocus: false)
                    workspace.editingTask = TaskEditTarget(projectPath: projectPath, task: task, startInEditMode: true)
                }
                .disabled(card.isBlocked)
            }
            if card.sessionID != nil || card.session?.paneID != nil {
                Button("Open Session") {
                    workspace.openBoardCard(card)
                }
            }
            if offersRetry {
                Button("Retry Session Host") {
                    workspace.retryBoardCard(card)
                }
            }
            if card.sessionID == nil && card.session?.paneID != nil && card.column == .needsYou {
                Button("Return to Backlog") {
                    workspace.returnBoardCardToBacklog(card)
                }
            }
            reviewMenu
            Divider()
            let reopen = task.done || card.column == .done
            Button(reopen ? "Reopen Task" : "Mark Done") {
                workspace.setTaskDone(!reopen, id: task.id, projectPath: projectPath)
            }
            .disabled(!reopen && card.hasOutstandingWork)
            Button("Copy Task ID") {
                SystemActions.copy(task.id)
            }
            Divider()
            Button("Delete Task", role: .destructive) {
                workspace.deleteTask(id: task.id, projectPath: projectPath)
            }
        } else if card.sessionID != nil || card.session?.paneID != nil {
            Button("Open Session") {
                workspace.openBoardCard(card)
            }
            if offersRetry {
                Button("Retry Session Host") {
                    workspace.retryBoardCard(card)
                }
            }
            if card.column == .needsYou || card.column == .done {
                Button(card.column == .done ? "Reopen" : "Mark Done") {
                    workspace.setSessionDone(card.column != .done, card: card, project: projectPath)
                }
                .disabled(card.column != .done && (card.session?.canAutoComplete != true || card.hasOutstandingWork))
            }
            reviewMenu
        }
    }

    @ViewBuilder private var reviewMenu: some View {
        if let work, work.showsChange {
            Button("Inspect Session Work…") { workspace.showReview(sessionID: work.sessionID) }
        }
    }
}

// MARK: - Sidebar Backlog Subsection

/// Compact Backlog list embedded inside a sidebar project folder when tasks exist.
struct SidebarBacklogSection: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var peekTarget: PeekTargetMirror
    let projectPath: String
    /// Shared with the folder's session rows; see `launchGeometryID`.
    let launchNamespace: Namespace.ID
    @ObservedObject private var taskBoard = TaskBoardVisibility.shared

    @State private var hoveredTaskID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One id for a task's backlog row and the session row started from it, so starting the
    /// task glides one into the other. Rows not tied to a task get a unique id instead.
    static func launchGeometryID(taskID: String?, fallback: String) -> String {
        taskID.map { "task:\($0)" } ?? "row:\(fallback)"
    }

    private var allTasks: [BoardTask] {
        workspace.resources.taskBoard.tasks(for: projectPath)
    }

    private var pendingTasks: [BoardTask] {
        // A task leaves the list the moment its session pane opens, not when the host binds
        // the session (`sessionID`) seconds later.
        let launched = workspace.startingTaskIDs(in: projectPath)
        return allTasks.filter { !$0.done && $0.sessionID.isEmpty && !launched.contains($0.id) }
    }

    var body: some View {
        if taskBoard.enabled, !pendingTasks.isEmpty {
            let collapsed = workspace.isBacklogCollapsed(projectPath)
            let tasksByID = workspace.resources.taskBoard.taskPrerequisites(for: projectPath)

            VStack(alignment: .leading, spacing: 2) {
                // A quiet footer line at the row title inset, not a section header:
                // "Backlog 8" toggles the task list, with add and board buttons trailing.
                HStack(spacing: 5) {
                    Button {
                        workspace.toggleBacklogCollapsed(projectPath)
                    } label: {
                        HStack(spacing: 4) {
                            Text("Backlog")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(pendingTasks.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 7, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    Button {
                        workspace.openQuickAddTask(for: projectPath)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(ShortcutAction.quickAddTask.help("Add task to Backlog"))

                    Button {
                        workspace.openBoard(for: projectPath)
                    } label: {
                        Image(systemName: "rectangle.split.3x1")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(ShortcutAction.toggleBoard.help("Open project task board"))
                }
                .padding(.leading, SidebarLayout.rowTitleInset)
                .padding(.trailing, 8)
                .padding(.top, 4)
                .padding(.bottom, 2)

                if !collapsed {
                    ForEach(pendingTasks.prefix(8)) { task in
                        let blockers = TaskBoard.activeBlockers(for: task, in: tasksByID)
                        let isBlocked = !blockers.isEmpty
                        let isHovered = hoveredTaskID == task.id
                        let isPeeked = peekTarget.isPeeked(taskID: task.id, projectPath: projectPath)
                        OpenOnPressButton {
                            workspace.peek.dismiss(restoreFocus: false)
                            workspace.editingTask = TaskEditTarget(projectPath: projectPath, task: task)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(isBlocked ? Color.pcodeAttention : Color.secondary.opacity(0.45))
                                    .frame(width: 6, height: 6)
                                Text(task.title)
                                    .font(.system(size: 12))
                                    .foregroundStyle(isPeeked ? .primary : .secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if isHovered {
                                    Button {
                                        workspace.peek.dismiss(restoreFocus: false)
                                        workspace.startTask(task, projectPath: projectPath)
                                    } label: {
                                        Image(systemName: isBlocked ? "lock.fill" : "play.fill")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(isBlocked ? Color.pcodeAttention.opacity(0.75) : Color.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isBlocked)
                                    .help(
                                        isBlocked
                                            ? "Blocked by: \(blockers.map(\.title).joined(separator: ", "))"
                                            : "Start in a new worktree session"
                                    )
                                }
                            }
                            .padding(.leading, SidebarLayout.rowTitleInset)
                            .padding(.trailing, 8)
                            .padding(.vertical, 3)
                            .background(
                                isHovered || isPeeked ? Color.primary.opacity(0.06) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                            // Same peeked-row outline as the sidebar.
                            .overlay {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(PeekStyle.outline, lineWidth: PeekStyle.outlineWidth)
                                    .opacity(isPeeked ? 1 : 0)
                                    .animation(Motion.micro(reduceMotion: reduceMotion), value: isPeeked)
                                    .allowsHitTesting(false)
                            }
                            .contentShape(Rectangle())
                        }
                        .focusable(false)
                        .matchedGeometryEffect(
                            id: Self.launchGeometryID(taskID: task.id, fallback: task.id),
                            in: launchNamespace
                        )
                        .onHover { hovering in
                            if hovering { hoveredTaskID = task.id }
                            else if hoveredTaskID == task.id { hoveredTaskID = nil }
                            workspace.peek.rowHoverChanged(.task(task, projectPath: projectPath), hovering: hovering)
                        }
                        .onDisappear {
                            if hoveredTaskID == task.id { hoveredTaskID = nil }
                            workspace.peek.rowHoverEnded(taskID: task.id, projectPath: projectPath)
                        }
                        .contextMenu {
                            Button("Peek") {
                                workspace.peek.peekFromMenu(.task(task, projectPath: projectPath))
                            }
                            Button("Edit Task…") {
                                workspace.peek.dismiss(restoreFocus: false)
                                workspace.editingTask = TaskEditTarget(projectPath: projectPath, task: task, startInEditMode: true)
                            }
                            Button("Start in New Worktree Session") {
                                workspace.peek.dismiss(restoreFocus: false)
                                workspace.startTask(task, projectPath: projectPath)
                            }
                            .disabled(isBlocked)
                            Button("Start with Prompt…") {
                                workspace.peek.dismiss(restoreFocus: false)
                                workspace.editingTask = TaskEditTarget(projectPath: projectPath, task: task, startInEditMode: true)
                            }
                            .disabled(isBlocked)
                            Divider()
                            Button("Mark Done") {
                                workspace.setTaskDone(true, id: task.id, projectPath: projectPath)
                            }
                            Button("Delete Task", role: .destructive) {
                                workspace.peek.clearHover(taskID: task.id, projectPath: projectPath)
                                workspace.deleteTask(id: task.id, projectPath: projectPath)
                            }
                        }
                    }

                    if pendingTasks.count > 8 {
                        Button {
                            workspace.openBoard(for: projectPath)
                        } label: {
                            Text("View all \(pendingTasks.count) tasks on board…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.leading, SidebarLayout.rowTitleInset)
                                .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - Responsive Lane Layout

/// How the four board lanes share the board's width.
///
/// - Wide: all four lanes side by side, equal widths (the classic Kanban).
/// - Medium: lanes with cards get the width; empty lanes fold into narrow strips that still
///   accept drops, so a split-view board shows Inbox instead of a blank Running lane.
///   If even that doesn't fit, lanes scroll horizontally.
/// - Narrow (fewer than two lanes fit): one full-width lane under a status selector.
struct BoardLaneLayout: Equatable {
    enum Mode: Equatable {
        case single(TaskColumn)
        case lanes
    }

    static let padding: CGFloat = 12
    static let spacing: CGFloat = 10
    /// Narrowest lane in the wide, all-lanes layout.
    static let minColumnWidth: CGFloat = 172
    /// Narrowest lane once empty lanes are folded away (cards are still two-line readable).
    static let compactColumnWidth: CGFloat = 156
    /// Lane width when lanes have to scroll horizontally.
    static let scrollColumnWidth: CGFloat = 190
    static let collapsedWidth: CGFloat = 40

    var mode: Mode
    /// Empty lanes drawn as narrow strips (medium widths only).
    var collapsed: Set<TaskColumn>
    var columnWidth: CGFloat
    var needsScroll: Bool

    static func plan(
        width: CGFloat,
        counts: [TaskColumn: Int],
        selected: TaskColumn?
    ) -> Self {
        let lanes = TaskColumn.allCases
        let n = CGFloat(lanes.count)
        let available = max(0, width - 2 * padding)

        if available >= n * minColumnWidth + (n - 1) * spacing {
            return Self(
                mode: .lanes,
                collapsed: [],
                columnWidth: (available - (n - 1) * spacing) / n,
                needsScroll: false
            )
        }

        if available < 2 * compactColumnWidth + spacing {
            return Self(
                mode: .single(selected ?? defaultLane(counts: counts)),
                collapsed: [],
                columnWidth: available,
                needsScroll: false
            )
        }

        var collapsed = Set(lanes.filter { (counts[$0] ?? 0) == 0 })
        if collapsed.count == lanes.count { collapsed.remove(.backlog) }
        let expanded = n - CGFloat(collapsed.count)
        let free = available - CGFloat(collapsed.count) * collapsedWidth - (n - 1) * spacing
        let fitted = free / expanded
        if fitted >= compactColumnWidth {
            return Self(mode: .lanes, collapsed: collapsed, columnWidth: fitted, needsScroll: false)
        }
        return Self(mode: .lanes, collapsed: collapsed, columnWidth: scrollColumnWidth, needsScroll: true)
    }

    /// The lane a single-lane board opens on: whatever needs the user, else what's running,
    /// else the Backlog.
    static func defaultLane(counts: [TaskColumn: Int]) -> TaskColumn {
        if (counts[.needsYou] ?? 0) > 0 { return .needsYou }
        if (counts[.running] ?? 0) > 0 { return .running }
        return .backlog
    }

    /// `filtering`: the card filter is active, so counts are matches and zero isn't "empty".
    static func accessibilityLabel(_ column: TaskColumn, count: Int, filtering: Bool = false) -> String {
        switch count {
        case 0: return filtering ? "\(column.title), no matching cards" : "\(column.title), empty"
        case 1: return "\(column.title), 1 card"
        default: return "\(column.title), \(count) cards"
        }
    }
}

private extension TaskColumn {
    var laneSymbol: String {
        switch self {
        case .backlog: "list.bullet"
        case .running: "play.fill"
        case .needsYou: "tray"
        case .done: "checkmark"
        }
    }
}

/// Accepts dragged Backlog cards (`task:<id>` plain text) for droppable lanes.
struct BoardLaneDropTarget: ViewModifier {
    let enabled: Bool
    @Binding var isTargeted: Bool
    let onDrop: ([NSItemProvider]) -> Bool

    /// Only Backlog (reopen), Running (start), and Done (complete) accept card drops;
    /// Inbox (`needsYou`) is derived from live session state and must not advertise drop targeting.
    static func acceptsDrop(on column: TaskColumn) -> Bool {
        column != .needsYou
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.onDrop(of: [.plainText], isTargeted: $isTargeted, perform: onDrop)
        } else {
            content
        }
    }
}

// MARK: - Responsive Header Layout

/// Places a leading and trailing header group on one row when they fit together,
/// or stacks them cleanly on two rows when the board is narrower so labels never
/// wrap vertically or clip off-screen.
struct BoardHeaderLayout: Layout {
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 8
    var alignTrailingToTrailingEdge: Bool = true

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        if subviews.count == 1 {
            let size = subviews[0].sizeThatFits(proposal)
            if alignTrailingToTrailingEdge, let width = proposal.width, width.isFinite, width > 0 {
                return CGSize(width: width, height: size.height)
            }
            return size
        }
        let leading = subviews[0]
        let trailing = subviews[1]

        guard let proposedWidth = proposal.width else {
            let l = leading.sizeThatFits(.unspecified)
            let t = trailing.sizeThatFits(.unspecified)
            return CGSize(
                width: l.width + horizontalSpacing + t.width,
                height: max(l.height, t.height)
            )
        }

        // Report stacked minimum width so opening the board never inflates window minSize.
        if proposedWidth == 0 {
            let l = leading.sizeThatFits(.zero)
            let t = trailing.sizeThatFits(.zero)
            return CGSize(
                width: max(l.width, t.width),
                height: l.height + verticalSpacing + t.height
            )
        }

        if proposedWidth.isInfinite {
            let l = leading.sizeThatFits(.unspecified)
            let t = trailing.sizeThatFits(.unspecified)
            return CGSize(
                width: l.width + horizontalSpacing + t.width,
                height: max(l.height, t.height)
            )
        }

        if let singleRow = singleRowSizes(
            availableWidth: proposedWidth,
            leading: leading,
            trailing: trailing
        ) {
            let width = alignTrailingToTrailingEdge
                ? proposedWidth
                : singleRow.leading.width + horizontalSpacing + singleRow.trailing.width
            return CGSize(
                width: width,
                height: max(singleRow.leading.height, singleRow.trailing.height)
            )
        }

        let rowProposal = ProposedViewSize(width: proposedWidth, height: nil)
        let l = leading.sizeThatFits(rowProposal)
        let t = trailing.sizeThatFits(rowProposal)
        return CGSize(
            width: alignTrailingToTrailingEdge ? proposedWidth : max(l.width, t.width),
            height: l.height + verticalSpacing + t.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        if subviews.count == 1 {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
            )
            return
        }
        let leading = subviews[0]
        let trailing = subviews[1]

        if let singleRow = singleRowSizes(
            availableWidth: bounds.width,
            leading: leading,
            trailing: trailing
        ) {
            leading.place(
                at: CGPoint(x: bounds.minX, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(singleRow.leading)
            )
            if alignTrailingToTrailingEdge {
                trailing.place(
                    at: CGPoint(x: bounds.maxX, y: bounds.midY),
                    anchor: .trailing,
                    proposal: ProposedViewSize(singleRow.trailing)
                )
            } else {
                trailing.place(
                    at: CGPoint(x: bounds.minX + singleRow.leading.width + horizontalSpacing, y: bounds.midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(singleRow.trailing)
                )
            }
            return
        }

        let rowProposal = ProposedViewSize(width: bounds.width, height: nil)
        let l = leading.sizeThatFits(rowProposal)
        let t = trailing.sizeThatFits(rowProposal)
        leading.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: l.height)
        )
        trailing.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + l.height + verticalSpacing),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: t.height)
        )
    }

    private func singleRowSizes(
        availableWidth: CGFloat,
        leading: LayoutSubview,
        trailing: LayoutSubview
    ) -> (leading: CGSize, trailing: CGSize)? {
        let leadingIdeal = leading.sizeThatFits(.unspecified)
        let trailingIdeal = trailing.sizeThatFits(.unspecified)

        if leadingIdeal.width + horizontalSpacing + trailingIdeal.width <= availableWidth + 0.5 {
            return (leadingIdeal, trailingIdeal)
        }

        // Allow flexible trailing controls (such as the search field) to narrow gently
        // before stacking onto a second row, as long as nothing overflows or wraps.
        let remaining = availableWidth - leadingIdeal.width - horizontalSpacing
        guard remaining > 0 else { return nil }
        let trailingFitted = trailing.sizeThatFits(ProposedViewSize(width: remaining, height: nil))
        if trailingFitted.width <= remaining + 0.5,
           trailingFitted.height <= trailingIdeal.height + 1 {
            return (leadingIdeal, trailingFitted)
        }
        return nil
    }
}

// MARK: - App Menu Integration

/// Installs `Task Board` (`⌥⌘B`) in View and `New Task…` (`⌘⇧T`) in File, both hidden
/// and inert when `TaskBoardVisibility` is off.
final class BoardMenu: NSObject, NSMenuItemValidation {
    static let shared = BoardMenu()

    static let boardTitle = "Task Board"
    static let quickAddTitle = "New Task…"

    func installInFileMenu(_ fileMenu: NSMenu) {
        guard !fileMenu.items.contains(where: { $0.action == #selector(quickAddTask(_:)) }) else { return }
        let item = NSMenuItem(title: Self.quickAddTitle, action: #selector(quickAddTask(_:)), keyEquivalent: "")
        ShortcutStore.shared.bind(item, to: .quickAddTask)
        item.target = self
        if let newIndex = fileMenu.items.firstIndex(where: { $0.action == Selector(("newTab:")) }) {
            fileMenu.insertItem(item, at: newIndex + 1)
        } else {
            fileMenu.insertItem(item, at: 0)
        }
    }

    func installInViewMenu(_ viewMenu: NSMenu) {
        guard !viewMenu.items.contains(where: { $0.action == #selector(toggleBoard(_:)) }) else { return }
        let item = NSMenuItem(title: Self.boardTitle, action: #selector(toggleBoard(_:)), keyEquivalent: "")
        ShortcutStore.shared.bind(item, to: .toggleBoard)
        item.target = self
        viewMenu.insertItem(item, at: 0)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let enabled = MainActor.assumeIsolated { TaskBoardVisibility.shared.enabled }
        menuItem.isHidden = !enabled
        return enabled
    }

    @objc private func toggleBoard(_ sender: Any?) {
        MainActor.assumeIsolated {
            WorkspaceController.existing?.workspace.toggleBoard()
        }
    }

    @objc private func quickAddTask(_ sender: Any?) {
        MainActor.assumeIsolated {
            WorkspaceController.existing?.workspace.openQuickAddTask()
        }
    }
}
