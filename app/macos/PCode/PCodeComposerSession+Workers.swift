import Foundation

/// What the session's workers run on, and saving its choices for new sessions. The host
/// changes both with `/agents` and `/model`; a pick shows here until its file says so.
extension PCodeComposerSession {
    var effectiveAgentsPolicy: PCodeSessionAgentPolicySnapshot { agentsPolicy.with(pickedWorkers) }

    /// What this session's workers are set to.
    var workers: PCodeWorkerChoice { effectiveAgentsPolicy.workers }

    /// Where quota spill sends workers that follow the lead now, if anywhere.
    @MainActor
    var workerSpillRoute: String? {
        let profile = conductorProfileID ?? PCodeProfileStore.shared.profile(forProject: directory).id
        return PCodeSessionAgents.spillRoute(lead: state.model, profileID: profile)
    }

    func takeAgentsPolicy(_ policy: PCodeSessionAgentPolicySnapshot) {
        if policy != agentsPolicy { agentsPolicy = policy }
        if let pickedWorkers, policy.workers == pickedWorkers { self.pickedWorkers = nil }
    }

    /// Set this session's workers with `/agents model`. An effort set for another model goes.
    func selectWorkers(_ model: PCodeAgentWorkerModel) {
        let changed = model != workers.model
        guard changed || savesPick else { return }
        pickWorkers(PCodeWorkerChoice(model: model, effort: changed ? "default" : workers.effort),
                    command: "/agents model \(model.rawValue)\(savesPick ? " --save" : "")")
    }

    func setWorkerEffort(_ level: String) {
        guard level != workers.effort, PCodeAgentSettings.workerEffortLevels.contains(level) else { return }
        pickWorkers(PCodeWorkerChoice(model: workers.model, effort: level), command: "/agents effort \(level)")
    }

    private func pickWorkers(_ choice: PCodeWorkerChoice, command: String) {
        pickedWorkers = choice
        deliverChoice(command)
        if connection == .attached { expirePickedWorkers() }
    }

    /// A pick the host refused is not on disk: go back to what is.
    func expirePickedWorkers() {
        let expected = pickedWorkers
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.pickedWorkers == expected else { return }
            self.pickedWorkers = nil
            self.agentsPolicyRefreshToken &+= 1
        }
    }

    /// Start new sessions on what this one uses now.
    func saveForNewSessions(_ role: PCodeModelPickerRole) {
        switch role {
        case .lead:
            // Named once it is sent (`flushPendingConfig`), as a later pick replaces it.
            if let pendingModel { pendingSavedModel = pendingModel } else { deliverChoice("/model --save") }
        case .workers: deliverChoice("/agents model --save")
        }
    }

    /// ⌥Return: pick the highlighted row and make it the default for new sessions.
    func acceptForNewSessions(_ picker: PCodePicker) {
        let role: PCodeModelPickerRole = picker.layerTag == nil ? .lead : .workers
        let picked = picker.current?.id
        savesPick = true
        picker.accept()
        savesPick = false
        // A list the host is waiting on takes the pick itself. The save follows and names the
        // model, so a pick that failed can't save the old one.
        if picker.busy, role == .lead, let picked { deliverChoice("/model \(picked) --save") }
    }
}
