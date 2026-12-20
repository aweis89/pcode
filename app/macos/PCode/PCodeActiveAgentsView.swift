import AppKit
import Combine
import SwiftUI

// The compact Active Agents strip at the top of a session (`dev/session-display.md`,
// "Sub-agents are participants") and the layered worker stream overlay. Selecting a worker
// covers the still-mounted main transcript (the same way Peek's result does) so switching back to
// Main never disturbs its scroll position, pin or answer hold.

/// Wraps the Activity transcript with the Active Agents strip and optional worker overlay.
/// It observes only the selection: the worker store and the composer's status are read by
/// the strip and the overlay themselves, so a worker's tool call never re-renders the
/// transcript's host.
struct PCodeActiveAgentsPaneLayer<Transcript: View>: View {
    let pane: PCodeSessionPane
    let session: PCodeComposerSession
    @ObservedObject var ui: PCodeActiveAgentsUIState
    let theme: PCodeTranscriptTheme
    let background: Color
    let enabled: Bool
    var isCoveredByResults = false
    @ViewBuilder let transcript: () -> Transcript

    @Environment(\.pcodeWindowOnScreen) private var windowOnScreen

    var body: some View {
        let selectedID = enabled ? ui.selectedAgentID : nil
        VStack(spacing: 0) {
            if enabled {
                PCodeActiveAgentsStripHost(
                    session: session,
                    agentsStore: pane.agentsStore,
                    ui: ui,
                    background: background)
            }

            ZStack {
                transcript()
                    .environment(\.pcodeWindowOnScreen, windowOnScreen && selectedID == nil)
                    .opacity(selectedID == nil ? 1 : 0)
                    .allowsHitTesting(selectedID == nil)
                    .accessibilityHidden(selectedID != nil)

                if let selectedID, !isCoveredByResults {
                    PCodeActiveAgentStreamOverlayHost(
                        pane: pane,
                        session: session,
                        agentsStore: pane.agentsStore,
                        agentID: selectedID,
                        theme: theme,
                        background: background,
                        onBackToMain: { ui.select(PCodeActiveAgents.mainID) })
                }
            }
        }
    }
}

/// Builds the strip's model from the worker store and the composer's status, and drops a
/// selection whose worker has left the strip.
private struct PCodeActiveAgentsStripHost: View {
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    @ObservedObject var ui: PCodeActiveAgentsUIState
    let background: Color

    var body: some View {
        let model = PCodeActiveAgents.build(
            agents: agentsStore.agents,
            currentTurnIndex: agentsStore.currentTurnIndex,
            mainBusy: session.composerStatus.busy,
            mainPhase: session.composerStatus.phase,
            mainStartedAt: session.phaseStartedAt,
            selection: ui.selectedAgentID,
            finishedExpanded: ui.finishedExpanded)
        Group {
            if model.isVisible {
                PCodeActiveAgentsStrip(model: model, ui: ui, background: background)
            }
        }
        .onAppear { ui.reconcile(with: model) }
        .onChange(of: model) { ui.reconcile(with: $0) }
    }
}

/// Looks the selected worker up as the store changes, so the overlay follows its status.
private struct PCodeActiveAgentStreamOverlayHost: View {
    let pane: PCodeSessionPane
    let session: PCodeComposerSession
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    let agentID: String
    let theme: PCodeTranscriptTheme
    let background: Color
    let onBackToMain: () -> Void

    var body: some View {
        if let agent = agentsStore.agents.first(where: { $0.id == agentID }) {
            PCodeActiveAgentStreamOverlay(
                pane: pane,
                session: session,
                agentsStore: agentsStore,
                agent: agent,
                theme: theme,
                background: background,
                onBackToMain: onBackToMain)
        } else {
            // Gone from the store; the strip's reconcile returns the pane to Main.
            background
        }
    }
}

