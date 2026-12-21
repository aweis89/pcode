import AppKit
import Foundation
import SwiftUI

// MARK: - Policy

/// Where a session's default worker model comes from. `PCodeSessionAgentPolicySnapshot.effectiveWorker`
/// walks these in order and the first that applies wins (mirrored by the Python core).
enum PCodeWorkerModelSource: Equatable, Sendable {
    /// `<saved session dir>/agents.json` `"model"` (a spec, or `same` = the lead).
    case sessionOverride
    /// Global `agents.json` `"workers"`, keyed by the lead spec it matched.
    case pairing(lead: String)
    /// Global `agents.json` `"model"` when it is a spec, or an explicit `same` (the lead).
    case globalDefault
    /// Quota spill (`implementation-routing.json` mode `auto`) moved workers off a hot plan.
    case quotaSpill
    /// Nothing chose, or the lead's pairing names the lead itself: workers run on the lead.
    case lead
}

/// A session's default worker model and why.
struct PCodeEffectiveWorker: Equatable, Sendable {
    let spec: String
    let source: PCodeWorkerModelSource
}

/// Resolved global + session sub-agent policy snapshot for one session pane.
struct PCodeSessionAgentPolicySnapshot: Equatable, Sendable {
    let globalUsage: PCodeAgentUsageMode
    let sessionUsageOverride: PCodeAgentUsageMode?
    let globalModel: PCodeAgentWorkerModel
    let sessionModelOverride: PCodeAgentWorkerModel?
    /// Global lead → worker pairings.
    var workers: [String: String] = [:]
    /// Whether the global file sets `"model"` itself; only an explicit `same` stops the
    /// fall-through to quota spill (unset and `auto` mean "no choice").
    var hasExplicitGlobalModel = false
    let allowedModels: [String]
    let maxConcurrent: Int
    let tokenBudget: Int

    static let `default` = Self(
        globalUsage: PCodeAgentSettings.defaultUsage,
        sessionUsageOverride: nil,
        globalModel: PCodeAgentSettings.defaultModel,
        sessionModelOverride: nil,
        allowedModels: PCodeAgentSettings.defaultAllowedModels,
        maxConcurrent: PCodeAgentSettings.defaultMaxConcurrent,
        tokenBudget: PCodeAgentSettings.defaultTokenBudget
    )

    var effectiveUsage: PCodeAgentUsageMode {
        sessionUsageOverride ?? globalUsage
    }

    var hasSessionOverride: Bool {
        sessionUsageOverride != nil || sessionModelOverride != nil
    }

    /// The default worker for `lead`: session override → pairing → global spec (or an
    /// explicit global `same`) → quota spill (`spillRoute`, only ever non-nil in routing
    /// mode `auto`) → the lead. `auto` at any layer means "no explicit choice here", and a
    /// pairing back to the lead itself means `same`.
    func effectiveWorker(lead rawLead: String, spillRoute: String? = nil) -> PCodeEffectiveWorker {
        let lead = rawLead.trimmingCharacters(in: .whitespacesAndNewlines)
        switch sessionModelOverride {
        case .same?: return PCodeEffectiveWorker(spec: lead, source: .sessionOverride)
        case .fixed(let spec)?: return PCodeEffectiveWorker(spec: spec, source: .sessionOverride)
        case .auto?, nil: break
        }
        if let key = PCodeAgentSettings.pairingKey(for: lead, in: workers), let worker = workers[key] {
            if worker == lead { return PCodeEffectiveWorker(spec: lead, source: .lead) }
            return PCodeEffectiveWorker(spec: worker, source: .pairing(lead: key))
        }
        switch globalModel {
        case .fixed(let spec): return PCodeEffectiveWorker(spec: spec, source: .globalDefault)
        case .same where hasExplicitGlobalModel: return PCodeEffectiveWorker(spec: lead, source: .globalDefault)
        case .same, .auto: break
        }
        if let spill = spillRoute?.trimmingCharacters(in: .whitespacesAndNewlines), !spill.isEmpty {
            return PCodeEffectiveWorker(spec: spill, source: .quotaSpill)
        }
        return PCodeEffectiveWorker(spec: lead, source: .lead)
    }

