import AppKit
import SwiftUI

/// One question of an `ask_user` call (`src/pcode/notifications.py`).
struct AskedQuestion: Equatable, Hashable, Codable, Sendable {
    struct Option: Equatable, Hashable, Codable, Sendable {
        let label: String
        var detail = ""
        var recommended = false

        private enum CodingKeys: String, CodingKey {
            case label, detail = "description", recommended
        }

        init(_ label: String, detail: String = "", recommended: Bool = false) {
            self.label = label
            self.detail = detail
            self.recommended = recommended
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = try c.decode(String.self, forKey: .label)
            detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
            recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
        }
    }

    let question: String
    var header = ""
    var options: [Option] = []
    var multiSelect = false

    private enum CodingKeys: String, CodingKey {
        case question, header, options, multiSelect = "multi_select"
    }

    init(_ question: String, header: String = "", options: [Option] = [], multiSelect: Bool = false) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        header = try c.decodeIfPresent(String.self, forKey: .header) ?? ""
        options = try c.decodeIfPresent([Option].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
    }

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

    enum Key: Equatable { case digit(Int), up, down, left, right, enter, skip }

    static let skipped = "No preference, use your judgment"

    let questions: [AskedQuestion]
    @Published private(set) var step = 0
    @Published private(set) var answers: [Answer]
    /// The option the arrow keys are on.
    @Published private(set) var highlighted: Int?
    @Published private(set) var phase = Phase.answering
    /// Folded to one line in its session, to read what led to it.
    @Published var folded = false
    private let deliver: @MainActor (String) async -> Bool

    init(_ questions: [AskedQuestion], deliver: @escaping @MainActor (String) async -> Bool) {
        self.questions = questions
        self.deliver = deliver
        answers = questions.map { _ in Answer() }
    }

    var current: AskedQuestion { questions[step] }
    var answer: Answer { answers[step] }
    var isLast: Bool { step == questions.count - 1 }
    var isComplete: Bool { !answers.contains { $0.isEmpty } }
    var isStarted: Bool { answers.contains { !$0.isEmpty } }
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
        return order.first { answers[$0].isEmpty }
    }

    func title(of index: Int) -> String {
        questions[index].header.isEmpty ? "\(index + 1)" : questions[index].header
    }

    func show(_ index: Int) {
        guard questions.indices.contains(index), !isBusy else { return }
        step = index
        highlighted = nil
    }

    func type(_ text: String) {
        guard !isBusy, text != answer.typed else { return }
        answers[step].typed = text
        answers[step].skipped = false
        // Their own words replace a pick, and add to a pick-any answer.
        if !current.multiSelect, !answer.trimmed.isEmpty { answers[step].picked = [] }
        if phase == .failed { phase = .answering }
    }

    func pick(_ index: Int) {
        guard !isBusy, current.options.indices.contains(index) else { return }
        highlighted = nil
        if phase == .failed { phase = .answering }
        if current.multiSelect {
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
        if canSkip { skip() } else { advance() }
    }

    /// On to the next question without an answer, or send them all.
    func advance() {
        guard canAdvance else { return }
        if let nextOpen { show(nextOpen) } else { send() }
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
        case .left: show(step - 1)
        case .right: show(step + 1)
        case .enter:
            if let highlighted { pick(highlighted) } else { advance() }
        }
        return true
    }

    /// What the agent reads: the bare answer to one question, or each question with its own.
    var text: String {
        let written = zip(questions, answers).map { question, answer in
            if answer.skipped { return Self.skipped }
            let picks = answer.picked.sorted().map { question.options[$0].label }
            return (picks + (answer.trimmed.isEmpty ? [] : [answer.trimmed])).joined(separator: ", ")
        }
        guard questions.count > 1 else { return written.first ?? "" }
        return zip(questions, written).map { "\($0.question) → \($1)" }.joined(separator: "\n")
    }

    private func send() {
        guard isComplete, !isBusy else { return }
        phase = .sending
        let text = text
        Task { phase = await deliver(text) ? .sent : .failed }
    }
}

