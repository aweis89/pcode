import AppKit
import Combine
import SwiftUI

/// Questions from any session, at the top of the screen and over whatever app is in front.
///
/// A question arrives as a short preview, so it covers little of what is being read. Resting the mouse
/// on it opens the card for as long as the mouse stays; a click or the global shortcut keeps it
/// open. The line counts any others waiting, and the open card lists them below its answers.
///
/// It never takes the keyboard by itself, so nothing typed into another app can answer a
/// question. A click in it or the shortcut does, without bringing Pcode forward, and folding it
/// or putting the question away gives the keyboard back.
@MainActor
final class QuestionPanel {
    static let shared = QuestionPanel()
    static let width: CGFloat = 480
    /// Clear room around the card for its shadow.
    static let margin: CGFloat = 28

    private var panel: Panel?
    private var subscriptions: Set<AnyCancellable> = []
    /// Bumped by every show and hide, so a finished fade can tell it was overtaken.
    private var generation = 0

    func start(_ watcher: NotificationWatcher) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        subscriptions.removeAll()
        watcher.$panelQuestions
            .map(\.isEmpty)
            .removeDuplicates()
            // `@Published` sends before it stores. A panel built right then would draw the old,
            // empty list and never hear of the change.
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak watcher] _ in
                MainActor.assumeIsolated {
                    guard let self, let watcher else { return }
                    let waiting = !watcher.panelQuestions.isEmpty
                    if waiting { self.show(watcher) } else { self.hide() }
                    QuestionShortcut.shared.panelWaiting = waiting
                }
            }
            .store(in: &subscriptions)
        watcher.$panelDepartures
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.panel?.questionLeft() } }
            .store(in: &subscriptions)
    }

    /// The global shortcut: open the question with the keyboard on it, or fold it again.
    func toggle() {
        guard let panel, panel.isVisible else { return }
        panel.toggle()
    }

    private func show(_ watcher: NotificationWatcher) {
        let panel = panel ?? Panel(watcher: watcher)
        self.panel = panel
        // The screen in use, chosen once: a card must not jump while it is being read.
        panel.anchor = NSScreen.userScreen(mouse: NSEvent.mouseLocation)
        generation += 1
        // Through the animator, to replace a fade still running.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().alphaValue = 1
        }
        panel.bringUp()
        NSAccessibility.post(element: panel, notification: .created)
    }

    private func hide() {
        guard let panel, panel.isVisible else { return }
        generation += 1
        let mine = generation
        guard !Motion.appKitReduceMotion else { return panel.orderOut(nil) }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.scaled(Motion.toastExitDuration)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Another question may have come in while it faded.
                if self?.generation == mine { panel.orderOut(nil) }
            }
        }
    }

    private final class Panel: NSPanel {
        private let watcher: NotificationWatcher
        private let disclosure = QuestionDisclosure()
        private var disclosing: AnyCancellable?
        var anchor: NSScreen? { didSet { place(height: frame.height) } }

        init(watcher: NotificationWatcher) {
            self.watcher = watcher
            super.init(
                contentRect: NSRect(x: 0, y: 0, width: QuestionPanel.width + QuestionPanel.margin * 2, height: 200),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            level = .statusBar
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            hidesOnDeactivate = false
            isReleasedWhenClosed = false
            animationBehavior = .none
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            title = "Question from Pcode"
            setAccessibilitySubrole(.floatingWindow)
            let host = Host(rootView: AnyView(
                QuestionPanelView(watcher: watcher, disclosure: disclosure) { [weak self] height in self?.place(height: height) }
                    .pcodePalette()))
            // Sized by `place`, which keeps the top edge where it is as the card grows.
            host.sizingOptions = []
            host.pointer = { [weak self] inside in self?.disclosure.pointer(inside: inside) }
            contentView = host
            disclosing = disclosure.$state.removeDuplicates().dropFirst().sink { [weak self] state in
                MainActor.assumeIsolated { self?.disclosed(state) }
            }
        }

        private func disclosed(_ state: QuestionDisclosure.State) {
            switch state {
            case .line: handBackKeyboard()
            case .peek: break
            case .held: if !isKeyWindow { makeKeyAndOrderFront(nil) }
            }
        }

        func toggle() {
            guard disclosure.state != .held else { return disclosure.fold() }
            // Asking for it by name is asking to see it, as clicking Show Question is.
            watcher.revealedQuestionID = watcher.panelQuestion?.id
            disclosure.hold()
            // Becoming key puts the cursor in the text field, where numbers would be typed.
            makeFirstResponder(nil)
        }

        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }

        private func place(height: CGFloat) {
            // Its display may have been unplugged since.
            let screen = NSScreen.physicalScreens.first { $0 == anchor } ?? NSScreen.userScreen()
            guard let visible = screen?.visibleFrame else { return }
            let top = visible.maxY - 8 + QuestionPanel.margin
            // In the corner it is out of the way of text, open or not.
            let centered = UserDefaults.standard.bool(forKey: NotificationSettings.questionsCenteredKey)
            let x = centered ? visible.midX - frame.width / 2 : visible.maxX - 8 + QuestionPanel.margin - frame.width
            setFrame(
                NSRect(x: x.rounded(), y: top - height, width: frame.width, height: height),
                display: true)
        }

        func bringUp() {
            if ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil && !NSApp.isActive {
                // A harness-launched test app stays behind the user's windows.
                level = .normal
                orderBack(nil)
            } else {
                orderFrontRegardless()
            }
        }

        /// The question on show is gone. Answering one goes on to the next, keyboard and all.
        /// Otherwise whoever types next is typing in their own app.
        func questionLeft() {
            if disclosure.goOn(answered: watcher.lastDepartureAnswered, more: !watcher.panelQuestions.isEmpty) {
                // Not the last card's text field.
                makeFirstResponder(nil)
            } else {
                disclosure.reset()
                handBackKeyboard()
            }
        }

        /// A click in another window has already taken the keyboard, and is back to reading there.
        override func resignKey() {
            super.resignKey()
            if disclosure.state == .held { disclosure.fold() }
        }

        private func handBackKeyboard() {
            guard isKeyWindow else { return }
            // Ordering out is what hands the keyboard back; `resignKey` only tells this window.
            orderOut(nil)
            if !watcher.panelQuestions.isEmpty { bringUp() }
        }

        override func sendEvent(_ event: NSEvent) {
            if event.type == .leftMouseDown { disclosure.pressed() }
            if event.type == .keyDown, handleKey(event) { return }
            super.sendEvent(event)
            // A click that opened nothing, on a line still sliding in, must not keep the keyboard.
            if event.type == .leftMouseUp, disclosure.state == .line { handBackKeyboard() }
        }

        private func handleKey(_ event: NSEvent) -> Bool {
            guard event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
                  let question = watcher.panelQuestion else { return false }
            let editor = firstResponder as? NSTextView
            if editor?.hasMarkedText() == true { return false }
            if event.keyCode == 53 {
                // Nor may Esc put away a question that only just opened.
                guard !event.isARepeat, disclosure.isArmed else { return true }
                watcher.closeCard(id: question.id)
                return true
            }
            guard disclosure.state == .held, editor == nil else { return false }
            if QuestionDraft.Key.isHeldDown(event) || !disclosure.isArmed { return true }
            if let other = event.charactersIgnoringModifiers.flatMap({ letter in
                QuestionStack.others(watcher).listed.first { $0.key == letter.lowercased() }
            }) {
                disclosure.choose(other.event.id, in: watcher)
                return true
            }
            guard let key = QuestionDraft.Key(event) else { return false }
            guard NotificationSettings().previews || watcher.revealedQuestionID == question.id else {
                if key == .enter { watcher.revealedQuestionID = question.id }
                return key == .enter
            }
            return watcher.draft(for: question).handle(key)
        }
    }

    /// The panel is rarely key, and the first click should still land.
    private final class Host: NSHostingView<AnyView> {
        var pointer: (Bool) -> Void = { _ in }
        private var tracking: NSTrackingArea?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard tracking == nil else { return }
            // `activeAlways`: another app is usually the one in front.
            let area = NSTrackingArea(
                rect: .zero, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }

        // Only a move opens it, not a line sliding in under a mouse at rest.
        override func mouseMoved(with event: NSEvent) {
            super.mouseMoved(with: event)
            let margin = QuestionPanel.margin
            pointer(bounds.insetBy(dx: margin, dy: margin).contains(convert(event.locationInWindow, from: nil)))
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            // SwiftUI's own areas, one per hoverable row, report here too.
            if event.trackingArea === tracking { pointer(false) }
        }
    }
}

