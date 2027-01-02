import SwiftUI

/// In-progress answers for one `PendingQuestion` on iOS, cached by `Gateway` so partial
/// answers survive folding, switching sessions, or rotating an iPad.
@MainActor @Observable
final class MobileQuestionDraft {
    struct Answer: Equatable {
        var picked: Set<Int> = []
        var typed = ""
        /// Left for the agent to decide.
        var skipped = false

        var trimmed: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }
        var hasWords: Bool { !picked.isEmpty || !trimmed.isEmpty }
        var isEmpty: Bool { !hasWords && !skipped }
    }

    let pending: PendingQuestion
    var questions: [AskedQuestion] { pending.questions }
    private(set) var step = 0
    private(set) var answers: [Answer]
    /// Pick-one questions the user chose to give several answers to.
    private var widened: Set<Int> = []
    var folded: Bool
    /// Brief lock during single-select tap confirmation so a double tap never hits the next step.
    private(set) var isAdvancing = false
    private(set) var hasSubmitted = false
    /// Counters for SwiftUI `.sensoryFeedback` triggers.
    private(set) var selectionHaptic = 0
    private(set) var successHaptic = 0
    @ObservationIgnored private var advanceTask: Task<Void, Never>?

    init(_ pending: PendingQuestion, folded: Bool = false) {
        self.pending = pending
        self.folded = folded
        self.answers = pending.questions.map { _ in Answer() }
    }

    deinit {
        advanceTask?.cancel()
    }

    /// Cancel any in-flight single-select auto-advance (on fold, dismiss, disappear, or eviction).
    func cancelAdvance() {
        advanceTask?.cancel()
        advanceTask = nil
        isAdvancing = false
    }

    var current: AskedQuestion {
        questions.indices.contains(step)
            ? questions[step]
            : AskedQuestion(pending.summaryQuestion, header: pending.summaryHeader)
    }

    var answer: Answer {
        answers.indices.contains(step) ? answers[step] : Answer()
    }

    var multiSelect: Bool { current.multiSelect || widened.contains(step) }
    /// Only a pick-one question needs the switch: a pick-any one takes a single answer too.
    var showsModeSwitch: Bool { !current.multiSelect && current.options.count > 1 }
    var canSwitchMode: Bool {
        showsModeSwitch && (answer.picked.isEmpty || (answer.picked.count == 1 && answer.trimmed.isEmpty))
    }

    var isComplete: Bool { !answers.isEmpty && !answers.contains { $0.isEmpty } }
    var isStarted: Bool { answers.contains { !$0.isEmpty } }
    var answeredCount: Int { answers.count { !$0.isEmpty } }
    var isBusy: Bool { isAdvancing || hasSubmitted }
    var canSkip: Bool { !answer.hasWords && !isBusy }
    var canAdvance: Bool { !answer.isEmpty && !isBusy }

    var nextOpen: Int? {
        guard !questions.isEmpty else { return nil }
        let after = (step + 1) < questions.count ? Array((step + 1)..<questions.count) : []
        let before = step > 0 ? Array(0..<step) : []
        return (after + before).first { answers[$0].isEmpty }
    }

    var buttonTitle: String {
        if !answer.hasWords { return "Skip" }
        return nextOpen == nil ? "Send" : "Next"
    }

    func show(_ index: Int) {
        guard questions.indices.contains(index), !hasSubmitted else { return }
        cancelAdvance()
        step = index
    }

    func type(_ text: String) {
        guard !isBusy, answers.indices.contains(step), text != answers[step].typed else { return }
        answers[step].typed = text
        answers[step].skipped = false
        // Custom prose replaces a single-select pick, and adds to a multi-select answer.
        if !multiSelect, !answers[step].trimmed.isEmpty {
            answers[step].picked = []
        }
    }

    /// Between picking one answer and picking several. Never sends anything.
    func switchMode() {
        guard canSwitchMode, !isBusy, answers.indices.contains(step) else { return }
        selectionHaptic += 1
        widened.formSymmetricDifference([step])
    }

    func pick(
        _ index: Int,
        immediate: Bool = false,
        onSubmit: @escaping @MainActor (String) -> Void
    ) {
        guard !isBusy, answers.indices.contains(step), current.options.indices.contains(index) else { return }
        selectionHaptic += 1
        if multiSelect {
            answers[step].picked.formSymmetricDifference([index])
            answers[step].skipped = false
            return
        }
        answers[step] = Answer(picked: [index])
        if immediate {
            finishAdvance(onSubmit: onSubmit)
        } else {
            isAdvancing = true
            advanceTask?.cancel()
            advanceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled, let self, !self.hasSubmitted else { return }
                self.isAdvancing = false
                self.advanceTask = nil
                self.finishAdvance(onSubmit: onSubmit)
            }
        }
    }

    func skip(onSubmit: @escaping @MainActor (String) -> Void) {
        guard canSkip, answers.indices.contains(step) else { return }
        selectionHaptic += 1
        answers[step] = Answer(skipped: true)
        finishAdvance(onSubmit: onSubmit)
    }

    func advance(onSubmit: @escaping @MainActor (String) -> Void) {
        guard canAdvance else { return }
        finishAdvance(onSubmit: onSubmit)
    }

    func pressButton(onSubmit: @escaping @MainActor (String) -> Void) {
        if canSkip { skip(onSubmit: onSubmit) } else { advance(onSubmit: onSubmit) }
    }

    /// Clean plain-text wire format shared with macOS (`AnsweredQuestion.format`).
    var formattedAnswer: String {
        let entries = zip(questions, answers).map { question, answer in
            let picks = answer.picked.sorted().compactMap { idx in
                question.options.indices.contains(idx) ? question.options[idx].label : nil
            }
            return AnsweredQuestion(
                header: question.header,
                question: question.question,
                picked: answer.skipped ? [] : picks,
                typed: answer.skipped ? "" : answer.trimmed,
                skipped: answer.skipped
            )
        }
        return AnsweredQuestion.format(entries)
    }

    private func finishAdvance(onSubmit: @escaping @MainActor (String) -> Void) {
        if let nextOpen {
            step = nextOpen
        } else {
            submit(onSubmit)
        }
    }

    private func submit(_ onSubmit: @escaping @MainActor (String) -> Void) {
        guard isComplete, !hasSubmitted else { return }
        hasSubmitted = true
        successHaptic += 1
        onSubmit(formattedAnswer)
    }
}

