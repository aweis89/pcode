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

    var current: AskedQuestion {
        questions.indices.contains(step)
            ? questions[step]
            : AskedQuestion(pending.summaryQuestion, header: pending.summaryHeader)
    }

    var answer: Answer {
        answers.indices.contains(step) ? answers[step] : Answer()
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

    func title(of index: Int) -> String {
        guard questions.indices.contains(index) else { return "\(index + 1)" }
        return questions[index].header.isEmpty ? "\(index + 1)" : questions[index].header
    }

    func show(_ index: Int) {
        guard questions.indices.contains(index), !hasSubmitted else { return }
        advanceTask?.cancel()
        advanceTask = nil
        isAdvancing = false
        step = index
    }

    func type(_ text: String) {
        guard !isBusy, answers.indices.contains(step), text != answers[step].typed else { return }
        answers[step].typed = text
        answers[step].skipped = false
        // Custom prose replaces a single-select pick, and adds to a multi-select answer.
        if !current.multiSelect, !answers[step].trimmed.isEmpty {
            answers[step].picked = []
        }
    }

    func pick(
        _ index: Int,
        immediate: Bool = false,
        onSubmit: @escaping @MainActor (String) -> Void
    ) {
        guard !isBusy, answers.indices.contains(step), current.options.indices.contains(index) else { return }
        selectionHaptic += 1
        if current.multiSelect {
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
                guard !Task.isCancelled, let self else { return }
                self.isAdvancing = false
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

/// Bottom dock for a session that has an open `ask_user` question: shows either the
/// focused Liquid Glass question card, or a compact floating bar above the regular Composer.
struct SessionQuestionDock: View {
    let session: String
    let pending: PendingQuestion
    @Bindable var draft: MobileQuestionDraft
    let isWorking: Bool
    let hasEnded: Bool
    let choice: ModelChoice?
    let isTyping: Binding<Bool>
    let onSent: () -> Void
    let onSubmitAnswer: @MainActor (String) -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var foldHaptic = 0

    var body: some View {
        VStack(spacing: 8) {
            if !draft.folded {
                QuestionCardView(
                    pending: pending,
                    draft: draft,
                    onFold: {
                        foldHaptic += 1
                        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                            draft.folded = true
                        }
                    },
                    onDismiss: onDismiss,
                    onSubmit: onSubmitAnswer
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                QuestionFoldedBar(pending: pending, draft: draft) {
                    isTyping.wrappedValue = false
                    foldHaptic += 1
                    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                        draft.folded = false
                    }
                }
                .padding(.horizontal, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                Composer(
                    session: session, isWorking: isWorking, hasEnded: hasEnded,
                    choice: choice, isTyping: isTyping, onSent: onSent)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: draft.folded)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: foldHaptic)
    }
}

/// Compact one-line Liquid Glass bar shown above the Composer when the user folds a question
/// to scroll the transcript or send a regular message with attachments/dictation.
struct QuestionFoldedBar: View {
    let pending: PendingQuestion
    let draft: MobileQuestionDraft
    let onExpand: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: onExpand) {
            HStack(spacing: 9) {
                QuestionAccentDot()
                summaryText
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if pending.questions.count > 1 {
                    Text(draft.isStarted
                        ? "\(draft.answeredCount)/\(pending.questions.count)"
                        : "\(pending.questions.count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Color.accentColor.opacity(scheme == .dark ? 0.22 : 0.14),
                            in: Capsule()
                        )
                }
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(
                Color.accentColor.opacity(scheme == .dark ? 0.10 : 0.05),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(scheme == .dark ? 0.32 : 0.24), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("folded question")
        .accessibilityLabel("Question: \(draft.current.question)")
        .accessibilityHint("Expands the question to answer")
    }

    private var summaryText: Text {
        let header = draft.current.header
        let question = draft.current.question
        if header.isEmpty {
            return Text(question).fontWeight(.medium).foregroundStyle(.primary)
        }
        let topic = Text(header).fontWeight(.semibold).foregroundStyle(Color.accentColor)
        let dot = Text(" · ").foregroundStyle(.tertiary)
        let body = Text(question).fontWeight(.medium).foregroundStyle(.primary)
        return Text("\(topic)\(dot)\(body)")
    }
}

/// Interactive multi-step question card matching the macOS redesign, crafted for iOS 26
/// Liquid Glass, touch targets, haptics, and swipe-down folding.
struct QuestionCardView: View {
    let pending: PendingQuestion
    @Bindable var draft: MobileQuestionDraft
    let onFold: () -> Void
    let onDismiss: () -> Void
    let onSubmit: @MainActor (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isTypingOwn: Bool
    @State private var dragY: CGFloat = 0
    @State private var answersHeight: CGFloat = 52
    @Namespace private var tabNamespace

    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 26, style: .continuous) }
    private var groupShape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }
    private var hairline: Color { Color.accentColor.opacity(scheme == .dark ? 0.20 : 0.15) }
    private var maxOptionsHeight: CGFloat { isTypingOwn ? 124 : 248 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            grabber
            headerRow
                .padding(.top, 2)
                .padding(.bottom, 10)
                .contentShape(Rectangle())
                .gesture(foldGesture)
            Rectangle()
                .fill(hairline)
                .frame(height: 0.5)
                .padding(.bottom, 12)
            VStack(alignment: .leading, spacing: 10) {
                if let context = pending.questionContext {
                    Text(context)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(draft.current.question)
                        .font(.callout.weight(.semibold))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if draft.current.multiSelect {
                        Text("Pick any that apply")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                optionGroup
            }
            .id(draft.step)
            .transition(.opacity)
            footerRow
                .padding(.top, 12)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .background(
            Color.accentColor.opacity(scheme == .dark ? 0.08 : 0.04),
            in: cardShape
        )
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .overlay(
            cardShape.strokeBorder(
                Color.accentColor.opacity(scheme == .dark ? 0.28 : 0.20),
                lineWidth: 0.5
            )
        )
        .offset(y: dragY)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .allowsHitTesting(!draft.hasSubmitted)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: draft.step)
        .onChange(of: draft.step) { isTypingOwn = false }
        .sensoryFeedback(.selection, trigger: draft.selectionHaptic)
        .sensoryFeedback(.success, trigger: draft.successHaptic)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question from Pcode")
        .accessibilityIdentifier("question card")
    }

    private var grabber: some View {
        HStack {
            Spacer()
            Capsule()
                .fill(Color.secondary.opacity(0.32))
                .frame(width: 34, height: 4)
            Spacer()
        }
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .gesture(foldGesture)
        .accessibilityHidden(true)
    }

    private var foldGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                let dy = value.translation.height
                dragY = dy > 0 ? min(dy * 0.65, 80) : 0
            }
            .onEnded { value in
                if value.translation.height > 44 || value.predictedEndTranslation.height > 90 {
                    isTypingOwn = false
                    dragY = 0
                    onFold()
                } else {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.8)) {
                        dragY = 0
                    }
                }
            }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            QuestionAccentDot()
            if draft.questions.count > 1 {
                QuestionStepPills(draft: draft, namespace: tabNamespace)
            } else {
                let topic = draft.current.header.isEmpty ? "Question" : draft.current.header
                Text(topic)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            HStack(spacing: 6) {
                headerIconButton(
                    title: "Fold Question",
                    symbol: "chevron.down",
                    identifier: "fold question"
                ) {
                    isTypingOwn = false
                    onFold()
                }
                headerIconButton(
                    title: "Dismiss Question",
                    symbol: "xmark",
                    identifier: "dismiss question"
                ) {
                    isTypingOwn = false
                    onDismiss()
                }
            }
        }
    }

    private func headerIconButton(
        title: String,
        symbol: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Color(.tertiarySystemFill), in: Circle())
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private var optionGroup: some View {
        VStack(spacing: 0) {
            if !draft.current.options.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(draft.current.options.enumerated()), id: \.offset) { index, option in
                            if index > 0 {
                                Rectangle().fill(hairline).frame(height: 0.5)
                            }
                            QuestionOptionCell(
                                option: option,
                                multiSelect: draft.current.multiSelect,
                                picked: draft.answer.picked.contains(index)
                            ) {
                                isTypingOwn = false
                                draft.pick(index, immediate: reduceMotion, onSubmit: onSubmit)
                            }
                            .opacity(draft.isBusy && !draft.answer.picked.contains(index) ? 0.45 : 1)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if height > 0 { answersHeight = height }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(answersHeight, 48), maxOptionsHeight))
                Rectangle().fill(hairline).frame(height: 0.5)
            }
            ownAnswerRow
                .opacity(draft.isBusy && draft.answer.trimmed.isEmpty ? 0.45 : 1)
        }
        .background(
            Color.primary.opacity(scheme == .dark ? 0.055 : 0.03),
            in: groupShape
        )
        .clipShape(groupShape)
        .overlay(
            groupShape.strokeBorder(
                Color.accentColor.opacity(scheme == .dark ? 0.24 : 0.16),
                lineWidth: 0.5
            )
        )
    }

    private var ownAnswerRow: some View {
        let active = isTypingOwn || !draft.answer.trimmed.isEmpty
        return HStack(alignment: .center, spacing: 11) {
            Image(systemName: "pencil")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            TextField(
                draft.current.options.isEmpty ? "Type your answer…" : "Something else…",
                text: Binding(get: { draft.answer.typed }, set: { draft.type($0) }),
                axis: .vertical
            )
            .font(.subheadline)
            .lineLimit(1...4)
            .focused($isTypingOwn)
            .submitLabel(draft.nextOpen == nil ? .send : .next)
            .onSubmit {
                if draft.canAdvance {
                    isTypingOwn = false
                    draft.advance(onSubmit: onSubmit)
                }
            }
            .accessibilityIdentifier("own answer")
            if !draft.answer.typed.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") {
                    draft.type("")
                }
                .labelStyle(.iconOnly)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(minHeight: 46)
        .background(active ? Color.accentColor.opacity(scheme == .dark ? 0.12 : 0.06) : .clear)
    }

    private var footerRow: some View {
        HStack(spacing: 10) {
            footerLeading
            Spacer(minLength: 8)
            if draft.canSkip {
                Button {
                    isTypingOwn = false
                    draft.skip(onSubmit: onSubmit)
                } label: {
                    Text("Skip")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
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
                    .padding(.horizontal, 15)
                    .frame(minHeight: 36)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(draft.isBusy)
                .accessibilityIdentifier("advance question")
            }
        }
    }

    @ViewBuilder private var footerLeading: some View {
        if draft.questions.count > 1 {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(draft.questions.indices, id: \.self) { index in
                        let isCurrent = index == draft.step
                        let answered = !draft.answers[index].isEmpty
                        let skipped = draft.answers[index].skipped
                        Capsule()
                            .fill(
                                isCurrent
                                    ? Color.accentColor
                                    : (answered && !skipped
                                        ? Color.accentColor.opacity(0.45)
                                        : Color.secondary.opacity(0.28))
                            )
                            .frame(width: isCurrent ? 14 : 6, height: 6)
                    }
                }
                Text("\(draft.step + 1) of \(draft.questions.count)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.8), value: draft.step)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Question \(draft.step + 1) of \(draft.questions.count)")
        } else if draft.current.multiSelect && !draft.answer.picked.isEmpty {
            let count = draft.answer.picked.count
            Text("\(count) selected")
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(Color.accentColor)
        } else {
            Text(draft.current.options.isEmpty ? "Write a reply" : "Tap to choose")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Horizontally scrollable step pills for multi-question cards, with animated active pill.
private struct QuestionStepPills: View {
    let draft: MobileQuestionDraft
    let namespace: Namespace.ID
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(draft.questions.indices, id: \.self) { index in
                        let isCurrent = index == draft.step
                        let answered = !draft.answers[index].isEmpty
                        let skipped = draft.answers[index].skipped
                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)) {
                                draft.show(index)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if answered {
                                    Image(systemName: skipped ? "minus" : "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                }
                                Text(draft.title(of: index))
                            }
                            .font(.caption.weight(isCurrent ? .semibold : .medium))
                            .foregroundStyle(
                                isCurrent
                                    ? Color.accentColor
                                    : (answered && !skipped ? Color.accentColor.opacity(0.8) : Color.secondary)
                            )
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 6)
                            .background {
                                if isCurrent {
                                    Capsule()
                                        .fill(Color.accentColor.opacity(scheme == .dark ? 0.22 : 0.14))
                                        .matchedGeometryEffect(id: "activeQuestionTab", in: namespace)
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(index)
                        .accessibilityLabel("Question \(index + 1): \(draft.questions[index].question)")
                        .accessibilityValue(skipped ? "Skipped" : answered ? "Answered" : "Not answered")
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
            }
            .onChange(of: draft.step) { _, step in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    proxy.scrollTo(step)
                }
            }
        }
    }
}

/// One touch-sized option row inside `QuestionCardView`'s hairline-divided group.
private struct QuestionOptionCell: View {
    let option: AskedQuestion.Option
    let multiSelect: Bool
    let picked: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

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
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .frame(minHeight: 48)
            .background(picked ? Color.accentColor.opacity(scheme == .dark ? 0.18 : 0.10) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(
                Color.accentColor.opacity(scheme == .dark ? 0.20 : 0.13),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .fixedSize()
    }

    @ViewBuilder private var indicator: some View {
        Group {
            if multiSelect {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                if picked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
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
                        .font(.system(size: 11, weight: .bold))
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

/// Subtle accent status dot shared between the expanded card and folded bar.
private struct QuestionAccentDot: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.20))
                .frame(width: 14, height: 14)
            Circle()
                .fill(Color.accentColor)
                .frame(width: 7.5, height: 7.5)
        }
        .accessibilityHidden(true)
    }
}
