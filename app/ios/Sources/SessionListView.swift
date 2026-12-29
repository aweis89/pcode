import SwiftUI

private struct SessionActions {
    let start: () -> Void
    let canStart: Bool
    let search: () -> Void
    let move: (Int) -> Void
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
            Button("Previous Session") { sessions?.move(-1) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                .disabled(sessions == nil)
            Button("Next Session") { sessions?.move(1) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                .disabled(sessions == nil)
        }
    }
}

struct SessionListView: View {
    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var shortcuts: HomeScreenActions
    @State private var wide = false
    @State private var selection: String?
    @State private var visibility = NavigationSplitViewVisibility.automatic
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
            List(selection: $selection) {
                if isOffline, let server = store.selected {
                    Section {
                        ConnectionNotice(server: server)
                    }
                }
                ForEach(sections) { section in
                    Section {
                        ForEach(section.sessions) { session in
                            let unread = gateway.isUnread(session)
                            let pinned = gateway.isPinned(session)
                            NavigationLink(value: session.id) {
                                SessionRow(
                                    session: session, group: section.group,
                                    isUnread: unread, isPinned: pinned, isLive: gateway.isListCurrent)
                            }
                            .listRowBackground(rowBackground(
                                for: section.group, selected: selection.map(session.isNamed) == true,
                                isUnread: unread, hasFailed: session.state == "failed"))
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                if unread, section.group == .unread || section.group == .pinned,
                                   gateway.syncsRead ? gateway.status == .connected : session.mark != nil {
                                    Button("Mark Read", systemImage: "envelope.open") {
                                        withAnimation { gateway.markRead(session) }
                                    }
                                    .tint(.blue)
                                } else if !unread, section.group == .read || section.group == .pinned,
                                          session.group != "needs",
                                          gateway.syncsRead, gateway.status == .connected {
                                    Button("Mark Unread", systemImage: "envelope.badge") {
                                        withAnimation { gateway.markUnread(session) }
                                    }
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
                                if gateway.syncsPins, gateway.status == .connected, session.host != session.id {
                                    Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                                        withAnimation { gateway.setPinned(!pinned, for: session) }
                                    }
                                }
                                if gateway.canFork {
                                    Button("Fork", systemImage: "arrow.triangle.branch") {
                                        forkTarget = ForkTarget(
                                            session: session.id,
                                            title: session.title,
                                            turn: nil,
                                            excerpt: nil,
                                            choice: ModelChoice(model: session.model),
                                            isWorking: section.group == .running,
                                            hasUncommittedChanges: false)
                                    }
                                    .disabled(gateway.status != .connected)
                                }
                                if unread, section.group == .unread || section.group == .pinned,
                                   gateway.syncsRead ? gateway.status == .connected : session.mark != nil {
                                    Button("Mark Read", systemImage: "envelope.open") {
                                        withAnimation { gateway.markRead(session) }
                                    }
                                } else if !unread, section.group == .read || section.group == .pinned,
                                          session.group != "needs",
                                          gateway.syncsRead, gateway.status == .connected {
                                    Button("Mark Unread", systemImage: "envelope.badge") {
                                        withAnimation { gateway.markUnread(session) }
                                    }
                                }
                            }
                            .accessibilityIdentifier("session")
                        }
                    } header: {
                        SessionSectionHeader(group: section.group, count: section.sessions.count)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(16)
            .contentMargins(.top, 8, for: .scrollContent)
            .scrollDismissesKeyboard(.immediately)
            .overlay {
                if gateway.sessions.isEmpty {
                    switch gateway.status {
                    case .connected where gateway.isListCurrent:
                        ContentUnavailableView(
                            "No sessions yet", systemImage: "terminal",
                            description: isSearching ? nil : Text(gateway.projects.isEmpty
                                ? "Start one in pcode on your Mac." : "Start one with the pencil above."))
                    case .connecting, .disconnected, .connected:
                        ProgressView("Connecting").progressViewStyle(ConnectingStyle())
                    case .failed:
                        EmptyView()
                    }
                } else if sections.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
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
                    if gateway.hasUsage {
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
                ContentUnavailableView("Select a session", systemImage: "text.bubble",
                    description: Text("Choose a conversation from the sidebar or start a new session."))
            }
        }
        // Measure outside the split: opening the inspector shrinks the detail itself.
        .onGeometryChange(for: Bool.self) { $0.size.width >= 1120 } action: { wide = $0 }
        .focusedSceneValue(\.sessions, SessionActions(
            start: { isStarting = true }, canStart: canStart, search: beginSearch, move: move))
        .sheet(isPresented: $isStarting) {
            NewSessionView { session in
                isStarting = false
                selection = session
            }
        }
        .sheet(isPresented: $isShowingUsage) { UsageSheet() }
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

    private func move(_ offset: Int) {
        let sessions = sections.flatMap(\.sessions)
        guard !sessions.isEmpty else { return }
        let index = selection.flatMap { name in sessions.firstIndex { $0.isNamed(name) } }
        let start = index ?? (offset > 0 ? -1 : 0)
        selection = sessions[(start + offset + sessions.count) % sessions.count].id
    }

    /// What is listed is from before the connection was lost.
    private var isOffline: Bool {
        if case .failed = gateway.status { true } else { false }
    }

    /// The sessions the search matches, separated by status group.
    private var sections: [SessionSection] {
        SessionSection.sections(from: gateway.sessions, matching: search, group: gateway.group(of:))
    }

    private func rowBackground(for group: SessionGroup, selected: Bool, isUnread: Bool, hasFailed: Bool) -> some View {
        let base = Color(.secondarySystemGroupedBackground)
        let tint: Color? = switch group {
        case .unread: Color.accentColor.opacity(scheme == .dark ? 0.16 : 0.11)
        case .pinned: isUnread ? Color.accentColor.opacity(scheme == .dark ? 0.16 : 0.11) : nil
        case .needs: (hasFailed ? Color.red : Color.orange).opacity(scheme == .dark ? 0.15 : 0.10)
        case .running, .read: nil
        }
        return base.overlay {
            if selected { Color.accentColor.opacity(0.18) } else if let tint { tint }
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

private struct SessionSectionHeader: View {
    let group: SessionGroup
    let count: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            if group == .pinned {
                Image(systemName: "pin.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else if group == .unread {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
            Text(group.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(titleColor)
            if group == .unread || group == .needs {
                Text(count, format: .number)
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(titleColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(titleColor.opacity(scheme == .dark ? 0.24 : 0.14), in: Capsule())
            } else {
                Text(count, format: .number)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            Spacer(minLength: 0)
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(group.title), \(count)")
    }

    private var titleColor: Color {
        switch group {
        case .needs: SessionGroupTint.needsText(for: scheme)
        case .unread: SessionGroupTint.unreadText(for: scheme)
        case .pinned, .running, .read: .secondary
        }
    }
}

private enum SessionGroupTint {
    static func unreadText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .accentColor : Color(red: 0.0, green: 0.38, blue: 0.84)
    }

    static func needsText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .orange : Color(red: 0.72, green: 0.34, blue: 0.0)
    }
}

private struct SessionRow: View {
    let session: Session
    let group: SessionGroup
    let isUnread: Bool
    let isPinned: Bool
    let isLive: Bool
    @Environment(\.colorScheme) private var scheme
    private var model: String { ModelShorthand.name(session.model) }
    private var hasFailed: Bool { session.state == "failed" }
    private var isEmphasized: Bool { isUnread || group == .needs }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if group != .read {
                StateMark(group: group, isUnread: isUnread, hasFailed: hasFailed, isLive: isLive)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(session.title)
                    .font(isEmphasized ? .body.weight(.semibold) : .body)
                    .foregroundStyle(titleColor)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if session.isFork {
                        Image(systemName: "arrow.triangle.branch")
                            .imageScale(.small)
                            .accessibilityLabel("Forked")
                    }
                    // Only the project gives way when the line is full.
                    Text(session.project)
                    if !model.isEmpty { Text("· \(model)").layoutPriority(1) }
                    Spacer(minLength: 8)
                    if isPinned, group != .pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Pinned")
                    }
                    Text(session.updatedAt, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                        .font(isEmphasized ? .caption.weight(.semibold) : .caption)
                        .foregroundStyle(timeColor)
                        .monospacedDigit()
                        .layoutPriority(1)
                }
                .font(.caption)
                .foregroundStyle(metadataColor)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .opacity(isLive ? 1 : 0.55)
        .animation(.easeInOut(duration: 0.25), value: isLive)
        .accessibilityElement(children: .combine)
        .accessibilityValue(group == .read ? "Read" : "")
    }

    private var titleColor: Color {
        switch group {
        case .pinned, .needs, .unread, .running: .primary
        case .read: Color.primary.opacity(scheme == .dark ? 0.72 : 0.75)
        }
    }

    private var metadataColor: Color {
        isEmphasized ? Color.primary.opacity(scheme == .dark ? 0.65 : 0.6) : .secondary
    }

    private var timeColor: Color {
        if isUnread { return SessionGroupTint.unreadText(for: scheme) }
        switch group {
        case .needs: return hasFailed ? .red : SessionGroupTint.needsText(for: scheme)
        case .pinned, .unread, .running, .read: return .secondary
        }
    }
}

private struct StateMark: View {
    let group: SessionGroup
    let isUnread: Bool
    let hasFailed: Bool
    let isLive: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size))
            .foregroundStyle(color)
            .overlay { if isSpinning { RunningDot() } }
            .frame(width: 14)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    /// Not while disconnected: it may have finished since.
    private var isSpinning: Bool { group == .running && isLive }

    private var size: CGFloat {
        switch group {
        case .pinned: 11
        case .needs: 13
        case .unread: 10
        case .running, .read: 9
        }
    }

    private var symbol: String {
        switch group {
        case .pinned: "pin.fill"
        case .needs: hasFailed ? "xmark.circle.fill" : "exclamationmark.circle.fill"
        case .unread, .running, .read: "circle.fill"
        }
    }

    private var color: Color {
        switch group {
        case .pinned: isUnread ? .accentColor : .secondary
        case .needs: hasFailed ? .red : .orange
        case .unread: .accentColor
        case .running: isSpinning ? .clear : .secondary
        case .read: .clear
        }
    }

    private var label: String {
        switch group {
        case .pinned: isUnread ? "Pinned, not read" : "Pinned"
        case .needs: hasFailed ? "Failed" : "Waiting for you"
        case .unread: "Finished, not read"
        case .running: "Working"
        case .read: "Read"
        }
    }
}

/// The Mac sidebar's RunningDot: a steady center and a fading arc, one orbit every 1.5s.
private struct RunningDot: View {
    var size: CGFloat = 14
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var spinning = false

    private var ink: Color {
        scheme == .dark
            ? Color(red: 0.60, green: 0.54, blue: 0.97)
            : Color(red: 0.42, green: 0.33, blue: 0.85)
    }

    var body: some View {
        ZStack {
            Circle().fill(ink.opacity(0.85)).frame(width: size * 0.4, height: size * 0.4)
            if reduceMotion {
                Circle().strokeBorder(ink, lineWidth: 1.5)
            } else {
                Circle().trim(from: 0, to: 0.32)
                    .stroke(
                        AngularGradient(colors: [ink.opacity(0), ink], center: .center,
                                        startAngle: .zero, endAngle: .degrees(360 * 0.32)),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .padding(0.8)
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .animation(.linear(duration: 1.5).repeatForever(autoreverses: false), value: spinning)
                    .onAppear { spinning = true }
                    .onDisappear { spinning = false }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct ConnectingStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack {
            RunningDot(size: 24)
            configuration.label
        }
        .foregroundStyle(.secondary)
    }
}