/// Compact one-line Liquid Glass bar shown above the Composer when the user folds a question
/// to scroll the transcript or send a regular message with attachments/dictation.
struct QuestionFoldedBar: View {
    let pending: PendingQuestion
    let draft: MobileQuestionDraft
    let onExpand: () -> Void
    @State private var expandHaptic = 0

    var body: some View {
        Button {
            expandHaptic += 1
            onExpand()
        } label: {
            HStack(spacing: 9) {
                Text(draft.current.question)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if pending.questions.count > 1 {
                    Text(draft.isStarted
                        ? "\(draft.answeredCount) of \(pending.questions.count)"
                        : "\(pending.questions.count) questions")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: expandHaptic)
        .accessibilityIdentifier("folded question")
        .accessibilityLabel(spokenLabel)
        .accessibilityHint("Expands the question to answer")
    }

    private var spokenLabel: String {
        let base = "Question: \(draft.current.question)"
        guard pending.questions.count > 1 else { return base }
        return draft.isStarted
            ? "\(base), \(draft.answeredCount) of \(pending.questions.count) answered"
            : "\(base), \(pending.questions.count) questions"
    }
}

/// The question a session waits on, as one quiet card like the Mac's: nothing boxed inside it, and
/// color only for what is recommended, picked or sends. Swiping it down folds it.
struct QuestionCardView: View {
    let pending: PendingQuestion
    @Bindable var draft: MobileQuestionDraft
    var canDismiss = true
    let onFold: () -> Void
    let onDismiss: () -> Void
    let onSubmit: @MainActor (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @FocusState private var isTypingOwn: Bool
    @GestureState private var dragY: CGFloat = 0
    @State private var foldHaptic = 0
    @State private var bodyHeight: CGFloat = 120

    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 26, style: .continuous) }
    /// Keep the header and footer reachable even on compact/landscape screens or large Dynamic Type.
    private var maxBodyHeight: CGFloat {
        if verticalSizeClass == .compact { return isTypingOwn ? 110 : 185 }
        return isTypingOwn ? 220 : 410
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            ScrollView {
                QuestionStepBody(
                    context: pending.questionContext,
                    question: draft.current,
                    draft: draft,
                    isTypingOwn: $isTypingOwn,
                    isCompact: verticalSizeClass == .compact,
                    onSubmit: onSubmit
                )
                .id(draft.step)
                .transition(.opacity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if height > 0 { bodyHeight = height }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(bodyHeight, 88), maxBodyHeight))
            footerRow
                .padding(.horizontal, QuestionStepBody.inset)
                .padding(.top, 6)
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .overlay(cardShape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
        .offset(y: dragY)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .allowsHitTesting(!draft.hasSubmitted)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: draft.step)
        .onChange(of: draft.step) { isTypingOwn = false }
        .onDisappear { draft.cancelAdvance() }
        .sensoryFeedback(.selection, trigger: draft.selectionHaptic)
        .sensoryFeedback(.success, trigger: draft.successHaptic)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: foldHaptic)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question from Pcode")
        .accessibilityIdentifier("question card")
    }

