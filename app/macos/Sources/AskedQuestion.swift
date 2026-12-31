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

/// Compact step tabs for multi-question cards, shared between `SessionQuestionCard`'s header
/// and `QuestionForm` in popovers/panels.
struct QuestionStepTabs: View {
    @ObservedObject var draft: QuestionDraft
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ChipFlowLayout {
            ForEach(draft.questions.indices, id: \.self) { index in
                let current = index == draft.step
                let answered = !draft.answers[index].isEmpty
                let skipped = draft.answers[index].skipped
                Button { draft.show(index) } label: {
                    HStack(spacing: 4) {
                        if answered {
                            Image(systemName: skipped ? "minus" : "checkmark")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        Text(verbatim: draft.title(of: index))
                    }
                    .font(.system(size: 11.5, weight: current ? .semibold : .medium))
                    .foregroundStyle(
                        current
                            ? Color.accentColor
                            : (answered && !skipped ? Color.accentColor.opacity(0.78) : Color.secondary)
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        current
                            ? Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.13)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(draft.questions[index].question)
                .accessibilityLabel("Question \(index + 1): \(draft.questions[index].question)")
                .accessibilityValue(skipped ? "Skipped" : answered ? "Answered" : "Not answered")
                .accessibilityAddTraits(current ? .isSelected : [])
            }
        }
    }
}

/// The question, its answers as a clean hairline-divided list, and a field for anything else.
struct QuestionForm<FooterLeading: View>: View {
    @ObservedObject var draft: QuestionDraft
    /// Room the answers may take before they scroll.
    var maxAnswersHeight: CGFloat = 320
    /// Whether to show the multi-question step tabs inside the form (`false` when the card's
    /// header bar hosts them directly).
    var showSteps = true
    /// Whether number keys pick an answer right now, which its numbers then show.
    var keysLive = false
    /// Each change puts the cursor in the text field.
    var typeRequests = 0
    var typingChanged: (Bool) -> Void = { _ in }
    /// Return was pressed in the text field, which may be gone with its question a moment later.
    var submitted: () -> Void = {}
    let footerLeading: FooterLeading
    @FocusState private var typing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var answersHeight: CGFloat = 1

    init(
        draft: QuestionDraft,
        maxAnswersHeight: CGFloat = 320,
        showSteps: Bool = true,
        keysLive: Bool = false,
        typeRequests: Int = 0,
        typingChanged: @escaping (Bool) -> Void = { _ in },
        submitted: @escaping () -> Void = {},
        @ViewBuilder footerLeading: () -> FooterLeading
    ) {
        self.draft = draft
        self.maxAnswersHeight = maxAnswersHeight
        self.showSteps = showSteps
        self.keysLive = keysLive
        self.typeRequests = typeRequests
        self.typingChanged = typingChanged
        self.submitted = submitted
        self.footerLeading = footerLeading()
    }

    private var groupShape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }
    private var hairline: Color { Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.13) }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if showSteps && draft.questions.count > 1 {
                QuestionStepTabs(draft: draft)
            }
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: draft.current.question)
                        .font(.system(size: 14.5, weight: .semibold))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)
                    if draft.multiSelect || draft.showsModeSwitch { mode }
                }
                Group {
                    if maxAnswersHeight.isInfinite {
                        options
                    } else {
                        ScrollView {
                            options.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answersHeight = $0 }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: min(answersHeight, maxAnswersHeight))
                    }
                }
                .background(
                    Color.primary.opacity(colorScheme == .dark ? 0.035 : 0.025),
                    in: groupShape
                )
                .clipShape(groupShape)
                .overlay(
                    groupShape.strokeBorder(
                        Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.16),
                        lineWidth: 1
                    )
                )
            }
            .id(draft.step)
            .transition(.opacity)
            footer
        }
        // Not `disabled`, which would dim the answer just given with the rest.
        .allowsHitTesting(!draft.isBusy)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.step)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.phase)
    }

    private var options: some View {
        VStack(spacing: 0) {
            ForEach(Array(draft.current.options.enumerated()), id: \.offset) { index, option in
                if index > 0 {
                    Rectangle().fill(hairline).frame(height: 1)
                }
                QuestionOptionRow(
                    number: index + 1, option: option, multiSelect: draft.multiSelect,
                    picked: draft.answer.picked.contains(index), highlighted: draft.highlighted == index,
                    sent: draft.phase == .sent, keyLive: keysLive && !draft.isBusy
                ) {
                    if !Self.isSecondClick { draft.pick(index) }
                }
                .opacity(draft.isBusy && !draft.answer.picked.contains(index) ? 0.4 : 1)
            }
            if !draft.current.options.isEmpty {
                Rectangle().fill(hairline).frame(height: 1)
            }
            ownAnswer.opacity(draft.isBusy && draft.answer.trimmed.isEmpty ? 0.4 : 1)
        }
    }

    /// The second half of a double-click, which would land on the next question. Only a mouse
    /// event may be asked for its click count; any other raises.
    private static var isSecondClick: Bool {
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown
        else { return false }
        return event.clickCount > 1
    }

    /// How many answers it takes, and the way to change that.
    private var mode: some View {
        HStack(spacing: 8) {
            if draft.multiSelect {
                Text("Pick any that apply").foregroundStyle(.secondary)
            }
            if draft.showsModeSwitch {
                Button { draft.switchMode() } label: {
                    HStack(spacing: 5) {
                        if keysLive { QuickKeycap(key: "m", size: .small) }
                        Text(draft.multiSelect ? "Pick One" : "Pick Several")
                            .fontWeight(.medium)
                            .foregroundStyle(Color.accentColor)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!draft.canSwitchMode)
                .opacity(draft.canSwitchMode ? 1 : 0.45)
                .help(draft.canSwitchMode
                    ? (draft.multiSelect ? "Answer with one click" : "Choose more than one answer")
                    : "Keep just one answer to switch back")
            }
        }
        .font(.system(size: 11.5))
        .frame(minHeight: 18)
        .opacity(draft.isBusy ? 0.4 : 1)
    }

    private var ownAnswer: some View {
        let active = typing || !draft.answer.trimmed.isEmpty
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "pencil")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            TextField(
                draft.current.options.isEmpty ? "Type your answer…" : "Something else…",
                text: Binding(get: { draft.answer.typed }, set: { draft.type($0) }), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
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
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(active ? Color.accentColor.opacity(colorScheme == .dark ? 0.12 : 0.06) : .clear)
    }

    @ViewBuilder private var footerStatus: some View {
        switch draft.phase {
        // A pick says so in its own row, where the click was.
        case .sent where !draft.answer.picked.isEmpty:
            EmptyView()
        case .sent:
            Label("Sent", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.pcodeSuccess)
        case .failed:
            Text("Couldn’t send. Try again, or open the session.")
                .font(.system(size: 11.5)).foregroundStyle(.pcodeError)
        case .sending:
            EmptyView()
        case .answering:
            footerLeading
        }
    }

    @ViewBuilder private var footerTrailing: some View {
        HStack(spacing: 8) {
            if draft.phase == .sending { ProgressView().controlSize(.small) }
            if !draft.isBusy {
                if draft.unsentCount > 0, draft.remainingCount > 0, draft.phase != .failed {
                    Button(draft.unsentCount == 1 ? "Send 1 answer now" : "Send \(draft.unsentCount) answers now") {
                        if !Self.isSecondClick { draft.sendPartial() }
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.accentColor).font(.system(size: 12, weight: .medium))
                    .help("Send these answers and leave the other questions open")
                }
                let press = { if !Self.isSecondClick { draft.pressButton() } }
                if draft.canSkip {
                    // Quiet: a way out, not one more answer.
                    Button(action: press) {
                        HStack(spacing: 5) {
                            if keysLive { QuickKeycap(key: "s", size: .small) }
                            Text(draft.buttonTitle).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Let the agent decide")
                } else {
                    Button(draft.buttonTitle, action: press)
                        .buttonStyle(QuestionButtonStyle())
                }
            }
        }
        .fixedSize()
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                footerStatus
                Spacer(minLength: 8)
                footerTrailing
            }
            .frame(minHeight: 24)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    footerTrailing
                }
                .frame(minHeight: 24)
                footerStatus
            }
        }
    }
}

