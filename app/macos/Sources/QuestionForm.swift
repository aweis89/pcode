import SwiftUI

enum QuestionMetrics {
    static let radius: CGFloat = 9
    static let mark: CGFloat = 20
    static let markGap: CGFloat = 12
    /// From the form's edge to its text. A highlight fills this, so a container with padding of
    /// its own can let the form reach into it.
    static let inset: CGFloat = 10
    static func line(_ scheme: ColorScheme) -> Color { .primary.opacity(scheme == .dark ? 0.12 : 0.10) }
}

/// The quiet card around a question in its session.
struct QuestionSurface: ViewModifier {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content.padding(6)
            .background(shape.fill(surfaceColors.background).overlay(shape.fill(Color.primary.opacity(0.025))))
            .overlay(shape.strokeBorder(QuestionMetrics.line(colorScheme)))
    }
}

/// Every question of the draft: the open one with its answers, the others as one line each.
struct QuestionForm: View {
    /// How the question folds to one line, where it can.
    struct Fold {
        var shortcut: String?
        /// Towards the editor below it, rather than up.
        var down = false
        let toggle: () -> Void
    }

    enum Presentation {
        case inline
        case panel(context: String?)
    }

    @ObservedObject var draft: QuestionDraft
    /// Room the answers may take before they scroll.
    var maxAnswersHeight: CGFloat = 320
    /// Whether number keys pick an answer right now.
    var keysLive = false
    /// Each change puts the cursor in the text field.
    var typeRequests = 0
    var fold: Fold?
    var presentation: Presentation = .inline
    var typingChanged: (Bool) -> Void = { _ in }
    /// Return was pressed in the text field, which may be gone with its question a moment later.
    var submitted: () -> Void = {}
    @FocusState private var typing: Bool
    @State private var hovered: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var inPanel: Bool {
        if case .panel = presentation { return true }
        return false
    }