    static func resolve(globalRaw: [String: Any], sessionRaw: [String: Any]) -> Self {
        let global = PCodeAgentSettings(raw: globalRaw)
        let session = PCodeAgentSettings(raw: sessionRaw)
        return Self(
            globalUsage: global.usage,
            sessionUsageOverride: session.hasExplicitUsage ? session.usage : nil,
            globalModel: global.model,
            sessionModelOverride: session.hasExplicitModel ? session.model : nil,
            // Only the global file holds pairings.
            workers: global.workers,
            hasExplicitGlobalModel: global.hasExplicitModel,
            allowedModels: session.hasExplicitAllowedModels ? session.allowedModels : global.allowedModels,
            maxConcurrent: session.hasExplicitMaxConcurrent ? session.maxConcurrent : global.maxConcurrent,
            tokenBudget: session.hasExplicitTokenBudget ? session.tokenBudget : global.tokenBudget
        )
    }
}

// MARK: - Saved Session Directory

/// Resolves a session's actual saved directory on disk (`<sessions root>/<session_id>`),
/// never falling back to global config or the workspace checkout directory.
enum PCodeSavedSessionDirectory {
    static func resolve(
        reportedDirectory: String?,
        sessionID: String?,
        sessionsRoot: URL = PCodeSessionInfo.root,
        fileManager: FileManager = .default
    ) -> URL? {
        if let raw = reportedDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            if isExistingNonSymlinkDirectory(url, fileManager: fileManager) {
                return url
            }
        }
        if let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           PCode.valid(sid, length: 1...64)
        {
            let url = sessionsRoot.appendingPathComponent(sid, isDirectory: true).standardizedFileURL
            if isExistingNonSymlinkDirectory(url, fileManager: fileManager) {
                return url
            }
        }
        return nil
    }

    static func isExistingNonSymlinkDirectory(_ url: URL, fileManager: FileManager = .default) -> Bool {
        guard !PCodeSessionAttention.isSymlink(url) else { return false }
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

/// Raw `agents.json` reader, injectable for deterministic tests (`nil` reads the global file).
struct PCodeSessionAgentSettingsIO {
    var read: (_ directory: URL?) -> [String: Any]

    static let live = Self(read: { directory in PCodeAgentSettings.read(directory: directory) })
}

/// Policy loading and worker-model presentation helpers shared by the composer and the Peek tray.
enum PCodeSessionAgents {
    /// Load global defaults and optional session overrides from `<saved session directory>/agents.json`.
    static func loadPolicy(
        sessionDirectory: URL?,
        io: PCodeSessionAgentSettingsIO = .live,
        fileManager: FileManager = .default
    ) -> PCodeSessionAgentPolicySnapshot {
        let globalRaw = io.read(nil)
        let sessionRaw: [String: Any]
        if let dir = sessionDirectory,
           PCodeSavedSessionDirectory.isExistingNonSymlinkDirectory(dir, fileManager: fileManager)
        {
            sessionRaw = io.read(dir)
        } else {
            sessionRaw = [:]
        }
        return PCodeSessionAgentPolicySnapshot.resolve(globalRaw: globalRaw, sessionRaw: sessionRaw)
    }

    /// The worker the model pill should show next to `lead`, or nil when workers simply run
    /// on the lead (or a model team already names its own worker).
    static func pillWorker(
        policy: PCodeSessionAgentPolicySnapshot,
        lead: String,
        team: PCodeModelTeamInfo?,
        spillRoute: String?
    ) -> PCodeEffectiveWorker? {
        let trimmed = lead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard team == nil, !trimmed.isEmpty else { return nil }
        let worker = policy.effectiveWorker(lead: trimmed, spillRoute: spillRoute)
        return worker.spec == trimmed ? nil : worker
    }

    /// Quota spill's current route for `lead`: nil unless routing is `auto` with a fresh decision.
    @MainActor
    static func spillRoute(lead: String, profileID: UUID?, routing: PCodeImplementationRouting = .shared) -> String? {
        guard !lead.isEmpty else { return nil }
        return routing.workerRoute(for: lead, profileID: profileID ?? PCodeProfile.defaultID)
    }

    /// Where `worker` came from, for the model pill's tooltip.
    static func sourceDescription(_ worker: PCodeEffectiveWorker) -> String {
        switch worker.source {
        case .sessionOverride:
            return "set for this session with /agents model"
        case .pairing(let lead):
            return "paired with \(shortModelName(lead)) (\(PCodeShortcutAction.modelHint) → Workers)"
        case .globalDefault:
            return "default worker model in Settings → Agents"
        case .quotaSpill:
            return "Quota spill: the lead's plan is running hot"
        case .lead:
            return "same as the lead"
        }
    }

    static func isWaiting(_ agent: PCodeInspectorAgentItem) -> Bool {
        agent.status == .waiting || (agent.isActive && !(agent.pendingQuestion ?? "").isEmpty)
    }

    static func shortModelName(_ spec: String) -> String {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let short = PCodeWorkerIdentity.shortName(trimmed)
        return short.isEmpty ? trimmed : short
    }

    static func didChangeAffects(notification: Notification, sessionDirectory: URL?) -> Bool {
        guard let changed = (notification.object as? URL)?.standardizedFileURL else { return true }
        if changed == PCodeAgentSettings.url().standardizedFileURL { return true }
        if let dir = sessionDirectory,
           changed == PCodeAgentSettings.url(directory: dir).standardizedFileURL
        {
            return true
        }
        return false
    }
}

// MARK: - Composer Pill Presentation

/// Display model for the composer toolbar's status-only Agents pill: shown only while workers run.
struct PCodeSessionAgentsPillDisplay: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case waiting
        case active
    }

    let icon: String
    let label: String
    let tone: Tone
    let activeCount: Int
    let waitingCount: Int
    let tooltip: String
    let accessibilityLabel: String

    /// nil when no workers are active: the pill is hidden.
    static func make(activeCount: Int, waitingCount: Int = 0, interactive: Bool = true) -> Self? {
        let active = max(0, activeCount)
        guard active > 0 else { return nil }
        let waiting = min(active, max(0, waitingCount))
        let noun = active == 1 ? "agent" : "agents"
        let summary = waiting > 0
            ? "\(active) active sub-\(noun) (\(waiting) waiting for answer)"
            : "\(active) active sub-\(noun)"
        return Self(
            icon: waiting > 0 ? "questionmark.circle.fill" : "person.2.fill",
            label: "\(active) \(noun)",
            tone: waiting > 0 ? .waiting : .active,
            activeCount: active,
            waitingCount: waiting,
            tooltip: interactive ? "\(summary) — click to open Sub-agent Overview" : summary,
            accessibilityLabel: summary
        )
    }
}

