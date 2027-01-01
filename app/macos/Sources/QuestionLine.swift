import AppKit
import SwiftUI

/// Which question the global shortcut works: the one in the session in front of the user, or
/// else the one in the floating panel. It is only taken from other apps while there is one.
@MainActor
final class QuestionShortcut: ObservableObject {
    static let shared = QuestionShortcut()

    /// The event whose card in its own session has the shortcut.
    @Published private(set) var sessionCard: String?
    private var owner: UUID?
    private var toggleCard: (() -> Void)?
    var panelWaiting = false { didSet { update() } }

    /// `owner` is the view claiming it: folding swaps the card for the editor's button, and
    /// the one leaving must not release what the other has just claimed.
    func claim(_ id: String, owner: UUID, toggle: @escaping () -> Void) {
        self.owner = owner
        toggleCard = toggle
        if sessionCard != id { sessionCard = id }
        update()
    }

    func release(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        sessionCard = nil
        toggleCard = nil
        update()
    }

    func press() {
        if let toggleCard { toggleCard() } else { QuestionPanel.shared.toggle() }
    }

    private func update() {
        GlobalHotkeys.shared.questionWaiting = panelWaiting || sessionCard != nil
    }
}

private extension View {
    /// Has the global shortcut work `event`'s question here while its session is in front.
    func claimsQuestionShortcut(
        for event: SessionAttention, watcher: NotificationWatcher, toggle: @escaping () -> Void
    ) -> some View {
        modifier(QuestionShortcutClaim(event: event, watcher: watcher, toggle: toggle))
    }
}

private struct QuestionShortcutClaim: ViewModifier {
    let event: SessionAttention
    @ObservedObject var watcher: NotificationWatcher
    let toggle: () -> Void
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: watcher.viewedSessionID == event.sessionID, initial: true) { _, viewed in
                if viewed {
                    QuestionShortcut.shared.claim(event.id, owner: owner, toggle: toggle)
                } else {
                    QuestionShortcut.shared.release(owner: owner)
                }
            }
            .onDisappear { QuestionShortcut.shared.release(owner: owner) }
    }
}

extension QuestionDraft.Key {
    /// A key held down, which must not answer the questions after this one.
    @MainActor
    static func isHeldDown(_ event: NSEvent) -> Bool {
        event.isARepeat && !(123...126).contains(event.keyCode)
    }

    @MainActor
    init?(_ event: NSEvent) {
        switch event.keyCode {
        case 126: self = .up
        case 125: self = .down
        case 123: self = .left
        case 124: self = .right
        case 36, 76: self = .enter
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "s":
                self = .skip
                return
            case "m":
                self = .several
                return
            default: break
            }
            guard let digit = event.charactersIgnoringModifiers.flatMap({ Int($0) }) else { return nil }
            self = .digit(digit)
        }
    }
}

// MARK: What a folded question shows, wherever it is

/// The accent dot, optional inline topic header, and the question cut to one line —
/// matching the `Header · Question` line in answered bubbles.
struct QuestionSummary: View {
    let event: SessionAttention
    var hidden = false

    var body: some View {
        let asked = event.asks.first
        let questionText = hidden ? "Pcode has a question" : asked?.question ?? event.message
        HStack(spacing: 8) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Group {
                if !hidden, let header = asked?.header, !header.isEmpty {
                    let topic = Text(verbatim: header)
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.accentColor)
                    let dot = Text(" · ")
                        .foregroundStyle(Color.secondary.opacity(0.6))
                    let question = Text(verbatim: questionText)
                        .fontWeight(.medium)
                        .foregroundStyle(Color.primary)
                    Text("\(topic)\(dot)\(question)")
                } else {
                    Text(verbatim: questionText)
                        .fontWeight(.medium)
                        .foregroundStyle(Color.primary)
                }
            }
            .font(.system(size: 13))
            .lineLimit(1)
            .truncationMode(.tail)
        }
    }
}

/// The shortcut's keycap, if it works here, and the chevron: what folds and unfolds a question.
struct QuestionFoldMark: View {
    let open: Bool
    let shortcut: String?
    /// In a session it folds down into the editor; the floating panel's folds up.
    var foldsDown = false

