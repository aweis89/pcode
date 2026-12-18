import SwiftUI

/// An alternate lens on the same session. Selection is independent of the grid's focus.
struct PCodeAgentThreads: View {
    @ObservedObject var store: PCodeInspectorAgentsStore
    let selected: String
    let actions: PCodeInspectorActions
    let theme: PCodeTranscriptTheme
    let sessionDirectory: String?

    @State private var pendingMessage: String?
    private typealias Activity = PCodeInspectorActivityView
    private typealias Agent = PCodeInspectorAgentItem

    var body: some View {
        let agents = store.agents.sorted { $0.createdSequence > $1.createdSequence }
        let threads = agents.filter { store.conversationAgents(for: $0).last?.id == $0.id }
        let selection = agents.first { $0.id == selected }
        if let current = selection.flatMap({ store.conversationAgents(for: $0).last }) ?? threads.first {
            GeometryReader { geometry in
                let narrow = geometry.size.width < 580
                HStack(spacing: 0) {
                    if !narrow {
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(threads) { agent in
                                    row(agent, current: current.id)
                                }
                            }.padding(6)
                        }
                        .frame(width: min(245, geometry.size.width * 0.32))
                        .background(Color.primary.opacity(0.025))
                        Divider()
                    }
                    VStack(spacing: 0) {
                        if narrow {
                            Menu {
                                ForEach(threads) { agent in
                                    Button(label(agent)) { store.overview.threadID = agent.id }
                                }
                            } label: { Text(label(current)).lineLimit(1) }
                            .padding(6)
                            Divider()
                        }
                        conversation(current).id(current.id)
                    }
                }
                .background(Color(nsColor: theme.background), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
            }
        }
    }

    private func label(_ agent: Agent) -> String {
        [agent.workerID, Activity.cleanAgentTitle(for: agent), Activity.statusLabel(for: agent.status)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func row(_ agent: Agent, current: String) -> some View {
        let messages = store.conversation(for: agent)
        let unread = current != agent.id && messages.last?.id != store.overview.readThrough[agent.id]
        return Button { store.overview.threadID = agent.id } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if unread { Circle().fill(Color.accentColor).frame(width: 7, height: 7).accessibilityLabel("Unread") }
                    Text(Activity.cleanAgentTitle(for: agent)).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                }
                HStack(spacing: 5) {
                    if let id = agent.workerID { Text(id).monospaced() }
                    Text(Activity.statusLabel(for: agent.status))
                    Spacer(minLength: 0)
                    Label("\(messages.count)", systemImage: "bubble.left")
                }
                .font(.caption).lineLimit(1)
                .foregroundStyle(PCodeSessionAgents.isWaiting(agent) ? Color.orange : Color.secondary)
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(current == agent.id ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(label(agent))
    }

    private func conversation(_ current: Agent) -> some View {
        let messages = store.conversation(for: current)
        let runs = store.conversationAgents(for: current)
        return VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(runs) { run in
                            ForEach(messages.filter { $0.agentID == run.id }) { message in
                                entry(message, run: run).id(message.id)
                            }
                            if let error = run.error, !error.isEmpty, error != run.reportMarkdown {
                                Text(error).foregroundStyle(.red).textSelection(.enabled)
                            }
                            if run.hasLiveOutput || !run.nestedCalls.isEmpty {
                                DisclosureGroup("Activity · \(run.nestedCalls.count) tool calls") {
                                    PCodeFittedEventTranscript(feed: store.streamFeed(for: run.id), theme: theme,
                                        typographyTransform: Activity.reportTypography,
                                        onInspectFile: { actions.openSource($0, $1, $2) })
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(14)
                }
                .onChange(of: messages.last?.id, initial: true) { old, id in
                    guard let id else { return }
                    if old == id {
                        pendingMessage = nil
                        store.overview.readThrough[current.id] = id
                        proxy.scrollTo(id, anchor: .top)
                    } else {
                        // Don't pull someone away from a brief or an expanded tool call.
                        pendingMessage = id
                    }
                }
                if let id = pendingMessage {
                    Button("Show latest message ↓") {
                        proxy.scrollTo(id, anchor: .top)
                        store.overview.readThrough[current.id] = id
                        pendingMessage = nil
                    }
                    .buttonStyle(.borderless).padding(.bottom, 6)
                }
            }
            if current.isActive {
                PCodeAgentOverviewComposer(agent: current, actions: actions,
                    steering: store.overview.input(for: current.id), showQuestion: false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("worker-thread-\(current.id)")
    }

    private func entry(_ message: PCodeAgentMessage, run: Agent) -> some View {
        let worker = message.author == "Worker"
        return VStack(alignment: .leading, spacing: 5) {
            Label(message.isReport ? "Worker · Report" : message.author,
                  systemImage: worker ? "person.crop.square" : "arrow.turn.down.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(worker ? Color.accentColor : Color.secondary)
            if message.isReport {
                PCodeAgentOverviewReport(agent: run, agentsStore: store, actions: actions,
                    theme: theme, sessionDirectory: sessionDirectory, embedded: true)
            } else {
                Text(message.text).font(.system(size: 13)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(worker ? 0 : 0.045), in: RoundedRectangle(cornerRadius: 9))
    }
}