/// The Agents pill's label.
struct PCodeSessionAgentsPillLabel: View {
    let display: PCodeSessionAgentsPillDisplay
    let accent: NSColor
    let isDark: Bool
    @Environment(\.pcodeStripDensity) private var density

    private var tint: Color {
        display.tone == .waiting ? .orange : Color(nsColor: accent)
    }

    var body: some View {
        HStack(spacing: 3.5) {
            Image(systemName: display.icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(density.showsLabels ? display.label : "\(display.activeCount)")
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(tint.opacity(display.tone == .waiting ? 0.95 : 0.92))
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Capsule(style: .continuous).fill(tint.opacity(isDark ? 0.14 : 0.10)))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    tint.opacity(display.tone == .waiting ? (isDark ? 0.48 : 0.42) : (isDark ? 0.36 : 0.30)),
                    lineWidth: 0.75)
        )
        .contentShape(Capsule())
    }
}

// MARK: - Model Picker Workers Tab

/// Pure helpers behind the ⌘L picker's Workers tab.
enum PCodeModelPickerWorkers {
    /// The Workers tab's "Same as lead" row. Not a model spec, so it can't collide with one.
    static let sameID = "same"

    /// The lead the tab edits: the highlighted row when it is a plain model spec, else the
    /// list's current model. Teams (`team:*`) name their own worker, so they have none.
    static func lead(highlighted: String?, current: String?) -> String? {
        for candidate in [highlighted, current] {
            guard let spec = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !spec.isEmpty else { continue }
            return PCodeAgentSettings.isPairingSpec(spec) ? spec : nil
        }
        return nil
    }

