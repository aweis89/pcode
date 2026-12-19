import Combine
import Foundation

/// The team working on a session's current turn, for the strip at the top of Activity
/// (`dev/session-display.md`, "Sub-agents are participants"): the parent as "Main" and one
/// entry per sub-agent with its current operation, clock and state. A value built from the
/// existing stores; it keeps no state of its own.
struct PCodeActiveAgents: Equatable {
    static let mainID = "main"

    enum State: Equatable, Sendable {
        case idle
        case running
        /// Blocked on a question only the reader (or the parent) can answer.
        case waiting
        case done
        case failed
        case cancelled

        var isFinished: Bool { self == .done || self == .failed || self == .cancelled }
    }

    struct Entry: Identifiable, Equatable {
        let id: String
        let isMain: Bool
        let title: String
        /// What it is doing now, or how it ended.
        let operation: String
        let state: State
        /// Start of a clock that is still running.
        var startedAt: Date? = nil
        /// How long a finished entry took.
        var elapsed: TimeInterval? = nil
        /// What a waiting worker asked.
        var question: String? = nil
        var model: String? = nil
    }

    /// Main first, then workers with a question, then the other running ones, then the
    /// finished ones that are listed. Empty when the strip is hidden.
    var entries: [Entry] = []
    /// Finished workers of this turn, listed or not.
    var finishedCount = 0
    var failedCount = 0
    var finishedExpanded = false
    /// `mainID`, or the worker whose stream the pane shows.
    var selectedID = PCodeActiveAgents.mainID

    var isVisible: Bool { !entries.isEmpty }
    /// The worker whose stream covers the transcript, if one is selected.
    var selectedWorkerID: String? { selectedID == Self.mainID ? nil : selectedID }
    var questionCount: Int { entries.reduce(0) { $0 + ($1.question == nil ? 0 : 1) } }

    /// "3 done", or "2 done · 1 failed": the finished workers folded into one control.
    var finishedLabel: String? {
        guard finishedCount > 0 else { return nil }
        let done = finishedCount - failedCount
        var parts: [String] = []
        if done > 0 { parts.append("\(done) done") }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        return parts.joined(separator: " · ")
    }

    /// - Parameters:
    ///   - agents: `PCodeInspectorAgentsStore.agents`, which holds every turn's workers.
    ///   - currentTurnIndex: the store's `currentTurnIndex`; workers of earlier turns are
    ///     left out unless they are still running.
    ///   - mainBusy, mainPhase, mainStartedAt: the composer's status, as the status strip
    ///     above the composer shows it.
    ///   - selection: the reader's selected worker, nil for Main.
    @MainActor
    static func build(
        agents: [PCodeInspectorAgentItem],
        currentTurnIndex: Int? = nil,
        mainBusy: Bool = false,
        mainPhase: String = "",
        mainStartedAt: Date? = nil,
        selection: String? = nil,
        finishedExpanded: Bool = false
    ) -> PCodeActiveAgents {
        let scoped = agents
            .filter { $0.isActive || ($0.turnIndex != nil && $0.turnIndex == currentTurnIndex) }
            .sorted { $0.createdSequence < $1.createdSequence }
        guard !scoped.isEmpty else { return PCodeActiveAgents() }

        let selected = selection.flatMap { id in scoped.first { $0.id == id }?.id }
        // Keep the strip up for the whole turn that has workers (even once every worker has
        // finished and the turn is idle), so finished workers stay inspectable via the
        // collapsed count and finishing a turn never removes the bar above visible text.
        // Starting the next turn advances `currentTurnIndex`, clearing `scoped` and hiding it.

        let asking = scoped.filter { $0.isActive && question(of: $0) != nil }
        let working = scoped.filter { $0.isActive && question(of: $0) == nil }
        let finished = scoped.filter { !$0.isActive }
        let listedFinished = finishedExpanded ? finished : finished.filter { $0.id == selected }

        var result = PCodeActiveAgents()
        result.entries = [mainEntry(busy: mainBusy, phase: mainPhase, startedAt: mainStartedAt)]
            + (asking + working + listedFinished).map(entry)
        result.finishedCount = finished.count
        result.failedCount = finished.reduce(0) { $0 + ($1.status == .failed ? 1 : 0) }
        result.finishedExpanded = finishedExpanded
        result.selectedID = selected ?? mainID
        return result
    }

    static func mainEntry(busy: Bool, phase: String, startedAt: Date?) -> Entry {
        let trimmed = phase.trimmingCharacters(in: .whitespacesAndNewlines)
        return Entry(
            id: mainID, isMain: true, title: "Main",
            // "Working" is the status strip's own word for a busy turn with no phase.
            operation: busy ? (trimmed.isEmpty ? "Working" : trimmed) : "Idle",
            state: busy ? .running : .idle,
            startedAt: busy ? startedAt : nil)
    }

