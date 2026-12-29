import AppKit
import SwiftUI

/// What the ⌘L model card edits. Both are always the session's own: the highlighted row is
/// only what Return would pick, and never changes whose setting shows.
enum ModelPickerRole: String, CaseIterable {
    case lead
    case workers

    var title: String {
        switch self {
        case .lead: "Lead"
        case .workers: "Workers"
        }
    }
}

/// The card's Workers list, layered over the host's list of lead models.
enum ModelPickerWorkers {
    /// The "Same as lead" row. Not a model spec, so it can't collide with one.
    static let sameID = "same"
    /// The picker layer that is the Workers list.
    static let tag = ModelPickerRole.workers.rawValue

    static func provider(_ spec: String) -> String {
        guard let colon = spec.firstIndex(of: ":") else { return "" }
        let head = spec[..<colon]
        return String(head.split(separator: "@", maxSplits: 1).first ?? head)
    }

    /// The list for a session led by `lead`, as `pcode.pick_ui.payload` sends one: "Same as
    /// lead", then the lead list's own models and chains (never teams). What workers are set
    /// to is checked and highlighted, and shows even when the catalog no longer offers it.
    static func list(lead: String, base: TerminalPicker.Payload, model: AgentWorkerModel, spill: String?)
        -> [String: Any]
    {
        let runsOn = spill.map { "Quota spill: now on \(SessionAgents.shortModelName($0))" }
            ?? "Now \(SessionAgents.shortModelName(lead))"
        let current = model.fixedSpec
        var items = [row(id: sameID, label: "Same as lead", detail: runsOn,
                         search: ["same as lead", lead], current: current == nil)]
        let offered = base.items.filter { AgentSettings.isWorkerSpec($0.id) }
        if let current, !offered.contains(where: { $0.id == current }) {
            items.append(row(id: current, label: current, detail: "", search: [current], current: true))
        }
        items += offered.map {
            row(id: $0.id, label: $0.label, detail: "", search: $0.search, current: $0.id == current,
                pinned: $0.pinned == true)
        }
        return [
            "title": "Workers",
            "header": "",
            "empty": base.empty,
            "selected": current ?? sameID,
            "query": "",
            "match": base.match,
            "custom": base.custom ?? NSNull(),
            "items": items,
            "actions": [] as [Any],
            "cancel_keys": base.cancelKeys ?? [],
        ]
    }

    private static func row(
        id: String, label: String, detail: String, search: [String], current: Bool, pinned: Bool = false
    ) -> [String: Any] {
        ["id": id, "label": label, "detail": detail, "marker": current ? "current" : "", "depth": 0,
         "search": search, "confirm": "", "pinned": pinned]
    }

    /// Tab, or a click on the other role: the session's workers, or back to its lead.
    @MainActor
    static func toggle(picker: TerminalPicker, session: ComposerSession) {
        if picker.layerTag != nil {
            picker.endLayer()
            return
        }
        guard session.state.team == nil, let base = picker.payload else { return }
        let list = list(lead: session.state.model, base: base, model: session.workers.model,
                        spill: session.workerSpillRoute)
        picker.showLayer(list, tag: tag) { [weak picker, weak session] id in
            MainActor.assumeIsolated {
                let spec = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard spec == sameID || AgentSettings.isWorkerSpec(spec) else {
                    return "\(spec) can't run workers. Pick a model or a chain."
                }
                session?.selectWorkers(spec == sameID ? .same : .fixed(spec))
                picker?.cancel()
                return nil
            }
        }
    }
}

/// The card's two settings, with what each is now. Tab and Shift-Tab switch which one the
/// list and the effort column edit.
struct ModelPickerRoles: View {
    @ObservedObject var picker: TerminalPicker
    @ObservedObject var session: ComposerSession

