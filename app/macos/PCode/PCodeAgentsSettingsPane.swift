import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Shared Subscription Quota Routing controls (`implementation-routing.json`),
/// used both inside Settings → Agents and the Usage popover sheet. The body is
/// a flat run of form rows, so place it inside a grouped `Form` section (or a
/// `DisclosureGroup` in one).
struct PCodeSubscriptionRoutingControls: View {
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    var choices: [String] = []
    @State private var candidate = ""

    private var model: String { candidate.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { PCodeImplementationRouting.validModel(model) && !routing.models.contains(model) }

    var body: some View {
        Group {
            Picker(selection: $routing.mode) {
                Text("Off").tag("off")
                Text("Manual").tag("manual")
                Text("Auto").tag("auto")
            } label: {
                PCodeSettingLabel(
                    "Routing mode",
                    detail: routing.saveError
                        ?? (routing.canEnable ? routing.summary : "Add a worker model below to enable quota routing."),
                    detailColor: routing.saveError == nil ? .secondary : .red)
            }
            .pickerStyle(.segmented)
            .disabled(!routing.canEnable)

            if routing.mode == "manual" {
                Toggle("Turn off automatically", isOn: Binding(
                    get: { routing.expiry != nil },
                    set: { routing.expiry = $0 ? Date().addingTimeInterval(3600) : nil }
                ))

                if let expiry = routing.expiry {
                    DatePicker("Until", selection: Binding(
                        get: { routing.expiry ?? expiry }, set: { routing.expiry = $0 }
                    ), in: Date()...)
                }
            }

            Stepper(value: $routing.reserve, in: 0...100) {
                PCodeSettingLabel(
                    "Auto reserve: \(routing.reserve)%",
                    detail: "Auto delegates when the lead provider is over pace or reaches its reserve.")
            }

            LabeledContent {
                Menu("Set Worker Pair") {
                    Button("Neon 4 and Opus 5.5 (Default)") {
                        routing.models = PCodeImplementationRouting.preferredWorkers
                    }
                    Button("Hydrogen and Sonnet 5") {
                        routing.models = PCodeImplementationRouting.alternateWorkers
                    }
                }
                .fixedSize()
                .help("Replace the worker pool with this pair")
            } label: {
                PCodeSettingLabel(
                    "Worker pool",
                    detail: "Manual uses the first model. Auto picks the model with the most quota to spare; "
                        + "list order only breaks ties and ranks models without usage data.")
            }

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
        }
    }

    private func addModel() {
        guard canAdd else { return }
        routing.models.append(model)
        candidate = ""
    }
}

/// Standalone sheet wrapper for Subscription Quota Routing, presented from the Usage popover.
struct PCodeImplementationRoutingSettings: View {
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    @State private var choices: [String] = []

    var body: some View {
        Form {
            Section {
                PCodeSubscriptionRoutingControls(choices: choices)
            } header: {
                Text("Subscription Quota Routing")
            } footer: {
                Text(
                    "Optional cross-provider routing across your signed-in subscriptions. Off by default; "
                        + "turning it on routes across providers in the pool above.")
                    .settingsFooter()
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 480)
        .onAppear {
            choices = PCodeCatalogStore().catalog(workspace: NSHomeDirectory()).snapshot.models
                .filter(PCodeImplementationRouting.validModel)
        }
    }
}

/// Settings → Agents: global sub-agent defaults (`<config_dir>/agents.json`),
/// with optional Subscription Quota Routing and legacy Model Teams under Advanced.
struct PCodeAgentsSettingsPane: View {
    nonisolated static let tab = PCodeAgentSettings.settingsTab

    @ObservedObject private var store = PCodeAgentSettingsStore.shared
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    @ObservedObject private var profileStore = PCodeProfileStore.shared

    @State private var selectedModelKind: PCodeAgentWorkerModel.Kind = .same
    @State private var fixedModelDraft = ""
    @State private var tokenBudgetDraft = ""
    @State private var tokenBudgetError: String?
    @State private var allowedCandidate = ""
    @State private var modelChoices: [String] = []
    @State private var showSubscriptionRouting = false
    @State private var showLegacyTeams = false
    @State private var selectedTeamProfileID: UUID = PCodeProfile.defaultID

    private enum Field { case fixedModel, tokenBudget, allowedModel }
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