/// How much of the waiting question shows.
@MainActor
final class QuestionDisclosure: ObservableObject {
    enum State {
        /// A compact preview.
        case line
        /// The card, for as long as the mouse rests on it.
        case peek
        /// The card, with the keyboard, until it is folded or left for another window.
        case held
    }

    @Published private(set) var state = State.line
    /// The cursor is in the card's text field, so keys are words rather than picks.
    @Published var typing = false
    /// The question the reader switched to, which needs none of an arriving one's caution.
    private(set) var chosenID: String?

    private let dwell: Duration
    private let linger: Duration
    private var inside = false
    private var armedAt = ContinuousClock.now
    private var pending: Task<Void, Never>?

    /// `dwell`: rest this long to open, so crossing it on the way to the menu bar doesn't.
    /// `linger`: how long it survives the mouse slipping off.
    init(dwell: Duration = .milliseconds(180), linger: Duration = .milliseconds(350)) {
        self.dwell = dwell
        self.linger = linger
    }

    var keysLive: Bool { state == .held && !typing }

    func pointer(inside: Bool) {
        guard inside != self.inside else { return }
        self.inside = inside
        pending?.cancel()
        let (from, to, delay) = inside ? (State.line, State.peek, dwell) : (State.peek, State.line, linger)
        guard state == from else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.state == from else { return }
            self.move(to: to)
        }
    }

    func hold() { move(to: .held) }

    /// A press on the open card keeps it open. One on the line is a click under way, and opening
    /// just then would take away the button it is on.
    func pressed() {
        pending?.cancel()
        if state == .peek { hold() }
    }

    /// Back to the preview. A mouse still on it has to leave before it opens the card again.
    func fold() { move(to: .line) }

    /// Keep the card open for the next question after an answer. False if it should fold.
    func goOn(answered: Bool, more: Bool) -> Bool {
        guard state == .held, answered, more else { return false }
        chosenID = nil
        typing = false
        armedAt = .now + QuestionPanelView.armDelay
        return true
    }

    /// Whether the card has been up long enough for a key to be meant for it.
    var isArmed: Bool { .now >= armedAt }

    /// Another question takes the place of the one that was open, as a line of its own.
    func reset() {
        inside = false
        chosenID = nil
        fold()
    }

    func choose(_ id: String, in watcher: NotificationWatcher) {
        chosenID = id
        typing = false
        watcher.showPanelQuestion(id: id)
    }

    private func move(to state: State) {
        pending?.cancel()
        if state == .line { typing = false }
        guard state != self.state else { return }
        withAnimation(Motion.disclosure(reduceMotion: Motion.appKitReduceMotion)) { self.state = state }
    }
}

