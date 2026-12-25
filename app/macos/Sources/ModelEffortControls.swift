import SwiftUI

/// The picker and its anchor move together. Only one location owns a session's controls.
struct ModelEffortControls: View {
    let pane: SessionPane
    let session: ComposerSession

    var body: some View {
        ModelEffortHost(pane: pane, session: session) { $0 }
    }
}

/// Owns what the controls depend on, so a row that lays them out several ways
/// (`ComposerStripFit`) measures and draws the same worker.
struct ModelEffortHost<Content: View>: View {
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    var interactive = true
    var aboveEditor = false
    @ViewBuilder let content: (ModelEffortRow) -> Content

    private var activeModel: String {
        !session.state.model.isEmpty ? session.state.model : pane.modelName
    }

    private var activeTeam: ModelTeamInfo? {
        !session.state.model.isEmpty ? session.state.team : pane.team
    }

    private var activeEffort: String {
        !session.state.effort.isEmpty ? session.state.effort : pane.modelEffort
    }

    var body: some View {
        ComposerToolbarWorkers(pane: pane, session: session, model: activeModel, team: activeTeam) { worker, _ in
            content(ModelEffortRow(
                session: session, heading: pane.headingSight, model: activeModel, team: activeTeam,
                effort: activeEffort, worker: worker,
                rateLimitFallbackFrom: session.state.model.isEmpty
                    ? pane.rateLimitFallbackFrom : session.state.rateLimitFallbackFrom,
                servedModel: session.state.model.isEmpty ? "" : session.state.servedModel,
                auto: session.state.auto,
                interactive: interactive, aboveEditor: aboveEditor))
        }
        .onChange(of: activeModel) { old, new in
            guard interactive, !old.isEmpty, !new.isEmpty, new != AutoPickInfo.spec else { return }
            let parts = SessionMetadataDisplay.splitModel(new)
            let provider = parts.provider.map { ComposerCompaction.providerLabel($0) + " · " } ?? ""
            let auto = session.state.auto == nil ? "" : "Auto picked "
            session.showToast(auto + provider + NativeSessionPaneContent.modelLabel(parts.name), seconds: 2)
        }
    }
}

struct ModelEffortRow: View {
    @ObservedObject var session: ComposerSession
    let heading: LiveHeadingSight
    let model: String
    let team: ModelTeamInfo?
    let effort: String
    let worker: EffectiveWorker?
    let rateLimitFallbackFrom: String
    let servedModel: String
    let auto: AutoPickInfo?
    let interactive: Bool
    let aboveEditor: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        let effort = SessionMetadataDisplay.normalizedEffort(effort)
        let effortLabel = effort.map(aboveEditor && density.showsLabels
            ? ComposerCompaction.effortName : ComposerCompaction.effortBadge)
        ComposerModelPill(
            session: session, model: model, team: team, worker: worker,
            display: NativeSessionPaneContent.modelPillDisplay(
                model: model, team: team, worker: worker, servedModel: servedModel, auto: auto),
            rateLimitFallbackFrom: rateLimitFallbackFrom,
            servedModel: servedModel,
            auto: auto,
            interactive: interactive, isDark: scheme == .dark,
            layout: ComposerToolbarLayout.preset(density.showsProvider ? .wide : .minimal),
            heading: heading, showsLogo: density.showsLogo,
            aboveEditor: aboveEditor, effort: effort, effortLabel: effortLabel)
            .pcodeIdealWidth(
                atMost: density.modelNameCap + ComposerModelPillLabel.effortWidth(effortLabel))
    }
}

/// The effort pill of a composer whose effort is a control of its own (the `/btw` side chat).
struct EffortPillLabel: View {
    let effort: String
    var showsName = true
    var showsChevron = true

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "brain")
            Text(showsName
                ? ComposerCompaction.effortName(effort)
                : ComposerCompaction.effortBadge(effort)).lineLimit(1)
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
