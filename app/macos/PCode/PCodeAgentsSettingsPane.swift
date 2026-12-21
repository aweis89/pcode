import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Quota spill (`implementation-routing.json`): on/off, the worker pool, and the reserve.
private struct PCodeQuotaSpillControls: View {
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    var choices: [String] = []
    @State private var candidate = ""

    private var model: String { candidate.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { PCodeImplementationRouting.validModel(model) && !routing.models.contains(model) }

    var body: some View {
        Group {
            Toggle(isOn: $routing.spillEnabled) {
                PCodeSettingLabel(
                    "When a plan runs hot, send workers to:",
                    detail: routing.saveError
                        ?? (routing.canEnable ? routing.summary : "Add a worker model below to turn on quota spill."),
                    detailColor: routing.saveError == nil ? .secondary : .red)
            }
            .disabled(!routing.canEnable && !routing.spillEnabled)
            .settingsAnchor("agents.advanced.spill")

            ForEach(Array(routing.models.enumerated()), id: \.element) { index, item in
                HStack(spacing: 6) {
                    Text(item)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item)
                    Spacer(minLength: 4)
                    Button { routing.models.swapAt(index, index - 1) } label: {
                        Image(systemName: "arrow.up")
                    }
                    .disabled(index == 0)
                    .help("Move up")

                    Button { routing.models.swapAt(index, index + 1) } label: {
                        Image(systemName: "arrow.down")
                    }
                    .disabled(index + 1 == routing.models.count)
                    .help("Move down")

                    Button { routing.models.remove(at: index) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .help("Remove worker")
                }
                .buttonStyle(.borderless)
            }

            HStack(spacing: 6) {
                TextField("Add worker", text: $candidate, prompt: Text("provider:model"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addModel() }
                if !choices.isEmpty {
                    Menu("Choose") {
                        ForEach(choices, id: \.self) { choice in
                            Button(choice) { candidate = choice; addModel() }
                                .disabled(routing.models.contains(choice))
                        }
                    }
                    .fixedSize()
                }
                Button("Add") { addModel() }
                    .disabled(!canAdd)
            }

            Stepper(value: $routing.reserve, in: 0...100) {
                PCodeSettingLabel(
                    "Reserve: \(routing.reserve)%",
                    detail: "Spill once the lead's plan is over pace or has less than this much left.")
            }
        }
    }

    private func addModel() {
        guard canAdd else { return }
        routing.models.append(model)
        candidate = ""
    }
}

struct PCodeAgentsSettingsPane: View {
    nonisolated static let tab = PCodeAgentSettings.settingsTab
    /// Deep-link anchor for the GUI Sandbox section.
    nonisolated static let guiSandboxAnchor = "agents.guiSandbox"

    @ObservedObject private var store = PCodeAgentSettingsStore.shared
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    @ObservedObject private var profileStore = PCodeProfileStore.shared

    @State private var tokenBudgetDraft = ""
    @State private var tokenBudgetError: String?
    @State private var allowedCandidate = ""
    @State private var modelChoices: [String] = []
    @State private var showAdvanced = false
    @State private var showLegacyTeams = false
    @State private var selectedTeamProfileID: UUID = PCodeProfile.defaultID
    @State private var newPairingLead = ""
    @State private var newPairingWorker = ""

    private enum Field { case tokenBudget, allowedModel }
    @FocusState private var focusedField: Field?

    private static let tokenBudgetPresets: [(label: String, tokens: Int)] = [
        ("Unlimited", 0),
        ("100k tokens", 100_000),
        ("250k tokens", 250_000),
        ("500k tokens", 500_000),
        ("1M tokens", 1_000_000),
        ("2M tokens", 2_000_000),
    ]

    private var knownProviders: Set<String> {
        var providers = PCodeProfileStore.knownProviderNames
        for catalog in profileStore.fallbackCatalogByProfile.values {
            providers.formUnion(catalog.providers.keys)
        }
        return providers
    }

    private var routingEligibleChoices: [String] {
        modelChoices.filter(PCodeImplementationRouting.validModel)
    }

    private var trimmedAllowedCandidate: String {
        allowedCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canAddAllowedModel: Bool {
        PCodeAgentSettings.isValidWorkerModelSpec(trimmedAllowedCandidate, knownProviders: knownProviders)
            && !store.settings.allowedModels.contains(trimmedAllowedCandidate)
    }

    private var allowedCandidateNotice: (text: String, isError: Bool)? {
        guard !trimmedAllowedCandidate.isEmpty else { return nil }
        if store.settings.allowedModels.contains(trimmedAllowedCandidate) {
            return ("Already in the allowed models list.", false)
        }
        if trimmedAllowedCandidate.hasPrefix("team:") {
            return ("Model teams can't be added here. Use an exact provider:model or chain:NAME spec.", true)
        }
        if trimmedAllowedCandidate.contains(":"),
           !PCodeAgentSettings.isValidWorkerModelSpec(trimmedAllowedCandidate, knownProviders: knownProviders)
        {
            return (
                "Use an exact provider:model (for example claude:claude-sonnet-5) or chain:NAME without spaces.",
                true
            )
        }
        return nil
    }

    private var selectedTeamProfile: PCodeProfile {
        profileStore.profile(id: selectedTeamProfileID)
            ?? profileStore.profiles.first
            ?? .defaultProfile
    }

    private var legacyTeamCount: Int {
        profileStore.fallbackCatalogByProfile[selectedTeamProfile.id]?.teams.count ?? 0
    }

    private var usageBinding: Binding<PCodeAgentUsageMode> {
        Binding(
            get: { store.settings.usage },
            set: { store.setUsage($0) }
        )
    }

    private var maxConcurrentBinding: Binding<Int> {
        Binding(
            get: { store.settings.maxConcurrent },
            set: { store.setMaxConcurrent($0) }
        )
    }

    /// The Default row's tag for an explicit `"model": "same"` (specs always hold a `:`).
    private static let sameAsLeadTag = "same"

    /// The Default row: `""` is Automatic (key cleared: the lead, or quota spill when it's on),
    /// `sameAsLeadTag` writes `"same"` (always the lead), anything else is a spec.
    private var defaultWorkerBinding: Binding<String> {
        Binding(
            get: {
                let settings = store.settings
                switch settings.model {
                case .fixed(let spec): return spec
                case .same where settings.hasExplicitModel: return Self.sameAsLeadTag
                case .same, .auto: return ""
                }
            },
            set: { tag in
                switch tag {
                case "": store.clearModel()
                case Self.sameAsLeadTag: store.setModel(.same)
                default: store.setModel(.fixed(tag), knownProviders: knownProviders)
                }
            }
        )
    }

    var body: some View {
        Form {
            if let error = store.errorMessage {
                Section {
                    LabeledContent {
                        Button("Reload") {
                            store.reload()
                            syncDraftsFromStore()
                        }
                    } label: {
                        Label {
                            Text(error)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            usageSection
            workerModelsSection
            limitsSection
            advancedSection
            if showAdvanced {
                quotaSpillSection
                allowedModelsSection
                legacyTeamsSection
            }
            PCodeGUISandboxSettingsSection()
                .id(Self.guiSandboxAnchor)
            resetSection
        }
        .formStyle(.grouped)
        // A grouped Form may not mount offscreen rows until after the scroll request.
        // Open both levels from the form itself, even with a long list of worker pairings.
        .settingsDisclosure("agents.advanced", isExpanded: $showAdvanced)
        .settingsDisclosure("agents.advanced.teams", isExpanded: $showLegacyTeams)
        .onAppear {
            store.reload()
            profileStore.reload()
            selectedTeamProfileID = profileStore.profile(id: selectedTeamProfileID)?.id ?? PCodeProfile.defaultID
            loadModelChoices()
            syncDraftsFromStore()
        }
        .onChange(of: store.settings) { _, _ in
            syncDraftsFromStore()
        }
        .onChange(of: focusedField) { old, _ in
            if old == .tokenBudget { commitTokenBudgetDraft() }
        }
        .onChange(of: showLegacyTeams) { _, expanded in
            if expanded {
                ensureTeamCatalogLoaded(for: selectedTeamProfile.id)
            }
        }
        .onChange(of: selectedTeamProfileID) { _, newID in
            if showLegacyTeams {
                ensureTeamCatalogLoaded(for: newID)
            }
        }
        .onChange(of: profileStore.fallbackCatalogByProfile) { _, _ in
            loadModelChoices()
        }
        .onDisappear {
            commitTokenBudgetDraft()
        }
    }

    // MARK: - Sections

    private var usageSection: some View {
        Section {
            Picker(selection: usageBinding) {
                ForEach(PCodeAgentUsageMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            } label: {
                // Not "Usage" again: that's the section header right above.
                PCodeSettingLabel("Delegation", detail: store.settings.usage.summary)
            }
            .pickerStyle(.segmented)
            .settingsAnchor("agents.usage")
        } header: {
            Text("Usage")
        } footer: {
            Text("Override per session with /agents.")
                .settingsFooter()
        }
    }

    /// `spec` in short form with its provider, for menus (`Opus 5.5 · claude`).
    private func choiceLabel(_ spec: String) -> String {
        let short = PCodeSessionAgents.shortModelName(spec)
        let provider = PCodeModelPickerWorkers.provider(spec)
        guard !provider.isEmpty, short != spec else { return spec }
        return "\(short) · \(provider)"
    }

    /// Catalog choices plus any saved value the catalog doesn't list, so a menu always shows it.
    private func choices(including extra: [String]) -> [String] {
        var seen = Set<String>()
        return (extra.filter { !$0.isEmpty } + modelChoices).filter { seen.insert($0).inserted }
    }

    private func modelMenu(
        _ selection: Binding<String>, placeholder: String, extra: [String], sameAsLead: Bool = false
    ) -> some View {
        Picker(placeholder, selection: selection) {
            Text(placeholder).tag("")
            if sameAsLead {
                Text("Same as lead").tag(Self.sameAsLeadTag)
            }
            Divider()
            ForEach(choices(including: extra), id: \.self) { spec in
                Text(choiceLabel(spec)).tag(spec)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }

    private var workerModelsSection: some View {
        Section {
            LabeledContent {
                modelMenu(
                    defaultWorkerBinding, placeholder: "Automatic",
                    extra: [store.settings.model.fixedSpec ?? ""], sameAsLead: true)
            } label: {
                PCodeSettingLabel(
                    "Default",
                    detail: store.settings.fixedModelOutsideAllowedList
                        ? "Not in Allowed Worker Models, so workers will be blocked until it's allowed."
                        : "Workers for any lead without a pairing below. Automatic uses the lead, "
                            + "or quota spill when it's on; Same as lead skips quota spill.",
                    detailColor: store.settings.fixedModelOutsideAllowedList ? .orange : .secondary)
            }
            .settingsAnchor("agents.workerModels")

            ForEach(pairingLeads, id: \.self) { lead in
                // A pairing back to the lead itself is "Same as lead", never `X → X`.
                let stored = store.settings.workers[lead] ?? lead
                let worker = stored == lead ? "" : stored
                HStack(spacing: 6) {
                    Text(choiceLabel(lead))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(lead)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("workers use")
                    Spacer(minLength: 4)
                    modelMenu(
                        Binding(
                            get: { worker },
                            set: { store.setPairing(lead: lead, worker: $0.isEmpty ? nil : $0) }),
                        placeholder: "Same as lead",
                        extra: [worker])
                    if PCodeAgentSettings.takesWorkerEffort(worker.isEmpty ? lead : worker) {
                        workerEffortMenu(lead: lead)
                    }
                    Button { store.removePairing(lead: lead) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove pairing")
                    .accessibilityLabel("Remove pairing for \(lead)")
                }
            }

            HStack(spacing: 6) {
                modelMenu($newPairingLead, placeholder: "Lead…", extra: [newPairingLead])
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                modelMenu($newPairingWorker, placeholder: "Workers…", extra: [newPairingWorker])
                Spacer(minLength: 4)
                Button("Add") {
                    store.setPairing(lead: newPairingLead, worker: newPairingWorker)
                    newPairingLead = ""
                    newPairingWorker = ""
                }
                .disabled(newPairingLead.isEmpty || newPairingWorker.isEmpty || newPairingLead == newPairingWorker)
            }
        } header: {
            Text("Worker Models")
        } footer: {
            Text(
                "Pair a lead with the model its sub-agents use, here or from the Workers tab in the "
                    + "\(PCodeShortcutAction.modelHint) model picker. A pairing matches the exact model first, then "
                    + "the same model from any provider. Effort sets how hard those workers think; Auto "
                    + "uses the worker model's own. Override the model per session with /agents model.")
                .settingsFooter()
        }
    }

    /// Leads with a pairing or a worker effort of their own (a `"default"` pin alone is neither).
    private var pairingLeads: [String] {
        let efforts = store.settings.workerEfforts.filter { $0.value != "default" }.keys
        return Set(store.settings.workers.keys).union(efforts).sorted()
    }

    /// The effort `lead`'s workers run at: Auto (the worker model's own) or a level.
    private func workerEffortMenu(lead: String) -> some View {
        let stored = store.settings.workerEfforts[lead]
        let effort = stored == "default" ? nil : stored
        return Picker("", selection: Binding(
            get: { effort ?? "" },
            set: { store.setWorkerEffort(lead: lead, effort: $0.isEmpty ? nil : $0) }
        )) {
            Text("Auto").tag("")
            ForEach(PCodeAgentSettings.workerEffortLevels, id: \.self) { level in
                Text(PCodeComposerCompaction.effortName(level)).tag(level)
            }
        }
        .labelsHidden()
        .fixedSize()
        .help("Thinking effort for workers when \(lead) leads")
        .accessibilityLabel("Worker effort for \(lead)")
    }

    private var advancedSection: some View {
        Section {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showAdvanced.toggle() }
            } label: {
                HStack {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                        .foregroundStyle(.secondary)
                    Text("Advanced")
                    Spacer()
                    Text(routing.spillEnabled ? "Quota spill on" : "Quota spill, allowed models, teams")
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showAdvanced ? "Hide advanced agent settings" : "Show advanced agent settings")
        }
    }

    private var quotaSpillSection: some View {
        Section {
            PCodeQuotaSpillControls(choices: routingEligibleChoices)
        } header: {
            Text("Quota Spill")
        } footer: {
            Text(
                "Only used when nothing else picked the worker: a session override, a pairing, or the "
                    + "Default above come first. Picks the pool model with the most quota to spare; "
                    + "list order breaks ties.")
                .settingsFooter()
        }
    }

    private var limitsSection: some View {
        Section("Limits") {
            LabeledContent {
                HStack(spacing: 8) {
                    Text(store.settings.maxConcurrent == 0 ? "Unlimited" : "\(store.settings.maxConcurrent)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Stepper(
                        "Max concurrent workers",
                        value: maxConcurrentBinding,
                        in: 0...max(16, store.settings.maxConcurrent)
                    )
                    .labelsHidden()
                }
            } label: {
                PCodeSettingLabel(
                    "Max concurrent workers",
                    detail: "Sub-agents running at once in a session. 0 means unlimited "
                        + "(default: \(PCodeAgentSettings.defaultMaxConcurrent)).")
            }
            .settingsAnchor("agents.concurrency")

            LabeledContent {
                PCodeSettingsComboBox(help: "Choose a preset token budget") {
                    TextField("Token budget", text: $tokenBudgetDraft, prompt: Text("Unlimited"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                        .focused($focusedField, equals: .tokenBudget)
                        .onSubmit { commitTokenBudgetDraft() }
                } choices: {
                    ForEach(Self.tokenBudgetPresets, id: \.tokens) { preset in
                        Button(preset.label) {
                            tokenBudgetError = nil
                            tokenBudgetDraft = PCodeAgentSettings.formatTokenBudget(preset.tokens)
                            store.setTokenBudget(preset.tokens)
                        }
                    }
                }
            } label: {
                PCodeSettingLabel(
                    "Token budget",
                    detail: tokenBudgetError
                        ?? (store.settings.tokenBudget > 0
                            ? "Caps sub-agent usage at \(PCodeAgentSettings.displayTokenBudget(store.settings.tokenBudget)) tokens. Enter 0 to remove the cap."
                            : "Optional sub-agent token cap. Enter a count like 250k or 1.5M, or 0 for unlimited."),
                    detailColor: tokenBudgetError == nil ? .secondary : .red)
            }
            .settingsAnchor("agents.tokens")
        }
    }

    private var allowedModelsSection: some View {
        Section {
            LabeledContent("Restriction") {
                HStack(spacing: 8) {
                    Text(
                        store.settings.isModelRestricted
                            ? "\(store.settings.allowedModels.count) allowed"
                            : "Unrestricted"
                    )
                    .foregroundStyle(store.settings.isModelRestricted ? Color.accentColor : .secondary)
                    if store.settings.isModelRestricted {
                        Button("Clear All") {
                            store.clearAllowedModels()
                        }
                    }
                }
            }
            .settingsAnchor("agents.advanced.allowed")

            ForEach(store.settings.allowedModels, id: \.self) { spec in
                HStack(spacing: 8) {
                    Text(spec)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(spec)
                    Spacer(minLength: 4)
                    Button {
                        store.removeAllowedModel(spec)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove allowed model")
                    .accessibilityLabel("Remove \(spec)")
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    TextField(
                        "Add allowed model", text: $allowedCandidate,
                        prompt: Text("provider:model or chain:NAME"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .allowedModel)
                        .onSubmit { addAllowedModel() }

                    if !modelChoices.isEmpty {
                        Menu("Choose") {
                            ForEach(modelChoices, id: \.self) { choice in
                                Button(choice) {
                                    allowedCandidate = choice
                                    addAllowedModel()
                                }
                                .disabled(store.settings.allowedModels.contains(choice))
                            }
                        }
                        .fixedSize()
                    }

                    Button("Add") { addAllowedModel() }
                        .disabled(!canAddAllowedModel)
                }

                if let notice = allowedCandidateNotice {
                    Text(notice.text)
                        .settingsFooter(color: notice.isError ? .red : .secondary)
                }
            }
        } header: {
            Text("Allowed Worker Models")
        } footer: {
            Text(
                "Optional hard restriction. When empty, sub-agents may use any available model; "
                    + "when set, workers are limited to these exact specs.")
                .settingsFooter()
        }
    }

    private var legacyTeamsSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showLegacyTeams) {
                if profileStore.profiles.count > 1 {
                    Picker("Profile", selection: $selectedTeamProfileID) {
                        ForEach(profileStore.profiles) { profile in
                            Text(profile.name).tag(profile.id)
                        }
                    }
                    .pickerStyle(.menu)
                }

                PCodeProfileTeamsSection(
                    store: profileStore,
                    profile: selectedTeamProfile,
                    compactHeader: true
                )
            } label: {
                LabeledContent("Legacy Model Teams") {
                    Text(legacyTeamCount > 0 ? "Compatibility · \(legacyTeamCount)" : "Compatibility")
                        .foregroundStyle(.secondary)
                }
            }
            .settingsAnchor("agents.advanced.teams")
        } footer: {
            Text(
                "Model Teams (team:NAME) are kept for existing setups. The sub-agent settings above "
                    + "replace them for new workflows.")
                .settingsFooter()
        }
    }

    private var resetSection: some View {
        Section {
            PCodeSettingsResetRow(
                title: "Reset agent settings",
                detail: "Return every agent setting to its default.",
                disabled: !store.settings.hasAnyExplicitSetting
            ) {
                store.resetDefaults()
                syncDraftsFromStore()
            }
        }
    }

    // MARK: - Actions & Sync

    private func syncDraftsFromStore() {
        tokenBudgetDraft = PCodeAgentSettings.formatTokenBudget(store.settings.tokenBudget)
        tokenBudgetError = nil
    }

    private func loadModelChoices() {
        var seen = Set<String>()
        var collected: [String] = []
        let homeModels = PCodeCatalogStore().catalog(workspace: NSHomeDirectory()).snapshot.models
        for spec in homeModels {
            guard PCodeAgentSettings.isValidWorkerModelSpec(spec, knownProviders: knownProviders),
                  seen.insert(spec).inserted
            else { continue }
            collected.append(spec)
        }
        for catalog in profileStore.fallbackCatalogByProfile.values {
            for chain in catalog.chains {
                if PCodeAgentSettings.isValidWorkerModelSpec(chain.spec, knownProviders: knownProviders),
                   seen.insert(chain.spec).inserted
                {
                    collected.append(chain.spec)
                }
            }
            for spec in catalog.models {
                if PCodeAgentSettings.isValidWorkerModelSpec(spec, knownProviders: knownProviders),
                   seen.insert(spec).inserted
                {
                    collected.append(spec)
                }
            }
        }
        modelChoices = collected
    }

    private func commitTokenBudgetDraft() {
        guard let parsed = PCodeAgentSettings.parseTokenBudget(tokenBudgetDraft) else {
            tokenBudgetError = "Enter a whole number like 250k, 1.5M, or 0 for unlimited."
            return
        }
        tokenBudgetError = nil
        tokenBudgetDraft = PCodeAgentSettings.formatTokenBudget(parsed)
        if parsed != store.settings.tokenBudget {
            store.setTokenBudget(parsed)
        }
    }

    private func addAllowedModel() {
        guard canAddAllowedModel else { return }
        if store.addAllowedModel(trimmedAllowedCandidate, knownProviders: knownProviders) {
            allowedCandidate = ""
        }
    }

    private func ensureTeamCatalogLoaded(for profileID: UUID) {
        if profileStore.fallbackCatalogByProfile[profileID] == nil,
           !profileStore.loadingFallbackCatalogProfiles.contains(profileID)
        {
            profileStore.refreshFallbackCatalog(for: profileID)
        }
    }
}