/// The question, its answers as rows to click, and a field for anything else.
struct QuestionForm: View {
    @ObservedObject var draft: QuestionDraft
    /// Room the answers may take before they scroll.
    var maxAnswersHeight: CGFloat = 320
    /// Whether number keys pick an answer right now, which its numbers then show.
    var keysLive = false
    /// Each change puts the cursor in the text field.
    var typeRequests = 0
    var typingChanged: (Bool) -> Void = { _ in }
    /// Return was pressed in the text field, which may be gone with its question a moment later.
    var submitted: () -> Void = {}
    @FocusState private var typing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var answersHeight: CGFloat = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if draft.questions.count > 1 { steps }
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: draft.current.question)
                        .font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)
                    if draft.current.multiSelect {
                        Text("Pick any that apply").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(Array(draft.current.options.enumerated()), id: \.offset) { index, option in
                            QuestionOptionRow(
                                number: index + 1, option: option, multiSelect: draft.current.multiSelect,
                                picked: draft.answer.picked.contains(index), highlighted: draft.highlighted == index,
                                sent: draft.phase == .sent, keyLive: keysLive && !draft.isBusy
                            ) {
                                if !Self.isSecondClick { draft.pick(index) }
                            }
                                .opacity(draft.isBusy && !draft.answer.picked.contains(index) ? 0.4 : 1)
                        }
                        ownAnswer.opacity(draft.isBusy && draft.answer.trimmed.isEmpty ? 0.4 : 1)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answersHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(answersHeight, maxAnswersHeight))
            }
            .id(draft.step)
            .transition(.opacity)
            if showsFooter { footer }
        }
        // Not `disabled`, which would dim the answer just given with the rest.
        .allowsHitTesting(!draft.isBusy)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.step)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.phase)
    }

    /// A pick-one answer moves on by itself, so the button is only for what doesn't. A lone
    /// pick also says "Sent" in its own row, where the click was, and the card keeps its size.
    private var showsFooter: Bool {
        draft.phase == .failed || draft.current.multiSelect || !draft.answer.trimmed.isEmpty
            || (draft.questions.count > 1 && !draft.answer.isEmpty)
    }

    /// The second half of a double-click, which would land on the next question. Only a mouse
    /// event may be asked for its click count; any other raises.
    private static var isSecondClick: Bool {
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown
        else { return false }
        return event.clickCount > 1
    }

    private var steps: some View {
        ChipFlowLayout {
            ForEach(draft.questions.indices, id: \.self) { index in
                let current = index == draft.step
                let answered = !draft.answers[index].isEmpty
                let skipped = draft.answers[index].skipped
                Button { draft.show(index) } label: {
                    HStack(spacing: 4) {
                        if answered { Image(systemName: skipped ? "minus" : "checkmark").font(.system(size: 8.5, weight: .bold)) }
                        Text(verbatim: draft.title(of: index))
                    }
                    .font(.system(size: 11, weight: current ? .semibold : .medium))
                    .foregroundStyle(current ? Color.accentColor : .secondary)
                    .padding(.horizontal, 9).padding(.vertical, 3.5)
                    .background(
                        current ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.06), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(draft.questions[index].question)
                .accessibilityLabel("Question \(index + 1): \(draft.questions[index].question)")
                .accessibilityValue(skipped ? "Skipped" : answered ? "Answered" : "Not answered")
                .accessibilityAddTraits(current ? .isSelected : [])
            }
        }
    }

    private var ownAnswer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "pencil")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            TextField(
                draft.current.options.isEmpty ? "Type your answer…" : "Something else…",
                text: Binding(get: { draft.answer.typed }, set: { draft.type($0) }), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...5)
                .focused($typing)
                .onChange(of: typing) { _, typing in typingChanged(typing) }
                .onChange(of: typeRequests) { typing = true }
                .onSubmit {
                    // Or the next question's field takes over, and its numbers can't be pressed.
                    typing = false
                    draft.advance()
                    submitted()
                }
                .accessibilityLabel("Your own answer")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    draft.answer.trimmed.isEmpty ? Color.primary.opacity(0.08) : Color.accentColor.opacity(0.55)))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            switch draft.phase {
            case .sent:
                Label("Sent", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.pcodeSuccess)
            case .failed:
                Text("Couldn’t send. Try again, or open the session.")
                    .font(.system(size: 11.5)).foregroundStyle(.pcodeError)
            case .sending, .answering: EmptyView()
            }
            Spacer(minLength: 0)
            if draft.phase == .sending { ProgressView().controlSize(.small) }
            if draft.phase != .sent {
                Button { if !Self.isSecondClick { draft.pressButton() } } label: {
                    HStack(spacing: 6) {
                        Text(draft.buttonTitle)
                        if keysLive && draft.canSkip { QuickKeycap(key: "s", size: .small, highlighted: true) }
                    }
                }
                .buttonStyle(QuestionButtonStyle(prominent: !draft.canSkip))
                .disabled(draft.isBusy)
                .help(draft.canSkip ? "Let the agent decide" : "")
            }
        }
        .frame(minHeight: 24)
    }
}

