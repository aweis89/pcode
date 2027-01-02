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

struct SideThreadActions {
    let toggle: () -> Void
    let next: () -> Void
    let canNext: Bool
}

extension FocusedValues {
    @Entry fileprivate var sessions: SessionActions?
    @Entry var sideThread: SideThreadActions?
}

struct SessionCommands: Commands {
    @FocusedValue(\.sessions) private var sessions
    @FocusedValue(\.sideThread) private var sideThread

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
            Divider()
            Button("Toggle Side Thread") { sideThread?.toggle() }
                .keyboardShortcut("q", modifiers: .control)
                .disabled(sideThread == nil)
            Button("Next Side Thread") { sideThread?.next() }
                .keyboardShortcut("\\", modifiers: .control)
                .disabled(sideThread?.canNext != true)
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
    /// Pins that were unread as the open session was opened, or earlier while stepping. Reading one
    /// moves it down, and stepping on from there would come back to those already read.
    @State private var unreadPins: Set<String> = []
    /// The session being stepped to, until it is opened.
    @State private var steppingTo: String?
    /// A row to scroll to, after stepping to it.
    @State private var reveal: String?
    @State private var notice: Notice?
    @State private var markedDone: MarkedDone?
    /// The open question about marking all done.
    @State private var markingAllDone: MarkAllDone?
    /// A new name since To Do: what was saved before says nothing of Done.
    @AppStorage("foldedSidebarGroups") private var foldedGroups = Sidebar.foldedAtFirst
    @SceneStorage("lastReadSession") private var lastRead: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var search = ""
    @State private var isSearching = false
    @FocusState private var searchFocused: Bool
    @State private var highlighted: String?
    @State private var browsedAway = false
    @State private var isStarting = false
    @State private var isShowingUsage = false
    @State private var isSettingDictation = false
    @State private var forkTarget: ForkTarget?
    /// One that didn't start, to change in the sheet it came from.
    @State private var editedLaunch: Launch?

