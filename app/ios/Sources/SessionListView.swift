import SwiftUI

struct SessionListView: View {
    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store
    @State private var path: [String] = []
    @State private var search = ""
    @State private var isStarting = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if isOffline, let server = store.selected {
                    ConnectionNotice(server: server)
                }
                ForEach(SessionGroup.allCases, id: \.self) { group in
                    let sessions = sessions(in: group)
                    if !sessions.isEmpty {
                        Section(group.title) {
                            ForEach(sessions) { session in
                                NavigationLink(value: session.id) {
                                    SessionRow(session: session, group: group, isLive: gateway.isListCurrent)
                                }
                                .accessibilityIdentifier("session")
                            }
                        }
                    }
                }
            }
            .searchable(
                text: $search, placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Title or project")
            .overlay {
                if gateway.sessions.isEmpty {
                    switch gateway.status {
                    case .connected where gateway.isListCurrent:
                        ContentUnavailableView(
                            "No sessions yet", systemImage: "terminal",
                            description: Text(gateway.projects.isEmpty
                                ? "Start one in pcode on your Mac." : "Start one with the pencil above."))
                    case .connecting, .disconnected, .connected:
                        ProgressView("Connecting")
                    case .failed:
                        EmptyView()
                    }
                }
            }
            .navigationTitle("Sessions")
            .navigationDestination(for: String.self) { TranscriptView(session: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { computers }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New Session", systemImage: "square.and.pencil") { isStarting = true }
                        .disabled(gateway.status != .connected || gateway.projects.isEmpty)
                }
            }
            .sheet(isPresented: $isStarting) {
                NewSessionView { session in
                    isStarting = false
                    path = [session]
                }
            }
            .sheet(isPresented: Binding { store.isShowingComputers } set: { store.isShowingComputers = $0 }) {
                MachinesView()
            }
        }
        #if DEBUG
        // Opens a session with no tap, for screenshots from `simctl`.
        .onChange(of: gateway.sessions.isEmpty) {
            if let id = ProcessInfo.processInfo.environment["PCODE_MOBILE_OPEN"], path.isEmpty {
                path = [id]
            }
        }
        #endif
    }

    /// What is listed is from before the connection was lost.
    private var isOffline: Bool {
        if case .failed = gateway.status { true } else { false }
    }

    private func sessions(in group: SessionGroup) -> [Session] {
        gateway.sessions.filter { session in
            gateway.group(of: session) == group
                && (search.isEmpty || session.title.localizedCaseInsensitiveContains(search)
                    || session.project.localizedCaseInsensitiveContains(search))
        }
    }

    /// The computer this list is from and whether it is live. Opens the others.
    private var computers: some View {
        Button { store.isShowingComputers = true } label: {
            HStack(spacing: 5) {
                if let server = store.selected {
                    MachineMark(state: gateway.state(of: server))
                    Text(server.name).lineLimit(1)
                }
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("Connection")
        .accessibilityLabel(store.selected?.name ?? "")
        .accessibilityValue(store.selected.map { gateway.state(of: $0).title } ?? "")
        .accessibilityHint("Shows your computers")
    }
}

private struct SessionRow: View {
    let session: Session
    let group: SessionGroup
    let isLive: Bool
    private var model: String { ModelShorthand.name(session.model) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StateMark(group: group, hasFailed: session.state == "failed", isLive: isLive)
            VStack(alignment: .leading, spacing: 3) {
                Text(session.title).lineLimit(2)
                HStack(spacing: 4) {
                    // Only the project gives way when the line is full.
                    Text(session.project)
                    if !model.isEmpty { Text("· \(model)").layoutPriority(1) }
                    Spacer(minLength: 8)
                    Text(session.updatedAt, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                        .monospacedDigit()
                        .layoutPriority(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .opacity(isLive ? 1 : 0.55)
        .animation(.easeInOut(duration: 0.25), value: isLive)
        .accessibilityElement(children: .combine)
    }
}

private struct StateMark: View {
    let group: SessionGroup
    let hasFailed: Bool
    let isLive: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: group == .needs ? 13 : 9))
            .foregroundStyle(color)
            .symbolEffect(.pulse, isActive: group == .running && isLive)
            .frame(width: 14)
            .accessibilityLabel(label)
    }

    private var symbol: String {
        guard group == .needs else { return "circle.fill" }
        return hasFailed ? "xmark.circle.fill" : "exclamationmark.circle.fill"
    }

    private var color: Color {
        switch group {
        case .needs: hasFailed ? .red : .orange
        case .unread: .blue
        case .running: isLive ? .green : .secondary
        case .read: .clear
        }
    }

    private var label: String {
        switch group {
        case .needs: hasFailed ? "Failed" : "Waiting for you"
        case .unread: "Finished, not read"
        case .running: "Working"
        case .read: "Read"
        }
    }
}