    static func provider(_ spec: String) -> String {
        guard let colon = spec.firstIndex(of: ":") else { return "" }
        let head = spec[..<colon]
        return String(head.split(separator: "@", maxSplits: 1).first ?? head)
    }

    /// Worker choices from the picker's own catalog: the lead's provider first, then the rest,
    /// each in catalog order; never the lead itself (that is "Same as lead") or a team.
    static func choices(lead: String, catalog: [String]) -> [String] {
        var seen: Set<String> = [lead]
        let valid = catalog.filter { PCodeAgentSettings.isPairingSpec($0) && seen.insert($0).inserted }
        let leadProvider = provider(lead)
        return valid.filter { provider($0) == leadProvider } + valid.filter { provider($0) != leadProvider }
    }

    /// The saved worker for `lead`, nil meaning "Same as lead".
    static func current(lead: String, workers: [String: String]) -> String? {
        guard let worker = PCodeAgentSettings.pairedWorker(for: lead, in: workers), worker != lead else { return nil }
        return worker
    }

    /// The Workers tab's list for `lead`, as `pcode.pick_ui.payload` sends one: "Same as lead",
    /// then the choices labelled and matched as the model list (`base`) has them. The saved
    /// worker is checked and highlighted, "Same as lead" when there is none, and says the effort
    /// workers run at; one the catalog no longer offers still shows, so the check is never lost.
    /// `query` and `selected` carry a search and row over when the list is rebuilt in place.
    static func list(
        lead: String, base: PCodePicker.Payload, current: String?, effort: String?,
        query: String = "", selected: String? = nil
    ) -> [String: Any] {
        let effortNote = effort.map { "\(PCodeComposerCompaction.effortName($0)) effort" }
        let runsOn = "Runs on \(PCodeSessionAgents.shortModelName(lead))"
        var items: [[String: Any]] = [row(
            id: sameID, label: "Same as lead",
            detail: [runsOn, current == nil ? effortNote : nil].compactMap { $0 }.joined(separator: " · "),
            search: ["same as lead", lead], current: current == nil)]
        let specs = choices(lead: lead, catalog: base.items.map(\.id))
        if let current, !specs.contains(current) {
            items.append(row(id: current, label: current, detail: effortNote ?? "", search: [current], current: true))
        }
        let byID = Dictionary(base.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for spec in specs {
            guard let item = byID[spec] else { continue }
            let chosen = spec == current
            items.append(row(id: spec, label: item.label, detail: chosen ? effortNote ?? "" : "",
                             search: item.search, current: chosen))
        }
        return [
            "title": "Workers",
            "header": "",
            "empty": base.empty,
            "selected": selected ?? current ?? sameID,
            "query": query,
            "match": base.match,
            "custom": base.custom ?? NSNull(),
            "items": items,
            "actions": [] as [Any],
            "cancel_keys": base.cancelKeys ?? [],
        ]
    }

    private static func row(id: String, label: String, detail: String, search: [String], current: Bool)
        -> [String: Any]
    {
        ["id": id, "label": label, "detail": detail, "marker": current ? "current" : "", "depth": 0,
         "search": search, "confirm": ""]
    }

    /// What picking `id` on the Workers tab saves for `lead`: nil for "Same as lead" (or the
    /// lead itself, typed), the spec for a model or chain; `.failure` for anything that can't
    /// run workers (a team).
    static func worker(picked id: String, lead: String) -> Result<String?, PickError> {
        let spec = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec == sameID || spec == lead { return .success(nil) }
        guard PCodeAgentSettings.isPairingSpec(spec) else { return .failure(PickError(spec: spec)) }
        return .success(spec)
    }

    struct PickError: Error, Equatable {
        let spec: String
        var message: String { "\(spec) can't run workers. Pick a model or a chain." }
    }

    /// The effort `lead`'s workers run at now, nil for the worker model's own.
    @MainActor
    static func effort(lead: String, store: PCodeAgentSettingsStore) -> String? {
        let settings = store.settings
        return settings.workerEffort(lead: lead, worker: current(lead: lead, workers: settings.workers))
    }

    /// Tab, a tab click or the footer's value: Model → Workers for the lead at hand, or back.
    @MainActor
    static func toggle(picker: PCodePicker, store: PCodeAgentSettingsStore? = nil) {
        if picker.layerTag != nil {
            picker.endLayer()
            return
        }
        guard let base = picker.payload,
              let lead = lead(highlighted: picker.current?.id, current: base.selected) else { return }
        show(picker: picker, lead: lead, store: store ?? .shared)
    }

    /// Set (nil clears) the effort the Workers tab's lead runs its workers at, and redraw the tab
    /// with its search and row as they were.
    @MainActor
    static func setEffort(_ effort: String?, picker: PCodePicker, store: PCodeAgentSettingsStore? = nil) {
        guard let lead = picker.layerTag else { return }
        let store = store ?? .shared
        store.setWorkerEffort(lead: lead, effort: effort)
        show(picker: picker, lead: lead, store: store, query: picker.query, selected: picker.current?.id)
    }

    /// Whether `lead`'s workers, as paired now, can run at a set effort (not on a chain).
    @MainActor
    static func takesEffort(lead: String, store: PCodeAgentSettingsStore) -> Bool {
        PCodeAgentSettings.takesWorkerEffort(current(lead: lead, workers: store.settings.workers) ?? lead)
    }

    /// ⌥⌘N / ⌥⌘P (the effort pill's chords) on the Workers tab: step its lead's worker effort.
    @MainActor
    static func stepEffort(up: Bool, picker: PCodePicker, store: PCodeAgentSettingsStore? = nil) {
        guard let lead = picker.layerTag else { return }
        let store = store ?? .shared
        guard takesEffort(lead: lead, store: store) else { return }
        let next = PCodeAgentSettings.steppedWorkerEffort(effort(lead: lead, store: store), up: up)
        setEffort(next, picker: picker, store: store)
    }

    @MainActor
    private static func show(
        picker: PCodePicker, lead: String, store: PCodeAgentSettingsStore, query: String = "",
        selected: String? = nil
    ) {
        // The Model tab's list: the layer keeps it while it shows.
        guard let base = picker.layerBase ?? picker.payload else { return }
        let saved = current(lead: lead, workers: store.settings.workers)
        let list = list(lead: lead, base: base, current: saved, effort: effort(lead: lead, store: store),
                        query: query, selected: selected)
        picker.showLayer(list, tag: lead) { [weak picker] id in
            MainActor.assumeIsolated {
                switch worker(picked: id, lead: lead) {
                case .failure(let error):
                    return error.message
                case .success(let spec):
                    store.setPairing(lead: lead, worker: spec)
                    if let error = store.errorMessage { return error }
                    picker?.endLayer()
                    return nil
                }
            }
        }
    }
}

/// The ⌘L model picker's tabs: Model lists the lead models, Workers the model sub-agents use
/// when the highlighted model leads, with the same search. Tab and Shift-Tab switch; on Workers,
/// the effort chords step the workers' effort.
struct PCodeModelPickerTabs: View {
    @ObservedObject var picker: PCodePicker

