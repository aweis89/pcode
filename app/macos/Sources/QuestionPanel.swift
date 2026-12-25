import AppKit
import Combine
import SwiftUI

/// Questions from any session, at the top of the screen and over whatever app is in front.
///
/// It never takes the keyboard by itself, so nothing typed into another app can answer a
/// question. A click in it does take the keyboard, without bringing Pcode forward, and
/// putting it away gives the keyboard back. One card shows at a time, and a question that
/// arrives meanwhile waits behind it instead of replacing what is being read.
@MainActor
final class QuestionPanel {
    static let shared = QuestionPanel()
    static let width: CGFloat = 460
    /// Clear room around the card for its shadow.
    static let margin: CGFloat = 28

    private var panel: Panel?
    private var subscription: AnyCancellable?

    func start(_ watcher: NotificationWatcher) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        subscription = watcher.$panelQuestions
            .map(\.isEmpty)
            .removeDuplicates()
            // `@Published` sends before it stores. A panel built right then would draw the old,
            // empty list and never hear of the change.
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak watcher] _ in
                MainActor.assumeIsolated {
                    guard let self, let watcher else { return }
                    if watcher.panelQuestions.isEmpty { self.hide() } else { self.show(watcher) }
                }
            }
    }

    private func show(_ watcher: NotificationWatcher) {
        let panel = panel ?? Panel(watcher: watcher)
        self.panel = panel
        // The screen in use, chosen once: a card must not jump while it is being read.
        let mouse = NSEvent.mouseLocation
        panel.anchor = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        panel.alphaValue = 1
        if ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil && !NSApp.isActive {
            // A harness-launched test app stays behind the user's windows.
            panel.level = .normal
            panel.orderBack(nil)
        } else {
            panel.orderFrontRegardless()
        }
        NSAccessibility.post(element: panel, notification: .created)
    }

    private func hide() {
        guard let panel, panel.isVisible else { return }
        guard !Motion.appKitReduceMotion else { return panel.orderOut(nil) }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.scaled(Motion.toastExitDuration)
            panel.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated {
                // Another question may have come in while it faded.
                if panel.alphaValue == 0 { panel.orderOut(nil) }
            }
        }
    }

    private final class Panel: NSPanel {
        private let watcher: NotificationWatcher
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
                QuestionPanelView(watcher: watcher) { [weak self] height in self?.place(height: height) }
                    .pcodePalette()))
            // Sized by `place`, which keeps the top edge where it is as the card grows.
            host.sizingOptions = []
            contentView = host
        }

        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }

        private func place(height: CGFloat) {
            guard let visible = (anchor ?? NSScreen.main)?.visibleFrame else { return }
            let top = visible.maxY - 8 + QuestionPanel.margin
            setFrame(
                NSRect(x: (visible.midX - frame.width / 2).rounded(), y: top - height, width: frame.width, height: height),
                display: true)
        }

        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown, handleKey(event) { return }
            super.sendEvent(event)
        }

        private func handleKey(_ event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let question = watcher.panelQuestion else { return false }
            let editor = firstResponder as? NSTextView
            if editor?.hasMarkedText() == true { return false }
            if event.keyCode == 53 {
                watcher.closeCard(id: question.id)
                return true
            }
            guard editor == nil, NotificationSettings().previews, let key = Self.key(for: event) else { return false }
            return watcher.draft(for: question).handle(key)
        }

        private static func key(for event: NSEvent) -> QuestionDraft.Key? {
            switch event.keyCode {
            case 126: return .up
            case 125: return .down
            case 123: return .left
            case 124: return .right
            case 36, 76: return .enter
            default: return event.charactersIgnoringModifiers.flatMap { Int($0) }.map { .digit($0) }
            }
        }
    }

    /// The panel is rarely key, and the first click should still land.
    private final class Host: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

struct QuestionPanelView: View {
    /// A card sliding in under a click meant for something else must not take it as an answer.
    static let armDelay: Duration = .milliseconds(400)

    @ObservedObject var watcher: NotificationWatcher
    let resize: (CGFloat) -> Void
    @AppStorage(NotificationSettings.previewsKey) private var previews = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shownID: String?
    @State private var armedID: String?
    @State private var revealedID: String?

    var body: some View {
        VStack(spacing: 0) {
            if let event = watcher.panelQuestion {
                card(event)
                    .id(event.id)
                    .offset(y: shownID == event.id || reduceMotion ? 0 : -14)
                    .opacity(shownID == event.id ? 1 : 0)
                    .allowsHitTesting(armedID == event.id)
                    .task(id: event.id) {
                        withAnimation(.snappy(duration: Motion.scaled(0.28))) { shownID = event.id }
                        try? await Task.sleep(for: Self.armDelay)
                        if !Task.isCancelled { armedID = event.id }
                    }
            }
        }
        .padding(QuestionPanel.margin)
        .frame(width: QuestionPanel.width + QuestionPanel.margin * 2)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resize($0) }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func card(_ event: SessionAttention) -> some View {
        let hidden = !previews && revealedID != event.id
        return VStack(alignment: .leading, spacing: 10) {
            header(event, hidden: hidden)
            if hidden {
                Button("Show Question") { revealedID = event.id }
            } else {
                if let context = event.questionContext {
                    Text(verbatim: context)
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                QuestionForm(draft: watcher.draft(for: event), maxAnswersHeight: 380)
            }
            footer(event)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.13)))
        .shadow(color: .black.opacity(0.24), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question from Pcode")
    }

    private func header(_ event: SessionAttention, hidden: Bool) -> some View {
        let label = watcher.sessionLabel?(event.sessionID)
        let source = event.cardSource(project: label?.project, sessionTitle: label?.title)
        return HStack(spacing: 7) {
            Image(systemName: event.symbolName).font(.system(size: 13)).foregroundStyle(event.tintColor)
                .accessibilityHidden(true)
            Text(verbatim: hidden ? "Pcode has a question" : source)
                .lineLimit(1).truncationMode(.middle).help(hidden ? "" : source)
            Spacer(minLength: 8)
            if watcher.panelQuestions.count > 1 { pager }
            Button { watcher.closeCard(id: event.id) } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Answer later (Esc). It stays in the Inbox.")
            .accessibilityLabel("Answer later")
        }
        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
    }

    private var pager: some View {
        let index = watcher.panelQuestions.firstIndex { $0.id == watcher.panelQuestion?.id } ?? 0
        return HStack(spacing: 1) {
            step("chevron.left", "Previous question", by: -1, disabled: index == 0)
            Text("\(index + 1) of \(watcher.panelQuestions.count)").monospacedDigit()
            step("chevron.right", "Next question", by: 1, disabled: index == watcher.panelQuestions.count - 1)
        }
    }

    private func step(_ symbol: String, _ label: String, by offset: Int, disabled: Bool) -> some View {
        Button { watcher.stepPanelQuestion(by: offset) } label: {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold))
                .frame(width: 20, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.35 : 1)
        .help(label).accessibilityLabel(label)
    }

    private func footer(_ event: SessionAttention) -> some View {
        HStack(spacing: 14) {
            Button("Open Session") { watcher.open(event) }
            Menu("Remind Me") {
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
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.secondary)
    }
}