/// The questions waiting besides the one on show, each with the letter that switches to it.
/// A letter belongs to a place in the queue, so switching back and forth doesn't move it.
@MainActor
enum QuestionStack {
    static let limit = 4

    struct Item: Identifiable {
        let key: String
        let event: SessionAttention
        var id: String { event.id }
    }

    static func others(_ watcher: NotificationWatcher) -> (listed: [Item], more: Int) {
        let current = watcher.panelQuestion?.id
        let all = zip("abcdefghijklmnopqrstuvwxyz", watcher.panelQuestions)
            .map { Item(key: String($0), event: $1) }
            .filter { $0.event.id != current }
        let listed = Array(all.prefix(limit))
        return (listed, max(watcher.panelQuestions.count - 1 - listed.count, 0))
    }
}

struct QuestionPanelView: View {
    /// A card sliding in under a click meant for something else must not take it as an answer.
    static let armDelay: Duration = .milliseconds(400)
    static let previewHeight: CGFloat = 78
    /// From the card's edge to its text.
    static let textInset: CGFloat = 16

    @ObservedObject var watcher: NotificationWatcher
    @ObservedObject var disclosure: QuestionDisclosure
    let resize: (CGFloat) -> Void
    @ObservedObject private var hotkeys = GlobalHotkeys.shared
    @ObservedObject private var keys = QuestionShortcut.shared
    @AppStorage(NotificationSettings.previewsKey) private var previews = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shownID: String?
    @State private var armedID: String?
    @State private var glows = 0

