import SwiftUI

/// Prototype switch between designs for the question in its session. Goes away with the
/// designs that aren't chosen: `defaults write <bundle id> PcodeQuestionLook card` (or `page`).
enum QuestionLook: String {
    case today, card, page

    static var saved: QuestionLook {
        UserDefaults.standard.string(forKey: "PcodeQuestionLook").flatMap(QuestionLook.init) ?? .today
    }
}

private struct QuestionLookKey: EnvironmentKey {
    static var defaultValue: QuestionLook { .saved }
}

extension EnvironmentValues {
    var questionLook: QuestionLook {
        get { self[QuestionLookKey.self] }
        set { self[QuestionLookKey.self] = newValue }
    }
}

private enum QuestionMetrics {
    static let radius: CGFloat = 9
    static let mark: CGFloat = 20
    static let markGap: CGFloat = 12
    /// How far a highlight on the page reaches past the prose's edges.
    static let bleed: CGFloat = 12
    static func line(_ scheme: ColorScheme) -> Color { .primary.opacity(scheme == .dark ? 0.12 : 0.10) }
}

/// The neutral surface of the `card` look, and nothing at all around the `page` one.
struct QuestionSurface: ViewModifier {
    let look: QuestionLook
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if look == .card {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            content.padding(6)
                .background(shape.fill(surfaceColors.background).overlay(shape.fill(Color.primary.opacity(0.025))))
                .overlay(shape.strokeBorder(QuestionMetrics.line(colorScheme)))
        } else {
            content
        }
    }
}

/// Every question of the draft: the open one with its answers, the others as one line each.
struct QuestionSheet: View {
    @ObservedObject var draft: QuestionDraft
    let look: QuestionLook
    var keysLive = false
    var typeRequests = 0
    var shortcut: String?
    var typingChanged: (Bool) -> Void = { _ in }
    var submitted: () -> Void = {}
    let toggleFold: () -> Void
    @FocusState private var typing: Bool
    @State private var hovered: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var inset: CGFloat { look == .card ? 10 : 0 }
    private var line: some View { Rectangle().fill(QuestionMetrics.line(colorScheme)).frame(height: 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if draft.folded {
                head
            } else {
                ForEach(draft.questions.indices, id: \.self) { index in
                    if index > 0 {
                        if look == .card { line.padding(.vertical, 6) } else { Color.clear.frame(height: 6) }
                    }
                    if index == draft.step {
                        head
                        answers.id(index).transition(.opacity)
                    } else {
                        other(index)
                    }
                }
                status
            }
        }
        .allowsHitTesting(!draft.isBusy)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.step)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: draft.phase)
        .onChange(of: draft.step) { hovered = nil }
    }

    private var head: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: draft.current.question)
                .font(.system(size: 15, weight: .semibold))
                .lineSpacing(2)
                .lineLimit(draft.folded ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: toggleFold) { QuestionFoldMark(open: !draft.folded, shortcut: shortcut) }
                .buttonStyle(.plain)
                .help(draft.folded ? "Open the question" : "Collapse question")
                .accessibilityLabel(draft.folded ? "Open question" : "Fold question")
        }
        .padding(.leading, inset).padding(.trailing, look == .card ? 8 : 2)
        .padding(.top, look == .card ? 5 : 2).padding(.bottom, draft.folded ? 4 : 6)
    }

    // MARK: The open question

    private var answers: some View {
        let options = draft.current.options
        return VStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                row(index, option)
            }
            ownAnswer
        }
    }

    private func isFilled(_ index: Int) -> Bool {
        draft.answer.picked.contains(index) || draft.highlighted == index || hovered == index
    }

    /// Thin lines between rows on the page, left out where a highlight already separates them.
    @ViewBuilder private func divider(above index: Int) -> some View {
        if look == .page {
            line.opacity(isFilled(index) || (index > 0 && isFilled(index - 1)) ? 0 : 1)
        }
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
                if draft.highlighted == index, !draft.multiSelect {
                    Text("↩").font(.system(size: 12)).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, inset).padding(.vertical, look == .card ? 8 : 10)
            .background {
                RoundedRectangle(cornerRadius: QuestionMetrics.radius, style: .continuous).fill(fill(index, picked))
                    .padding(.horizontal, look == .page ? -QuestionMetrics.bleed : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) { divider(above: index) }
        .opacity(draft.isBusy && !picked ? 0.4 : 1)
        .onHover { inside in
            if inside { hovered = index } else if hovered == index { hovered = nil }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(option.recommended ? "\(option.label), recommended" : option.label)
        .accessibilityHint(option.detail)
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }

    private func fill(_ index: Int, _ picked: Bool) -> Color {
        if picked { return .accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10) }
        return isFilled(index) ? .primary.opacity(colorScheme == .dark ? 0.07 : 0.05) : .clear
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { field.frame(minWidth: 180); controls }
            VStack(alignment: .leading, spacing: 8) { field; HStack(spacing: 16) { Spacer(minLength: 0); controls } }
        }
        .padding(.horizontal, inset).padding(.vertical, look == .card ? 7 : 9)
        .overlay(alignment: .top) { divider(above: draft.current.options.count) }
        .overlay(alignment: .bottom) { if look == .page { line } }
        .opacity(draft.isBusy && draft.answer.trimmed.isEmpty ? 0.4 : 1)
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
            if draft.canSwitchMode, !draft.isBusy {
                quiet(draft.multiSelect ? "Choose just one" : "Choose several") { draft.switchMode() }
            }
            if !draft.isBusy {
                let press = { if !Self.isSecondClick { draft.pressButton() } }
                if draft.canSkip {
                    quiet(draft.buttonTitle, action: press).help("Let the agent decide")
                } else {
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

    @ViewBuilder private var status: some View {
        if draft.phase == .failed {
            Text("Couldn’t send. Try again.").font(.system(size: 12)).foregroundStyle(.pcodeError)
                .padding(.horizontal, inset).padding(.vertical, 6)
        } else if !draft.isBusy, draft.unsentCount > 0, draft.remainingCount > 0 {
            HStack {
                Spacer(minLength: 0)
                Button(draft.unsentCount == 1 ? "Send 1 answer now" : "Send \(draft.unsentCount) answers now") {
                    if !Self.isSecondClick { draft.sendPartial() }
                }
                .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.accentColor)
                .help("Send these answers and leave the other questions open")
            }
            .padding(.horizontal, inset).padding(.vertical, 6)
        }
    }

    // MARK: The other questions

    private func other(_ index: Int) -> some View {
        let sent = draft.sentIndices.contains(index)
        return Button { draft.show(index) } label: {
            QuestionAnswerLine(
                question: draft.questions[index].question,
                answer: draft.answers[index].isEmpty ? nil : draft.entries[index], waiting: true, sent: sent)
                .padding(.horizontal, inset).padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(sent || draft.isBusy)
    }

    /// The second half of a double-click, which would land on the next question.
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

    var body: some View {
        HStack(spacing: QuestionMetrics.markGap) {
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
            .frame(width: QuestionMetrics.mark)
            HStack(spacing: 10) {
                if let answer {
                    Text(answer.plainAnswer).fontWeight(.medium).layoutPriority(1)
                }
                Text(verbatim: question).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if sent { Text("Sent").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .font(.system(size: 13.5)).lineLimit(1)
    }
}