    private var workers: Bool { picker.layerTag != nil }

    /// Workers needs a plain lead; a highlighted team names its own worker.
    private var canShowWorkers: Bool {
        workers
            || PCodeModelPickerWorkers.lead(highlighted: picker.current?.id, current: picker.payload?.selected) != nil
    }

    var body: some View {
        HStack(spacing: 6) {
            Picker("", selection: Binding(get: { workers }, set: { wanted in
                if wanted != workers { PCodeModelPickerWorkers.toggle(picker: picker) }
                // The control took the keyboard; give it back to the search field.
                DispatchQueue.main.async { picker.focus() }
            })) {
                Text("Model").tag(false)
                Text("Workers").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .disabled(!canShowWorkers)
            .accessibilityLabel("Model or workers")
            Text("⇥")
                .cardFont(.caption, weight: .semibold)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .help(canShowWorkers
            ? "Tab switches between the lead model and the model its sub-agents use"
            : picker.current?.id.hasPrefix("team:") == true ? "A team names its own worker" : "Pick a model")
        .onAppear { [picker] in
            picker.onTab = { [weak picker] _ in
                guard let picker else { return }
                MainActor.assumeIsolated { PCodeModelPickerWorkers.toggle(picker: picker) }
            }
            picker.onKey = { [weak picker] event in
                guard let picker, picker.layerTag != nil else { return false }
                return MainActor.assumeIsolated {
                    let shortcuts = PCodeShortcutStore.shared
                    let up = shortcuts.matches(.effortUp, event)
                    guard up || shortcuts.matches(.effortDown, event) else { return false }
                    PCodeModelPickerWorkers.stepEffort(up: up, picker: picker)
                    return true
                }
            }
        }
        .onDisappear {
            picker.onTab = nil
            picker.onKey = nil
        }
    }
}

/// The ⌘L model picker's footer: which model (and effort) sub-agents use when the highlighted
/// model leads, or on the Workers tab, the lead it is for and an effort menu.
struct PCodeModelPickerWorkersRow: View {
    @ObservedObject var picker: PCodePicker
    @ObservedObject private var store = PCodeAgentSettingsStore.shared

    private var lead: String? {
        PCodeModelPickerWorkers.lead(highlighted: picker.current?.id, current: picker.payload?.selected)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "person.2")
                .cardFont(.detail, weight: .medium)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let lead = picker.layerTag {
                ViewThatFits(in: .horizontal) {
                    Text("Workers when \(PCodeSessionAgents.shortModelName(lead)) leads").fixedSize()
                    Text("Workers")
                }
                .cardFont(.detail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Sub-agents use the checked model when \(lead) leads. Saved for every session.")
                Spacer(minLength: 4)
                if PCodeModelPickerWorkers.takesEffort(lead: lead, store: store) {
                    effortMenu(lead: lead)
                } else {
                    Text("Chain members keep their own effort")
                        .cardFont(.detail)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            } else if let lead {
                let current = PCodeModelPickerWorkers.current(lead: lead, workers: store.settings.workers)
                let effort = PCodeModelPickerWorkers.effort(lead: lead, store: store)
                let value = [current.map(PCodeSessionAgents.shortModelName) ?? "Same as lead",
                             effort.map(PCodeComposerCompaction.effortName)].compactMap { $0 }.joined(separator: " · ")
                ViewThatFits(in: .horizontal) {
                    Text("Workers for \(PCodeSessionAgents.shortModelName(lead))").fixedSize()
                    Text("Workers")
                }
                .cardFont(.detail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Workers for \(lead)")
                Spacer(minLength: 4)
                Button {
                    PCodeModelPickerWorkers.toggle(picker: picker, store: store)
                    DispatchQueue.main.async { picker.focus() }
                } label: {
                    Text(value)
                        .cardFont(.detail, weight: .medium)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Sub-agents use this model when \(lead) leads. Tab to change.")
                .accessibilityLabel("Workers for \(lead)")
                .accessibilityValue(value)
            } else {
                Text("Workers")
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(picker.current?.id.hasPrefix("team:") == true ? "Set by the team" : "Pick a model")
                    .cardFont(.detail)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 4)
    }

    /// The Workers tab's effort: Auto (the worker model's own) or a level, saved for this lead.
    private func effortMenu(lead: String) -> some View {
        let effort = PCodeModelPickerWorkers.effort(lead: lead, store: store)
        let chords = PCodeShortcutAction.effortHint
        return HStack(spacing: 4) {
            Menu {
                ForEach([nil] + PCodeAgentSettings.workerEffortLevels.map(Optional.some), id: \.self) { level in
                    Button {
                        PCodeModelPickerWorkers.setEffort(level, picker: picker, store: store)
                        DispatchQueue.main.async { picker.focus() }
                    } label: {
                        let name = level.map(PCodeComposerCompaction.effortName) ?? "Auto (model's own)"
                        if level == effort { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                }
            } label: {
                Text("\(effort.map(PCodeComposerCompaction.effortName) ?? "Auto") effort")
                    .cardFont(.detail, weight: .medium)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("The thinking effort workers run at when \(lead) leads"
                + (chords.map { " (\($0))" } ?? ""))
            .accessibilityLabel("Worker effort")
            .accessibilityValue(effort.map(PCodeComposerCompaction.effortName) ?? "Auto")
            if let chords {
                Text(chords)
                    .cardFont(.caption, weight: .semibold)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
    }
}