    var body: some View {
        HStack(spacing: 8) {
            if let shortcut {
                QuickKeycap(key: shortcut, size: .small).accessibilityLabel("Shortcut \(shortcut)")
            }
            Image(systemName: open != foldsDown ? "chevron.up" : "chevron.down")
                .font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                .frame(width: 16, height: 22).accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

/// The keys that work in the open card right now, or the one that turns them on.
struct QuestionKeyHints: View {
    @ObservedObject var draft: QuestionDraft
    let hidden: Bool
    let held: Bool
    let typing: Bool
    let shortcut: String?
    var escape = "Later"

    private var hints: [(key: String, label: String)] {
        guard held else { return shortcut.map { [($0, "Answer with the keyboard")] } ?? [] }
        let later = ("esc", escape)
        if hidden { return [("↩", "Show"), later] }
        // Return picks the highlighted answer, or moves on once there is one.
        let next = draft.highlighted != nil && !typing
            ? [("↩", "Choose")] : draft.canAdvance ? [("↩", draft.buttonTitle)] : []
        if typing { return next + [later] }
        let count = min(draft.current.options.count, 9)
        var hints: [(String, String)] = []
        if count > 0 { hints = [(count > 1 ? "1–\(count)" : "1", "Pick"), ("↑↓", "Move")] }
        if draft.questions.count > 1 { hints.append(("←→", "Step")) }
        return hints + [("⇥", "Type")] + next + [later]
    }

    var body: some View {
        if !hints.isEmpty {
            HStack(spacing: 12) {
                ForEach(hints, id: \.key) { hint in
                    HStack(spacing: 5) {
                        QuickKeycap(key: hint.key, size: .small)
                        Text(hint.label).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            .fixedSize()
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: In the session

/// A folded question, as a button in its session's editor. It stays until the question is
/// answered, dismissed or settled by another message.
struct SessionQuestionButton: View {
    @ObservedObject private var attentionStore: SessionAttentionStore
    @ObservedObject var pane: SessionPane
    let scale: CGFloat

    init(workspace: Workspace, pane: SessionPane, scale: CGFloat) {
        attentionStore = workspace.resources.attention
        self.pane = pane
        self.scale = scale
    }

    var body: some View {
        if let event = attentionStore.question(for: pane.sessionID) {
            let watcher = attentionStore.notificationWatcher
            FoldedQuestionButton(
                event: event, draft: watcher.draft(for: event), watcher: watcher, navigation: pane.questions, scale: scale,
                dismiss: { attentionStore.dismiss(event.sessionID) })
                .id(event.id)
        }
    }
}

private struct FoldedQuestionButton: View {
    let event: SessionAttention
    @ObservedObject var draft: QuestionDraft
    let watcher: NotificationWatcher
    @ObservedObject var navigation: InlineQuestions
    let scale: CGFloat
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    @State private var fallback = false

    private func openFallback() {
        if navigation.document == nil { draft.open() } else { fallback = true }
    }

    private var question: String { event.asks.first?.question ?? event.message }

    var body: some View {
        if let location = navigation.location, location != .visible {
            let count = draft.remainingCount
            let label = count == 0 ? "Ready to send" : count == 1 ? "1 question" : "\(count) questions"
            let pending = draft.unsentCount > 0 ? " · \(draft.unsentCount) unsent" : ""
            let open = { draft.open(); navigation.reveal() }
            Button(action: open) {
                Label(label + pending, systemImage: location == .above ? "arrow.up" : "arrow.down")
                    .font(.system(size: 12 * scale, weight: .semibold))
                    .foregroundStyle(Color.accentColor).lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain).help(question)
            .contextMenu { Button("Dismiss Without Answering", action: dismiss) }
            .claimsQuestionShortcut(for: event, watcher: watcher, toggle: open)
        } else if navigation.location == nil && (draft.folded || navigation.document != nil) {
            let side = ComposerToolbarLayout.buttonSide * scale
            Button(action: openFallback) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.system(size: 12 * scale, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: side, height: side)
                    .background(
                        Color.accentColor.opacity(
                            (colorScheme == .dark ? 0.20 : 0.13) + (hovering ? 0.10 : 0)),
                        in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            // Pressed, it goes from under the pointer without a hover ending.
            .onDisappear { hovering = false }
            .help("Open the question: \(question)")
            .accessibilityLabel("Open the question")
            .accessibilityValue(question)
            .contextMenu {
                Button("Open Question", action: openFallback)
                Button("Dismiss Without Answering", action: dismiss)
            }
            // Older histories can lack the original tool arguments. Keep the
            // question reachable without pinning the form above the editor.
            .popover(isPresented: $fallback) {
                QuestionForm(draft: draft).padding().frame(width: 390)
            }
            .claimsQuestionShortcut(for: event, watcher: watcher, toggle: openFallback)
        }
    }
}

/// The question a session is waiting on. It folds into the editor (`SessionQuestionButton`), so
/// the transcript can be read before answering, or to one line where there is no editor.
struct SessionQuestionCard: View {
    let event: SessionAttention
    let maxHeight: CGFloat
    let composer: ComposerSession
    /// True while this card is hiding the composer editor below it.
    var hidesEditor = false
    /// True when the editor already holds a draft/edit/quote/popover so a newly arriving
    /// question should fold instead of taking the editor away.
    var keepsEditor = false
    @ObservedObject var draft: QuestionDraft
    @ObservedObject var watcher: NotificationWatcher
    var navigation: InlineQuestions?
    @ObservedObject private var hotkeys = GlobalHotkeys.shared
    @ObservedObject private var shortcuts = QuestionShortcut.shared
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.colorScheme) private var colorScheme
    @State private var keys = QuestionKeyCatcher.Handle()
    @State private var focusRegistrationID = UUID()
    @State private var held = false
    @State private var typing = false
    @Environment(\.questionLook) private var savedLook

    /// The prototypes are only for questions in the transcript.
    private var look: QuestionLook { navigation == nil ? .today : savedLook }
    private var viewed: Bool { watcher.viewedSessionID == event.sessionID }
    private var shortcut: String? {
        shortcuts.sessionCard == event.id ? hotkeys.questionShortcut?.label : nil
    }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    @ViewBuilder private var surface: some View {
        if look == .today {
            today
        } else {
            QuestionSheet(
                draft: draft, look: look, keysLive: held, typeRequests: keys.typeRequests, shortcut: shortcut,
                typingChanged: { typing = $0 }, submitted: keys.focus,
                toggleFold: { if draft.folded { open() } else { fold() } })
                .onExitCommand(perform: fold)
                .background(QuestionKeyCatcher(handle: keys, focused: $held, key: handle))
                .modifier(QuestionSurface(look: look))
                .contextMenu { Button("Dismiss Without Answering") { navigation?.dismiss() } }
        }
    }

    private var today: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The same height either way, so the mouse that folded it can unfold it.
            header
                .frame(minHeight: 40)
                .fixedSize(horizontal: false, vertical: true)
            if !draft.folded {
                Rectangle()
                    .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.13))
                    .frame(height: 1)
                    .padding(.bottom, 12)
                if navigation != nil && draft.questions.count > 1 {
                    steps
                } else {
                    details.padding(.bottom, 12)
                }
            }
        }
        .padding(.horizontal, 16)
        .background(QuestionKeyCatcher(handle: keys, focused: $held, key: handle))
        .background(
            cardShape
                .fill(surfaceColors.background)
                .overlay(cardShape.fill(Color.accentColor.opacity(colorScheme == .dark ? 0.08 : 0.045)))
                .shadow(color: .black.opacity(navigation != nil ? 0 : (colorScheme == .dark ? 0.28 : 0.08)), radius: 12, x: 0, y: 3))
        .overlay(
            cardShape
                .strokeBorder(
                    Color.accentColor.opacity(
                        draft.folded
                            ? (colorScheme == .dark ? 0.34 : 0.26)
                            : (colorScheme == .dark ? 0.24 : 0.18)
                    ),
                    lineWidth: 1))
    }

    var body: some View {
        surface
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question from the agent")
        .onChange(of: viewed, initial: true) { _, viewed in
            if viewed, hidesEditor, !draft.folded {
                claimAbandonedKeyboard { keys.focus() }
            }
        }
        .claimsQuestionShortcut(for: event, watcher: watcher, toggle: toggle)
        .onChange(of: hidesEditor, initial: true) { _, hidden in
            syncQuestionFocusRegistration(hidden: hidden)
            if hidden, !draft.folded {
                claimAbandonedKeyboard { keys.focus() }
            }
        }
        .onChange(of: !draft.folded, initial: true) { _, expanded in
            if expanded, draft.takeOpenRequest() {
                // Once the card is in the window, which it isn't yet if the editor held it.
                DispatchQueue.main.async { MainActor.assumeIsolated { keys.focus() } }
            } else if expanded, keepsEditor {
                draft.folded = true
                return
            }
            syncQuestionFocusRegistration(hidden: hidesEditor && expanded)
            if expanded, hidesEditor {
                claimAbandonedKeyboard { keys.focus() }
            }
        }
        .onDisappear {
            composer.questionCover.setFocus(id: focusRegistrationID, view: nil, focus: nil)
            // Answered or dismissed in this pane: once the hidden editor remounts in the same
            // window and nothing else took focus, hand the keyboard back to it.
            let window = keys.view?.window ?? keys.lastWindow ?? composer.textView?.window
            whenNothingHasTheKeyboard(in: window, requireComposerWindow: true) { composer.focus() }
        }
        .onChange(of: draft.step) {
            if let navigation {
                DispatchQueue.main.async { navigation.reveal() }
            }
            // The field that was typed in went with its question.
            typing = false
            let window = keys.view?.window ?? keys.lastWindow ?? composer.textView?.window
            whenNothingHasTheKeyboard(in: window, requireComposerWindow: false) { keys.focus() }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if draft.folded {
                Button { open() } label: {
                    HStack(spacing: 8) {
                        QuestionSummary(event: event)
                        Spacer(minLength: 4)
                        QuestionFoldMark(open: false, shortcut: shortcut, foldsDown: navigation == nil)
                    }
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open the question")
                .accessibilityHint("Opens the answers")
            } else {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    if draft.questions.count > 1, navigation != nil {
                        Text("\(draft.questions.count) questions").foregroundStyle(Color.accentColor)
                        Text(status).foregroundStyle(.secondary).lineLimit(1)
                    } else if draft.questions.count > 1 {
                        QuestionStepTabs(draft: draft)
                    } else {
                        let topic = draft.current.header.isEmpty ? "Question" : draft.current.header
                        Text(verbatim: topic)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.vertical, 6)
                .layoutPriority(1)
                Spacer(minLength: 4)
                Button { fold() } label: {
                    QuestionFoldMark(open: true, shortcut: shortcut, foldsDown: navigation == nil)
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Collapse question")
                .accessibilityLabel("Fold question")
                .contextMenu { Button("Dismiss Without Answering") { navigation?.dismiss() }.disabled(navigation == nil) }
            }
        }
    }

    private var status: String {
        var parts = ["\(draft.remainingCount) remaining"]
        if !draft.sentIndices.isEmpty { parts.append("\(draft.sentIndices.count) sent") }
        if draft.unsentCount > 0 { parts.append("\(draft.unsentCount) unsent") }
        return parts.joined(separator: " · ")
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(draft.questions.indices, id: \.self) { index in
                let sent = draft.sentIndices.contains(index)
                let answer = draft.entries[index]
                let current = draft.step == index
                if index > 0 { Divider() }
                Button { draft.show(index) } label: {
                    HStack(spacing: 8) {
                        if draft.answers[index].isEmpty {
                            Text("\(index + 1)").monospacedDigit()
                        } else {
                            Image(systemName: answer.skipped ? "minus" : "checkmark")
                        }
                        Text(answer.header.isEmpty ? (current ? "Question" : answer.question) : answer.header)
                        if !current && !draft.answers[index].isEmpty {
                            Text(answer.plainAnswer).foregroundStyle(.primary)
                        }
                        Spacer(minLength: 0)
                        if sent { Text("Sent") } else if !current { Image(systemName: "chevron.right") }
                    }.lineLimit(1).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(sent || draft.isBusy)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(current ? Color.accentColor : .secondary)
                if current { details }
            }
        }.padding(.bottom, 12)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if navigation == nil, let context = event.questionContext {
                Text(verbatim: context)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            QuestionForm(
                draft: draft, maxAnswersHeight: maxHeight, showSteps: false,
                keysLive: held, typeRequests: keys.typeRequests,
                typingChanged: { typing = $0 }, submitted: keys.focus
            ) {
                if navigation != nil {
                    Image(systemName: "keyboard")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .help("1–9 Pick · ↑↓ Move · ←→ Step · Tab Type · Esc Fold · S Skip")
                } else {
                    QuestionKeyHints(
                        draft: draft, hidden: false, held: held || typing, typing: typing, shortcut: shortcut, escape: "Fold")
                }
            }
        }
        .onExitCommand(perform: fold)
    }

    /// The shortcut: open it, then put the keyboard on it, then fold it.
    private func toggle() {
        if draft.folded || !(held || typing) { open() } else { fold() }
    }

    private func open() {
        navigation?.reveal()
        if draft.folded { draft.open() } else { keys.focus() }
    }

    private func fold() {
        let hadKeyboard = held || typing || hidesEditor
        composer.questionCover.setFocus(id: focusRegistrationID, view: nil, focus: nil)
        draft.folded = true
        typing = false
        if hadKeyboard { composer.focus() }
    }

    private func syncQuestionFocusRegistration(hidden: Bool) {
        guard hidden, !draft.folded else {
            composer.questionCover.setFocus(id: focusRegistrationID, view: nil, focus: nil)
            return
        }
        composer.questionCover.setFocus(id: focusRegistrationID, view: keys.view) { [keys] in
            guard let view = keys.view, let window = view.window else { return false }
            return window.makeFirstResponder(view)
        }
    }

    /// Take the keyboard after the hidden editor drops it, without stealing from another control.
    private func claimAbandonedKeyboard(_ focus: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let window = keys.view?.window ?? keys.lastWindow, window.isKeyWindow else { return }
                if window.firstResponder === window || window.firstResponder === composer.textView {
                    focus()
                }
            }
        }
    }

    /// AppKit gives the keyboard to the window itself once the view that had it is gone.
    private func whenNothingHasTheKeyboard(
        in window: NSWindow?,
        requireComposerWindow: Bool,
        _ focus: @escaping @MainActor () -> Void
    ) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let window, window.firstResponder === window else { return }
                if requireComposerWindow, composer.textView?.window !== window { return }
                focus()
            }
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return false }
        if QuestionDraft.Key.isHeldDown(event) { return true }
        switch event.keyCode {
        case 53: fold()
        case 48: keys.typeRequests += 1
        default: return QuestionDraft.Key(event).map(draft.handle) ?? false
        }
        return true
    }
}

/// Takes the keyboard for a question in a session, whose window has other things to type in.
struct QuestionKeyCatcher: NSViewRepresentable {
    @MainActor @Observable
    final class Handle {
        @ObservationIgnored fileprivate weak var view: Catcher?
        @ObservationIgnored fileprivate weak var lastWindow: NSWindow?
        /// Bumped to move the cursor to the card's own text field.
        var typeRequests = 0

        func focus() { view?.window?.makeFirstResponder(view) }
    }

    final class Catcher: NSView {
        var focusChanged: (Bool) -> Void = { _ in }
        var key: (NSEvent) -> Bool = { _ in false }
        var windowChanged: (NSWindow?) -> Void = { _ in }

        override var acceptsFirstResponder: Bool { true }
        /// Only the shortcut and a click on the card put the keyboard here.
        override var canBecomeKeyView: Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { windowChanged(window) }
        }

        override func becomeFirstResponder() -> Bool {
            focusChanged(true)
            return true
        }

        override func resignFirstResponder() -> Bool {
            focusChanged(false)
            return true
        }

        override func keyDown(with event: NSEvent) {
            if !key(event) { super.keyDown(with: event) }
        }
    }

    let handle: Handle
    @Binding var focused: Bool
    let key: (NSEvent) -> Bool

    func makeNSView(context: Context) -> Catcher {
        let view = Catcher()
        handle.view = view
        view.windowChanged = { [handle] window in handle.lastWindow = window }
        return view
    }

    func updateNSView(_ view: Catcher, context: Context) {
        view.key = key
        view.focusChanged = { focused = $0 }
        view.windowChanged = { [handle] window in handle.lastWindow = window }
        if let window = view.window { handle.lastWindow = window }
    }
}
