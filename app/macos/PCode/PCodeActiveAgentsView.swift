import AppKit
import SwiftUI

// Keep Main mounted so inspecting a worker doesn't disturb its pin or answer hold.
// Worker updates are observed only by the controls and the selected stream.
struct PCodeActiveAgentsPaneLayer<Transcript: View>: View {
    let pane: PCodeSessionPane
    let selectedID: String?
    let theme: PCodeTranscriptTheme
    @ViewBuilder let transcript: () -> Transcript

    @Environment(\.pcodeWindowOnScreen) private var windowOnScreen

    var body: some View {
        ZStack {
            transcript()
                .environment(\.pcodeWindowOnScreen, windowOnScreen && selectedID == nil)
                .opacity(selectedID == nil ? 1 : 0)
                .allowsHitTesting(selectedID == nil)
                .accessibilityHidden(selectedID != nil)
            if let selectedID {
                PCodeActiveAgentStream(pane: pane, store: pane.agentsStore, id: selectedID, theme: theme)
                    .id(selectedID)
            }
        }
    }
}

private struct PCodeActiveAgentStream: View {
    let pane: PCodeSessionPane
    @ObservedObject var store: PCodeInspectorAgentsStore
    let id: String
    let theme: PCodeTranscriptTheme

    var body: some View {
        if let agent = store.agents.first(where: { $0.id == id }) {
            VStack(spacing: 0) {
                if agent.isActive, let question = agent.pendingQuestion, !question.isEmpty {
                    let prompt = VStack(alignment: .leading, spacing: 4) {
                        Label(question, systemImage: "questionmark.bubble.fill")
                        if let fallback = agent.fallback, !fallback.isEmpty {
                            Text("If unanswered: \(fallback)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    ViewThatFits(in: .vertical) {
                        prompt
                        ScrollView { prompt }
                    }
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    .frame(maxHeight: 106, alignment: .top)
                    .padding(.horizontal, 16).padding(.top, 8)
                }
                PCodeEventTranscriptView(
                    feed: store.streamFeed(for: id), theme: theme,
                    onInspectFile: { path, start, end in
                        pane.openFileInInspector(path: path, line: start, endLine: end)
                    }, workerReadingPosition: pane.activeAgentsUI.position(for: id))
            }
        } else {
            Color.clear.onAppear {
                if pane.activeAgentsUI.selectedAgentID == id { pane.showActivityForReveal() }
            }
        }
    }
}

/// Mounted *instead of* Main's draft, inside the same composer card. Separate native
/// text storage keeps Main's undo stack, attachments and command handling isolated.
struct PCodeWorkerComposer: View {
    let pane: PCodeSessionPane
    @ObservedObject var store: PCodeInspectorAgentsStore
    let id: String
    let theme: PCodeTranscriptTheme
    let maxHeight: CGFloat
    @Binding var isFocused: Bool
    var style = PCodeComposerStyle.classic

    var body: some View {
        if let agent = store.agents.first(where: { $0.id == id }) {
            PCodeWorkerDraftEditor(
                pane: pane, agent: agent, input: store.overview.input(for: id),
                theme: theme, maxHeight: maxHeight, isFocused: $isFocused, style: style)
        }
    }
}

struct PCodeWorkerDestination: View {
    let pane: PCodeSessionPane
    @ObservedObject var store: PCodeInspectorAgentsStore
    let id: String

    var body: some View {
        let model = PCodeActiveAgents.build(
            agents: store.agents, currentTurnIndex: store.currentTurnIndex,
            mainBusy: pane.isTurnInFlight, selection: id, finishedExpanded: true,
            includeHistoricalSelection: true)
        if let entry = model.entries.first(where: { $0.id == id }) {
            HStack(spacing: 6) {
                Button { pane.showActiveAgent(PCodeActiveAgents.mainID) } label: {
                    Label("Main", systemImage: "chevron.left").fixedSize()
                }
                .buttonStyle(.plain).help("Return to Main")
                Divider().frame(height: 12)
                PCodeAgentSwitcher(pane: pane, model: model, recipient: entry.title)
                    .frame(maxWidth: 210, alignment: .leading).layoutPriority(1)
                Text(entry.operation).foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.system(size: 11, weight: .medium))
        }
    }
}

@MainActor
private final class PCodeWorkerEditorStorage: ObservableObject {
    let editor = PCodeComposerEditorView()
}

private struct PCodeWorkerDraftEditor: View {
    let pane: PCodeSessionPane
    let agent: PCodeInspectorAgentItem
    @ObservedObject var input: PCodeAgentOverviewSteering
    let theme: PCodeTranscriptTheme
    let maxHeight: CGFloat
    @Binding var isFocused: Bool
    let style: PCodeComposerStyle
    @StateObject private var storage = PCodeWorkerEditorStorage()
    @State private var height: CGFloat = 44

    private var placeholder: String {
        let name = PCodeInspectorActivityView.targetLabel(for: agent)
        if PCodeAgentOverviewSteering.directID(agent, actions: pane.workerActions) == nil {
            return "Draft a request to Main for \(name)…"
        }
        return PCodeSessionAgents.isWaiting(agent) ? "Answer \(name)…" : "Message \(name)…"
    }

    var body: some View {
        if agent.isActive {
            HStack(spacing: 5) {
                PCodeComposerEditor(
                    editor: storage.editor, foreground: theme.foreground, accent: theme.accent,
                    contentHeight: $height, isFocused: $isFocused, placeholder: placeholder,
                    verticalInset: style.verticalInset)
                    .frame(height: max(style.minEditorHeight, min(height, maxHeight)))
                    .onAppear { connect() }
                    .onChange(of: input.draft) { _, draft in syncDraft(draft) }
                Button { pane.submitWorkerDraft(id: agent.id) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(input.canSubmit ? Color.white : Color.secondary)
                        .frame(width: PCodeComposerToolbarLayout.buttonSide, height: PCodeComposerToolbarLayout.buttonSide)
                        .background(Circle().fill(input.canSubmit ? Color(nsColor: theme.accent) : Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain).disabled(!input.canSubmit)
                .help(placeholder).accessibilityLabel(placeholder)
                .padding(.trailing, style.buttonInsets.trailing)
            }
        } else if !input.draft.isEmpty {
            // A worker can finish mid-edit. Leave the unsent text available to copy.
            ScrollView { Text(input.draft).textSelection(.enabled) }.frame(maxHeight: 70)
                .padding(.horizontal, 12).accessibilityLabel("Unsent draft")
        }
        if let error = input.error {
            Text(error).font(.caption).foregroundStyle(.red).padding(8)
        }
    }

    private func syncDraft(_ draft: String) {
        let text = storage.editor.textView
        guard text.string != draft else { return }
        text.string = draft
        text.setSelectedRange(NSRange(location: draft.utf16.count, length: 0))
        storage.editor.reportHeight()
    }

    private func connect() {
        let text = storage.editor.textView
        let id = agent.id
        syncDraft(input.draft)
        pane.workerEditor = text
        text.onTextChange = { [weak input] draft, _ in input?.draft = draft }
        text.onAction = { [weak pane, weak input] action in
            switch action {
            case .submit, .interruptSubmit: pane?.submitWorkerDraft(id: id)
            case .clearOrCancel: input?.draft = ""
            case .escape: pane?.showActiveAgent(PCodeActiveAgents.mainID)
            default: return false
            }
            return true
        }
        DispatchQueue.main.async { [weak text, weak pane] in
            guard let text, pane?.activeAgentsUI.selectedAgentID == id else { return }
            text.window?.makeFirstResponder(text)
        }
    }
}

/// The toolbar and the worker editor share one switcher, including finished siblings.
struct PCodeAgentSwitcher: View {
    let pane: PCodeSessionPane
    let model: PCodeActiveAgents
    var recipient: String? = nil

    var body: some View {
        Menu {
            ForEach(model.entries) { entry in
                Button {
                    pane.showActiveAgent(entry.id)
                } label: {
                    Label("\(entry.title) · \(entry.operation)", systemImage: entry.id == model.selectedID
                        ? "checkmark" : entry.symbol)
                }
            }
            Divider()
            Button("Previous agent") { pane.showActiveAgent(model.adjacentID(forward: false)) }
                .keyboardShortcut("[", modifiers: [.control, .command])
            Button("Next agent") { pane.showActiveAgent(model.adjacentID(forward: true)) }
                .keyboardShortcut("]", modifiers: [.control, .command])
            Button("Show sub-agent overview") {
                pane.showAgentOverview(in: pane.commandWorkspace, callID: model.selectedWorkerID)
            }
        } label: {
            HStack(spacing: 4) {
                if let recipient {
                    Text(recipient).lineLimit(1).truncationMode(.tail)
                } else {
                    Image(systemName: "person.2.fill")
                    Text("\(model.entries.count - 1)").monospacedDigit()
                }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11, weight: .medium))
            .frame(height: 20)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .help("Switch between Main and sub-agents")
        .accessibilityLabel(recipient.flatMap { $0.isEmpty ? nil : "Switch agent, viewing \($0)" } ?? "Switch agent")
    }
}

extension PCodeActiveAgents.Entry {
    var symbol: String {
        switch state {
        case .waiting: return "questionmark.circle.fill"
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .cancelled: return "stop.circle"
        case .idle, .running: return isMain ? "house" : "person.crop.circle.fill"
        }
    }

    func tooltip(now: Date) -> String {
        let seconds = elapsed ?? startedAt.map { max(0, now.timeIntervalSince($0)) }
        let duration = seconds.map { " · \(PCodePeekToolCall.formatDuration($0))" } ?? ""
        return "\(title)\n\(question ?? operation)\(duration)" + (model.map { "\n\($0)" } ?? "")
    }
}