    private var folded: Bool { fold != nil && draft.folded }
    private var line: some View { Rectangle().fill(QuestionMetrics.line(colorScheme)).frame(height: 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if folded {
                foldedHead
            } else {
                ForEach(draft.questions.indices, id: \.self) { index in
                    if index > 0 { line.padding(.vertical, 6) }
                    if index == draft.step {
                        head
                        if case .panel(let context) = presentation, let context {
                            Text(verbatim: context).font(.system(size: 12.5)).foregroundStyle(.secondary)
                                .lineSpacing(1).fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, QuestionMetrics.inset).padding(.bottom, 6)
                        }
                        answers.id(index).transition(.opacity)
                    } else {
                        other(index)
                    }
                }
                partialSend
            }
        }
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.step)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.phase)
        .onChange(of: draft.step) { hovered = nil }
    }

    private var head: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: draft.current.question)
                .font(.system(size: inPanel ? 16 : 15, weight: .semibold))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(draft.multiSelect ? "Choose any that apply" : "")
            Spacer(minLength: 0)
            if let fold {
                Button(action: fold.toggle) {
                    QuestionFoldMark(open: true, shortcut: fold.shortcut, foldsDown: fold.down)
                }
                .buttonStyle(.plain)
                .help("Collapse question")
                .accessibilityLabel("Fold question")
            }
        }
        .padding(.horizontal, QuestionMetrics.inset).padding(.vertical, 5)
    }

    private var foldedHead: some View {
        Button { fold?.toggle() } label: {
            HStack(spacing: 10) {
                Text(verbatim: draft.current.question).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                QuestionFoldMark(open: false, shortcut: fold?.shortcut, foldsDown: fold?.down == true)
            }
            .padding(.horizontal, QuestionMetrics.inset)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open the question")
        .accessibilityHint("Opens the answers")
    }

    // MARK: The open question

    private var answers: some View {
        VStack(spacing: 0) {
            if maxAnswersHeight.isInfinite {
                options
            } else if !draft.current.options.isEmpty {
                // As tall as its answers from the first frame, without measuring them first.
                SizedToFit(maxHeight: maxAnswersHeight) {
                    ScrollView { options }.scrollBounceBehavior(.basedOnSize)
                }
            }
            // Never scrolled away: it holds the way on.
            ownAnswer
        }
        // Not `disabled`, which would dim the answer just given with the rest.
        .allowsHitTesting(!draft.isBusy)
    }

    private var options: some View {
        VStack(spacing: inPanel ? 6 : 0) {
            ForEach(Array(draft.current.options.enumerated()), id: \.offset) { index, option in
                row(index, option)
            }
        }
        .padding(inPanel ? 5 : 0)
    }

    private func isFilled(_ index: Int) -> Bool {
        draft.answer.picked.contains(index) || draft.highlighted == index || hovered == index
    }

    private func row(_ index: Int, _ option: AskedQuestion.Option) -> some View {
        let picked = draft.answer.picked.contains(index)
        return Button { if !Self.isSecondClick { draft.pick(index) } } label: {
            HStack(alignment: .top, spacing: QuestionMetrics.markGap) {
                mark(index, picked: picked)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: option.label).font(.system(size: 13.5, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                        if option.recommended {
                            Text("Recommended").font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.accentColor).fixedSize()
                        }
                    }
                    if !option.detail.isEmpty {
                        Text(verbatim: option.detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                            .lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.top, 1.5)
                Spacer(minLength: 0)
                if let key = trailingKey(index) {
                    Text(key).font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                        .padding(.top, 1.5).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, QuestionMetrics.inset).padding(.vertical, 8)
            .background {
                let shape = RoundedRectangle(cornerRadius: QuestionMetrics.radius, style: .continuous)
                shape.fill(fill(index, picked))
                if inPanel {
                    shape.strokeBorder(isFilled(index) ? Color.accentColor : QuestionMetrics.line(colorScheme))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(draft.isBusy && !picked ? 0.4 : 1)
        .onHover { inside in
            if inside { hovered = index } else if hovered == index { hovered = nil }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(option.recommended ? "\(option.label), recommended" : option.label)
        .accessibilityHint(option.detail)
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }

    /// What Return would pick, or the number of a row whose mark is a checkbox.
    private func trailingKey(_ index: Int) -> String? {
        guard !draft.isBusy else { return nil }
        if draft.highlighted == index { return "↩" }
        return draft.multiSelect && keysLive && index < 9 ? "\(index + 1)" : nil
    }

    private func fill(_ index: Int, _ picked: Bool) -> Color {
        if picked { return .accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10) }
        if isFilled(index) { return .primary.opacity(colorScheme == .dark ? 0.07 : 0.05) }
        return inPanel ? .primary.opacity(0.035) : .clear
    }

    /// The key that picks it, a checkbox when several can be picked, or a check.
    private func mark(_ index: Int, picked: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Group {
            if picked {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.pcodeOnAccent)
            } else if !draft.multiSelect {
                Text("\(index + 1)").font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(keysLive ? .primary : .secondary)
            } else {
                Color.clear
            }
        }
        .frame(width: QuestionMetrics.mark, height: QuestionMetrics.mark)
        .background {
            if picked {
                shape.fill(Color.accentColor)
            } else if draft.multiSelect {
                shape.strokeBorder(Color.primary.opacity(0.28), lineWidth: 1.5)
            } else {
                shape.fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055))
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: Their own words, and the way on

    private var ownAnswer: some View {
        AnswerFieldLayout {
            field
                .padding(.vertical, inPanel ? 7 : 0)
                .padding(.horizontal, inPanel ? 5 : 0)
                .background {
                    if inPanel {
                        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                        shape.fill(Color.black.opacity(colorScheme == .dark ? 0.14 : 0.03))
                        shape.strokeBorder(typing ? Color.accentColor : QuestionMetrics.line(colorScheme))
                    }
                }
                .opacity(draft.isBusy && draft.answer.trimmed.isEmpty ? 0.4 : 1)
            controls
        }
        .padding(.horizontal, QuestionMetrics.inset).padding(.vertical, 7)
    }

    private var field: some View {
        HStack(alignment: .firstTextBaseline, spacing: QuestionMetrics.markGap) {
            Image(systemName: "pencil").font(.system(size: 12, weight: .medium))
                .foregroundStyle(typing ? Color.accentColor : .secondary)
                .frame(width: QuestionMetrics.mark).accessibilityHidden(true)
            TextField(
                draft.current.options.isEmpty ? "Type your answer…" : "Something else…",
                text: Binding(get: { draft.answer.typed }, set: { draft.type($0) }), axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13.5)).lineLimit(1...5)
                .focused($typing)
                .onChange(of: typing) { _, typing in typingChanged(typing) }
                .onChange(of: typeRequests) { typing = true }
                .onSubmit {
                    typing = false
                    draft.advance()
                    submitted()
                }
                .accessibilityLabel("Your own answer")
        }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            if draft.phase == .sending { ProgressView().controlSize(.small) }
            if draft.phase == .sent {
                Label("Sent", systemImage: "checkmark").font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.pcodeSuccess)
            }
            if draft.phase == .failed {
                Text("Couldn’t send").font(.system(size: 12.5)).foregroundStyle(.pcodeError)
            } else if draft.canSwitchMode, !draft.isBusy {
                quiet(draft.multiSelect ? "Choose just one" : "Choose several") { draft.switchMode() }
                    .help(draft.multiSelect ? "Answer with one click (M)" : "Choose more than one answer (M)")
            }
            if !draft.isBusy {
                let press = { if !Self.isSecondClick { draft.pressButton() } }
                if draft.canSkip {
                    quiet(draft.buttonTitle, action: press).help("Let the agent decide (S)")
                } else {
                    // Drawn here because `.borderedProminent` goes grey in a window that isn't active, as
                    // the floating panel usually isn't.
                    Button(action: press) {
                        Text(draft.buttonTitle).font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.pcodeOnAccent)
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        // One height whatever it holds, so choosing an answer doesn't move the page.
        .frame(height: 24).fixedSize()
    }

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5)).foregroundStyle(.secondary).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Its row stays while the answers go out, or fail to: nobody asked the page to move then.
    @ViewBuilder private var partialSend: some View {
        if draft.questions.count > 1, draft.unsentCount > 0 {
            HStack {
                Spacer(minLength: 0)
                if draft.remainingCount > 0, !draft.isBusy, draft.phase != .failed {
                    Button(draft.unsentCount == 1 ? "Send 1 answer now" : "Send \(draft.unsentCount) answers now") {
                        if !Self.isSecondClick { draft.sendPartial() }
                    }
                    .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.accentColor)
                    .help("Send these answers and leave the other questions open")
                }
            }
            .frame(height: 28)
            .padding(.horizontal, QuestionMetrics.inset)
        }
    }

    // MARK: The other questions

    private func other(_ index: Int) -> some View {
        let sent = draft.sentIndices.contains(index)
        let answer = draft.answers[index].isEmpty ? nil : draft.entries[index]
        let state = answer.map { $0.skipped ? "Skipped" : "Answered: \($0.plainAnswer)" } ?? "Not answered"
        return Button { if !Self.isSecondClick { draft.show(index) } } label: {
            QuestionAnswerLine(
                question: draft.questions[index].question, answer: answer, waiting: true, sent: sent)
                .padding(.horizontal, QuestionMetrics.inset).padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Not `disabled`, which would fade an answer worth reading back.
        .allowsHitTesting(!sent && !draft.isBusy)
        .accessibilityLabel("Question \(index + 1): \(draft.questions[index].question)")
        .accessibilityValue(sent ? "\(state), sent" : state)
        .accessibilityRemoveTraits(sent ? .isButton : [])
    }

    /// The second half of a double-click, which would land on the next question. Only a mouse
    /// event may be asked for its click count; any other raises.
    private static var isSecondClick: Bool {
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown
        else { return false }
        return event.clickCount > 1
    }
}

/// A question that isn't open, as its answer and then what was asked.
struct QuestionAnswerLine: View {
    let question: String
    let answer: AnsweredQuestion?
    /// Still to be answered, rather than left without one.
    var waiting = false
    var sent = false
    var expanded = false

    var body: some View {
        HStack(alignment: expanded ? .top : .center, spacing: QuestionMetrics.markGap) {
            Group {
                if let answer {
                    Image(systemName: answer.skipped ? "minus" : "checkmark").font(.system(size: 11, weight: .bold))
                        .foregroundStyle(answer.skipped ? Color.secondary : Color.accentColor)
                } else if waiting {
                    Circle().strokeBorder(Color.primary.opacity(0.28), lineWidth: 1.5).frame(width: 12, height: 12)
                } else {
                    Image(systemName: "bubble.left").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .frame(width: QuestionMetrics.mark, height: 18)
            let layout = expanded
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                if let answer {
                    Text(answer.plainAnswer).fontWeight(.medium).layoutPriority(1)
                }
                Text(verbatim: question).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if sent { Text("Sent").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .font(.system(size: 13.5)).lineLimit(expanded ? nil : 1)
    }
}

/// The text field with its buttons beside it, or below where there isn't the width. What is typed
/// must not decide: swapping the field for another one would take the cursor out of it.
private struct AnswerFieldLayout: Layout {
    private static let sideBySide: CGFloat = 360
    private static let gap: CGFloat = 16

    private func fieldProposal(width: CGFloat, controls: CGSize) -> ProposedViewSize {
        .init(width: width >= Self.sideBySide ? max(width - controls.width - Self.gap, 0) : width, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: Self.sideBySide, height: 0)).width
        let controls = subviews[1].sizeThatFits(.unspecified)
        let field = subviews[0].sizeThatFits(fieldProposal(width: width, controls: controls))
        let height = width >= Self.sideBySide
            ? max(field.height, controls.height) : field.height + Self.gap / 2 + controls.height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let controls = subviews[1].sizeThatFits(.unspecified)
        let wide = bounds.width >= Self.sideBySide
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: wide ? bounds.midY : bounds.minY), anchor: wide ? .leading : .topLeading,
            proposal: fieldProposal(width: bounds.width, controls: controls))
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: wide ? bounds.midY : bounds.maxY), anchor: wide ? .trailing : .bottomTrailing,
            proposal: .unspecified)
    }
}

/// Its one view at the size it wants, up to a limit it is then held to. `frame(maxWidth:)` takes
/// all the room it is offered instead.
struct SizedToFit: Layout {
    var maxWidth: CGFloat?
    var maxHeight: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(.init(width: maxWidth == nil ? proposal.width : nil, height: nil))
        return CGSize(width: min(size.width, maxWidth ?? .infinity), height: min(size.height, maxHeight ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