    private var sidebarColor: Color {
        scheme == .dark ? Color(red: 0.095, green: 0.105, blue: 0.125) : Color(.systemBackground)
    }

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
                    if !gateway.launchesHere.isEmpty {
                        Section { ForEach(gateway.launchesHere) { row($0) } }
                    }
                    ForEach(sections) { section in
                        Section {
                            ForEach(rows(in: section)) { row($0) }
                        } header: {
                            SidebarHeader(
                                group: section.group, count: section.sessions.count,
                                unread: section.sessions.count(where: gateway.isUnread),
                                isFolded: isFolded(section.group),
                                toggle: canFold(section.group) ? { toggleFold(section.group) } : nil)
                            .overlay(alignment: .top) {
                                if section.id != sections.first?.id { Divider() }
                            }
                            .padding(.horizontal, 16)
                            .background(sidebarColor)
                            .listRowInsets(EdgeInsets())
                        }
                        .listSectionSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                // The rounded selection already identifies the open row; blue means unread.
                .focusEffectDisabled()
                .navigationLinkIndicatorVisibility(.hidden)
                .scrollContentBackground(.hidden)
                .background(sidebarColor)
                .listSectionSpacing(0)
                .environment(\.defaultMinListRowHeight, 44)
                .environment(\.defaultMinListHeaderHeight, 32)
                .contentMargins(.top, 0, for: .scrollContent)
                .scrollDismissesKeyboard(.immediately)
                .onScrollPhaseChange { old, _, context in
                    if old == .interacting { browsedAway = true }
                    let geometry = context.geometry
                    if old == .interacting, sizeClass == .compact, !isSearching,
                       geometry.contentOffset.y + geometry.contentInsets.top < -65 {
                        beginSearch()
                    }
                }
                .onChange(of: reveal) { _, id in
                    guard let id else { return }
                    withAnimation(reduceMotion ? nil : .default) { scroll.scrollTo(id) }
                    reveal = nil
                }
            }
            .overlay { emptyState(isFiltered: sections.isEmpty) }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    toolbar
                    if !gateway.sessions.isEmpty { filterBar }
                }
                .background(sidebarColor)
            }
            .navigationTitle("Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 270, ideal: 312, max: 350)
            .sheet(isPresented: Binding { store.isShowingComputers } set: { store.isShowingComputers = $0 }) {
                MachinesView()
            }
        } detail: {
            Group {
                if let selection {
                    // Once the Mac has made one, its name takes over from the launch's. The screen stays.
                    TranscriptView(
                        session: gateway.name(of: selection), roomForInspector: wide,
                        onOpen: { self.selection = $0 }, onEdit: { editedLaunch = $0 })
                        .id(selection)
                } else {
                    ContentUnavailableView {
                        Label("Select a session", systemImage: "text.bubble")
                    } actions: {
                        if visibility == .detailOnly {
                            Button("Show Sessions") { visibility = .all }
                                .buttonStyle(.bordered)
                        }
                        if canStart {
                            Button("New Session") { isStarting = true }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                if sizeClass == .regular {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Toggle Sidebar", systemImage: "sidebar.left") {
                            withAnimation { visibility = visibility == .detailOnly ? .all : .detailOnly }
                        }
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
        .onChange(of: hasHighlight(in: sections)) { _, present in
            if !present { highlighted = nil }
        }
        // Not at first, with none: another window can have one open.
        .onChange(of: selection) {
            gateway.show(selection)
            opened()
        }
        // Also when another window chose the Space, or the Mac changed what is in it.
        .onChange(of: SidebarProject.all(in: inSpace)) { _, projects in
            if let project, gateway.isListCurrent, !projects.contains(project) { self.project = nil }
        }
        .onChange(of: openInProject) { _, id in if id != nil { revealOpenSpace() } }
        .onChange(of: openReadSession, initial: true) { _, id in
            guard let id else { return }
            lastRead = id
            // Once the dwell moves the row to Read, keep it in reach. Don't scroll
            // on subsequent refreshes or while the list covers the conversation.
            if !overlays && !browsedAway { reveal = id }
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
        .environment(\.setSessionDone, SetSessionAction(action: setDone))
        .environment(\.setSessionPinned, SetSessionAction(action: setPinned))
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
        .sheet(isPresented: $isSettingDictation) { DictationSheet() }
        .sheet(item: $markingAllDone) { offer in
            MarkAllDoneSheet(offer: offer) { finish(offer, $0) }
        }
        .sheet(item: $forkTarget) { target in
            ForkSessionView(target: target) { forked in
                forkTarget = nil
                selection = forked
            }
        }
        .sheet(item: $editedLaunch) { launch in
            switch launch.source {
            case .new:
                NewSessionView(failed: launch) { restarted($0) }
            case .fork(let target, _):
                ForkSessionView(target: target, failed: launch) { restarted($0) }
            }
        }
        .onChange(of: shortcuts.pending, initial: true) { _, action in
            guard let action else { return }
            shortcuts.pending = nil
            store.isAdding = false
            store.isShowingComputers = false
            isShowingUsage = false
            isSettingDictation = false
            forkTarget = nil
            editedLaunch = nil
            markingAllDone = nil
            switch action {
            case .newSession:
                isStarting = true
            case .search:
                // Don't throw away a first message already being written in the sheet.
                beginSearch()
            }
        }
        #if DEBUG || PCODE_LOCAL_INSTALL
        // Opens a session with no tap, from `simctl` or `devicectl`.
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

    private func hasHighlight(in sections: [SessionSection]) -> Bool {
        guard let highlighted else { return false }
        return sections.contains { section in rows(in: section).contains { $0.id == highlighted } }
    }

    /// Preview a search hit without opening it (and marking it read) until Return.
    private func highlight(_ forward: Bool) -> KeyPress.Result {
        let ids = sections.flatMap { rows(in: $0) }.map(\.id)
        highlighted = Sidebar.neighbour(in: ids, of: highlighted, forward: forward) ?? ids.first
        reveal = highlighted
        return .handled
    }

    private func closeSearch() {
        highlighted = nil
        search = ""
        isSearching = false
    }

    /// The next row on screen. What is folded away is skipped.
    private func move(_ forward: Bool) {
        step(forward, through: listed(unreadPins: unreadPins).flatMap { rows(in: $0) })
    }

    /// The next unread session, also in a folded group: opening it shows its row.
    private func moveUnread(_ forward: Bool) {
        let sessions = listed(unreadPins: unreadPins).flatMap(\.sessions)
        let unread = Set(sessions.filter(gateway.isUnread).map(\.id))
        guard !step(forward, through: sessions, where: unread.contains) else { return }
        let place = !query.isEmpty ? " in this search" : (project?.name ?? gateway.space?.name).map { " in \($0)" } ?? ""
        notice = Notice(text: "Nothing \(openIsUnread ? "else " : "")unread\(place)")
        AccessibilityNotification.Announcement(notice?.text ?? "").post()
    }

    @discardableResult
    private func step(
        _ forward: Bool, through sessions: [Session], where eligible: (String) -> Bool = { _ in true }
    ) -> Bool {
        let open = selection.map(gateway.key)
        // `unreadPins` already keeps a pin where it was.
        let isPin = openSession.map { gateway.group(of: $0) == .pinned } == true
        let order = Sidebar.order(sessions.map(\.id), placing: isPin ? nil : open, asIn: orderBefore)
        guard let next = Sidebar.neighbour(in: order, of: open, forward: forward, where: eligible) else { return false }
        steppingTo = next
        selection = next
        reveal = next
        return true
    }

    private var openSession: Session? {
        openName.flatMap { name in gateway.sessions.first { $0.isNamed(name) } }
    }

    /// `selection` as the Mac calls it.
    private var openName: String? { selection.map(gateway.name(of:)) }

    private var openIsUnread: Bool { openSession.map(gateway.isUnread) == true }

    /// The open session once it is read: what folded Read shows after it is closed.
    private var openReadSession: String? {
        openSession.flatMap { gateway.group(of: $0) == .read ? $0.id : nil }
    }

    /// Another session was opened, or none is open now.
    private func opened() {
        browsedAway = false
        highlighted = nil
        guard let selection else { return kept = nil }
        let id = gateway.key(selection)
        let sections = sections
        orderBefore = sections.flatMap(\.sessions).map(\.id)
        let pins = sections.first { $0.group == .pinned }?.sessions ?? []
        let unread = Set(pins.filter(gateway.isUnread).map(\.id))
        unreadPins = steppingTo == id ? unreadPins.union(unread) : unread
        steppingTo = nil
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
        if done, let openName, session.isNamed(openName) {
            // Back to the list, for the next one.
            self.selection = nil
            visibility = .all
        }
        markedDone = marked
        if done { AccessibilityNotification.Announcement("Marked done").post() }
        report(sent)
    }

    private func setPinned(_ session: Session, _ pinned: Bool) {
        report(withAnimation(reduceMotion ? nil : .default) { gateway.setPinned(pinned, for: session) })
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

    /// What Mark All Done offers. Pins and what waits on the user are in their own groups.
    private var rowsToMarkDone: [Session] {
        inProject.filter { gateway.group(of: $0) == .todo && gateway.doneTarget($0) == true }
    }

    private func reviewAllDone(startsFresh: Bool = false) {
        let offer = MarkAllDone(
            startsFresh: startsFresh, items: rowsToMarkDone.map { .init(session: $0, hold: gateway.hold($0)) })
        if !(startsFresh ? offer.free : offer.items).isEmpty { markingAllDone = offer }
    }

    /// One that replied since the sheet opened, or no longer qualifies, is left alone.
    private func finish(_ offer: MarkAllDone, _ picked: Set<String>) {
        let marks = Dictionary(offer.items.map { ($0.id, $0.session.mark) }, uniquingKeysWith: { first, _ in first })
        let sessions = rowsToMarkDone.filter { picked.contains($0.id) && marks[$0.id] == .some($0.mark) }
        guard !sessions.isEmpty else { return }
        report(withAnimation(reduceMotion ? nil : .default) { gateway.setDone(true, for: sessions) })
    }

    private func show(_ space: Space?) {
        guard space != gateway.space else { return }
        withAnimation(reduceMotion ? nil : .default) { gateway.space = space }
        kept = nil
        highlighted = nil
    }

    /// The open session once its project is known. A new one goes by its host's folder until then.
    private var openInProject: String? { openSession.flatMap { $0.isUnsaved ? nil : $0.id } }

    /// Go where the session just opened is listed, as the Mac does. Choosing another Space
    /// afterwards leaves it open.
    private func revealOpenSpace() {
        guard let session = openSession, let space = gateway.space, !space.includes(session) else { return }
        show(gateway.spaces.first { $0.includes(session) })
    }

    private func show(_ view: SidebarView) {
        guard view != gateway.sidebarView else { return }
        withAnimation(reduceMotion ? nil : .default) { gateway.sidebarView = view }
        if view == .todo { reviewAllDone(startsFresh: true) }
    }

    /// What is listed is from before the connection was lost.
    private var isOffline: Bool {
        if case .failed = gateway.status { true } else { false }
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var inSpace: [Session] {
        guard let space = gateway.space else { return gateway.sessions }
        return gateway.sessions.filter(space.includes)
    }

    private var inProject: [Session] {
        guard let project else { return inSpace }
        return inSpace.filter { SidebarProject($0) == project }
    }

    /// The sessions the filters and the search match, separated by status group.
    private var sections: [SessionSection] { listed() }

    /// `unreadPins` are placed in Pinned as if they were still unread.
    private func listed(unreadPins: Set<String> = []) -> [SessionSection] {
        let sessions = unreadOnly ? inProject.filter { gateway.isUnread($0) || $0.id == kept } : inProject
        return SessionSection.sections(
            from: sessions, matching: search, group: gateway.group(of:),
            pinnedRank: { gateway.pinnedRank($0, asUnread: unreadPins.contains($0.id)) }, doneAt: gateway.doneAt)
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
        Sidebar.rows(
            in: section, folded: isFolded(section.group), open: openName, lastRead: lastRead,
            needsUser: { gateway.look(of: $0) == .needs })
    }

    private func restarted(_ launch: String) {
        editedLaunch = nil
        selection = launch
    }

    private func row(_ launch: Launch) -> some View {
        NavigationLink(value: launch.id) { LaunchRow(launch: launch) }
            .listRowInsets(rowInsets)
            .listRowSeparator(.hidden)
            .listRowBackground(sidebarColor)
            .swipeActions(edge: .trailing) {
                if launch.problem != nil {
                    Button("Discard", systemImage: "trash", role: .destructive) {
                        if selection == launch.id { selection = nil }
                        gateway.discard(launch)
                    }
                }
            }
            .accessibilityIdentifier("launch")
    }

    private func row(_ session: Session) -> some View {
        let group = gateway.look(of: session), pinned = gateway.isPinned(session)
        return NavigationLink(value: session.id) {
            SessionRow(
                session: session, group: group, isUnread: gateway.isUnread(session),
                isPinned: pinned, isLive: gateway.isListCurrent,
                showProject: project == nil, compactWidth: sizeClass == .compact)
        }
        .listRowInsets(rowInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(rowBackground(
            for: group, selected: highlighted.map { $0 == session.id }
                ?? (sizeClass == .regular && openName.map(session.isNamed) == true),
            hasFailed: session.state == "failed"))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if gateway.listsToDo {
                DoneButton(session: session).tint(gateway.isDone(session) ? .gray : .green)
            }
            if let unread = gateway.unreadTarget(session) {
                Button(unread ? "Mark Unread" : "Mark Read",
                       systemImage: unread ? "envelope.badge" : "envelope.open") { mark(session, unread: unread) }
                    .tint(.blue)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if gateway.syncsPins, gateway.status == .connected, session.host != session.id {
                Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                    setPinned(session, !pinned)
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
                        hasUncommittedChanges: false,
                        isChoiceExact: false)
                }
                .disabled(gateway.status != .connected)
            }
        }
        .accessibilityIdentifier("session")
    }

    private var filterBar: some View {
        SidebarFilterBar(
            projects: SidebarProject.all(in: inSpace),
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
                    Button("Mark All Done", systemImage: "checklist") { reviewAllDone() }
                }
                Divider()
            }
            Button("Next Unread", systemImage: "arrow.down") { moveUnread(true) }
            Button("Previous Unread", systemImage: "arrow.up") { moveUnread(false) }
            if let session = openSession, let unread = gateway.unreadTarget(session) {
                Button(unread ? "Mark Open Session as Unread" : "Mark Open Session as Read",
                       systemImage: unread ? "envelope.badge" : "envelope.open") { mark(session, unread: unread) }
            }
            Divider()
            Button("Dictation", systemImage: "mic") { isSettingDictation = true }
            if gateway.hasUsage {
                Button("Usage", systemImage: "gauge.medium") { isShowingUsage = true }
            }
        }
    }

    @ViewBuilder private func emptyState(isFiltered: Bool) -> some View {
        if gateway.sessions.isEmpty, gateway.launchesHere.isEmpty {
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
            let isOnlySpace = gateway.space != nil && project == nil && !unreadOnly
            SidebarEmptyState(
                search: query, place: project?.name ?? gateway.space?.name, unreadOnly: unreadOnly,
                showAllTitle: isOnlySpace
                    ? (query.isEmpty ? "Show All Spaces" : "Search All Spaces") : "Show All Sessions"
            ) {
                // What was searched for may be in another Space. Otherwise the choice of one stays.
                guard !isOnlySpace else { return show(Space?.none) }
                closeSearch()
                project = nil
                unreadOnly = false
                kept = nil
            }
        }
    }

    private var rowInsets: EdgeInsets {
        let vertical: CGFloat = sizeClass == .compact ? 9 : 6
        return EdgeInsets(top: vertical, leading: 12, bottom: vertical, trailing: 16)
    }

    private func rowBackground(for group: SessionGroup, selected: Bool, hasFailed: Bool) -> some View {
        sidebarColor.overlay {
            if selected {
                RoundedRectangle(cornerRadius: 11)
                    .fill(Color.primary.opacity(scheme == .dark ? 0.12 : 0.08))
                    .padding(.horizontal, 6)
            } else if group == .needs {
                (hasFailed ? Color.red : .orange).opacity(0.07)
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            if isSearching {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Title or project", text: $search)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($searchFocused)
                        .onAppear { searchFocused = true }
                        .onChange(of: search) { highlighted = nil }
                        .onChange(of: project) { highlighted = nil }
                        .onChange(of: unreadOnly) { highlighted = nil }
                        .onKeyPress(.downArrow) { highlight(true) }
                        .onKeyPress(.upArrow) { highlight(false) }
                        .onKeyPress(.escape) { closeSearch(); return .handled }
                        .onSubmit {
                            guard let highlighted, hasHighlight(in: sections) else { return }
                            selection = highlighted
                            self.highlighted = nil
                            searchFocused = false
                        }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .background(.quaternary, in: Capsule())
                .padding(.leading, 8)
                Button(action: closeSearch) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close Search")
            } else {
                computers
                if gateway.spaces.isEmpty {
                    Text("Sessions")
                        .font(.title3.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.leading, 6)
                } else {
                    SpacePicker(choose: show)
                }
                Spacer(minLength: 0)
                if gateway.sessions.isEmpty && gateway.hasUsage {
                    Button { isShowingUsage = true } label: {
                        Image(systemName: "gauge.medium").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Usage")
                }
                Button(action: beginSearch) {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Search")
                Button { isStarting = true } label: {
                    Image(systemName: "square.and.pencil").frame(width: 44, height: 44)
                }
                .accessibilityLabel("New Session")
                .disabled(!canStart)
            }
        }
        .font(.title3)
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, 8)
        .frame(minHeight: 52)
    }

    /// The computer this list is from and whether it is live. Opens the others.
    private var computers: some View {
        Button { store.isShowingComputers = true } label: {
            if let server = store.selected {
                Text(server.monogram)
                    .font(.footnote.weight(.semibold)).lineLimit(1)
                    .frame(width: 34, height: 34)
                    .background(.quaternary, in: Circle())
                    .overlay(alignment: .bottomTrailing) {
                        MachineMark(state: gateway.state(of: server))
                            .background(sidebarColor, in: Circle())
                            .offset(x: 2, y: 1)
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .accessibilityIdentifier("Connection")
        .accessibilityLabel(store.selected?.name ?? "")
        .accessibilityValue(store.selected.map { gateway.state(of: $0).title } ?? "")
        .accessibilityHint("Shows your computers")
    }
}
