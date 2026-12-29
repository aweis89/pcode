import SwiftUI

/// An alternate lens on the same session. Selection is independent of the grid's focus.
struct AgentThreads: View {
    @ObservedObject var store: InspectorAgentsStore
    let selected: String
    var scrollRequest: OverviewScrollTarget<String>? = nil
    let actions: InspectorActions
    let theme: TranscriptTheme
    let sessionDirectory: String?
    let showTranscript: (String) -> Void

    @State private var pendingMessage: String?
    private typealias Activity = InspectorActivityView
    private typealias Agent = InspectorAgentItem

    var body: some View {
        let agents = store.agents.sorted {
            $0.isActive == $1.isActive ? $0.createdSequence > $1.createdSequence : $0.isActive
        }
        let threads = agents.filter { store.conversationAgents(for: $0).last?.id == $0.id }
        if let current = store.currentConversationAgent(selected) ?? threads.first {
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
                        HStack {
                            if narrow {
                                Menu {
                                    ForEach(threads) { agent in
                                        Button(label(agent)) { store.overview.threadID = agent.id }
                                    }
                                } label: { Text(label(current)).lineLimit(1) }
                            } else {
                                Text(label(current)).font(.caption).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Button { showTranscript(current.id) } label: {
                                Label("Full transcript", systemImage: "arrow.up.right.square")
                                    .font(.caption).fixedSize()
                            }
                            .buttonStyle(.borderless)
                            .help("Open full worker transcript")
                        }
                        .padding(6)
                        Divider()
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
                .foregroundStyle(SessionAgents.isWaiting(agent) ? Color.pcodeAttention : Color.secondary)
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(current == agent.id ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(label(agent))
    }

    private struct ThreadPosition: Equatable {
        let request: OverviewScrollTarget<String>?
        let latest: String?
    }

    private func conversation(_ current: Agent) -> some View {
        let messages = store.conversation(for: current)
        let position = ThreadPosition(request: scrollRequest, latest: messages.last?.id)
        let runs = store.conversationAgents(for: current)
        let byRun = Dictionary(grouping: messages, by: \.agentID)
        return VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(runs) { run in
                            ForEach(byRun[run.id] ?? []) { message in
                                entry(message, run: run).id(message.id)
                            }
                            if let error = run.error, !error.isEmpty, error != run.reportMarkdown {
                                Text(error).foregroundStyle(.pcodeError).textSelection(.enabled)
                            }
                            if run.hasLiveOutput || !run.nestedCalls.isEmpty {
                                DisclosureGroup("Activity · \(run.nestedCalls.count) tool calls") {
                                    FittedEventTranscript(feed: store.streamFeed(for: run.id), theme: theme,
                                        typographyTransform: Activity.reportTypography,
                                        onInspectFile: { actions.openSource($0, $1, $2) })
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(14)
                }
                .onChange(of: position, initial: true) { old, new in
                    if let request = new.request {
                        store.overview.consumeThreadScrollRequest(request.nonce)
                    } else if old != new {
                        // A consumed link must not snap back to the latest message.
                        // Subsequent arrivals offer a jump instead of pulling the reader away.
                        if old.latest != new.latest { pendingMessage = new.latest }
                        return
                    }
                    guard let latest = new.latest else { return }
                    let target = new.request.flatMap { request in messages.first { $0.id == request.id }?.id } ?? latest
                    pendingMessage = target == latest ? nil : latest
                    if target == latest { store.overview.readThrough[current.id] = latest }
                    proxy.scrollTo(target, anchor: .top)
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
                AgentOverviewComposer(agent: current, actions: actions,
                    steering: store.overview.input(for: current.id), showQuestion: false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("worker-thread-\(current.id)")
    }

    private func entry(_ message: AgentMessage, run: Agent) -> some View {
        let worker = message.author == "Worker"
        return VStack(alignment: .leading, spacing: 5) {
            Label(message.isReport ? "Worker · Report" : message.author,
                  systemImage: worker ? "person.crop.square" : "arrow.turn.down.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(worker ? Color.accentColor : Color.secondary)
            if message.isReport {
                AgentOverviewReport(agent: run, agentsStore: store, actions: actions,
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
