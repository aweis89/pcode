import Foundation

/// What the composer's model pill says, and its tooltip.
extension NativeSessionPaneContent {
    /// `worker` (from `SessionAgents.pillWorker`) shows `Lead → Worker` in short names.
    static func modelPillDisplay(
        model: String,
        team: ModelTeamInfo?,
        worker: EffectiveWorker? = nil,
        servedModel: String = "",
        auto: AutoPickInfo? = nil
    ) -> ComposerModelPillDisplay? {
        if model == AutoPickInfo.spec {
            return ComposerModelPillDisplay(provider: nil, model: "Auto", isTeam: false, worker: nil)
        }
        // The model answering, when the provider swapped the chosen one for another.
        let model = servedModel.isEmpty ? model : servedModel
        let parts = SessionMetadataDisplay.splitModel(model)
        guard !parts.name.isEmpty else { return nil }
        if team == nil, let worker {
            // The lead keeps its provider (`claude` and `anthropic` serve the same model);
            // the toolbar's tiers drop it only when tight.
            return ComposerModelPillDisplay(
                provider: parts.provider,
                model: SessionAgents.shortModelName(model),
                isTeam: false,
                worker: SessionAgents.shortModelName(worker.spec),
                isAuto: auto != nil
            )
        }
        return ComposerModelPillDisplay(
            provider: parts.provider,
            model: modelLabel(parts.name),
            isTeam: team != nil,
            worker: team?.shortWorker,
            isAuto: auto != nil
        )
    }

    static func modelPillTooltip(
        model: String,
        team: ModelTeamInfo?,
        rateLimitFallbackFrom: String,
        interactive: Bool,
        worker: EffectiveWorker? = nil,
        servedModel: String = "",
        auto: AutoPickInfo? = nil
    ) -> String {
        if !servedModel.isEmpty {
            let base = modelPillTooltip(
                model: model, team: team, rateLimitFallbackFrom: rateLimitFallbackFrom,
                interactive: interactive, worker: worker, auto: auto)
            return "\(servedModel) is answering, not \(model). Your organization may restrict that model, "
                + "or the provider redirected the request.\n\(base)"
        }
        if team == nil, let worker {
            let base = modelPillTooltip(
                model: model, team: nil, rateLimitFallbackFrom: rateLimitFallbackFrom, interactive: interactive,
                auto: auto)
            return "\(base)\nWorkers: \(worker.spec) — \(SessionAgents.sourceDescription(worker))"
        }
        let isFallback = !rateLimitFallbackFrom.isEmpty
        // A backup is a rate limit's choice, which its own line explains.
        if let auto, !isFallback { return auto.tooltip(running: model, interactive: interactive) }
        if let team {
            if isFallback {
                let base = "Team \(team.spec) (\(team.lead) → \(team.worker)), now \(model), switched from \(rateLimitFallbackFrom) due to rate limit"
                return interactive ? "\(base) — click to change model (\(ShortcutAction.modelHint))" : base
            }
            let base = "Team \(team.spec): \(team.lead) → \(team.worker)"
            return interactive ? "\(base) — click to change model (\(ShortcutAction.modelHint))" : base
        }
        if isFallback {
            let base = "\(model) — switched from \(rateLimitFallbackFrom) due to rate limit"
            return interactive ? "\(base) — click to change model (\(ShortcutAction.modelHint))" : base
        }
        return interactive ? "Switch model (\(ShortcutAction.modelHint)) — \(model)" : model
    }
}
