import SwiftUI

/// The picker and its anchor move together. Only one location owns a session's controls.
struct PCodeModelEffortControls: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    var interactive = true
    var aboveEditor = false
    @Environment(\.colorScheme) private var scheme

    private var activeModel: String {
        !session.state.model.isEmpty ? session.state.model : pane.modelName
    }

    private var activeRateLimitFallbackFrom: String {
        if !session.state.model.isEmpty {
            return session.state.rateLimitFallbackFrom
        }
        return pane.rateLimitFallbackFrom
    }

    private var activeServedModel: String {
        session.state.model.isEmpty ? "" : session.state.servedModel
    }

    private var activeTeam: PCodeModelTeamInfo? {
        if !session.state.model.isEmpty {
            return session.state.team
        }
        return pane.team
    }

    private var activeEffort: String {
        !session.state.effort.isEmpty ? session.state.effort : pane.modelEffort
    }

    private func effortPopover(_ effortLabel: String) -> PCodeEffortPopover {
        PCodeEffortPopover(
            activeEffort: effortLabel,
            model: activeModel,
            reasoningDeadline: session.state.activeReasoningDeadline,
            onSelect: { level in
                session.effortPopoverShown = false
                if level != effortLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    session.setEffort(level)
                }
                DispatchQueue.main.async { session.focus() }
            }
        )
    }

    var body: some View {
        PCodeComposerToolbarWorkers(pane: pane, session: session, model: activeModel, team: activeTeam) { worker, _ in
            HStack(spacing: 0) {
                PCodeComposerModelPill(
                    session: session, model: activeModel, team: activeTeam, worker: worker,
                    display: PCodeNativeSessionPaneContent.modelPillDisplay(
                        model: activeModel, team: activeTeam, worker: worker, servedModel: activeServedModel),
                    rateLimitFallbackFrom: activeRateLimitFallbackFrom,
                    servedModel: activeServedModel,
                    interactive: interactive, isDark: scheme == .dark,
                    layout: PCodeComposerToolbarLayout.preset(.wide, badge: .none), aboveEditor: aboveEditor)
                if let effort = PCodeSessionMetadataDisplay.normalizedEffort(activeEffort) {
                    Button { session.effortPopoverShown.toggle() } label: {
                        if aboveEditor {
                            HStack(spacing: 5) {
                                Image(systemName: "brain")
                                Text(PCodeComposerCompaction.effortName(effort)).lineLimit(1)
                                if interactive {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .semibold)).opacity(0.5)
                                }
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 3.5)
                            .contentShape(Capsule())
                        } else {
                            Text(PCodeComposerCompaction.effortBadge(effort))
                                .font(.system(size: 10.5, weight: .semibold))
                                .padding(.horizontal, 6).frame(minWidth: 23, minHeight: 19)
                        }
                    }
                    .modifier(PCodeComposerControl()).disabled(!interactive)
                    .fixedSize(horizontal: !aboveEditor, vertical: true)
                    .layoutPriority(aboveEditor ? 1 : 0)
                    .help("Reasoning effort: \(effort) (/effort)")
                    .accessibilityLabel("Reasoning effort").accessibilityValue(effort)
                    .floatingCard(isPresented: interactive ? $session.effortPopoverShown : .constant(false)) {
                        effortPopover(effort)
                    }
                }
            }
        }
        .onDisappear {
            // Dismantling a floating panel does not reset its presentation binding.
            if interactive { session.effortPopoverShown = false }
        }
        .onChange(of: activeEffort) { _, value in
            if PCodeSessionMetadataDisplay.normalizedEffort(value) == nil { session.effortPopoverShown = false }
        }
        .onChange(of: activeModel) { old, new in
            guard interactive, !old.isEmpty, !new.isEmpty else { return }
            let parts = PCodeSessionMetadataDisplay.splitModel(new)
            let provider = parts.provider.map { PCodeComposerCompaction.providerLabel($0) + " · " } ?? ""
            session.showToast(provider + PCodeNativeSessionPaneContent.modelLabel(parts.name), seconds: 2)
        }
    }
}