/// Prominent even in a window that isn't active, as the floating panel usually isn't;
/// `.borderedProminent` goes grey there.
private struct QuestionButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(isEnabled && prominent ? Color.pcodeOnAccent : .secondary)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(
                isEnabled && prominent ? Color.accentColor : Color.primary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Rectangle())
    }
}

private struct QuestionOptionRow: View {
    let number: Int
    let option: AskedQuestion.Option
    let multiSelect: Bool
    let picked: Bool
    let highlighted: Bool
    let sent: Bool
    let keyLive: Bool
    let action: () -> Void
    @State private var hovering = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 9, style: .continuous) }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                badge
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(verbatim: option.label)
                            .font(.system(size: 13, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                        if option.recommended {
                            Text("Recommended")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.13), in: Capsule())
                                .fixedSize()
                        }
                    }
                    if !option.detail.isEmpty {
                        Text(verbatim: option.detail)
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.top, 1.5)
                Spacer(minLength: 0)
                if sent && picked {
                    Text("Sent").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.pcodeSuccess)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(stroke))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(option.recommended ? "\(option.label), recommended" : option.label)
        .accessibilityHint(option.detail)
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }

    private var fill: Color {
        if picked { return Color.accentColor.opacity(0.14) }
        return Color.primary.opacity(hovering || highlighted ? 0.085 : 0.035)
    }

    private var stroke: Color {
        picked || highlighted ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08)
    }

    private var badge: some View {
        // Square for pick-any, round for pick-one, as checkboxes and radio buttons are.
        let shape = RoundedRectangle(cornerRadius: multiSelect ? 5 : 10, style: .continuous)
        return Group {
            if keyLive && !picked && number <= 9 {
                QuickKeycap(key: "\(number)", size: .small, highlighted: true)
            } else if picked {
                Image(systemName: "checkmark").font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.pcodeOnAccent)
            } else {
                Text("\(number)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 20, height: 20)
        .background(
            picked ? Color.accentColor : Color.primary.opacity(keyLive && number <= 9 ? 0 : 0.07), in: shape)
        .accessibilityHidden(true)
    }
}

/// The question a session is waiting on, right above its composer: that is where the reader
/// is when a turn ends, and typing a reply there answers it too.
struct SessionQuestionHost: View {
    @ObservedObject private var attentionStore: SessionAttentionStore
    @ObservedObject var pane: SessionPane
    let maxHeight: CGFloat
    let verticalPadding: CGFloat

    init(workspace: Workspace, pane: SessionPane, maxHeight: CGFloat, verticalPadding: CGFloat = 0) {
        attentionStore = workspace.resources.attention
        self.pane = pane
        self.maxHeight = maxHeight
        self.verticalPadding = verticalPadding
    }

    var body: some View {
        if let id = pane.sessionID, let event = attentionStore.event(for: id), event.kind == "question" {
            let watcher = attentionStore.notificationWatcher
            SessionQuestionCard(
                event: event, maxHeight: maxHeight, composer: pane.composer,
                dismiss: { attentionStore.dismiss(event.sessionID) },
                draft: watcher.draft(for: event), watcher: watcher)
                .id(event.id).padding(.vertical, verticalPadding)
        }
    }
}