/// One fixed-height horizontal chip strip showing Main and this turn's workers.
/// Fixed height (`36pt`) guarantees that workers finishing and collapsing into the count
/// never resize the transcript below it.
struct PCodeActiveAgentsStrip: View {
    let model: PCodeActiveAgents
    @ObservedObject var ui: PCodeActiveAgentsUIState
    let background: Color

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height: CGFloat = 36

    var body: some View {
        let isDark = colorScheme == .dark
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(model.entries) { entry in
                    agentChip(entry, isDark: isDark)
                }
                if let finishedLabel = model.finishedLabel {
                    finishedToggle(label: finishedLabel, isDark: isDark)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: Self.height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .background(background)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(isDark ? 0.07 : 0.08))
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Active agents")
    }

    private func agentChip(_ entry: PCodeActiveAgents.Entry, isDark: Bool) -> some View {
        let selected = model.selectedID == entry.id
        let isWaiting = entry.state == .waiting
        let fill: Color
        if isWaiting {
            fill = Color.orange.opacity(selected ? (isDark ? 0.24 : 0.18) : (isDark ? 0.14 : 0.10))
        } else if selected {
            fill = Color.primary.opacity(isDark ? 0.12 : 0.09)
        } else {
            fill = Color.primary.opacity(isDark ? 0.045 : 0.035)
        }
        let stroke: Color
        if isWaiting {
            stroke = Color.orange.opacity(selected ? 0.65 : 0.42)
        } else if selected {
            stroke = Color.primary.opacity(isDark ? 0.20 : 0.16)
        } else {
            stroke = Color.primary.opacity(isDark ? 0.08 : 0.07)
        }

        return Button {
            withAnimation(PCodeMotion.micro(reduceMotion: reduceMotion)) {
                ui.select(entry.id)
            }
        } label: {
            HStack(spacing: 5) {
                stateGlyph(entry.state)

                Text(entry.title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.86))
                    .lineLimit(1)
                    .fixedSize()

                if !entry.operation.isEmpty {
                    Text("·")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary.opacity(0.6))
                    Text(entry.operation)
                        .font(.system(size: 11, weight: isWaiting ? .medium : .regular))
                        .foregroundStyle(operationColor(entry.state))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 180, alignment: .leading)
                }

