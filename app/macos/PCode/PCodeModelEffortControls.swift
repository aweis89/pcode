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

    var body: some View {
        let effort = PCodeSessionMetadataDisplay.normalizedEffort(effort)
        let effortLabel = effort.map(aboveEditor && density.showsLabels
            ? PCodeComposerCompaction.effortName : PCodeComposerCompaction.effortBadge)
        PCodeComposerModelPill(
            session: session, model: model, team: team, worker: worker,
            display: PCodeNativeSessionPaneContent.modelPillDisplay(
                model: model, team: team, worker: worker, servedModel: servedModel),
            rateLimitFallbackFrom: rateLimitFallbackFrom,
            servedModel: servedModel,
            interactive: interactive, isDark: scheme == .dark,
            layout: PCodeComposerToolbarLayout.preset(density.showsProvider ? .wide : .minimal),
            aboveEditor: aboveEditor, effort: effort, effortLabel: effortLabel)
            .pcodeIdealWidth(
                atMost: density.modelNameCap + PCodeComposerModelPillLabel.effortWidth(effortLabel))
    }
}

/// The effort pill of a composer whose effort is a control of its own (the `/btw` side chat).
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
