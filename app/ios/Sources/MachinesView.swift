import SwiftUI

/// A computer's state as a mark. The shapes differ too, so it doesn't rest on color alone.
struct MachineMark: View {
    let state: MachineState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(color)
            .symbolEffect(.pulse, isActive: isBusy && !reduceMotion)
            .frame(width: 16, height: 14)
            .accessibilityLabel(state.title)
    }

    private var size: CGFloat {
        switch state {
        case .connected, .available, .unknown, .checking, .connecting, .updating: 10
        default: 13
        }
    }

    private var isBusy: Bool {
        switch state {
        case .updating, .connecting, .checking, .reconnecting: true
        default: false
        }
    }

    private var symbol: String {
        switch state {
        case .connected: "circle.fill"
        case .available: "circle"
        case .updating, .connecting, .checking, .unknown: "circle.dotted"
        case .reconnecting: "arrow.triangle.2.circlepath"
        case .unreachable: "circle.slash"
        case .refused, .incompatible: "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch state {
        case .connected: .green
        case .available: .blue
        case .reconnecting: .orange
        case .refused, .incompatible: .red
        default: .secondary
        }
    }
}

/// "Last seen 4 min ago", which goes on counting while it is on screen.
struct LastSeen: View {
    let date: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            Text(Self.text(date, now: context.date))
        }
    }

    static func text(_ date: Date?, now: Date) -> String {
        guard let date else { return "Not seen yet" }
        guard now.timeIntervalSince(date) >= 60 else { return "Last seen just now" }
        let format = RelativeDateTimeFormatter()
        format.unitsStyle = .short
        return "Last seen \(format.localizedString(for: date, relativeTo: now))"
    }
}

/// Every computer this phone knows: whether it answers, when it last did, and which one
/// the app controls.
struct MachinesView: View {
    private static let checkSeconds = 30.0

    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.servers) { server in
                        MachineRow(server: server) {
                            store.isShowingComputers = false
                            store.select(server.id)
                        } ping: {
                            Task { await gateway.ping(server) }
                        }
                        .swipeActions {
                            Button("Remove", systemImage: "trash", role: .destructive) {
                                // The one in use takes the screen under this sheet with it.
                                if store.selected?.id == server.id { store.isShowingComputers = false }
                                store.remove(server)
                                gateway.machines.forget(server.id)
                            }
                        }
                    }
                } footer: {
                    Text("Tap a computer to control it. A sleeping Mac can't be woken from here: "
                        + "to keep one reachable, turn on Keep Mac awake in its Pcode Settings.")
                }
            }
            .navigationTitle("Computers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { store.isShowingComputers = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Add a Computer", systemImage: "plus") { store.isAdding = true }
                }
            }
            .refreshable { await checkAll() }
            .task {
                while !Task.isCancelled {
                    await checkAll()
                    try? await Task.sleep(for: .seconds(Self.checkSeconds))
                }
            }
            .onChange(of: scenePhase) {
                if scenePhase == .active { Task { await checkAll() } }
            }
            .onDisappear { gateway.machines.forgetChecks() }
            .sheet(isPresented: Binding { store.isAdding } set: { store.isAdding = $0 }) {
                ConnectView {
                    store.isAdding = false
                } onAdd: {
                    store.isAdding = false
                    store.isShowingComputers = false
                }
            }
        }
    }

    private func checkAll() async {
        await withTaskGroup(of: Void.self) { group in
            for server in store.servers {
                group.addTask { await gateway.ping(server) }
            }
        }
    }
}

private struct MachineRow: View {
    let server: Server
    let select: () -> Void
    let ping: () -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store

    private var isSelected: Bool { store.selected?.id == server.id }

    var body: some View {
        let state = gateway.state(of: server)
        HStack(spacing: 10) {
            Button(action: select) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    MachineMark(state: state).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(server.name).foregroundStyle(Color.primary)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityLabel("Selected")
                            }
                        }
                        detail(state)
                        if let advice = state.advice {
                            Text(advice).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("computer")
            if gateway.machines.asking.contains(server.id) {
                ProgressView().frame(minWidth: 52)
            } else {
                Button("Ping", action: ping)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .font(.footnote)
                    .accessibilityLabel("Ping \(server.name)")
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func detail(_ state: MachineState) -> some View {
        switch state {
        case .connected, .available:
            let latency = gateway.machines.latency[server.id].map { " · answered in \($0) ms" } ?? ""
            let way = state == .connected && gateway.isRelayed ? " through a relay" : ""
            Text(state == .connected ? "Connected\(way), up to date\(latency)" : "Available\(latency)")
        default:
            HStack(spacing: 4) {
                Text(state.title)
                Text("·")
                LastSeen(date: gateway.machines.lastSeen[server.id])
            }
        }
    }
}

/// Says that what is on screen is not live, and why.
struct ConnectionNotice: View {
    let server: Server

    @Environment(Gateway.self) private var gateway

    var body: some View {
        let state = gateway.state(of: server)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            MachineMark(state: state).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.title)
                    .font(.subheadline.weight(.medium))
                Group {
                    if let advice = state.advice { Text(advice) }
                    LastSeen(date: gateway.machines.lastSeen[server.id])
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Try Again") { gateway.retry() }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .font(.footnote)
        }
    }
}