                if let startedAt = entry.startedAt {
                    PCodeAppKitElapsedLabel(
                        startedAt: startedAt,
                        minWidth: 0,
                        alignment: .left,
                        isLightOverride: !isDark
                    ) { elapsed in
                        guard elapsed >= 1 else { return nil }
                        return PCodeElapsedLabelStyle(
                            text: PCodeComposerStatus.formatElapsed(elapsed),
                            fontSize: 10.5,
                            weight: .regular,
                            color: .secondaryLabelColor,
                            alpha: 0.78
                        )
                    }
                    .fixedSize()
                } else if let elapsed = entry.elapsed, elapsed >= 1 {
                    Text(PCodeComposerStatus.formatElapsed(elapsed))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary.opacity(0.78))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(stroke, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(chipTooltip(entry))
        .accessibilityLabel("\(entry.title), \(entry.operation)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func finishedToggle(label: String, isDark: Bool) -> some View {
        Button {
            withAnimation(PCodeMotion.micro(reduceMotion: reduceMotion)) {
                ui.finishedExpanded.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Text(label)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(model.failedCount > 0 ? Color.red.opacity(0.9) : Color.secondary)
                Image(systemName: model.finishedExpanded ? "chevron.left" : "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.05 : 0.04))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.primary.opacity(isDark ? 0.09 : 0.08), lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(model.finishedExpanded ? "Collapse finished agents" : "Show finished agents from this turn")
        .accessibilityLabel(model.finishedExpanded ? "Hide \(label)" : "Show \(label)")
    }

    @ViewBuilder
    private func stateGlyph(_ state: PCodeActiveAgents.State) -> some View {
        switch state {
        case .running:
            PCodeInspectorPulseDot(pulsing: true)
        case .idle:
            Circle()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 6, height: 6)
        case .waiting:
            Image(systemName: "questionmark.bubble.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.green.opacity(0.85))
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.red)
        case .cancelled:
            Image(systemName: "stop.circle")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private func operationColor(_ state: PCodeActiveAgents.State) -> Color {
        switch state {
        case .waiting: return .orange
        case .failed: return .red
        default: return .secondary
        }
    }

    private func chipTooltip(_ entry: PCodeActiveAgents.Entry) -> String {
        if let question = entry.question {
            return "\(entry.title): \(question)"
        }
        if let model = entry.model, !model.isEmpty {
            return "\(entry.title) (\(model)) — \(entry.operation)"
        }
        return "\(entry.title) — \(entry.operation)"
    }
}

/// The selected worker's live transcript and question/message controls, layered over the
/// main transcript without unmounting it.
struct PCodeActiveAgentStreamOverlay: View {
    let pane: PCodeSessionPane
    let session: PCodeComposerSession
    let agentsStore: PCodeInspectorAgentsStore
    let agent: PCodeInspectorAgentItem
    let theme: PCodeTranscriptTheme
    let background: Color
    let onBackToMain: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var draft = ""
    @State private var isSending = false
    @State private var activeRequestToken: UUID?
    @State private var feedback: (token: UUID, text: String, isError: Bool)?
    @FocusState private var replyFocused: Bool

    private var cleanTitle: String {
        let raw = PCodeInspectorActivityView.cleanAgentTitle(for: agent)
        return raw.prefix(1).uppercased() + raw.dropFirst()
    }

    private var trimmedQuestion: String? {
        guard agent.isActive else { return nil }
        let q = agent.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return q.isEmpty ? nil : q
    }

    private var workerID: String {
        agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// Top-level workers (`w1`) can be answered or messaged directly on the host hub;
    /// nested workers (`w1.1`) go through the parent composer.
    private var canSteerDirectly: Bool {
        !workerID.isEmpty && !workerID.contains(".")
    }

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(spacing: 0) {
            headerBar(isDark: isDark)

            if let question = trimmedQuestion {
                pendingQuestionCard(question: question, isDark: isDark)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
            }

            PCodeEventTranscriptView(
                feed: agentsStore.streamFeed(for: agent.id),
                theme: theme,
                onInspectFile: { path, startLine, endLine in
                    pane.openFileInInspector(path: path, line: startLine, endLine: endLine)
                })
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if agent.isActive, trimmedQuestion == nil {
                activeReplyBar(isWaiting: false, isDark: isDark)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color.primary.opacity(isDark ? 0.07 : 0.08))
                            .frame(height: 1)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
        .onChange(of: agent.id) { _ in
            draft = ""
            feedback = nil
            isSending = false
            activeRequestToken = nil
        }
        .onAppear {
            if trimmedQuestion != nil {
                replyFocused = true
            }
        }
    }

    private func headerBar(isDark: Bool) -> some View {
        HStack(spacing: 8) {
            Button(action: onBackToMain) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Main")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(isDark ? 0.06 : 0.05)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Return to the main session transcript")

            Text(cleanTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let presentation = PCodeAgentModelPresentation.parse(agent.model) {
                PCodeAgentModelBadge(presentation: presentation, isQuiet: true)
            }

            if agent.isActive, let startedAt = agent.startedAt {
                PCodeAppKitElapsedLabel(
                    startedAt: startedAt,
                    minWidth: 0,
                    alignment: .left,
                    isLightOverride: !isDark
                ) { elapsed in
                    guard elapsed >= 1 else { return nil }
                    return PCodeElapsedLabelStyle(
                        text: PCodeComposerStatus.formatElapsed(elapsed),
                        fontSize: 11,
                        weight: .regular,
                        color: .secondaryLabelColor,
                        alpha: 0.78
                    )
                }
                .fixedSize()
            } else if let elapsed = agent.elapsedSeconds, elapsed >= 1 {
                Text(PCodeComposerStatus.formatElapsed(elapsed))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if agent.isActive {
                Button(role: .destructive) {
                    if canSteerDirectly {
                        sendDirect(action: "stop")
                    } else {
                        session.insert(PCodeInspectorActivityView.stopActionPrompt(for: agent))
                    }
                } label: {
                    Label("Stop", systemImage: "stop.circle")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .disabled(isSending)
                .help(canSteerDirectly ? "Stop \(workerID) directly" : "Prefill stop command in composer")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(isDark ? 0.06 : 0.07))
                .frame(height: 1)
        }
    }

    private func pendingQuestionCard(question: String, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                Text("Question from \(PCodeInspectorActivityView.targetLabel(for: agent))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.orange)
                Spacer(minLength: 4)
            }

            Text(question)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            if let fallback = agent.fallback, !fallback.isEmpty {
                Text("If unanswered: \(fallback)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            activeReplyBar(isWaiting: true, isDark: isDark)
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(isDark ? 0.14 : 0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.38), lineWidth: 1)
        )
    }

    private func activeReplyBar(isWaiting: Bool, isDark: Bool) -> some View {
        let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(
                    isWaiting
                        ? "Answer \(PCodeInspectorActivityView.targetLabel(for: agent))…"
                        : "Message \(PCodeInspectorActivityView.targetLabel(for: agent))…",
                    text: $draft
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .disabled(isSending)
                .focused($replyFocused)
                .onSubmit {
                    guard !isSending else { return }
                    if canSteerDirectly {
                        sendDirect(action: isWaiting ? "answer" : "message")
                    } else {
                        prefillViaParent(isAnswer: isWaiting)
                    }
                }

                if canSteerDirectly {
                    Button {
                        sendDirect(action: isWaiting ? "answer" : "message")
                    } label: {
                        Label(isWaiting ? "Answer" : "Send", systemImage: "paperplane.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isSending || trimmedDraft.isEmpty)
                    .help(isWaiting ? "Answer \(workerID) directly" : "Send directly to \(workerID)")

                    Button {
                        prefillViaParent(isAnswer: isWaiting)
                    } label: {
                        Label("Via Parent", systemImage: "arrow.turn.up.left")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Prefill in main composer so the parent agent relays it")
                } else {
                    Button {
                        prefillViaParent(isAnswer: isWaiting)
                    } label: {
                        Label(isWaiting ? "Answer" : "Message", systemImage: "paperplane")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(isWaiting ? "Prefill answer in composer" : "Prefill message in composer")
                }
            }

            if let feedback {
                HStack(spacing: 4) {
                    Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10))
                    Text(feedback.text)
                        .font(.system(size: 10.5))
                        .lineLimit(2)
                }
                .foregroundStyle(feedback.isError ? Color.red : Color.green)
            }
        }
    }

    private func sendDirect(action: String) {
        guard !isSending, canSteerDirectly else { return }
        let body = action == "stop" ? "" : draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if action != "stop", body.isEmpty { return }
        isSending = true
        feedback = nil
        let token = UUID()
        activeRequestToken = token
        pane.manageWorker(action: action, workerID: workerID, text: body) { result in
            guard activeRequestToken == token else { return }
            activeRequestToken = nil
            isSending = false
            switch result {
            case .success(let message):
                if action != "stop", draft.trimmingCharacters(in: .whitespacesAndNewlines) == body {
                    draft = ""
                }
                feedback = (token: token, text: message, isError: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    if feedback?.token == token { feedback = nil }
                }
            case .failure(let error):
                feedback = (token: token, text: error.localizedDescription, isError: true)
            }
        }
    }

    private func prefillViaParent(isAnswer: Bool) {
        let prompt = isAnswer
            ? PCodeInspectorActivityView.answerActionPrompt(for: agent, body: draft)
            : "Message \(PCodeInspectorActivityView.targetLabel(for: agent)): \(draft.trimmingCharacters(in: .whitespacesAndNewlines))"
        session.insert(prompt)
        draft = ""
        onBackToMain()
    }
}
