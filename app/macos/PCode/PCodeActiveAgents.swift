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

    /// Whether the Active Agents strip has any entries to show for the current turn.
    static func hasEntries(agents: [PCodeInspectorAgentItem], currentTurnIndex: Int?) -> Bool {
        agents.contains { $0.isActive || ($0.turnIndex != nil && $0.turnIndex == currentTurnIndex) }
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

/// What the status strip adds beside the phase, where the phase alone does not say what
/// the session is doing: what the running tool is working on, and that the workers the
/// parent is waiting for are themselves waiting for an answer.
enum PCodeActivityStripDetail: Equatable {
    case target(String)
    case workerQuestions(Int)

    static let targetLimit = 64

    var text: String {
        switch self {
        case .target(let target): return target
        case .workerQuestions(let count):
            return count == 1 ? "1 needs your answer" : "\(count) need your answer"
        }
    }

    /// - Parameters:
    ///   - phase: the phase the strip shows (`PCodeComposerStatus.phase`).
    ///   - hostPhase, target: the host's own phase and what follows it
    ///     (`PCodeHostClientState.phase`, `phaseTarget`).
    ///   - workerQuestions: active workers with a pending question.
    static func detail(busy: Bool, phase: String, hostPhase: String, target: String, workerQuestions: Int) -> Self? {
        guard busy else { return nil }
        // "Waiting for 2 sub-agents" would otherwise sit there while the wait is on the reader.
        if workerQuestions > 0 { return .workerQuestions(workerQuestions) }
        // The strip can word the phase its own way ("Working with 2 agents", "Waiting for
        // approval"); the target belongs to the host's phase only.
        guard phase == hostPhase else { return nil }
        let line = target.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !line.isEmpty else { return nil }
        return .target(line.count > targetLimit ? String(line.prefix(targetLimit - 1)) + "…" : line)
    }

    /// The bottom composer strip omits its inline worker summary when Activity's Active
    /// Agents strip is already showing those workers at the top of the pane. In Results
    /// (and non-switching panes such as Conductor or Peek) the top strip is absent, so the
    /// summary stays visible.
    static func showsWorkerSummary(
        busy: Bool,
        hasWorkerActivity: Bool,
        activeAgentsStripVisible: Bool
    ) -> Bool {
        busy && hasWorkerActivity && !activeAgentsStripVisible
    }
}
