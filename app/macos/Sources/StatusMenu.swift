import AppKit
import Combine
import SwiftUI

/// The menu bar item: how many sessions need the user, and a panel that lists every
/// waiting, failed, running and unread session with its approval or question inline.
@MainActor
final class StatusMenu: NSObject, NSWindowDelegate {
    static let shared = StatusMenu()
    static let enabledKey = "PCodeMenuBarItem"

    static var isEnabled: Bool {
        get { isEnabled(in: .standard) }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            shared.apply()
        }
    }

    static func isEnabled(in defaults: UserDefaults) -> Bool { defaults.object(forKey: enabledKey) as? Bool ?? true }

    private var item: NSStatusItem?
    private var panel: StatusPanel?
    private var subscription: AnyCancellable?
    private var refreshTimer: Timer?
    private var closedAt: TimeInterval = 0

    /// Add or remove the item to match the setting. Tests never touch the menu bar.
    func apply() {
        let environment = ProcessInfo.processInfo.environment
        // Nor do test builds agents launch, which would put a second icon in the user's menu
        // bar; PCODE_MENU_BAR=1 asks for it.
        guard environment["XCTestConfigurationFilePath"] == nil,
              environment["PCODE_BACKGROUND_LAUNCH"] == nil || environment["PCODE_MENU_BAR"] == "1" else { return }
        guard Self.isEnabled else {
            close()
            subscription = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "PcodeStatus"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.imagePosition = .imageLeading
        self.item = item
        subscription = AgentStatusStore.shared.$items
            .map(AgentStatusSummary.init)
            .removeDuplicates()
            .sink { [weak self] summary in MainActor.assumeIsolated { self?.show(summary) } }
    }

    /// The symbol and count for a summary. Only something waiting on the user gets a number:
    /// a count that is always there stops being noticed.
    static func badge(_ summary: AgentStatusSummary) -> (symbol: String, count: String) {
        if summary.needsYou > 0 { return ("exclamationmark.bubble.fill", "\(summary.needsYou)") }
        if summary.failed > 0 { return ("exclamationmark.triangle", "") }
        if summary.running > 0 { return ("terminal.fill", "") }
        return ("terminal", "")
    }

    private func show(_ summary: AgentStatusSummary) {
        guard let button = item?.button else { return }
        let badge = Self.badge(summary)
        let label = "Pcode: \(summary.text)"
        button.image = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: label)
        button.image?.isTemplate = true
        button.title = badge.count
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    @objc private func toggle() {
        // The click that closed the panel (it lost the keyboard) must not open it again.
        guard panel?.isVisible != true, ProcessInfo.processInfo.systemUptime - closedAt > 0.25 else { return close() }
        AgentStatusStore.shared.refresh()
        let panel = panel ?? makePanel()
        self.panel = panel
        position()
        panel.makeKeyAndOrderFront(nil)
        // An approval can be replaced by another without the session's status changing.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { AgentStatusStore.shared.refresh() }
        }
    }

    func close() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard let panel, panel.isVisible else { return }
        closedAt = ProcessInfo.processInfo.systemUptime
        panel.orderOut(nil)
    }

    private func makePanel() -> StatusPanel {
        let panel = StatusPanel(
            contentRect: NSRect(x: 0, y: 0, width: StatusMenuView.width, height: 200),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let hosting = NSHostingController(rootView: StatusMenuView(store: .shared) { [weak self] in self?.close() }.pcodePalette())
        hosting.sizingOptions = [.preferredContentSize]
        panel.contentViewController = hosting
        panel.delegate = self
        return panel
    }

    /// Hang the panel from the item, inside its screen, however tall the list gets.
    private func position() {
        guard let panel, let button = item?.button, let window = button.window else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? anchor
        let size = panel.frame.size
        let x = min(max(anchor.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: anchor.minY - size.height - 4))
    }

    func windowDidResize(_ notification: Notification) { position() }
    func windowDidResignKey(_ notification: Notification) { close() }
}

/// Takes typing without bringing Pcode's windows forward.
private final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { StatusMenu.shared.close() }
}

struct StatusMenuView: View {
    static let width: CGFloat = 360
    /// How many quiet rows a section lists; whatever needs the user is never cut off.
    static let quietLimit = 6