    private var role: ModelPickerRole { picker.layerTag == nil ? .lead : .workers }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(ModelPickerRole.allCases, id: \.self) { button($0) }
        }
        // Never cleared: the picker goes with its card, and a rebuilt card's old copy
        // disappears after the new one appeared.
        .onAppear { [picker, session] in
            picker.onTab = { [weak picker, weak session] _ in
                guard let picker, let session else { return }
                MainActor.assumeIsolated { ModelPickerWorkers.toggle(picker: picker, session: session) }
            }
        }
    }

    private func button(_ role: ModelPickerRole) -> some View {
        let selected = role == self.role
        let value = Self.value(role, session: session)
        // A team names its own worker.
        let locked = role == .workers && session.state.team != nil
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Button {
            if !selected { ModelPickerWorkers.toggle(picker: picker, session: session) }
            // The control took the keyboard; give it back to the search field.
            DispatchQueue.main.async { picker.focus() }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(role.title).foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    Spacer(minLength: 0)
                    if !selected, !locked { Text("⇥").foregroundStyle(.tertiary) }
                }
                .cardFont(.caption, weight: .semibold)
                Text(value)
                    .cardFont(.detail, weight: .medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(selected ? AnyShapeStyle(.tint.opacity(0.14)) : AnyShapeStyle(Color.primary.opacity(0.06))))
            .overlay(shape.strokeBorder(.tint.opacity(selected ? 0.55 : 0), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .help(locked ? "The team names its own worker" : "\(role.title): \(value). Tab switches.")
        .accessibilityLabel("\(role.title), \(value)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// What `role` is set to now, in short names.
    static func value(_ role: ModelPickerRole, session: ComposerSession) -> String {
        let state = session.state
        switch role {
        case .lead:
            if state.model == AutoPickInfo.spec { return "Auto" }
            let prefix = state.auto == nil ? "" : "Auto · "
            return prefix + summary(state.model, effort: SessionMetadataDisplay.normalizedEffort(state.effort)?.lowercased())
        case .workers:
            if let team = state.team { return SessionAgents.shortModelName(team.worker) }
            if session.effectiveAgentsPolicy.effectiveUsage == .off { return "Off" }
            return summary(session.workers)
        }
    }

    static func summary(_ workers: WorkerChoice) -> String {
        guard let spec = workers.model.fixedSpec else {
            return ["Same as lead", effortName(workers.effort)].compactMap { $0 }.joined(separator: " · ")
        }
        return summary(spec, effort: workers.effort)
    }

    static func summary(_ model: String, effort: String?) -> String {
        [model.isEmpty ? "No model" : SessionAgents.shortModelName(model), effortName(effort)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// nil for the model's own effort, which goes without saying.
    private static func effortName(_ effort: String?) -> String? {
        guard let effort, effort != "default" else { return nil }
        return ComposerCompaction.effortName(effort)
    }
}

/// What new sessions start with, under the list, and the one way to change it from here.
struct ModelPickerDefaultsRow: View {
    @ObservedObject var picker: TerminalPicker
    @ObservedObject var session: ComposerSession
    @State private var defaults = NewSessionDefaults()

    private var role: ModelPickerRole { picker.layerTag == nil ? .lead : .workers }

    var body: some View {
        let differs = defaults.differ(from: session, role: role)
        HStack(spacing: 6) {
            Text(differs ? "New sessions: \(defaults.summary(role))" : "Same in new sessions")
                .cardFont(.detail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if differs {
                Button("Use for New Sessions") {
                    session.saveForNewSessions(role)
                    defaults.take(from: session, role: role)
                    DispatchQueue.main.async { picker.focus() }
                }
                .buttonStyle(.plain)
                .cardFont(.detail, weight: .medium)
                .foregroundStyle(.tint)
                .fixedSize()
                .help("Start new sessions on this too. ⌥Return picks the highlighted model and does both.")
            }
        }
        .padding(.horizontal, 4)
        // The same height with and without the button, so the card doesn't jump.
        .frame(minHeight: 18)
        .onAppear { defaults = .load(for: session) }
    }
}

/// The lead and workers new sessions start with, read from the settings files.
struct NewSessionDefaults: Equatable {
    var team: ModelTeamInfo?
    var auto = false
    var model = ""
    var effort: String?
    var workers = WorkerChoice()

    @MainActor
    static func load(for session: ComposerSession) -> Self {
        let seed = SessionSeed.load(directory: session.directory, projectPath: session.projectPath)
        let settings = AgentSettings.load()
        return Self(
            team: seed.team, auto: seed.auto != nil, model: seed.model, effort: normalized(seed.effort),
            workers: WorkerChoice(model: settings.model, effort: settings.workerEffort))
    }

    private static func normalized(_ effort: String) -> String? {
        SessionMetadataDisplay.normalizedEffort(effort)?.lowercased()
    }

    @MainActor
    func differ(from session: ComposerSession, role: ModelPickerRole) -> Bool {
        let state = session.state
        switch role {
        case .workers: return state.team == nil && workers != session.workers
        case .lead:
            // Persistent reasoning is only ever a session's own, and a backup model is a
            // rate limit's choice, not the user's.
            guard !state.model.isEmpty, state.rateLimitFallbackFrom.isEmpty else { return false }
            // Which model Auto runs a session on is not a choice to save.
            if auto || state.auto != nil { return auto != (state.auto != nil) }
            let current = Self.normalized(state.effort)
            return model != state.model || team != state.team || (current != "persistent" && effort != current)
        }
    }

    /// Show what was just saved without waiting for the host to write it.
    @MainActor
    mutating func take(from session: ComposerSession, role: ModelPickerRole) {
        switch role {
        case .workers: workers = session.workers
        case .lead:
            (team, model, effort) = (session.state.team, session.state.model, Self.normalized(session.state.effort))
            auto = session.state.auto != nil
        }
    }

    func summary(_ role: ModelPickerRole) -> String {
        switch role {
        case .lead: auto ? "Auto" : team.map { "Team \($0.name)" } ?? ModelPickerRoles.summary(model, effort: effort)
        case .workers: ModelPickerRoles.summary(workers)
        }
    }
}
