import SwiftUI

struct SessionListView: View {
    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store
    @State private var path: [String] = []
    @State private var isStarting = false
    @State private var isAdding = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if case .failed(let message) = gateway.status {
                    Label(message, systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section(store.selected?.name ?? "") {
                    ForEach(gateway.sessions) { session in
                        NavigationLink(value: session.id) { SessionRow(session: session) }
                            .accessibilityIdentifier("session")
                    }
                }
                .textCase(nil)
            }
            .overlay {
                if gateway.sessions.isEmpty {
                    switch gateway.status {
                    case .connected:
                        ContentUnavailableView(
                            "No sessions running", systemImage: "terminal",
                            description: Text(gateway.projects.isEmpty
                                ? "Start one in pcode on your Mac." : "Start one with the pencil above."))
                    case .connecting, .disconnected:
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
            .sheet(isPresented: $isAdding) { ConnectView { isAdding = false } }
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

    /// The computers this phone knows, to switch between.
    private var computers: some View {
        Menu {
            Picker("Computer", selection: Binding { store.selected?.id } set: { id in
                if let id { store.select(id) }
            }) {
                ForEach(store.servers) { Text($0.name).tag(Optional($0.id)) }
            }
            Button("Add a Computer", systemImage: "plus") { isAdding = true }
            if let server = store.selected {
                Button("Remove \(server.name)", systemImage: "trash", role: .destructive) {
                    store.remove(server)
                }
            }
        } label: {
            Label(store.selected?.name ?? "", systemImage: "desktopcomputer")
                .labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("Connection")
    }
}

private struct SessionRow: View {
    let session: Session

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StateDot(state: session.state, unseen: session.unseen)
            VStack(alignment: .leading, spacing: 3) {
                Text(session.title).lineLimit(2)
                HStack(spacing: 4) {
                    Text(session.project)
                    Text("·")
                    Text(session.shortModel)
                    Spacer()
                    Text(session.updatedAt, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct StateDot: View {
    let state: String
    let unseen: Bool

    var body: some View {
        Image(systemName: state == "waiting" ? "exclamationmark.circle.fill" : "circle.fill")
            .font(.system(size: state == "waiting" ? 13 : 9))
            .foregroundStyle(color)
            .symbolEffect(.pulse, isActive: state == "working")
            .frame(width: 14)
            .accessibilityLabel(label)
    }

    private var color: Color {
        switch state {
        case "waiting": .orange
        case "working", "starting": .green
        default: unseen ? .blue : Color(.systemGray4)
        }
    }

    private var label: String {
        switch state {
        case "waiting": "Waiting for you"
        case "working", "starting": "Working"
        default: unseen ? "Finished, not read" : "Idle"
        }
    }
}