    @ObservedObject var store: AgentStatusStore
    let close: () -> Void
    @State private var listHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(AgentStatusSummary(store.items).text)
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            Divider()
            if store.items.isEmpty {
                Text("Sessions that are running or need you show up here.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(14)
            } else {
                // Shrinks to a short list, scrolls a long one. One copy of the rows either
                // way (not `ViewThatFits`), so a half-typed reply survives the list growing.
                ScrollView {
                    sections.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(listHeight, 460))
            }
            Divider()
            footer
        }
        .frame(width: Self.width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(AgentStatusItem.State.allCases, id: \.self) { state in
                let items = store.items.filter { $0.state == state }
                if !items.isEmpty {
                    let shown = state == .needsYou ? items : Array(items.prefix(Self.quietLimit))
                    Text(state.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 8)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(shown) { StatusMenuRow(item: $0, store: store, close: close) }
                    if items.count > shown.count {
                        Text("\(items.count - shown.count) more in Pcode")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 8)
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack {
            Button("Open Pcode") {
                close()
                AgentStatusStore.frontWorkspace()
            }
            Spacer()
            Button("New Session…") {
                close()
                AgentStatusStore.frontWorkspace()?.openDirectoryPicker()
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct StatusMenuRow: View {
    let item: AgentStatusItem
    let store: AgentStatusStore
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                close()
                store.open(item)
            } label: { summary }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the session")
            // By ID: another request in the same row starts afresh, with nothing typed for or
            // about the last one.
            if let approval = item.approval {
                StatusMenuApproval(item: item, approval: approval, store: store).id(approval.id)
            } else if let question = item.question {
                if question.kind == "question", let watcher = store.watcher {
                    QuestionForm(
                        draft: watcher.draft(for: question), context: question.questionContext, maxAnswersHeight: 260
                    ).id(question.id)
                } else if question.kind == SessionAttention.handover {
                    Button("Show Browser") {
                        close()
                        store.open(item)
                    }
                    .controlSize(.small)
                } else {
                    StatusMenuReply(question: question, store: store).id(question.id)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.06) : .clear))
        .onHover { hovering = $0 }
    }

    private var showsForm: Bool { item.question?.kind == "question" && store.watcher != nil }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(item.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .layoutPriority(1)
                // Other rows name it on the second line.
                if item.state == .needsYou {
                    Text(item.project)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let since = item.since {
                    Text(TimeFormat.relative(since) ?? "")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            // The question itself is what gets answered below, so don't cut it short.
            // An approval's card says what it is for, and a question's form asks it.
            if item.approval == nil, !showsForm {
                Text(item.state == .needsYou ? item.detail : item.project)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(item.question == nil ? 1 : 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

}

/// One request, whole, with its answers.
private struct StatusMenuApproval: View {
    let item: AgentStatusItem
    let approval: AgentStatusItem.Approval
    let store: AgentStatusStore
    /// The text is taller than its space.
    @State private var scrolls = false
    /// Off for a moment after it appears, so a click meant for the request it replaced
    /// can't land on it.
    @State private var armed = false
    @State private var problem: String?
    private static let textHeight: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Shown whole (scrolling if long): nobody should allow half a command.
            // Measured from the text, not its box: the hint must not change the answer.
            FittedScroll(maxHeight: Self.textHeight, overflowing: $scrolls) { text }
            if scrolls {
                Label("Scroll to read all of it", systemImage: "arrow.up.and.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.pcodeAttention)
            }
            HStack(spacing: 8) {
                Button(approval.allowLabel) { answer(allow: true) }
                    .buttonStyle(.borderedProminent)
                Button(approval.denyLabel) { answer(allow: false) }
            }
            .controlSize(.small)
            .disabled(!armed)
            if let problem { Text(problem).font(.system(size: 11)).foregroundStyle(.pcodeError) }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(500))
            armed = true
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(approval.title).font(.system(size: 11.5, weight: .medium))
            if !approval.message.isEmpty { Text(approval.message).font(.system(size: 11.5)) }
            if !approval.code.isEmpty {
                Text(approval.code)
                    .font(.system(size: 11, design: .monospaced))
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            }
            if !approval.detail.isEmpty {
                Text(approval.detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func answer(allow: Bool) {
        problem = store.resolve(approval, of: item, allow: allow) ? nil : "That request was already answered."
    }
}

/// Answers to one question.
private struct StatusMenuReply: View {
    let question: SessionAttention
    let store: AgentStatusStore
    @State private var answer = ""
    @State private var problem: String?
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !question.options.isEmpty {
                ChipFlowLayout {
                    ForEach(question.options, id: \.self) { option in
                        Button(option) { send(option) }
                    }
                }
                .controlSize(.small)
            }
            TextField("Reply", text: $answer)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .onSubmit { send(answer) }
            if let problem { Text(problem).font(.system(size: 11)).foregroundStyle(.pcodeError) }
        }
        .disabled(sending)
    }

    private func send(_ text: String) {
        guard !sending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sending = true
        problem = nil
        Task { @MainActor in
            let sent = await store.reply(text, to: question)
            sending = false
            if sent { answer = "" } else { problem = "Couldn't send. Open the session to answer." }
        }
    }
}