    /// None while the shortcut belongs to the question in the session in front.
    private var shortcut: String? { keys.sessionCard == nil ? hotkeys.questionShortcut?.label : nil }
    private var open: Bool { disclosure.state != .line }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FloatingCard.cornerRadius) }

    var body: some View {
        // Not a `Group`, which once empty stops telling of changes: the next one wouldn't arrive.
        VStack(spacing: 0) {
            if let event = watcher.panelQuestion {
                card(event)
                    .id(event.id)
                    // Out from under the menu bar, or in place of the one just answered.
                    .offset(y: shownID == event.id || reduceMotion || open ? 0 : -Self.previewHeight - 8)
                    .opacity(shownID == event.id ? 1 : 0)
                    .allowsHitTesting(armedID == event.id)
            }
        }
        // Not the card's own `task` or `onDisappear`: handing the keyboard back orders the panel
        // out for a moment, which ends both while the card stays.
        .onChange(of: watcher.panelQuestion?.id, initial: true) { _, id in arrive(id) }
        .onChange(of: watcher.panelArrivals, initial: true) { _, count in if count > 0 { glows += 1 } }
        .padding(QuestionPanel.margin)
        .frame(width: QuestionPanel.width + QuestionPanel.margin * 2)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resize($0) }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// Slide in the question now on show, and take clicks a moment later. `nil` starts over, so
    /// one that comes back as a reminder arrives like a new one.
    private func arrive(_ id: String?) {
        armedID = nil
        guard let id else { return shownID = nil }
        if disclosure.chosenID == id {
            shownID = id
            armedID = id
            return
        }
        withAnimation(.snappy(duration: Motion.scaled(0.28))) { shownID = id }
        Task { @MainActor in
            try? await Task.sleep(for: Self.armDelay)
            if watcher.panelQuestion?.id == id { armedID = id }
        }
    }

    private func isHidden(_ event: SessionAttention) -> Bool {
        !previews && watcher.revealedQuestionID != event.id
    }

    // MARK: The card, folded or open

    private func card(_ event: SessionAttention) -> some View {
        let hidden = isHidden(event)
        return VStack(alignment: .leading, spacing: 0) {
            if open {
                header(event, hidden: hidden)
                details(event, hidden: hidden).transition(.opacity)
                others.transition(.opacity)
            } else {
                preview(event, hidden: hidden)
            }
        }
        .pcodeCardSurface(.appOrDefault)
        .background { glow }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question from Pcode")
    }

    /// Lights up twice as a question comes in, which the preview alone could let you miss.
    private var glow: some View {
        shape.stroke(Color.accentColor, lineWidth: 5).blur(radius: 7)
            .keyframeAnimator(initialValue: 0.0, trigger: reduceMotion ? 0 : glows) { view, light in
                view.opacity(light)
            } keyframes: { _ in
                CubicKeyframe(1, duration: 0.35)
                CubicKeyframe(0.15, duration: 0.45)
                CubicKeyframe(1, duration: 0.45)
                CubicKeyframe(0, duration: 0.9)
            }
    }

    private func origin(_ event: SessionAttention, hidden: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "questionmark.bubble.fill")
                .font(.system(size: 14)).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            Text(verbatim: hidden ? "Pcode has a question" : source(event))
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
        .help(hidden ? "" : source(event))
    }

    private func preview(_ event: SessionAttention, hidden: Bool) -> some View {
        let waiting = watcher.panelQuestions.count - 1
        return Button { disclosure.hold() } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    origin(event, hidden: hidden)
                    Spacer(minLength: 0)
                    if waiting > 0 {
                        Text("\(waiting) more").font(.system(size: 11.5)).monospacedDigit()
                            .foregroundStyle(.secondary).fixedSize()
                            .accessibilityLabel("\(waiting) more waiting")
                    }
                    QuestionFoldMark(open: false, shortcut: shortcut)
                }
                .padding(.trailing, 24)
                if !hidden {
                    QuestionPreview(draft: watcher.draft(for: event))
                }
            }
            .padding(.horizontal, Self.textInset).padding(.top, 8).padding(.bottom, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the answers")
        .overlay(alignment: .topTrailing) { closeButton(event).padding(.top, 8).padding(.trailing, 10) }
    }

    private func closeButton(_ event: SessionAttention) -> some View {
        Button { watcher.closeCard(id: event.id) } label: {
            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Answer later. It stays in the Inbox.")
        .accessibilityLabel("Answer later")
    }

    private func source(_ event: SessionAttention) -> String {
        let label = watcher.sessionLabel?(event.sessionID)
        return event.cardSource(project: label?.project, sessionTitle: label?.title)
    }

    /// The session alone, where there is no room to name its project too.
    private func title(_ event: SessionAttention) -> String {
        event.cardTitle(sessionTitle: watcher.sessionLabel?(event.sessionID).title)
    }

    private func question(_ event: SessionAttention) -> String { event.asks.first?.question ?? event.message }

    private func header(_ event: SessionAttention, hidden: Bool) -> some View {
        HStack(spacing: 8) {
            origin(event, hidden: hidden)
            Spacer(minLength: 4)
            Button { disclosure.fold() } label: {
                QuestionFoldMark(open: true, shortcut: shortcut)
            }
            .buttonStyle(.plain)
            .help("Collapse question")
            .accessibilityLabel("Collapse question")
            closeButton(event)
        }
        .padding(.leading, Self.textInset).padding(.trailing, 10).padding(.top, 8)
    }

    private func details(_ event: SessionAttention, hidden: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if hidden {
                Button("Show Question") { watcher.revealedQuestionID = event.id }
                    .padding(.horizontal, Self.textInset).padding(.vertical, 8)
            } else {
                QuestionForm(
                    draft: watcher.draft(for: event), maxAnswersHeight: 380, keysLive: disclosure.keysLive,
                    presentation: .panel(context: event.questionContext), typingChanged: { disclosure.typing = $0 })
                    .padding(.horizontal, Self.textInset - QuestionMetrics.inset)
            }
            VStack(alignment: .leading, spacing: 8) {
                footer(event)
                QuestionKeyHints(
                    draft: watcher.draft(for: event), hidden: hidden, held: disclosure.state == .held,
                    typing: disclosure.typing)
            }
            .padding(.horizontal, Self.textInset).padding(.vertical, 11)
            .background(Color.primary.opacity(0.035))
        }
    }

    private func footer(_ event: SessionAttention) -> some View {
        HStack(spacing: 14) {
            Button("Open Session", systemImage: "arrow.up.forward.square") { watcher.open(event) }
            Menu("Remind Me", systemImage: "clock") {
                ForEach([5, 15, 60], id: \.self) { minutes in
                    Button("In \(minutes) minutes") { watcher.snooze(event, minutes: minutes) }
                }
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            Spacer(minLength: 0)
            if let date = TimeFormat.parseISO8601(event.createdAt) {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(TimeFormat.relative(date, now: context.date) ?? "now").foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }

    // MARK: The rest of the stack

    @ViewBuilder private var others: some View {
        let stack = QuestionStack.others(watcher)
        if !stack.listed.isEmpty {
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(stack.listed) { item in
                    OtherQuestion(
                        question: isHidden(item.event) ? "Pcode has a question" : question(item.event),
                        session: isHidden(item.event) ? "" : title(item.event),
                        key: disclosure.keysLive ? item.key : nil
                    ) { disclosure.choose(item.event.id, in: watcher) }
                        .help(isHidden(item.event) ? "Switch to this question" : source(item.event))
                }
                if stack.more > 0 {
                    Text("\(stack.more) more waiting").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .padding(.horizontal, QuestionMetrics.inset).padding(.vertical, 6)
                }
            }
            .padding(Self.textInset - QuestionMetrics.inset)
        }
    }
}

/// Follow the active step even if the answer was started in the session.
private struct QuestionPreview: View {
    @ObservedObject var draft: QuestionDraft

    var body: some View {
        Text(verbatim: draft.current.question)
            .font(.system(size: 14, weight: .semibold)).lineSpacing(1)
            .lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }
}

/// Another session's question, which a click switches to.
private struct OtherQuestion: View {
    let question: String
    let session: String
    /// The letter that switches to it, while keys work.
    let key: String?
    let choose: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                Text(verbatim: question).font(.system(size: 13))
                Spacer(minLength: 0)
                SizedToFit(maxWidth: 150) {
                    Text(verbatim: session).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                if let key { QuickKeycap(key: key, size: .small).accessibilityHidden(true) }
            }
            .lineLimit(1)
            .padding(.horizontal, QuestionMetrics.inset)
            .frame(height: 32)
            .background(
                Color.primary.opacity(hovering ? 0.05 : 0),
                in: RoundedRectangle(cornerRadius: QuestionMetrics.radius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityHint("Switches to this question")
    }
}