    private static func question(of agent: PCodeInspectorAgentItem) -> String? {
        let text = agent.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    @MainActor
    private static func entry(_ agent: PCodeInspectorAgentItem) -> Entry {
        let asked = agent.isActive ? question(of: agent) : nil
        let state: State
        switch agent.status {
        case .running: state = asked == nil ? .running : .waiting
        case .waiting: state = .waiting
        case .completed: state = .done
        case .failed: state = .failed
        case .cancelled: state = .cancelled
        }
        let title = PCodeInspectorActivityView.cleanAgentTitle(for: agent)
        return Entry(
            id: agent.id, isMain: false,
            title: title.prefix(1).uppercased() + title.dropFirst(),
            operation: operation(of: agent, state: state),
            state: state,
            startedAt: agent.isActive ? agent.startedAt : nil,
            elapsed: agent.isActive ? nil : agent.elapsedSeconds,
            question: asked,
            model: agent.model)
    }

    private static func operation(of agent: PCodeInspectorAgentItem, state: State) -> String {
        switch state {
        case .waiting: return "Needs an answer"
        case .done: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        case .idle, .running:
            let phase = agent.activityPhase.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = phase.isEmpty ? "Working" : phase
            guard let step = agent.livePlan.first(where: { $0.status == "in_progress" }) else { return base }
            let label = (step.activeForm.isEmpty ? step.content : step.activeForm)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return label.isEmpty ? base : "\(base) · \(label)"
        }
    }
}

/// What the active agents strip remembers per pane (`pane.activeAgentsUI`): whose stream
/// the reader is looking at, and whether the finished workers are listed.
final class PCodeActiveAgentsUIState: ObservableObject {
    /// Nil is Main, the session's own transcript.
    @Published var selectedAgentID: String?
    @Published var finishedExpanded = false

    func select(_ id: String) {
        let next = id == PCodeActiveAgents.mainID ? nil : id
        if selectedAgentID != next { selectedAgentID = next }
    }

    /// Clear a selection whose worker is no longer part of the current turn's strip.
    func reconcile(with model: PCodeActiveAgents) {
        if selectedAgentID != nil && model.selectedWorkerID == nil {
            selectedAgentID = nil
        }
        if !model.isVisible && finishedExpanded {
            finishedExpanded = false
        }
    }
}

/// The foreground commands the main agent is running right now, from the host's tool events.
/// The Inspector's commands store can be a whole history behind while the Inspector is shut
/// (`PCodeSessionPane.applyOrDeferClosedInspectorEvent`), so the status strip reads this.
struct PCodeRunningCommands: Equatable {
    private(set) var commands: [(id: String, command: String)] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.commands.map(\.id) == rhs.commands.map(\.id)
            && lhs.commands.map(\.command) == rhs.commands.map(\.command)
    }

    /// The one command running, when it is the only one.
    var only: String? { commands.count == 1 ? commands[0].command : nil }

    mutating func apply(_ event: PCodeHostEvent) {
        switch event {
        case .toolStarted(let callID, let parentCallID, _, _, let command, _, _, _, _, _, let isBackgroundJob, _, _, _):
            let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard parentCallID.isEmpty, !isBackgroundJob, !callID.isEmpty, !text.isEmpty,
                  !commands.contains(where: { $0.id == callID }) else { return }
            commands.append((callID, text))
        case .toolSummary(let callID, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            commands.removeAll { $0.id == callID }
        case .turnStarted(_, let isSide, _, _, _):
            if !isSide { commands.removeAll() }
        case .turnEnded, .history, .conversationReset:
            commands.removeAll()
        default:
            break
        }
    }
}

/// `PCodeRunningCommands` for one pane, observed only by the status strip's detail label.
final class PCodeRunningCommandsState: ObservableObject {
    @Published private(set) var running = PCodeRunningCommands()

    func apply(_ event: PCodeHostEvent) {
        var next = running
        next.apply(event)
        if next != running { running = next }
    }
}

/// What the status strip adds beside the host's phase, where the phase alone does not say
/// what the session is doing: which command a lone running tool is, and that the workers
/// the parent is waiting for are themselves waiting for an answer.
enum PCodeActivityStripDetail: Equatable {
    case command(String)
    case workerQuestions(Int)

    static let commandLimit = 64

    var text: String {
        switch self {
        case .command(let command): return command
        case .workerQuestions(let count):
            return count == 1 ? "1 needs your answer" : "\(count) need your answer"
        }
    }

    /// - Parameters:
    ///   - phase: the host's phase (`PCodeComposerStatus.phase`).
    ///   - command: `PCodeRunningCommands.only`.
    ///   - workerQuestions: active workers with a pending question.
    static func detail(busy: Bool, phase: String, command: String?, workerQuestions: Int) -> Self? {
        guard busy else { return nil }
        // "Waiting for 2 agents" would otherwise sit there while the wait is on the reader.
        if workerQuestions > 0 { return .workerQuestions(workerQuestions) }
        // The host says "Working" while exactly one tool runs.
        guard phase == "Working", let command else { return nil }
        let line = command.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !line.isEmpty else { return nil }
        return .command(line.count > commandLimit ? String(line.prefix(commandLimit - 1)) + "…" : line)
    }
}
