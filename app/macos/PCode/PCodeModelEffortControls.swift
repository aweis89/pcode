import SwiftUI

/// The picker and its anchor move together. Only one location owns a session's controls.
struct PCodeModelEffortControls: View {
    let pane: PCodeSessionPane
    let session: PCodeComposerSession

    var body: some View {
        PCodeModelEffortHost(pane: pane, session: session) { $0 }
    }
}

/// Owns what the controls depend on, so a row that lays them out several ways
/// (`PCodeComposerStripFit`) measures and draws the same worker pairing.
struct PCodeModelEffortHost<Content: View>: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    var interactive = true
    var aboveEditor = false
    @ViewBuilder let content: (PCodeModelEffortRow) -> Content

    private var activeModel: String {
        !session.state.model.isEmpty ? session.state.model : pane.modelName
    }

    private var activeTeam: PCodeModelTeamInfo? {
        !session.state.model.isEmpty ? session.state.team : pane.team
    }

    private var activeEffort: String {
        !session.state.effort.isEmpty ? session.state.effort : pane.modelEffort
    }

    var body: some View {
        PCodeComposerToolbarWorkers(pane: pane, session: session, model: activeModel, team: activeTeam) { worker, _ in
            content(PCodeModelEffortRow(
                session: session, model: activeModel, team: activeTeam, effort: activeEffort, worker: worker,
                rateLimitFallbackFrom: session.state.model.isEmpty
                    ? pane.rateLimitFallbackFrom : session.state.rateLimitFallbackFrom,
                servedModel: session.state.model.isEmpty ? "" : session.state.servedModel,
                interactive: interactive, aboveEditor: aboveEditor))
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

struct PCodeModelEffortRow: View {
    @ObservedObject var session: PCodeComposerSession
    let model: String
    let team: PCodeModelTeamInfo?
    let effort: String
    let worker: PCodeEffectiveWorker?
    let rateLimitFallbackFrom: String
    let servedModel: String
    let interactive: Bool
    let aboveEditor: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pcodeStripDensity) private var density

    private func effortPopover(_ effortLabel: String) -> PCodeEffortPopover {
        PCodeEffortPopover(
            activeEffort: effortLabel,
            model: model,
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
        HStack(spacing: 0) {
            PCodeComposerModelPill(
                session: session, model: model, team: team, worker: worker,
                display: PCodeNativeSessionPaneContent.modelPillDisplay(
                    model: model, team: team, worker: worker, servedModel: servedModel),
                rateLimitFallbackFrom: rateLimitFallbackFrom,
                servedModel: servedModel,
                interactive: interactive, isDark: scheme == .dark,
                layout: PCodeComposerToolbarLayout.preset(density.showsProvider ? .wide : .minimal, badge: .none),
                aboveEditor: aboveEditor)
                .pcodeIdealWidth(atMost: density.modelNameCap)
            if let effort = PCodeSessionMetadataDisplay.normalizedEffort(effort) {
                Button { session.effortPopoverShown.toggle() } label: {
                    if aboveEditor {
                        PCodeEffortPillLabel(
                            effort: effort, showsName: density.showsLabels, showsChevron: interactive)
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
}

/// The effort pill of every composer, beside `PCodeComposerModelPillLabel`.
struct PCodeEffortPillLabel: View {
    let effort: String
    var showsName = true
    var showsChevron = true

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "brain")
            Text(showsName
                ? PCodeComposerCompaction.effortName(effort)
                : PCodeComposerCompaction.effortBadge(effort)).lineLimit(1)
            if showsChevron, showsName {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).opacity(0.5)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, showsName ? 8 : 5).padding(.vertical, 3.5)
        .contentShape(Capsule())
    }
}
