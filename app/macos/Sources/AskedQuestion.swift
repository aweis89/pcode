import AppKit
import SwiftUI

extension AskedQuestion {
    var payload: [String: Any] {
        [
            "question": question, "header": header, "multi_select": multiSelect,
            "options": options.map {
                ["label": $0.label, "description": $0.detail, "recommended": $0.recommended] as [String: Any]
            },
        ]
    }
}

/// The answer being put together for one request. Every surface showing that request (the
/// card in the session, the floating panel, the Inbox, the menu bar) shares one draft, so an
/// answer started in one can be finished in another.
@MainActor
final class QuestionDraft: ObservableObject {
    enum Phase: Equatable { case answering, sending, sent, failed }

    struct Answer: Equatable {
        var picked: Set<Int> = []
        var typed = ""
        /// Left for the agent to decide.
        var skipped = false

        var trimmed: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }
        /// Whether it says something, rather than leaving it to the agent.
        var hasWords: Bool { !picked.isEmpty || !trimmed.isEmpty }
        var isEmpty: Bool { !hasWords && !skipped }
    }

    enum Key: Equatable { case digit(Int), up, down, left, right, enter, skip, several }

    static let skipped = AnsweredQuestion.skippedText

    let questions: [AskedQuestion]
    @Published private(set) var step = 0
    @Published private(set) var answers: [Answer]
    /// The option the arrow keys are on.
    @Published private(set) var highlighted: Int?
    @Published private(set) var phase = Phase.answering
    /// Pick-one questions the user chose to give several answers to: the agent asked for one,
    /// but its answers can go together.
    @Published private var widened: Set<Int> = []
    /// Put away in its session, to read what led to it.
    @Published var folded = false
    private var openRequested = false
    @Published private(set) var sentIndices: Set<Int> = []
    private let deliver: @MainActor (String, [Int: AnsweredQuestion]) async -> Bool

    convenience init(_ questions: [AskedQuestion], deliver: @escaping @MainActor (String) async -> Bool) {
        self.init(questions, sentAnswers: [:]) { text, _ in await deliver(text) }
    }

    init(
        _ questions: [AskedQuestion], sentAnswers: [Int: AnsweredQuestion],
        deliver: @escaping @MainActor (String, [Int: AnsweredQuestion]) async -> Bool
    ) {
        self.questions = questions
        self.deliver = deliver
        answers = questions.map { _ in Answer() }
        for (index, sent) in sentAnswers where questions.indices.contains(index) {
            let options = questions[index].options
            let picked = Set(options.indices.filter { sent.picked.contains(options[$0].label) })
            answers[index] = Answer(picked: picked, typed: sent.typed, skipped: sent.skipped)
            sentIndices.insert(index)
        }
        step = questions.indices.first { !sentIndices.contains($0) } ?? 0
    }

    /// The user asked to see it again, which a draft in the editor doesn't stop.
    func open() {
        openRequested = true
        folded = false
    }

    /// Whether the user just opened it, once: the card then takes the keyboard.
    func takeOpenRequest() -> Bool {
        defer { openRequested = false }
        return openRequested
    }

    var current: AskedQuestion { questions[step] }
    var answer: Answer { answers[step] }
    var multiSelect: Bool { current.multiSelect || widened.contains(step) }
    /// Only a pick-one question needs the switch: a pick-any one takes a single answer too.
    var showsModeSwitch: Bool { !current.multiSelect && current.options.count > 1 }
    var canSwitchMode: Bool {
        showsModeSwitch && (answer.picked.isEmpty || (answer.picked.count == 1 && answer.trimmed.isEmpty))
    }
    var isLast: Bool { step == questions.count - 1 }
    private var ready: [Int] { answers.indices.filter { !sentIndices.contains($0) && !answers[$0].isEmpty } }
    var unsentCount: Int { ready.count }
    var remainingCount: Int { questions.count - sentIndices.count - unsentCount }
    var isComplete: Bool { remainingCount == 0 }
    var isStarted: Bool { unsentCount > 0 }
    var isBusy: Bool { phase == .sending || phase == .sent }
    /// What the one button does. A pick needs none: it moves on, and the last one sends. Only
    /// the reader knows when they are done typing, or ticking answers off.
    var buttonTitle: String {
        if phase == .failed { return "Try Again" }
        if !answer.hasWords { return "Skip" }
        return nextOpen == nil ? "Done" : "Next"
    }
    var canSkip: Bool { !answer.hasWords && !isBusy && phase != .failed }
    var canAdvance: Bool { !answer.isEmpty && !isBusy }

    private var nextOpen: Int? {
        let order = Array(questions.indices[(step + 1)...]) + Array(questions.indices[..<step])
        return order.first { !sentIndices.contains($0) && answers[$0].isEmpty }
    }

    func title(of index: Int) -> String {
        questions[index].header.isEmpty ? "\(index + 1)" : questions[index].header
    }

    func show(_ index: Int) {
        guard questions.indices.contains(index), !sentIndices.contains(index), !isBusy else { return }
        step = index
        highlighted = nil
    }

    func type(_ text: String) {
        guard !isBusy, text != answer.typed else { return }
        answers[step].typed = text
        answers[step].skipped = false
        // Their own words replace a pick, and add to a pick-any answer.
        if !multiSelect, !answer.trimmed.isEmpty { answers[step].picked = [] }
        if phase == .failed { phase = .answering }
    }

    /// Between picking one answer and picking several. Never sends anything.
    func switchMode() {
        guard canSwitchMode, !isBusy else { return }
        if phase == .failed { phase = .answering }
        widened.formSymmetricDifference([step])
    }

    func pick(_ index: Int) {
        guard !isBusy, current.options.indices.contains(index) else { return }
        highlighted = nil
        if phase == .failed { phase = .answering }
        if multiSelect {
            answers[step].picked.formSymmetricDifference([index])
            answers[step].skipped = false
            return
        }
        answers[step] = Answer(picked: [index])
        advance()
    }

    /// Leave this one to the agent.
    func skip() {
        guard canSkip else { return }
        answers[step] = Answer(skipped: true)
        advance()
    }

    func pressButton() {
        if phase == .failed { sendPartial() } else if canSkip { skip() } else { advance() }
    }

    /// On to the next question without an answer, or send them all.
    func advance() {
        guard canAdvance else { return }
        if let nextOpen { show(nextOpen) } else { sendPartial() }
    }

    func handle(_ key: Key) -> Bool {
        guard !isBusy else { return false }
        let count = current.options.count
        switch key {
        case .digit(let number):
            guard (1...max(count, 1)).contains(number), count > 0 else { return false }
            pick(number - 1)
        case .up, .down:
            guard count > 0 else { return false }
            let from = highlighted ?? (key == .down ? -1 : count)
            highlighted = min(max(from + (key == .down ? 1 : -1), 0), count - 1)
        case .skip:
            guard canSkip else { return false }
            skip()
        case .several:
            guard canSwitchMode else { return false }
            switchMode()
        case .left:
            if let previous = (0..<step).last(where: { !sentIndices.contains($0) }) { show(previous) }
        case .right:
            if let next = questions.indices.first(where: { $0 > step && !sentIndices.contains($0) }) { show(next) }
        case .enter:
            if let highlighted { pick(highlighted) } else if phase == .failed { sendPartial() } else { advance() }
        }
        return true
    }

    /// What the agent reads and what the transcript styles: each question with its header,
    /// picked option(s), typed prose, or skipped note.
    var entries: [AnsweredQuestion] {
        zip(questions, answers).map { question, answer in
            let picks = answer.picked.sorted().map { question.options[$0].label }
            return AnsweredQuestion(
                header: question.header,
                question: question.question,
                picked: answer.skipped ? [] : picks,
                typed: answer.skipped ? "" : answer.trimmed,
                skipped: answer.skipped
            )
        }
    }

    var text: String {
        let entries = entries
        let reply = AnsweredQuestion.format(ready.map { entries[$0] })
        let pending = questions.indices.compactMap { index -> String? in
            guard !sentIndices.contains(index), answers[index].isEmpty else { return nil }
            let question = questions[index]
            return question.header.isEmpty ? question.question : question.header
        }
        return pending.isEmpty ? reply : reply + AnsweredQuestion.pendingPrefix + pending.joined(separator: ", ")
    }

    /// The prompt contains only this batch. The attention flag keeps all sent
    /// answers under the original indices so any surface can resume the draft.
    func sendPartial() {
        let batch = ready
        guard !batch.isEmpty, !isBusy else { return }
        let sent = sentIndices.union(batch)
        let entries = entries
        let progress = Dictionary(uniqueKeysWithValues: sent.map { ($0, entries[$0]) })
        let text = text
        phase = .sending
        Task {
            guard await deliver(text, progress) else { phase = .failed; return }
            sentIndices = sent
            highlighted = nil
            if let next = questions.indices.first(where: { !sent.contains($0) }) {
                step = next
                phase = .answering
            } else {
                phase = .sent
            }
        }
    }
}

