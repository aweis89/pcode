import SwiftUI

private struct SessionActions {
    let start: () -> Void
    let canStart: Bool
    let search: () -> Void
    let move: (_ forward: Bool) -> Void
    let moveUnread: (_ forward: Bool) -> Void
    /// Whether marking the open session makes it unread. Nil when it can't be marked.
    let marksUnread: Bool?
    let toggleUnread: () -> Void
    /// Whether marking the open session makes it done. Nil when it can't be decided.
    let marksDone: Bool?
    let toggleDone: () -> Void
}

extension FocusedValues {
    @Entry fileprivate var sessions: SessionActions?
}

struct SessionCommands: Commands {
    @FocusedValue(\.sessions) private var sessions

    var body: some Commands {
        CommandMenu("Sessions") {
            Button("New Session") { sessions?.start() }
                .keyboardShortcut("n")
                .disabled(sessions?.canStart != true)
            Button("Search Sessions") { sessions?.search() }.keyboardShortcut("k")
                .disabled(sessions == nil)
            Button("Previous Session") { sessions?.move(false) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                .disabled(sessions == nil)
            Button("Next Session") { sessions?.move(true) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                .disabled(sessions == nil)
            Divider()
            // The Mac's keys.
            Button("Next Unread") { sessions?.moveUnread(true) }
                .keyboardShortcut("u", modifiers: [.command, .control])
                .disabled(sessions == nil)
            Button("Previous Unread") { sessions?.moveUnread(false) }
                .keyboardShortcut("u", modifiers: [.command, .control, .shift])
                .disabled(sessions == nil)
            Button(sessions?.marksUnread == false ? "Mark as Read" : "Mark as Unread") { sessions?.toggleUnread() }
                .keyboardShortcut("u", modifiers: [.command, .option])
                .disabled(sessions?.marksUnread == nil)
            Button(sessions?.marksDone == false ? "Move to To Do" : "Mark Done") { sessions?.toggleDone() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(sessions?.marksDone == nil)
        }
    }
}

/// A word on a command that had nothing to do. Its ID shows it anew each time.
private struct Notice: Equatable {
    let id = UUID()
    let text: String
    var symbol = "checkmark.circle"
}

/// What the Undo bar puts back.
private struct MarkedDone: Equatable {
    let id = UUID()
    let session: Session
    let wasUnread: Bool
}

struct SessionListView: View {
    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var shortcuts: HomeScreenActions
    @State private var wide = false
    @State private var selection: String?
    /// Not `.automatic`, which launches an upright iPad into an empty conversation.
    @State private var visibility = NavigationSplitViewVisibility.all
    /// Too narrow for the sidebar to sit beside the conversation: it lies over it.
    @State private var overlays = false
    /// The sidebar went away for the conversation under it, not because the user closed it.
    @State private var madeWay = false
    @State private var project: SidebarProject?
    @State private var unreadOnly = false
    /// Opened from the unread list, and kept there until another is.
    @State private var kept: String?
    /// The order when the open session was opened, to step on from where it was.
    @State private var orderBefore: [String] = []
    /// A row to scroll to, after stepping to it.
    @State private var reveal: String?
    @State private var notice: Notice?
    @State private var markedDone: MarkedDone?
    /// What the question about marking all done is about.
    @State private var freshStart: [Session] = []
    @State private var isOfferingFreshStart = false
    @State private var tidyUp: TidyUp?
    /// A new name since To Do: what was saved before says nothing of Done.
    @AppStorage("foldedSidebarGroups") private var foldedGroups = Sidebar.foldedAtFirst
    @SceneStorage("lastReadSession") private var lastRead: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var search = ""
    @State private var isSearching = false
    @FocusState private var searchFocused: Bool
    @State private var isStarting = false
    @State private var isShowingUsage = false
    @State private var forkTarget: ForkTarget?

    var body: some View {
        let sections = self.sections
        NavigationSplitView(columnVisibility: $visibility) {
            ScrollViewReader { scroll in
                List(selection: $selection) {
                    if isOffline, let server = store.selected {
                        Section {
                            ConnectionNotice(server: server)
                        }
                    }
                    ForEach(sections) { section in
                        Section {
                            ForEach(rows(in: section)) { row($0, in: section.group) }
                            if section.group == .todo, !isFolded(.todo) { tidyUpRow }
                        } header: {
                            SidebarHeader(
                                group: section.group, count: section.sessions.count,
                                unread: section.sessions.count(where: gateway.isUnread),
                                isFolded: isFolded(section.group),
                                toggle: canFold(section.group) ? { toggleFold(section.group) } : nil)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(4)
                .environment(\.defaultMinListRowHeight, 44)
                .environment(\.defaultMinListHeaderHeight, 32)
                .contentMargins(.top, 4, for: .scrollContent)
                .scrollDismissesKeyboard(.immediately)
                // The selected row is filled. A blue ring around it as well reads as unread.
                .focusEffectDisabled()
                .onChange(of: reveal) { _, id in
                    guard let id else { return }
                    withAnimation(reduceMotion ? nil : .default) { scroll.scrollTo(id) }
                    reveal = nil
                }
            }
            .overlay { emptyState(isFiltered: sections.isEmpty) }
            .safeAreaInset(edge: .top, spacing: 0) {
                if !gateway.sessions.isEmpty { filterBar }
            }
            // Only the back button and VoiceOver need the title: this is the app's first page.
            .navigationTitle("Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: isSearching ? nil : .title)
            .navigationSplitViewColumnWidth(min: 270, ideal: 300, max: 350)
            .toolbar {
                if isSearching {
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Title or project", text: $search)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                                .focused($searchFocused)
                                .onAppear { searchFocused = true }
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(.quaternary, in: Capsule())
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Close Search", systemImage: "xmark") {
                            search = ""
                            isSearching = false
                        }
                    }
                } else {
                    ToolbarItem(placement: .topBarLeading) { computers }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("New Session", systemImage: "square.and.pencil") { isStarting = true }
                            .disabled(!canStart)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Search", systemImage: "magnifyingglass") { isSearching = true }
                    }
                    // An iPad's sidebar has no room for it, and would put Search in a menu.
                    if gateway.hasUsage, sizeClass == .compact {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Usage", systemImage: "gauge.medium") { isShowingUsage = true }
                        }
                    }
                }
            }
            .sheet(isPresented: Binding { store.isShowingComputers } set: { store.isShowingComputers = $0 }) {
                MachinesView()
            }
        } detail: {
            if let selection {
                TranscriptView(session: selection, roomForInspector: wide) { self.selection = $0 }
                    .id(selection)
            } else {
                ContentUnavailableView {
                    Label("Select a session", systemImage: "text.bubble")
                } actions: {
                    Button("Show Sessions") { visibility = .all }
                        .buttonStyle(.bordered)
                    if canStart {
                        Button("New Session") { isStarting = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        // Measure outside the split: opening the inspector shrinks the detail itself.
        .onGeometryChange(for: Bool.self) { $0.size.width >= 1120 } action: { wide = $0 }
        // Even the largest portrait iPad is under 1100 pt wide. The keyboard can
        // shorten it below its width without making room for a sidebar.
        .onGeometryChange(for: Bool.self) { $0.size.width < max($0.size.height, 1100) } action: { overlays = $0 }
        .onChange(of: overlays) {
            if overlays { makeWay() } else if madeWay { visibility = .all }
            if !overlays { madeWay = false }
        }
        .onChange(of: selection) { opened() }
        .onChange(of: openReadSession, initial: true) { _, id in
            guard let id else { return }
            lastRead = id
            // Once the dwell moves the row to Read, keep it in reach. Don't scroll
            // on subsequent refreshes or while the list covers the conversation.
            if !overlays { reveal = id }
        }
        .overlay(alignment: .top) {
            if let notice {
                Label(notice.text, systemImage: notice.symbol)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .glassEffect()
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true) // It is announced.
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: notice)
        .task(id: notice) {
            guard notice != nil, (try? await Task.sleep(for: .seconds(1.8))) != nil else { return }
            notice = nil
        }
        .overlay(alignment: .bottom) {
            if let markedDone {
                UndoBar { undoDone(markedDone) }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: markedDone)
        .task(id: markedDone) {
            guard markedDone != nil, (try? await Task.sleep(for: .seconds(5))) != nil else { return }
            markedDone = nil
        }
        // Another session was opened: the bar would cover its message field.
        .onChange(of: selection) { if selection != nil { markedDone = nil } }
        .environment(\.setSessionDone, setDone)
        .alert("Start fresh?", isPresented: $isOfferingFreshStart) {
            Button("Mark All Done") { markAllDone() }
            Button("Keep Them", role: .cancel) {}
        } message: {
            let count = freshStart.count, unread = freshStart.count(where: gateway.isUnread)
            Text("Mark \(count == 1 ? "1 session" : "all \(count) sessions") done and start with an empty list. "
                + "(You can still open them from Done, at the bottom.)"
                + (unread == 0 ? "" : " \(unread) unread \(unread == 1 ? "reply is" : "replies are") marked as read."))
        }
        .focusedSceneValue(\.sessions, SessionActions(
            start: { isStarting = true }, canStart: canStart, search: beginSearch, move: move,
            moveUnread: moveUnread, marksUnread: openSession.flatMap(gateway.unreadTarget), toggleUnread: toggleUnread,
            marksDone: openSession.flatMap(gateway.doneTarget), toggleDone: toggleDone))
        .sheet(isPresented: $isStarting) {
            NewSessionView { session in
                isStarting = false
                selection = session
            }
        }
        .sheet(isPresented: $isShowingUsage) { UsageSheet() }
        .sheet(item: $tidyUp) { tidyUp in
            TidyUpSheet(tidyUp: tidyUp, automatically: gateway.autoDoneDays > 0) { finish(tidyUp, $0, automatically: $1) }
        }
        .sheet(item: $forkTarget) { target in
            ForkSessionView(target: target) { forked in
                forkTarget = nil
                selection = forked
            }
        }
        .onChange(of: shortcuts.pending, initial: true) { _, action in
            guard let action else { return }
            shortcuts.pending = nil
            store.isAdding = false
            store.isShowingComputers = false
            isShowingUsage = false
            forkTarget = nil
            tidyUp = nil
            switch action {
            case .newSession:
                isStarting = true
            case .search:
                // Don't throw away a first message already being written in the sheet.
                beginSearch()
            }
        }
        #if DEBUG
        // Opens a session with no tap, for screenshots from `simctl`.
        .onChange(of: gateway.sessions.isEmpty) {
            if let id = ProcessInfo.processInfo.environment["PCODE_MOBILE_OPEN"], selection == nil {
                selection = id
            }
        }
        #endif
    }

    private var canStart: Bool { gateway.status == .connected && !gateway.projects.isEmpty }

    private func beginSearch() {
        if sizeClass == .compact { selection = nil }
        visibility = .all
        isSearching = true
        searchFocused = true
    }

    /// The next row on screen. What is folded away is skipped.
    private func move(_ forward: Bool) {
        step(forward, through: sections.flatMap { rows(in: $0) })
    }

    /// The next unread session, also in a folded group: opening it shows its row.
    private func moveUnread(_ forward: Bool) {
        let sessions = sections.flatMap(\.sessions)
        let unread = Set(sessions.filter(gateway.isUnread).map(\.id))
        guard !step(forward, through: sessions, where: unread.contains) else { return }
        let place = !query.isEmpty ? " in this search" : project.map { " in \($0.name)" } ?? ""
        notice = Notice(text: "Nothing \(openIsUnread ? "else " : "")unread\(place)")
        AccessibilityNotification.Announcement(notice?.text ?? "").post()
    }

    @discardableResult
    private func step(
        _ forward: Bool, through sessions: [Session], where eligible: (String) -> Bool = { _ in true }
    ) -> Bool {
        let open = selection.map(gateway.key)
        let order = Sidebar.order(sessions.map(\.id), placing: open, asIn: orderBefore)
        guard let next = Sidebar.neighbour(in: order, of: open, forward: forward, where: eligible) else { return false }
        selection = next
        reveal = next
        return true
    }

    private var openSession: Session? {
        selection.flatMap { name in gateway.sessions.first { $0.isNamed(name) } }
    }

    private var openIsUnread: Bool { openSession.map(gateway.isUnread) == true }

    /// The open session once it is read: what folded Read shows after it is closed.
    private var openReadSession: String? {
        openSession.flatMap { gateway.group(of: $0) == .read ? $0.id : nil }
    }

    /// Another session was opened, or none is open now.
    private func opened() {
        guard let selection else { return kept = nil }
        let id = gateway.key(selection)
        orderBefore = sections.flatMap(\.sessions).map(\.id)
        kept = unreadOnly && orderBefore.contains(id) ? id : nil
        if overlays { makeWay() }
    }

    /// Uncover the open conversation.
    private func makeWay() {
        guard selection != nil, visibility != .detailOnly else { return }
        madeWay = true
        withAnimation { visibility = .detailOnly }
    }

    private func toggleUnread() {
        guard let session = openSession, let unread = gateway.unreadTarget(session) else { return }
        mark(session, unread: unread)
    }

    private func mark(_ session: Session, unread: Bool) {
        withAnimation { unread ? gateway.markUnread(session) : gateway.markRead(session) }
    }

    private func toggleDone() {
        guard let session = openSession, let done = gateway.doneTarget(session) else { return }
        setDone(session, done)
    }

    private func setDone(_ session: Session, _ done: Bool) {
        let marked = done ? MarkedDone(session: session, wasUnread: gateway.isUnread(session)) : nil
        let sent = withAnimation(reduceMotion ? nil : .default) { gateway.setDone(done, for: [session]) }
        if done, let selection, session.isNamed(selection) {
            // Back to the list, for the next one.
            self.selection = nil
            visibility = .all
        }
        markedDone = marked
        if done { AccessibilityNotification.Announcement("Marked done").post() }
        report(sent)
    }

    private func undoDone(_ marked: MarkedDone) {
        markedDone = nil
        let sent = withAnimation(reduceMotion ? nil : .default) { gateway.setDone(false, for: [marked.session]) }
        report(sent)
        guard marked.wasUnread else { return }
        Task {
            // Once the Mac's list has it back, read.
            guard await sent.value == nil,
                  let row = gateway.sessions.first(where: { $0.id == marked.session.id }) else { return }
            gateway.markUnread(row)
        }
    }

    /// Say so when the Mac didn't take it: the row is back where it was.
    private func report(_ sent: Task<String?, Never>) {
        Task {
            guard let problem = await sent.value else { return }
            markedDone = nil
            notice = Notice(text: problem, symbol: "exclamationmark.triangle")
            AccessibilityNotification.Announcement(problem).post()
        }
    }

    /// What Mark All Done takes. Pins, unsent messages and what waits on the user stay, as on the Mac.
    private var rowsToMarkDone: [Session] {
        inProject.filter {
            gateway.group(of: $0) == .todo && gateway.doneTarget($0) == true && !gateway.hasDraft($0.id)
        }
    }

    /// Shown while there is something to tidy, and not in a search.
    @ViewBuilder private var tidyUpRow: some View {
        if gateway.tidies, gateway.status == .connected, query.isEmpty, !unreadOnly {
            let quiet = quietSessions, free = quiet.count { gateway.hold($0) == nil }
            if free > 0 {
                Button {
                    tidyUp = TidyUp(days: tidyDays, items: quiet.map { .init(session: $0, hold: gateway.hold($0)) })
                } label: {
                    HStack {
                        Text("\(free) \(TidyUp.quietFor(tidyDays))").foregroundStyle(.secondary)
                        Spacer()
                        Text("Tidy Up").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                    }
                    .font(.subheadline)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(Color(.secondarySystemGroupedBackground))
                .accessibilityIdentifier("tidy up")
            }
        }
    }

    private var tidyDays: Int { gateway.autoDoneDays > 0 ? gateway.autoDoneDays : Gateway.tidyDays }

    private var quietSessions: [Session] {
        inProject.filter {
            $0.quiet == true && gateway.group(of: $0) == .todo && gateway.doneTarget($0) == true
        }
    }

    /// One that replied since the sheet opened, or no longer qualifies, is left alone.
    private func finish(_ tidyUp: TidyUp, _ picked: Set<String>, automatically: Bool?) {
        let marks = Dictionary(tidyUp.items.map { ($0.id, $0.session.mark) }, uniquingKeysWith: { first, _ in first })
        let sessions = gateway.sessions.filter {
            picked.contains($0.id) && marks[$0.id] == .some($0.mark) && gateway.doneTarget($0) == true
        }
        if !sessions.isEmpty {
            report(withAnimation(reduceMotion ? nil : .default) { gateway.setDone(true, for: sessions) })
        }
        // Nil when it was left as it was, which another device may have changed since.
        if let automatically { setAutoDone(automatically) }
    }

    private func setAutoDone(_ on: Bool) {
        if on != (gateway.autoDoneDays > 0) { report(gateway.setAutoDone(on)) }
    }

    private func offerFreshStart() {
        freshStart = rowsToMarkDone
        isOfferingFreshStart = !freshStart.isEmpty
    }

    /// One that replied since the question, or no longer qualifies, is left alone.
    private func markAllDone() {
        let asked = Dictionary(freshStart.map { ($0.id, $0.mark) }, uniquingKeysWith: { first, _ in first })
        let sessions = rowsToMarkDone.filter { asked[$0.id] == .some($0.mark) }
        guard !sessions.isEmpty else { return }
        report(withAnimation(reduceMotion ? nil : .default) { gateway.setDone(true, for: sessions) })
    }

    private func show(_ view: SidebarView) {
        guard view != gateway.sidebarView else { return }
        withAnimation(reduceMotion ? nil : .default) { gateway.sidebarView = view }
        if view == .todo { offerFreshStart() }
    }

    /// What is listed is from before the connection was lost.
    private var isOffline: Bool {
        if case .failed = gateway.status { true } else { false }
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var inProject: [Session] {
        guard let project else { return gateway.sessions }
        return gateway.sessions.filter { SidebarProject($0) == project }
    }

    /// The sessions the filters and the search match, separated by status group.
    private var sections: [SessionSection] {
        let sessions = unreadOnly ? inProject.filter { gateway.isUnread($0) || $0.id == kept } : inProject
        return SessionSection.sections(from: sessions, matching: search, group: gateway.group(of:))
    }

    /// Not while narrowed to what was asked for, which folding would hide.
    private func canFold(_ group: SessionGroup) -> Bool { group != .needs && query.isEmpty && !unreadOnly }

    private func isFolded(_ group: SessionGroup) -> Bool {
        canFold(group) && Sidebar.folded(foldedGroups).contains(group)
    }

    private func toggleFold(_ group: SessionGroup) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            foldedGroups = Sidebar.toggling(group, in: foldedGroups)
        }
    }

    private func rows(in section: SessionSection) -> [Session] {
        Sidebar.rows(in: section, folded: isFolded(section.group), open: selection, lastRead: lastRead)
    }

    private func row(_ session: Session, in group: SessionGroup) -> some View {
        let pinned = gateway.isPinned(session)
        return NavigationLink(value: session.id) {
            SessionRow(
                session: session, group: group, isUnread: gateway.isUnread(session),
                isPinned: pinned, isLive: gateway.isListCurrent)
        }
        .listRowInsets(EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12))
        .listRowBackground(rowBackground(
            for: group, selected: selection.map(session.isNamed) == true, hasFailed: session.state == "failed"))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if gateway.listsToDo {
                DoneButton(session: session).tint(gateway.isDone(session) ? .gray : .green)
            } else if let unread = gateway.unreadTarget(session) {
                Button(unread ? "Mark Unread" : "Mark Read",
                       systemImage: unread ? "envelope.badge" : "envelope.open") { mark(session, unread: unread) }
                    .tint(.blue)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if gateway.syncsPins, gateway.status == .connected, session.host != session.id {
                Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                    withAnimation { gateway.setPinned(!pinned, for: session) }
                }
                .tint(pinned ? .gray : .orange)
            }
        }
        .contextMenu {
            SessionActionsMenu(row: session)
            if gateway.canFork {
                Button("Fork", systemImage: "arrow.triangle.branch") {
                    forkTarget = ForkTarget(
                        session: session.id,
                        title: session.title,
                        turn: nil,
                        excerpt: nil,
                        choice: ModelChoice(model: session.model),
                        isWorking: group == .running,
                        hasUncommittedChanges: false)
                }
                .disabled(gateway.status != .connected)
            }
        }
        .accessibilityIdentifier("session")
    }

    private var filterBar: some View {
        SidebarFilterBar(
            projects: SidebarProject.all(in: gateway.sessions),
            unread: inProject.count(where: gateway.isUnread),
            project: $project,
            unreadOnly: Binding { unreadOnly } set: { unreadOnly = $0; kept = nil }
        ) {
            if gateway.syncsDone {
                Picker("Sidebar View", selection: Binding { gateway.sidebarView } set: { show($0) }) {
                    ForEach(SidebarView.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                if gateway.listsToDo, !rowsToMarkDone.isEmpty {
                    Button("Mark All Done", systemImage: "checklist", action: offerFreshStart)
                }
                if gateway.listsToDo, gateway.tidies {
                    Toggle(isOn: Binding { gateway.autoDoneDays > 0 } set: { setAutoDone($0) }) {
                        Label("Auto Done", systemImage: "clock.badge.checkmark")
                        Text("When \(TidyUp.quietFor(tidyDays))")
                    }
                    .disabled(gateway.status != .connected)
                }
                Divider()
            }
            Button("Next Unread", systemImage: "arrow.down") { moveUnread(true) }
            Button("Previous Unread", systemImage: "arrow.up") { moveUnread(false) }
            if let session = openSession, let unread = gateway.unreadTarget(session) {
                Button(unread ? "Mark Open Session as Unread" : "Mark Open Session as Read",
                       systemImage: unread ? "envelope.badge" : "envelope.open") { mark(session, unread: unread) }
            }
            if gateway.hasUsage, sizeClass != .compact {
                Divider()
                Button("Usage", systemImage: "gauge.medium") { isShowingUsage = true }
            }
        }
    }

    @ViewBuilder private func emptyState(isFiltered: Bool) -> some View {
        if gateway.sessions.isEmpty {
            switch gateway.status {
            case .connected where gateway.isListCurrent:
                ContentUnavailableView {
                    Label("No sessions yet", systemImage: "terminal")
                } description: {
                    if gateway.projects.isEmpty { Text("Start one in pcode on your Mac.") }
                } actions: {
                    if canStart {
                        Button("New Session") { isStarting = true }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                }
            case .connecting, .disconnected, .connected:
                ProgressView("Connecting").progressViewStyle(ConnectingStyle())
            case .failed:
                EmptyView()
            }
        } else if isFiltered {
            SidebarEmptyState(search: query, project: project, unreadOnly: unreadOnly) {
                search = ""
                isSearching = false
                project = nil
                unreadOnly = false
                kept = nil
            }
        }
    }

    private func rowBackground(for group: SessionGroup, selected: Bool, hasFailed: Bool) -> some View {
        Color(.secondarySystemGroupedBackground)
            .overlay {
                if group == .needs {
                    (hasFailed ? Color.red : Color.orange).opacity(scheme == .dark ? 0.15 : 0.10)
                }
            }
            .overlay {
                // Neutral: blue says unread.
                if selected { Color.primary.opacity(scheme == .dark ? 0.16 : 0.10) }
            }
    }

    /// The computer this list is from and whether it is live. Opens the others.
    private var computers: some View {
        Button { store.isShowingComputers = true } label: {
            HStack(spacing: 5) {
                if let server = store.selected {
                    if sizeClass == .compact { Image(systemName: "desktopcomputer") }
                    Text(server.monogram).font(.subheadline.weight(.semibold)).lineLimit(1)
                    MachineMark(state: gateway.state(of: server))
                }
                if sizeClass == .compact {
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityIdentifier("Connection")
        .accessibilityLabel(store.selected?.name ?? "")
        .accessibilityValue(store.selected.map { gateway.state(of: $0).title } ?? "")
        .accessibilityHint("Shows your computers")
    }
}