    private var foldGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($dragY) { value, state, _ in
                let dy = value.translation.height
                guard dy > 0, dy > abs(value.translation.width) else { return }
                state = min(dy * 0.65, 80)
            }
            .onEnded { value in
                let dy = value.translation.height
                guard dy > 0, dy > abs(value.translation.width) else { return }
                if dy > 44 || value.predictedEndTranslation.height > 90 {
                    isTypingOwn = false
                    foldHaptic += 1
                    onFold()
                }
            }
    }

    private var headerRow: some View {
        HStack(spacing: 0) {
            if draft.questions.count > 1 { stepper }
            Spacer(minLength: 0)
            headerIconButton(title: "Fold Question", symbol: "chevron.down", identifier: "fold question") {
                isTypingOwn = false
                foldHaptic += 1
                onFold()
            }
            headerIconButton(
                title: "Dismiss Question", symbol: "xmark", identifier: "dismiss question", disabled: !canDismiss
            ) {
                isTypingOwn = false
                onDismiss()
            }
        }
        .frame(minHeight: 44)
        .overlay(alignment: .top) {
            Capsule()
                .fill(Color.secondary.opacity(0.32))
                .frame(width: 34, height: 4)
                .padding(.top, 8)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        // Fixed-size controls in one line: the question below grows all the way.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        // Over its buttons too, which would otherwise take a swipe that starts on them.
        .highPriorityGesture(foldGesture)
    }

    /// Back to an earlier question, or on without answering this one.
    private var stepper: some View {
        HStack(spacing: 0) {
            headerIconButton(
                title: "Previous Question", symbol: "chevron.left", identifier: "previous question",
                disabled: draft.step == 0
            ) { step(to: draft.step - 1) }
            Text("\(draft.step + 1) of \(draft.questions.count)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityLabel("Question \(draft.step + 1) of \(draft.questions.count)")
                .accessibilityValue(
                    draft.answer.skipped ? "Skipped" : draft.answer.isEmpty ? "Not answered" : "Answered")
            headerIconButton(
                title: "Next Question", symbol: "chevron.right", identifier: "next question",
                disabled: draft.step >= draft.questions.count - 1
            ) { step(to: draft.step + 1) }
        }
    }

    private func step(to index: Int) {
        draft.show(index)
        // VoiceOver stays on the arrow, while the question it is about to answer changes.
        AccessibilityNotification.Announcement(
            "Question \(draft.step + 1) of \(draft.questions.count): \(draft.current.question)").post()
    }

    private func headerIconButton(
        title: String,
        symbol: String,
        identifier: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(disabled ? .quaternary : .secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private var footerRow: some View {
        HStack(spacing: 10) {
            mode
            Spacer(minLength: 8)
            if !draft.answer.hasWords {
                Button {
                    isTypingOwn = false
                    draft.skip(onSubmit: onSubmit)
                } label: {
                    Text(draft.answer.skipped ? "Skipped" : "Skip")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(draft.isBusy)
                .accessibilityHint("Let the agent decide")
                .accessibilityIdentifier("skip question")
            } else {
                Button {
                    isTypingOwn = false
                    draft.pressButton(onSubmit: onSubmit)
                } label: {
                    HStack(spacing: 5) {
                        Text(draft.buttonTitle)
                        Image(systemName: draft.nextOpen == nil ? "arrow.up" : "arrow.right")
                            .font(.caption.weight(.bold))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 36)
                    .background(Color.accentColor, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(draft.isBusy)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("advance question")
            }
        }
        // One height whatever it holds, so choosing an answer doesn't move the card.
        .frame(minHeight: 44)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// How many answers it takes, and the way to change that while it can be.
    @ViewBuilder private var mode: some View {
        if draft.canSwitchMode {
            Button { draft.switchMode() } label: {
                Text(draft.multiSelect ? "Choose just one" : "Choose several")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(draft.isBusy)
            .accessibilityHint(
                draft.multiSelect ? "Answers with one tap" : "Lets you choose more than one answer")
            .accessibilityIdentifier("switch question mode")
        } else if draft.multiSelect {
            Text("Choose any that apply")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

/// One step's context, prompt, options, and custom reply field.
/// Scoped per `draft.step` so switching steps cleanly resets option height measurements.
private struct QuestionStepBody: View {
    /// From a row's edge to its text. A picked row's highlight fills it.
    static let inset: CGFloat = 10

    let context: String?
    let question: AskedQuestion
    @Bindable var draft: MobileQuestionDraft
    var isTypingOwn: FocusState<Bool>.Binding
    let isCompact: Bool
    let onSubmit: @MainActor (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 4 : 8) {
            VStack(alignment: .leading, spacing: 6) {
                if let context {
                    Text(context)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(question.question)
                    .font(.headline)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, Self.inset)
            VStack(spacing: 0) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    QuestionOptionCell(
                        option: option,
                        multiSelect: draft.multiSelect,
                        picked: draft.answer.picked.contains(index)
                    ) {
                        isTypingOwn.wrappedValue = false
                        draft.pick(index, immediate: reduceMotion, onSubmit: onSubmit)
                    }
                    .opacity(draft.isBusy && !draft.answer.picked.contains(index) ? 0.45 : 1)
                }
                ownAnswerRow
                    .opacity(draft.isBusy && draft.answer.trimmed.isEmpty ? 0.45 : 1)
            }
        }
    }

    private var ownAnswerRow: some View {
        let active = isTypingOwn.wrappedValue || !draft.answer.trimmed.isEmpty
        return HStack(alignment: .center, spacing: 11) {
            Image(systemName: "pencil")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            TextField(
                question.options.isEmpty ? "Type your answer…" : "Something else…",
                text: Binding(get: { draft.answer.typed }, set: { draft.type($0) }),
                axis: .vertical
            )
            .font(.subheadline)
            .lineLimit(1...4)
            .focused(isTypingOwn)
            .accessibilityIdentifier("own answer")
            if !draft.answer.typed.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") {
                    draft.type("")
                }
                .labelStyle(.iconOnly)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .padding(.trailing, -10)
            }
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, 1)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
        .onTapGesture { isTypingOwn.wrappedValue = true }
    }
}

/// One touch-sized option row inside `QuestionStepBody`.
private struct QuestionOptionCell: View {
    let option: AskedQuestion.Option
    let multiSelect: Bool
    let picked: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 11) {
                indicator
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    if option.recommended {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                optionLabel.lineLimit(1)
                                recommendedBadge
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                optionLabel
                                recommendedBadge
                            }
                        }
                    } else {
                        optionLabel
                    }
                    if !option.detail.isEmpty {
                        Text(option.detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, QuestionStepBody.inset)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(QuestionRowStyle(picked: picked))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(option.recommended ? "\(option.label), recommended" : option.label)
        .accessibilityHint(option.detail)
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }

    private var optionLabel: some View {
        Text(option.label)
            .font(.subheadline.weight(picked ? .semibold : .medium))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var recommendedBadge: some View {
        Text("Recommended")
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color.accentColor)
    }

    @ViewBuilder private var indicator: some View {
        Group {
            if multiSelect {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                if picked {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Color.accentColor, in: shape)
                } else {
                    shape
                        .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1.5)
                        .frame(width: 20, height: 20)
                }
            } else {
                if picked {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Color.accentColor, in: Circle())
                } else {
                    Circle()
                        .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1.5)
                        .frame(width: 20, height: 20)
                }
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// Rounded fill under a picked row, and under a finger.
private struct QuestionRowStyle: ButtonStyle {
    let picked: Bool
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(fill(pressed: configuration.isPressed), in: .rect(cornerRadius: 14))
    }

    private func fill(pressed: Bool) -> Color {
        if picked { return .accentColor.opacity(scheme == .dark ? 0.18 : 0.10) }
        return pressed ? .primary.opacity(0.06) : .clear
    }
}