/// Keyed registry on `ComposerSession` tracking active unfolded question cards so overlapping
/// Peek and column views never clobber each other's focus routing or popover revealers.
final class QuestionCoverRegistry {
    private struct WeakView { weak var view: NSView? }
    private var revealers: [UUID: () -> Bool] = [:]
    private var focusHandlers: [UUID: () -> Bool] = [:]
    private var keyViews: [UUID: WeakView] = [:]

    func setRevealer(id: UUID, _ reveal: (() -> Bool)?) {
        if let reveal { revealers[id] = reveal } else { revealers.removeValue(forKey: id) }
    }

    func setFocus(id: UUID, view: NSView?, focus: (() -> Bool)?) {
        if let focus {
            focusHandlers[id] = focus
            keyViews[id] = WeakView(view: view)
        } else {
            focusHandlers.removeValue(forKey: id)
            keyViews.removeValue(forKey: id)
        }
    }

    func focusIfActive() -> Bool {
        focusHandlers.values.contains { $0() }
    }

    func revealIfHidden() -> Bool {
        revealers.values.contains { $0() }
    }

    func owns(_ view: NSView) -> Bool {
        keyViews.values.contains { box in
            guard let target = box.view else { return false }
            return view === target || view.isDescendant(of: target)
        }
    }
}