    private var trimmedFixedDraft: String {
        fixedModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isFixedDraftValid: Bool {
        PCodeAgentSettings.isValidWorkerModelSpec(trimmedFixedDraft, knownProviders: knownProviders)
    }

    private var fixedDraftNotice: (text: String, isError: Bool)? {
        guard !trimmedFixedDraft.isEmpty else { return nil }
        if trimmedFixedDraft.hasPrefix("team:") {
            return ("Model teams can't be used here. Pick a provider:model or chain:NAME.", true)
        }
        if !isFixedDraftValid {
            return (
                "Use provider:model (for example claude:claude-sonnet-5 or antigravity:gemini-4-neon) or chain:NAME without spaces.",
                true
            )
        }
        return nil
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

    private var workerModelKindBinding: Binding<PCodeAgentWorkerModel.Kind> {
        Binding(
            get: { selectedModelKind },
            set: { next in
                selectedModelKind = next
                switch next {
                case .same:
                    store.setModel(.same)
                case .auto:
                    // Never turns on Subscription Quota Routing implicitly;
                    // falls back to the session's model when routing is off.
                    store.setModel(.auto)
                case .fixed:
                    // Wait for an explicit model choice before saving so switching
                    // to Fixed never opts into another provider accidentally.
                    if case .fixed(let existing) = store.settings.model {
                        fixedModelDraft = existing
                    } else if isFixedDraftValid {
                        store.setModel(.fixed(trimmedFixedDraft), knownProviders: knownProviders)
                    }
                }
            }
        )
    }

    private var maxConcurrentBinding: Binding<Int> {
        Binding(
            get: { store.settings.maxConcurrent },
            set: { store.setMaxConcurrent($0) }
        )
    }

    var body: some View {
        Form {
            if let error = store.errorMessage {
                Section {
                    LabeledContent {
                        Button("Reload") {
                            store.reload()
                            syncDraftsFromStore(forceModelKind: true)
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

            subAgentsSection
            limitsSection
            allowedModelsSection
            subscriptionRoutingSection
            PCodeGUISandboxSettingsSection()
            legacyTeamsSection
            resetSection
        }
        .formStyle(.grouped)
        .onAppear {
            store.reload()
            profileStore.reload()
            selectedTeamProfileID = profileStore.profile(id: selectedTeamProfileID)?.id ?? PCodeProfile.defaultID
            loadModelChoices()
            syncDraftsFromStore(forceModelKind: true)
        }
        .onChange(of: store.settings) { old, next in
            let modelChanged = old.model != next.model || old.hasExplicitModel != next.hasExplicitModel
            syncDraftsFromStore(forceModelKind: modelChanged)
        }
        .onChange(of: routing.mode) { _, _ in
            if !store.settings.hasExplicitModel {
                selectedModelKind = routing.mode == "off" ? .same : .auto
            }
        }
        .onChange(of: focusedField) { old, _ in
            if old == .fixedModel { commitFixedModelDraft() }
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
            commitFixedModelDraft()
            commitTokenBudgetDraft()
        }
    }

    // MARK: - Sections

    /// What the selected worker-model choice does, or what is wrong with it.
    private var workerModelCaption: (text: String, color: Color) {
        switch selectedModelKind {
        case .same:
            return ("Workers run on the same model and provider as the active session.", .secondary)
        case .auto:
            if routing.mode == "off" {
                return (
                    "Uses Subscription Quota Routing when it's on, and the session's model otherwise. "
                        + "Routing is currently off.",
                    .secondary
                )
            }
            return (
                "Following Subscription Quota Routing (\(routing.summary)). Falls back to the session's model "
                    + "when no route applies.",
                .secondary
            )
        case .fixed:
            if let notice = fixedDraftNotice {
                return (notice.text, notice.isError ? .red : .secondary)
            }
            if store.settings.fixedModelOutsideAllowedList {
                return (
                    "This model isn't in Allowed Worker Models below and will be blocked until allowed.",
                    .orange
                )
            }
            if store.settings.model.fixedSpec == nil {
                return (
                    "Pick or enter a model to save. Workers stay on the session's model until a fixed model is applied.",
                    .secondary
                )
            }
            return (
                "Workers always use \(store.settings.model.displayLabel) unless overridden per session.",
                .secondary
            )
        }
    }

    private var subAgentsSection: some View {
        Section {
            Picker(selection: usageBinding) {
                ForEach(PCodeAgentUsageMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            } label: {
                PCodeSettingLabel("Usage", detail: store.settings.usage.summary)
            }
            .pickerStyle(.segmented)

            Picker(selection: workerModelKindBinding) {
                ForEach(PCodeAgentWorkerModel.Kind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            } label: {
                let caption = workerModelCaption
                PCodeSettingLabel("Worker model", detail: caption.text, detailColor: caption.color)
            }
            .pickerStyle(.segmented)

            if selectedModelKind == .auto && routing.mode == "off" {
                Button("Configure Subscription Quota Routing…") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showSubscriptionRouting = true
                    }
                }
                .buttonStyle(.link)
            }

            if selectedModelKind == .fixed {
                LabeledContent("Fixed model") {
                    HStack(spacing: 6) {
                        TextField(
                            "Fixed model", text: $fixedModelDraft,
                            prompt: Text("provider:model or chain:NAME"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 180, maxWidth: 280)
                            .focused($focusedField, equals: .fixedModel)
                            .onSubmit { commitFixedModelDraft() }

                        if !modelChoices.isEmpty {
                            Menu("Choose") {
                                ForEach(modelChoices, id: \.self) { choice in
                                    Button(choice) {
                                        fixedModelDraft = choice
                                        store.setModel(.fixed(choice), knownProviders: knownProviders)
                                    }
                                }
                            }
                            .fixedSize()
                        }

                        Button("Apply") { commitFixedModelDraft() }
                            .disabled(!isFixedDraftValid || store.settings.model.fixedSpec == trimmedFixedDraft)
                    }
                }
            }
        } header: {
            Text("Sub-Agents")
        } footer: {
            Text("Saved to agents.json. Override them per session with /agents.")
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

            LabeledContent {
                HStack(spacing: 4) {
                    TextField("Token budget", text: $tokenBudgetDraft, prompt: Text("Unlimited"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                        .focused($focusedField, equals: .tokenBudget)
                        .onSubmit { commitTokenBudgetDraft() }

                    Menu {
                        ForEach(Self.tokenBudgetPresets, id: \.tokens) { preset in
                            Button(preset.label) {
                                tokenBudgetError = nil
                                tokenBudgetDraft = PCodeAgentSettings.formatTokenBudget(preset.tokens)
                                store.setTokenBudget(preset.tokens)
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Choose a preset token budget")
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

    private var subscriptionRoutingSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showSubscriptionRouting) {
                if routing.mode != "off" && store.settings.blocksQuotaRouting {
                    LabeledContent {
                        Button("Use Automatic") {
                            selectedModelKind = .auto
                            store.setModel(.auto)
                        }
                    } label: {
                        Text(
                            "Worker model is pinned to \(store.settings.model.displayLabel) above. "
                                + "Switch it to Automatic to let sub-agents use quota routing.")
                            .settingsFooter(color: .orange)
                    }
                }

                PCodeSubscriptionRoutingControls(choices: routingEligibleChoices)
            } label: {
                LabeledContent("Subscription Quota Routing") {
                    Text(routing.mode == "off" ? "Off" : routing.mode.capitalized)
                        .foregroundStyle(routing.mode == "off" ? Color.secondary : Color.accentColor)
                }
            }
        } header: {
            Text("Advanced")
        } footer: {
            Text(
                "Optional cross-provider routing across your signed-in subscriptions. Off by default; "
                    + "workers only cross providers when you turn routing on here.")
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
        } footer: {
            Text(
                "Model Teams (team:NAME) are kept for existing setups. The sub-agent settings above "
                    + "replace them for new workflows.")
                .settingsFooter()
        }
    }

    private var resetSection: some View {
        Section {
            LabeledContent {
                Button("Reset Defaults") {
                    store.resetDefaults()
                    syncDraftsFromStore(forceModelKind: true)
                }
                .disabled(!store.settings.hasAnyExplicitSetting)
            } label: {
                PCodeSettingLabel(
                    "Reset agent settings",
                    detail: "Return every agent setting to its default.")
            }
        }
    }

    // MARK: - Actions & Sync

    private func syncDraftsFromStore(forceModelKind: Bool = false) {
        if forceModelKind {
            if store.settings.hasExplicitModel {
                selectedModelKind = store.settings.model.kind
                fixedModelDraft = store.settings.model.fixedSpec ?? ""
            } else {
                selectedModelKind = routing.mode == "off" ? .same : .auto
                fixedModelDraft = ""
            }
        } else if case .fixed(let spec) = store.settings.model {
            fixedModelDraft = spec
        }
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

    private func commitFixedModelDraft() {
        guard selectedModelKind == .fixed else { return }
        let trimmed = trimmedFixedDraft
        guard !trimmed.isEmpty, isFixedDraftValid else { return }
        fixedModelDraft = trimmed
        if store.settings.model.fixedSpec != trimmed {
            store.setModel(.fixed(trimmed), knownProviders: knownProviders)
        }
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