extension QuestionForm where FooterLeading == EmptyView {
    init(
        draft: QuestionDraft,
        maxAnswersHeight: CGFloat = 320,
        showSteps: Bool = true,
        keysLive: Bool = false,
        typeRequests: Int = 0,
        typingChanged: @escaping (Bool) -> Void = { _ in },
        submitted: @escaping () -> Void = {}
    ) {
        self.init(
            draft: draft,
            maxAnswersHeight: maxAnswersHeight,
            showSteps: showSteps,
            keysLive: keysLive,
            typeRequests: typeRequests,
            typingChanged: typingChanged,
            submitted: submitted
        ) {
            EmptyView()
        }
    }
}

/// Prominent even in a window that isn't active, as the floating panel usually isn't;
/// `.borderedProminent` goes grey there.
private struct QuestionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Color.pcodeOnAccent)
            .padding(.horizontal, 13).padding(.vertical, 5.5)
            .background(
                Color.accentColor,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                indicator
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(verbatim: option.label)
                            .font(.system(size: 13.5, weight: picked ? .semibold : .medium))
                            .foregroundStyle(Color.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if option.recommended {
                            Text("Recommended")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6.5).padding(.vertical, 2)
                                .background(
                                    Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .fixedSize()
                        }
                    }
                    if !option.detail.isEmpty {
                        Text(verbatim: option.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.top, 1)
                Spacer(minLength: 0)
                if sent && picked {
                    Label("Sent", systemImage: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.pcodeSuccess)
                        .padding(.top, 2)
                } else if multiSelect && showsKey {
                    keycap
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(fill)
            .overlay(alignment: .leading) {
                if highlighted && !picked {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 2.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(option.recommended ? "\(option.label), recommended" : option.label)
        .accessibilityHint(option.detail)
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }

    private var fill: Color {
        if picked { return Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10) }
        if highlighted { return Color.accentColor.opacity(colorScheme == .dark ? 0.12 : 0.065) }
        if hovering { return Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.035) }
        return .clear
    }

    private var showsKey: Bool { keyLive && number <= 9 }

    private var keycap: some View {
        QuickKeycap(key: "\(number)", size: .small, highlighted: true)
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }

    /// A checkbox when several can be picked, with its key at the other end of the row.
    private var indicator: some View {
        let pillShape = RoundedRectangle(cornerRadius: multiSelect ? 5 : 6, style: .continuous)
        return Group {
            if picked {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20, height: 20)
                    .background(
                        Color.accentColor.opacity(colorScheme == .dark ? 0.24 : 0.16),
                        in: pillShape
                    )
            } else if multiSelect {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(hovering || highlighted ? 0.7 : 0.4), lineWidth: 1.25)
                    .frame(width: 15, height: 15)
                    .frame(width: 20, height: 20)
            } else if showsKey {
                keycap
            } else {
                Text("\(number)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(hovering || highlighted ? Color.accentColor : Color.secondary.opacity(0.75))
                    .frame(width: 20, height: 20)
            }
        }
        .accessibilityHidden(true)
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