/// Observes only `attentionStore`, `pane.sessionID`, and the active `QuestionDraft.folded`
/// around the lower composer tray (never the transcript above it), so the editor hides on
/// frame 1 with zero flash or transcript bounce.
struct SessionQuestionScope<Content: View>: View {
    let workspace: Workspace?
    let pane: SessionPane
    let interactive: Bool
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        if interactive, let workspace {
            ActiveObserver(workspace: workspace, pane: pane, content: content)
        } else {
            content(false)
        }
    }

    private struct ActiveObserver: View {
        @ObservedObject private var attentionStore: SessionAttentionStore
        @ObservedObject var pane: SessionPane
        let content: (Bool) -> Content

        init(workspace: Workspace, pane: SessionPane, content: @escaping (Bool) -> Content) {
            attentionStore = workspace.resources.attention
            self.pane = pane
            self.content = content
        }

        var body: some View {
            if let event = attentionStore.question(for: pane.sessionID) {
                DraftObserver(draft: attentionStore.notificationWatcher.draft(for: event), content: content)
            } else {
                content(false)
            }
        }
    }

    private struct DraftObserver: View {
        @ObservedObject var draft: QuestionDraft
        let content: (Bool) -> Content
        var body: some View { content(!draft.folded) }
    }
}

/// The question a session is waiting on, right above its composer (and replacing the editor
/// while unfolded so the transcript and options have more room).
struct SessionQuestionHost: View {
    @ObservedObject private var attentionStore: SessionAttentionStore
    @ObservedObject var pane: SessionPane
    let maxHeight: CGFloat
    let verticalPadding: CGFloat
    let hidesEditor: Bool
    let keepsEditor: Bool
    /// The editor is there to hold a folded question (`SessionQuestionButton`).
    let foldsIntoEditor: Bool

    init(
        workspace: Workspace,
        pane: SessionPane,
        maxHeight: CGFloat,
        verticalPadding: CGFloat = 0,
        hidesEditor: Bool = false,
        keepsEditor: Bool = false,
        foldsIntoEditor: Bool = false
    ) {
        attentionStore = workspace.resources.attention
        self.pane = pane
        self.maxHeight = maxHeight
        self.verticalPadding = verticalPadding
        self.hidesEditor = hidesEditor
        self.keepsEditor = keepsEditor
        self.foldsIntoEditor = foldsIntoEditor
    }

    /// Whether an expanded question should hide the composer editor to make room.
    static func hidesComposer(
        interactive: Bool,
        viewingWorker: Bool,
        hasApproval: Bool,
        questionExpanded: Bool,
        keepsEditor: Bool
    ) -> Bool {
        interactive && !viewingWorker && !hasApproval && questionExpanded && !keepsEditor
    }

    /// Fold any open question in `pane` so the composer editor comes back cleanly.
    /// Returns true only when an active unfolded question was folded.
    @MainActor @discardableResult
    static func foldActiveQuestion(in workspace: Workspace?, pane: SessionPane) -> Bool {
        guard let workspace,
              let event = workspace.resources.attention.question(for: pane.sessionID) else { return false }
        let draft = workspace.resources.attention.notificationWatcher.draft(for: event)
        guard !draft.folded else { return false }
        draft.folded = true
        return true
    }

    var body: some View {
        if let event = attentionStore.question(for: pane.sessionID) {
            let watcher = attentionStore.notificationWatcher
            let draft = watcher.draft(for: event)
            UnlessFolded(draft: draft, applies: foldsIntoEditor) {
                SessionQuestionCard(
                    event: event, maxHeight: maxHeight, composer: pane.composer,
                    hidesEditor: hidesEditor,
                    keepsEditor: keepsEditor,
                    draft: draft, watcher: watcher)
                    .id(event.id).padding(.vertical, verticalPadding)
            }
        }
    }

    private struct UnlessFolded<Card: View>: View {
        @ObservedObject var draft: QuestionDraft
        let applies: Bool
        @ViewBuilder let card: Card
        var body: some View { if !(applies && draft.folded) { card } }
    }
}
