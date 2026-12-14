import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Presents the native macOS Pcode Settings window (⌘,).
@MainActor
final class PCodeSettingsController: NSWindowController, NSWindowDelegate {
    static let shared = PCodeSettingsController()

    private init() {
        let hostingController = NSHostingController(rootView: PCodeSettingsView())
        hostingController.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Pcode Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.isRestorable = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.setContentSize(hostingController.view.fittingSize)
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(tab: String? = nil) {
        if let tab {
            UserDefaults.standard.set(PCodeAgentSettings.normalizedSettingsTab(tab), forKey: "PCodeSettingsTab")
        }
        PCodeProfileStore.shared.reload()
        PCodeAgentSettingsStore.shared.reload()
        guard let window else { return }
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hide() {
        window?.close()
    }

    // MARK: - First Responder

    @IBAction func close(_ sender: Any?) {
        window?.performClose(sender)
    }

    @IBAction func closeWindow(_ sender: Any?) {
        window?.performClose(sender)
    }

    @IBAction func increaseFontSize(_ sender: Any?) {
        PCodeTypography.shared.increaseSize()
    }

    @IBAction func decreaseFontSize(_ sender: Any?) {
        PCodeTypography.shared.decreaseSize()
    }

    @IBAction func resetFontSize(_ sender: Any?) {
        PCodeTypography.shared.resetSize()
    }

    override func cancelOperation(_ sender: Any?) {
        hide()
    }

    @objc func cancel(_ sender: Any?) {
        hide()
    }
}

/// Shared Subscription Quota Routing controls (`implementation-routing.json`),
/// used both inside Settings → Agents → Advanced and the Usage popover sheet.
struct PCodeSubscriptionRoutingControls: View {
    @ObservedObject private var routing = PCodeImplementationRouting.shared
    var choices: [String] = []
    @State private var candidate = ""

    private var model: String { candidate.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { PCodeImplementationRouting.validModel(model) && !routing.models.contains(model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Routing mode", selection: $routing.mode) {
                    Text("Off").tag("off")
                    Text("Manual").tag("manual")
                    Text("Auto").tag("auto")
                }
                .pickerStyle(.segmented)
                .disabled(!routing.canEnable)

                Text(routing.canEnable ? routing.summary : "Add a worker model below to enable quota routing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let error = routing.saveError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if routing.mode == "manual" {
                    Toggle("Turn off automatically", isOn: Binding(
                        get: { routing.expiry != nil },
                        set: { routing.expiry = $0 ? Date().addingTimeInterval(3600) : nil }
                    ))
                    .controlSize(.small)

                    if let expiry = routing.expiry {
                        DatePicker("Until", selection: Binding(
                            get: { routing.expiry ?? expiry }, set: { routing.expiry = $0 }
                        ), in: Date()...)
                        .controlSize(.small)
                    }
                }

                Stepper("Auto reserve: \(routing.reserve)%", value: $routing.reserve, in: 0...100)
                PCodeSectionFootnote("Auto delegates when the lead provider is over pace or reaches its reserve.")
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Worker pool")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Menu("Set worker pair") {
                        Button("Neon 4 and Opus 5.5 (Default)") {
                            routing.models = PCodeImplementationRouting.preferredWorkers
                        }
                        Button("Hydrogen and Sonnet 5") {
                            routing.models = PCodeImplementationRouting.alternateWorkers
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Replace the worker pool with this pair")
                }

                PCodeSectionFootnote(
                    "Manual uses the first model. Auto picks the model with the most quota to spare; list order only breaks ties and ranks models without usage data."
                )

                if !routing.models.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(routing.models.enumerated()), id: \.element) { index, item in
                            if index > 0 { Divider() }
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
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                        }
                    }
                    .background(PCodeSettingsListBackground())
                }

                HStack(spacing: 6) {
                    TextField("provider:model", text: $candidate)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit { addModel() }
                    if !choices.isEmpty {
                        Menu("Choose") {
                            ForEach(choices, id: \.self) { choice in
                                Button(choice) { candidate = choice; addModel() }
                                    .disabled(routing.models.contains(choice))
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                    Button("Add") { addModel() }
                        .controlSize(.small)
                        .disabled(!canAdd)
                }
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
            Section("Subscription quota routing") {
                PCodeSectionFootnote(
                    "Optional cross-provider routing across your signed-in subscriptions. Off by default; turning it on routes across providers in the pool below."
                )
                PCodeSubscriptionRoutingControls(choices: choices)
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
        VStack(spacing: 0) {
            Form {
                if let error = store.errorMessage {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button("Reload") {
                                    store.reload()
                                    syncDraftsFromStore(forceModelKind: true)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }

                subAgentsSection
                limitsSection
                allowedModelsSection
                advancedSection
            }
            .formStyle(.grouped)
            .frame(height: 540)

            Divider()

            HStack {
                Button("Reset Defaults") {
                    store.resetDefaults()
                    syncDraftsFromStore(forceModelKind: true)
                }
                .disabled(!store.settings.hasAnyExplicitSetting)

                Spacer()

                Text("Saved to agents.json · Override per session with /agents")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 560)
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

    private var subAgentsSection: some View {
        Section("Sub-Agents") {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Usage", selection: usageBinding) {
                    ForEach(PCodeAgentUsageMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                PCodeSectionFootnote(store.settings.usage.summary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Picker("Worker model", selection: workerModelKindBinding) {
                    ForEach(PCodeAgentWorkerModel.Kind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .pickerStyle(.segmented)

                switch selectedModelKind {
                case .same:
                    PCodeSectionFootnote(
                        "Sub-agent workers run on the same model and provider as the active session."
                    )
                case .auto:
                    if routing.mode == "off" {
                        VStack(alignment: .leading, spacing: 6) {
                            PCodeSectionFootnote(
                                "Uses Subscription Quota Routing when enabled, and falls back to the session's model otherwise. Cross-provider routing is currently off."
                            )
                            Button("Configure Subscription Quota Routing…") {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    showSubscriptionRouting = true
                                }
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                        }
                    } else {
                        PCodeSectionFootnote(
                            "Following Subscription Quota Routing (\(routing.summary)). Falls back to the session's model when no route applies."
                        )
                    }
                case .fixed:
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("provider:model or chain:NAME", text: $fixedModelDraft)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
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
                                .controlSize(.small)
                                .fixedSize()
                            }

                            Button("Apply") { commitFixedModelDraft() }
                                .controlSize(.small)
                                .disabled(!isFixedDraftValid || store.settings.model.fixedSpec == trimmedFixedDraft)
                        }

                        if let notice = fixedDraftNotice {
                            PCodeSectionFootnote(notice.text, color: notice.isError ? .red : .secondary)
                        } else if store.settings.fixedModelOutsideAllowedList {
                            PCodeSectionFootnote(
                                "This model isn't in Allowed Worker Models below and will be blocked until allowed.",
                                color: .orange
                            )
                        } else if store.settings.model.fixedSpec == nil {
                            PCodeSectionFootnote(
                                "Pick or enter a model to save. Workers stay on the session's model until a fixed model is applied."
                            )
                        } else {
                            PCodeSectionFootnote(
                                "Sub-agent workers always use \(store.settings.model.displayLabel) unless overridden per session."
                            )
                        }
                    }
                }
            }
        }
    }

    private var limitsSection: some View {
        Section("Limits") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Max concurrent workers")
                    Spacer()
                    Text(store.settings.maxConcurrent == 0 ? "Unlimited" : "\(store.settings.maxConcurrent)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Stepper(
                        "",
                        value: maxConcurrentBinding,
                        in: 0...max(16, store.settings.maxConcurrent)
                    )
                    .labelsHidden()
                }
                PCodeSectionFootnote(
                    "Maximum sub-agents running at once in a session. Set to 0 for unlimited (default: \(PCodeAgentSettings.defaultMaxConcurrent))."
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Token budget")
                    Spacer()
                    TextField("Unlimited", text: $tokenBudgetDraft)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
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
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 20, height: 20)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Choose a preset token budget")
                }

                if let tokenBudgetError {
                    PCodeSectionFootnote(tokenBudgetError, color: .red)
                } else {
                    PCodeSectionFootnote(
                        store.settings.tokenBudget > 0
                            ? "Caps sub-agent usage at \(PCodeAgentSettings.displayTokenBudget(store.settings.tokenBudget)) tokens (enter 0 or Unlimited to remove)."
                            : "Optional sub-agent token cap. Enter a count like 250k or 1.5M, or leave Unlimited (0)."
                    )
                }
            }
        }
    }

    private var allowedModelsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Allowed worker models")
                        .font(.callout.weight(.medium))
                    Text(
                        store.settings.isModelRestricted
                            ? "\(store.settings.allowedModels.count) allowed"
                            : "Unrestricted"
                    )
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(store.settings.isModelRestricted ? Color.accentColor : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(
                                store.settings.isModelRestricted
                                    ? Color.accentColor.opacity(0.12)
                                    : Color.primary.opacity(0.06)
                            )
                    )
                    Spacer()
                    if store.settings.isModelRestricted {
                        Button("Clear All") {
                            store.clearAllowedModels()
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }

                PCodeSectionFootnote(
                    "Optional hard restriction. When empty, sub-agents may use any available model. When set, workers are strictly limited to these exact specs."
                )

                if !store.settings.allowedModels.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(store.settings.allowedModels.enumerated()), id: \.element) { index, spec in
                            if index > 0 { Divider() }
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
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                        }
                    }
                    .background(PCodeSettingsListBackground())
                }

                HStack(spacing: 6) {
                    TextField("provider:model or chain:NAME", text: $allowedCandidate)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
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
                        .controlSize(.small)
                        .fixedSize()
                    }

                    Button("Add") { addAllowedModel() }
                        .controlSize(.small)
                        .disabled(!canAddAllowedModel)
                }

                if let notice = allowedCandidateNotice {
                    PCodeSectionFootnote(notice.text, color: notice.isError ? .red : .secondary)
                }
            }
        }
    }

    private var advancedSection: some View {
        Section("Advanced") {
            DisclosureGroup(isExpanded: $showSubscriptionRouting) {
                VStack(alignment: .leading, spacing: 10) {
                    PCodeSectionFootnote(
                        "Optional cross-provider routing across your signed-in subscriptions. Off by default — workers only cross providers when you explicitly enable routing here."
                    )

                    if routing.mode != "off" && store.settings.blocksQuotaRouting {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            PCodeSectionFootnote(
                                "Worker model is currently pinned to \(store.settings.model.displayLabel) above. Switch it to Automatic to let sub-agents use quota routing.",
                                color: .orange
                            )
                            Button("Use Automatic") {
                                selectedModelKind = .auto
                                store.setModel(.auto)
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                            .fixedSize()
                        }
                    }

                    PCodeSubscriptionRoutingControls(choices: routingEligibleChoices)
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 8) {
                    Text("Subscription Quota Routing")
                    Spacer()
                    Text(routing.mode == "off" ? "Off" : routing.mode.capitalized)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(routing.mode == "off" ? Color.secondary : Color.accentColor)
                }
            }

            DisclosureGroup(isExpanded: $showLegacyTeams) {
                VStack(alignment: .leading, spacing: 10) {
                    PCodeSectionFootnote(
                        "Legacy Model Teams (team:NAME) are kept for compatibility with existing setups. Sub-agent settings above replace them for new workflows."
                    )

                    if profileStore.profiles.count > 1 {
                        Picker("Profile", selection: $selectedTeamProfileID) {
                            ForEach(profileStore.profiles) { profile in
                                Text(profile.name).tag(profile.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    PCodeProfileTeamsSection(
                        store: profileStore,
                        profile: selectedTeamProfile,
                        compactHeader: true
                    )
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 8) {
                    Text("Legacy Model Teams")
                    Spacer()
                    Text(legacyTeamCount > 0 ? "Compatibility · \(legacyTeamCount)" : "Compatibility")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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

struct PCodeSettingsView: View {
    @ObservedObject var typography: PCodeTypography = .shared
    @ObservedObject var transcriptPrefs: PCodeTranscriptPreferences = .shared
    @ObservedObject var modelAccess: PCodeModelAccess = .shared
    @ObservedObject var keepAwake: PCodeKeepAwake = .shared

    @State private var monoFamilies: [String] = []
    @State private var allFamilies: [String] = []
    /// Prose Width while its slider is dragged. Each change re-lays out every transcript,
    /// so the drag applies once, on release.
    @State private var proseWidthDraft: Double?

    /// Installed families plus the explicit system-font (SF Pro) choice, since the
    /// default (`nil`) prose family is Avenir.
    private var proseFamilies: [String] {
        [PCodeTypography.systemProseFamily] + allFamilies
    }
    @State private var streamingPace: PCodeStreamingPaceMode = PCodeStreamingPaceMode.loadDefaultFromPreferences()
    @State private var sandboxDefaultOn: Bool = PCodeSandboxState.fromPreferences().defaultEnabled
    @State private var conductorModel: String = PCodeConductor.loadModel()
    @State private var conductorEffort: String = PCodeConductor.loadEffort()
    @State private var conductorProfileID: UUID = PCodeConductor.loadProfileID()
    @State private var conductorModelChoices: [String] = []
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @ObservedObject private var taskBoard = PCodeTaskBoardVisibility.shared

    /// The tab shown last, so Settings reopens where it was left.
    @AppStorage("PCodeSettingsTab") private var selectedTab = "general"

    var body: some View {
        TabView(selection: $selectedTab) {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            PCodeProfilesSettingsPane()
                .tabItem { Label("Profiles", systemImage: "person.crop.circle") }
                .tag("profiles")
            PCodeAgentsSettingsPane()
                .tabItem { Label("Agents", systemImage: "person.2") }
                .tag(PCodeAgentsSettingsPane.tab)
            PCodeBrowserSettingsPane(onManageProfiles: { selectedTab = "profiles" })
                .tabItem { Label("Browser", systemImage: "globe") }
                .tag("browser")
            PCodeNotificationSettingsPane()
                .tabItem { Label("Notifications", systemImage: "bell") }
                .tag(PCodeNotificationSettingsPane.tab)
            PCodeLSPSettingsPane()
                .tabItem { Label("Language Servers", systemImage: "curlybraces") }
                .tag(PCodeLSPSettingsPane.tab)
            PCodeAdvancedSettingsPane()
                .tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
                .tag(PCodeAdvancedSettingsPane.tab)
        }
        .padding(.top, 8)
        .onAppear {
            let normalized = PCodeAgentSettings.normalizedSettingsTab(selectedTab)
            if normalized != selectedTab { selectedTab = normalized }
        }
        .onChange(of: selectedTab) { _, next in
            let normalized = PCodeAgentSettings.normalizedSettingsTab(next)
            if normalized != next { selectedTab = normalized }
        }
    }

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    previewCard

                    VStack(alignment: .leading, spacing: 12) {
                settingRow("Style") {
                    Picker("", selection: $typography.style) {
                        ForEach(PCodeTypography.Style.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }

                settingRow("Code Font") {
                    PCodeFontFamilyPicker(
                        selection: $typography.codeFamily,
                        defaultLabel: typography.isCodeFamilyAvailable
                            ? "JetBrains Mono (Bundled)"
                            : "System Monospaced",
                        defaultFamily: typography.isCodeFamilyAvailable
                            ? PCodeTypography.defaultCodeFamily : nil,
                        primaryFamilies: monoFamilies,
                        allFamilies: allFamilies,
                        supportsMonospaceFilter: true
                    )
                }

                settingRow("Prose Font") {
                    VStack(alignment: .leading, spacing: 4) {
                        PCodeFontFamilyPicker(
                            selection: $typography.proseFamily,
                            defaultLabel: "\(PCodeTypography.defaultProseFamily) (Default)",
                            defaultFamily: PCodeTypography.defaultProseFamily,
                            primaryFamilies: proseFamilies,
                            allFamilies: proseFamilies,
                            supportsMonospaceFilter: false
                        )
                        .disabled(typography.style == .mono)
                        .opacity(typography.style == .mono ? 0.5 : 1)

                        if typography.style == .mono {
                            Text("Uses Code Font everywhere while in Mono style.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                settingRow("Weight") {
                    Picker("", selection: $typography.weight) {
                        ForEach(PCodeTypography.Weight.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }

                settingRow("Size") {
                    HStack(spacing: 10) {
                        Slider(
                            value: $typography.size,
                            in: PCodeTypography.minSize...PCodeTypography.maxSize,
                            step: 1
                        )
                        .frame(maxWidth: 180)

                        Text("\(Int(typography.size.rounded())) pt")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)

                        Text("⌘+ / ⌘- / ⌘0")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                settingRow("Prose Width") {
                    HStack(spacing: 10) {
                        Slider(
                            value: proseWidthBinding,
                            in: PCodeTypography.minProseWidth...PCodeTypography.maxProseWidth,
                            step: 2,
                            onEditingChanged: { editing in
                                if editing {
                                    proseWidthDraft = typography.proseWidth
                                } else if let draft = proseWidthDraft {
                                    proseWidthDraft = nil
                                    typography.proseWidth = draft
                                }
                            }
                        )
                        .frame(maxWidth: 180)

                        Text("\(Int(proseWidthBinding.wrappedValue.rounded())) ch")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)

                        Text("characters per line")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                Divider()
                    .padding(.vertical, 2)

                settingRow("Light Theme") {
                    PCodeThemePicker(selection: $typography.lightTheme, appearance: .light)
                }

                settingRow("Dark Theme") {
                    VStack(alignment: .leading, spacing: 4) {
                        PCodeThemePicker(selection: $typography.darkTheme, appearance: .dark)
                        Text("Pcode only; your Ghostty terminal keeps its own theme.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()
                    .padding(.vertical, 2)

                settingRow("Prompt Style") {
                    Picker("", selection: $transcriptPrefs.promptStyle) {
                        ForEach(PCodePromptStyle.cycleOrder) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }

                settingRow("Tool Groups") {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Fold consecutive tool calls into one row", isOn: $transcriptPrefs.groupTools)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        Toggle("Cross-fade the summary as a call folds in", isOn: $transcriptPrefs.foldSummaryFade)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(!transcriptPrefs.groupTools)
                    }
                }

                settingRow("Notes") {
                    Toggle("Dim and fold notes between tool calls", isOn: $transcriptPrefs.demoteNotes)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                settingRow("Streaming") {
                    revealSettings
                }

                Divider()
                    .padding(.vertical, 2)

                settingRow("Sandbox") {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(
                            "Sandbox new sessions by default",
                            isOn: Binding(
                                get: { sandboxDefaultOn },
                                set: { newValue in
                                    sandboxDefaultOn = newValue
                                    PCodePreferences.set("sandbox", value: newValue ? "on" : "off")
                                }
                            )
                        )
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        Text("Limits writes to the repo, caches & temp and hides credential files. Toggleable per session in the composer toolbar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                settingRow("Model Access") {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("", selection: $modelAccess.mode) {
                            ForEach(PCodeModelAccess.Mode.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                        Text(modelAccessCaption)
                            .font(.caption)
                            .foregroundStyle(modelAccess.problem == nil ? Color.secondary : Color.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                settingRow("Keep Awake") {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("", selection: $keepAwake.mode) {
                            ForEach(PCodeKeepAwake.Mode.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()

                        Toggle("Only while plugged in", isOn: $keepAwake.onlyOnACPower)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(keepAwake.mode == .off)
                            .opacity(keepAwake.mode == .off ? 0.5 : 1)

                        Text(keepAwake.statusCaption)
                            .font(.caption)
                            .foregroundStyle(keepAwake.problem == nil ? Color.secondary : Color.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()
                    .padding(.vertical, 2)

                settingRow("Conductor") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            TextField(
                                "Default session model (e.g. antigravity:gemini-4-neon)",
                                text: $conductorModel
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                            .onSubmit { saveConductorModel(conductorModel) }

                            if !conductorModelChoices.isEmpty {
                                Menu {
                                    Button("Use default session model") {
                                        conductorModel = ""
                                        saveConductorModel("")
                                    }
                                    Divider()
                                    ForEach(conductorModelChoices, id: \.self) { choice in
                                        Button(choice) {
                                            conductorModel = choice
                                            saveConductorModel(choice)
                                        }
                                    }
                                } label: {
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 22, height: 22)
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help("Pick a Conductor model")
                            }
                        }

                        Picker("Effort", selection: $conductorEffort) {
                            Text("Default").tag("default")
                            Text("Low").tag("low")
                            Text("Medium").tag("medium")
                            Text("High").tag("high")
                            Text("XHigh").tag("xhigh")
                        }
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .fixedSize()
                        .onChange(of: conductorEffort) { _, next in
                            PCodeConductor.saveEffort(next)
                            PCodeWorkspaceController.existing?.workspace.applyConductorDefaults(effort: next)
                        }

                        if profileStore.profiles.count > 1 {
                            Picker("Profile", selection: $conductorProfileID) {
                                ForEach(profileStore.profiles) { profile in
                                    Text(profile.name).tag(profile.id)
                                }
                            }
                            .pickerStyle(.menu)
                            .controlSize(.small)
                            .fixedSize()
                            .onChange(of: conductorProfileID) { _, next in
                                PCodeConductor.saveProfileID(next)
                                conductorModelChoices = PCodeCatalogStore().catalog(
                                    workspace: PCodeConductor.directoryPath(profileID: next)
                                ).snapshot.models.filter { !$0.hasPrefix("team:") }
                                PCodeWorkspaceController.existing?.workspace.setConductorProfile(next)
                            }
                        }

                        Text(
                            "Global Conductor (⌥⌘K): \(PCodeConductor.shortSummary). "
                                + "It keeps its own model and effort, independent of project sessions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                settingRow("Task Board") {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(
                            "Show the Task Board",
                            isOn: Binding(get: { taskBoard.enabled }, set: { taskBoard.set($0) })
                        )
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        Text("The board (⌥⌘B), its sidebar Backlog section and /todo. Same as `pcode config set task_board on|off`.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                    }
                }
                .padding(20)
            }
            .frame(height: 620)

            Divider()

            HStack {
                Button("Reset to Defaults") {
                    typography.reset()
                }
                .disabled(isAtDefaults)

                Spacer()

                Button("Open Ghostty Config…") {
                    if let delegate = NSApp.delegate as? AppDelegate {
                        delegate.ghostty.openConfig()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 480)
        .onAppear {
            keepAwake.start()
            keepAwake.refreshPowerSource()
            sandboxDefaultOn = PCodeSandboxState.fromPreferences().defaultEnabled
            streamingPace = PCodeStreamingPaceMode.loadDefaultFromPreferences()
            conductorModel = PCodeConductor.loadModel()
            conductorEffort = PCodeConductor.loadEffort()
            profileStore.reload()
            let loadedProfile = PCodeConductor.loadProfileID()
            conductorProfileID = profileStore.profile(id: loadedProfile)?.id ?? PCodeProfile.defaultID
            conductorModelChoices = PCodeCatalogStore().catalog(
                workspace: PCodeConductor.directoryPath(profileID: conductorProfileID)
            ).snapshot.models.filter { !$0.hasPrefix("team:") }
            taskBoard.reload()
            if allFamilies.isEmpty {
                let discovered = PCodeTypography.discoverSystemFontFamilies()
                allFamilies = discovered.all
                monoFamilies = discovered.monospace
            }
        }
    }

    private func saveConductorModel(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        conductorModel = trimmed
        PCodeConductor.saveModel(trimmed)
        if !trimmed.isEmpty {
            PCodeWorkspaceController.existing?.workspace.applyConductorDefaults(model: trimmed)
        }
    }

    private var modelAccessCaption: String {
        if let problem = modelAccess.problem { return problem }
        switch modelAccess.mode {
        case .off:
            return "Lets models in pcode sessions see this app's windows, without Screen Recording permission."
        case .view:
            return "Models can snapshot Pcode's windows and read their layout and terminal text."
        case .full:
            return "Models can also type, click and choose menu items in this app. For debugging Pcode."
        }
    }

    /// Writes to the draft mid-drag, and straight through otherwise (keyboard, VoiceOver).
    private var proseWidthBinding: Binding<Double> {
        Binding(
            get: { proseWidthDraft ?? typography.proseWidth },
            set: { value in
                if proseWidthDraft != nil {
                    proseWidthDraft = value
                } else {
                    typography.proseWidth = value
                }
            })
    }

    private var isAtDefaults: Bool {
        typography.style == .sansAndMono
            && typography.size == PCodeTypography.defaultSize
            && typography.weight == .medium
            && typography.proseFamily == nil
            && typography.codeFamily == nil
            && typography.proseWidth == PCodeTypography.defaultProseWidth
            && typography.lightTheme == nil
            && typography.darkTheme == nil
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Applies to scrollback, popups, and editor")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 6) {
                (Text("Updated ")
                    .font(typography.proseFont())
                    + Text("PCodeTypography")
                    .font(typography.codeFont(scale: typography.inlineCodeScale))
                    + Text(" to keep scrollback and popups consistent.")
                    .font(typography.proseFont()))
                    .lineLimit(2)

                Text("let font = typography.codeNSFont(scale: 0.92)")
                    .font(typography.codeFont(scale: typography.codeBlockScale))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )
        }
    }

    /// Streaming pace plus the reveal-edge effects, which only draw on prose in Typed pace.
    private var revealSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("", selection: Binding(
                get: { streamingPace },
                set: { next in
                    streamingPace = next
                    PCodePreferences.set("paced_scrollback", value: next.rawValue)
                }
            )) {
                Text("Rows").tag(PCodeStreamingPaceMode.rows)
                Text("Typed").tag(PCodeStreamingPaceMode.typed)
                Text("Off").tag(PCodeStreamingPaceMode.off)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()

            let effectsEnabled = streamingPace != .off
            let anyEffect = transcriptPrefs.revealBlurRise || transcriptPrefs.revealEdgeTint
            Toggle("Blur and rise", isOn: $transcriptPrefs.revealBlurRise)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!effectsEnabled)
            Toggle("Accent tint", isOn: $transcriptPrefs.revealEdgeTint)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!effectsEnabled)
            Toggle("Also on diffs, code and tool output", isOn: $transcriptPrefs.revealEffectOnBlocks)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!effectsEnabled || !anyEffect)

            if effectsEnabled && anyEffect {
                revealSliders
            }

            HStack(spacing: 8) {
                Text(revealCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Preview…") {
                    PCodeRevealPlaygroundWindow.shared.show()
                }
                .controlSize(.small)
                .help(PCodeRevealPlaygroundMenu.title)
            }
        }
    }

    /// Tuning for whichever effects are on; changes reach open transcripts immediately.
    private var revealSliders: some View {
        VStack(alignment: .leading, spacing: 4) {
            revealSlider("Edge width", \.featherWidth, PCodeRevealEffectParams.featherWidthRange, step: 4) {
                "\(Int($0)) pt"
            }
            if transcriptPrefs.revealBlurRise {
                revealSlider("Blur", \.blurRadius, PCodeRevealEffectParams.blurRadiusRange, step: 0.5) {
                    String(format: "%.1f pt", $0)
                }
                revealSlider("Rise", \.rise, PCodeRevealEffectParams.riseRange, step: 0.5) {
                    String(format: "%+.1f pt", $0)
                }
            }
            if transcriptPrefs.revealEdgeTint {
                revealSlider("Tint", \.tintStrength, PCodeRevealEffectParams.tintStrengthRange, step: 0.05) {
                    "\(Int(($0 * 100).rounded()))%"
                }
            }
            Button("Reset Sliders") { transcriptPrefs.revealParams = PCodeRevealEffectParams() }
                .controlSize(.small)
                .disabled(transcriptPrefs.revealParams == PCodeRevealEffectParams())
        }
        .padding(.leading, 2)
        .padding(.vertical, 2)
    }

    private func revealSlider(
        _ label: String,
        _ key: WritableKeyPath<PCodeRevealEffectParams, CGFloat>,
        _ range: ClosedRange<CGFloat>,
        step: CGFloat,
        format: @escaping (CGFloat) -> String
    ) -> some View {
        let value = transcriptPrefs.revealParams[keyPath: key]
        return HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 66, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(transcriptPrefs.revealParams[keyPath: key]) },
                    // Snap here rather than with `step:`, which draws a tick mark per step.
                    // Snapping back onto the default lands on it exactly (0.85 isn't 17 × 0.05 in binary).
                    set: {
                        let snapped = (CGFloat($0) / step).rounded() * step
                        let base = PCodeRevealEffectParams()[keyPath: key]
                        transcriptPrefs.revealParams[keyPath: key] = abs(snapped - base) < 0.001 ? base : snapped
                    }),
                in: Double(range.lowerBound)...Double(range.upperBound))
                .controlSize(.small)
                .frame(maxWidth: 160)
            Text(format(value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(value == PCodeRevealEffectParams()[keyPath: key] ? .secondary : .primary)
                .frame(width: 48, alignment: .trailing)
        }
    }

    private var revealCaption: String {
        switch streamingPace {
        case .off:
            return "Blocks appear at once, so there is nothing to animate. Pace changes apply to sessions opened afterwards."
        case .typed:
            return "Prose sharpens and lifts into place, or glows in your accent colour, as it types out. Turn both on to combine them."
        case .rows:
            return "Rows rolls whole blocks in, so the effects show only with “Also on diffs” on. Typed adds them to prose as it types out."
        }
    }

    private func settingRow<Content: View>(
        _ label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        PCodeSettingRow(label: label, content: content)
    }
}

/// Menu of Ghostty themes for one appearance: the user's config, featured themes, then
/// every other bundled theme classified as that appearance.
struct PCodeThemePicker: View {
    @Binding var selection: String?
    let appearance: PCodeTheme.Appearance

    var body: some View {
        let options = PCodeTheme.pickerOptions(for: appearance, themes: PCodeTheme.bundledThemes)
        Picker("", selection: $selection) {
            Text("Ghostty Config (default)").tag(String?.none)
            Divider()
            ForEach(options.featured, id: \.self) { Text($0).tag(String?.some($0)) }
            Divider()
            ForEach(options.others, id: \.self) { Text($0).tag(String?.some($0)) }
            // Keep a stored choice selectable even if it's no longer bundled.
            if let selection, !options.featured.contains(selection),
               !options.others.contains(selection)
            {
                Divider()
                Text(selection).tag(String?.some(selection))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }
}

/// A right-aligned label and its control, as every settings tab lays them out.
struct PCodeSettingRow<Content: View>: View {
    let label: String
    let content: Content

    init(label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .trailing)
            content
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Profiles

/// Unified profiles: folders, AI provider logins, and browser data stores (`PCodeProfileStore`).
private struct PCodeProfilesSettingsPane: View {
    @ObservedObject var store: PCodeProfileStore = .shared

    @State private var selectedID: UUID = PCodeProfile.defaultID
    @State private var nameDraft = ""
    @State private var pendingDelete: PCodeProfile?
    @State private var pendingClearHistory: PCodeProfile?
    @State private var antigravityCodeDraft = ""

    private var selectedProfile: PCodeProfile {
        store.profile(id: selectedID) ?? store.profiles.first ?? .defaultProfile
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            profileList
                .frame(width: 165)

            Divider()

            profileDetail
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 620, height: 500)
        .onAppear {
            store.reload()
            syncSelection(to: selectedProfile)
            refreshStatus(for: selectedProfile.id)
        }
        .onChange(of: selectedID) { newID in
            if let profile = store.profile(id: newID) {
                nameDraft = profile.name
                antigravityCodeDraft = ""
                store.clearSignInError()
                refreshStatus(for: profile.id)
            }
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.name ?? "")”?",
            isPresented: isPresent($pendingDelete),
            presenting: pendingDelete
        ) { profile in
            Button("Delete Profile", role: .destructive) {
                store.deleteProfile(profile.id)
                selectedID = PCodeProfile.defaultID
                syncSelection(to: selectedProfile)
            }
        } message: { _ in
            Text("Its stored AI logins, MCP sign-ins, browser cookies, site data and browsing history are deleted.")
        }
        .confirmationDialog(
            "Clear browsing history for “\(pendingClearHistory?.name ?? "")”?",
            isPresented: isPresent($pendingClearHistory),
            presenting: pendingClearHistory
        ) { profile in
            Button("Clear History", role: .destructive) {
                PCodeBrowserHistory.shared.clear(profileID: profile.id)
            }
        } message: { _ in
            Text("Address bar suggestions start over. Cookies and logins are kept.")
        }
    }

    private var profileList: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(store.profiles) { profile in
                        let isSelected = profile.id == selectedProfile.id
                        Button {
                            selectedID = profile.id
                        } label: {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 4)
                                if profile.isDefault {
                                    Text("Default")
                                        .font(.caption2)
                                        .foregroundStyle(isSelected ? Color.primary.opacity(0.75) : Color.secondary)
                                } else if !profile.directories.isEmpty {
                                    Text("\(profile.directories.count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(isSelected ? Color.primary.opacity(0.75) : Color.secondary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
            }

            Divider()

            HStack(spacing: 4) {
                Button {
                    let created = store.addProfile(name: "")
                    selectedID = created.id
                    nameDraft = created.name
                    refreshStatus(for: created.id)
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .help("Add profile")

                Button {
                    if !selectedProfile.isDefault {
                        pendingDelete = selectedProfile
                    }
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .disabled(selectedProfile.isDefault)
                .help("Delete selected profile")

                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private var profileDetail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Name
                HStack(spacing: 8) {
                    Text("Name")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .trailing)
                    TextField("Profile name", text: $nameDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitName() }
                    if nameDraft.trimmingCharacters(in: .whitespacesAndNewlines) != selectedProfile.name,
                       !nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        Button("Save") { commitName() }
                            .controlSize(.small)
                    }
                }

                Divider()

                // Folders
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Folders")
                            .font(.callout.weight(.semibold))
                        Spacer()
                        if !selectedProfile.isDefault {
                            Button("Add Folder…") {
                                pickFolder(for: selectedProfile.id)
                            }
                            .controlSize(.small)
                        }
                    }

                    if selectedProfile.isDefault {
                        Text("Used for projects that don't match any other profile's folders or overrides.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if selectedProfile.directories.isEmpty {
                        Text("No folders attached. Add a root directory (e.g. ~/work) so repos inside it automatically use this profile.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(selectedProfile.directories.enumerated()), id: \.element) { idx, dir in
                                if idx > 0 { Divider() }
                                HStack(spacing: 8) {
                                    Image(systemName: "folder")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(dir)
                                        .font(.callout.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Button {
                                        store.removeDirectory(dir, from: selectedProfile.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove folder")
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                            }
                        }
                        .background(listBackground)
                        Text("Deepest matching folder wins. Per-project overrides can be set from a project's right-click menu.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                // AI Logins
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("AI Logins")
                            .font(.callout.weight(.semibold))
                        Spacer()
                        if store.loadingStatusProfiles.contains(selectedProfile.id) {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button {
                                store.refreshAuthStatus(for: selectedProfile.id)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .help("Refresh login status")
                        }
                    }

                    VStack(spacing: 0) {
                        ForEach(Array(PCodeProfileStore.orderedAuthProviders.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 { Divider() }
                            providerLoginRow(providerID: item.id, label: item.label)
                        }
                    }
                    .background(listBackground)

                    if store.pendingAntigravityCode, store.activeSignIn?.profileID == selectedProfile.id {
                        HStack(spacing: 6) {
                            TextField("Paste authorization code or callback URL", text: $antigravityCodeDraft)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .onSubmit { submitAntigravityCode() }
                            Button("Submit") { submitAntigravityCode() }
                                .controlSize(.small)
                                .disabled(antigravityCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }

                    if let msg = store.signInMessage, store.activeSignIn?.profileID == selectedProfile.id {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if let err = store.signInError, store.signInErrorProfileID == selectedProfile.id {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }

                Divider()

                PCodeProfileFallbacksSection(store: store, profile: selectedProfile)

                Divider()

                PCodeProfileMCPSection(store: store, profile: selectedProfile)

                Divider()

                PCodeProfileEnvSection(store: store, profile: selectedProfile)

                Divider()

                // Browser
                VStack(alignment: .leading, spacing: 8) {
                    Text("Browser")
                        .font(.callout.weight(.semibold))

                    Toggle(
                        "Allow agent to control this profile's browser tabs",
                        isOn: Binding(
                            get: { store.profile(id: selectedProfile.id)?.allowAgent ?? true },
                            set: { store.setAllowAgent($0, forProfile: selectedProfile.id) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    HStack {
                        Button("Clear Browsing History…") {
                            pendingClearHistory = selectedProfile
                        }
                        .controlSize(.small)
                        Spacer()
                    }

                    Text("Each profile keeps its own cookies, logins and history, and is used by default for new browser tabs in matching projects.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
        }
    }

    private func providerLoginRow(providerID: String, label: String) -> some View {
        let status = store.authStatusByProfile[selectedProfile.id]?[providerID]
        let isSigningInThis = store.activeSignIn?.profileID == selectedProfile.id
            && store.activeSignIn?.provider == providerID
        let isAnySigningIn = store.activeSignIn != nil

        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.callout)
                Text(status?.detail ?? (store.loadingStatusProfiles.contains(selectedProfile.id) ? "Checking…" : "Unknown"))
                    .font(.caption)
                    .foregroundStyle(status?.signedIn == true ? .secondary : .tertiary)
            }
            Spacer(minLength: 8)
            if isSigningInThis {
                ProgressView()
                    .controlSize(.small)
                Button("Cancel") {
                    antigravityCodeDraft = ""
                    store.cancelSignIn()
                }
                .controlSize(.small)
            } else {
                if status?.canSignOut == true {
                    Button("Sign Out") {
                        store.signOut(provider: providerID, profileID: selectedProfile.id)
                    }
                    .controlSize(.small)
                    .disabled(isAnySigningIn)
                }
                Button(status?.signedIn == true ? "Re-authenticate" : "Sign In") {
                    store.signIn(provider: providerID, profileID: selectedProfile.id)
                }
                .controlSize(.small)
                .disabled(isAnySigningIn)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func refreshStatus(for profileID: UUID) {
        store.refreshAuthStatus(for: profileID)
        store.refreshFallbackCatalog(for: profileID)
        store.refreshMCPStatus(for: profileID)
        store.refreshEnvVars(for: profileID)
    }

    private func syncSelection(to profile: PCodeProfile) {
        selectedID = profile.id
        nameDraft = profile.name
    }

    private func commitName() {
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            nameDraft = selectedProfile.name
        } else {
            store.renameProfile(selectedProfile.id, to: trimmed)
        }
    }

    private func submitAntigravityCode() {
        store.submitAntigravityCode(antigravityCodeDraft)
        antigravityCodeDraft = ""
    }

    private func pickFolder(for profileID: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Attach Folder"
        panel.message = "Repos inside this folder will automatically use this profile."
        if panel.runModal() == .OK, let url = panel.url {
            store.addDirectory(url.path, to: profileID)
        }
    }

    private var listBackground: some View {
        PCodeSettingsListBackground()
    }

    private func isPresent<T>(_ binding: Binding<T?>) -> Binding<Bool> {
        optionalPresence(binding)
    }
}

/// The rounded box settings lists sit in.
private struct PCodeSettingsListBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.035))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
            )
    }
}

/// `true` while `binding` holds a value; setting `false` clears it (for dialogs and sheets).
private func optionalPresence<T>(_ binding: Binding<T?>) -> Binding<Bool> {
    Binding(
        get: { binding.wrappedValue != nil },
        set: { if !$0 { binding.wrappedValue = nil } }
    )
}

/// A section title with a refresh button that becomes a spinner while loading.
private struct PCodeSectionHeader: View {
    let title: String
    let isLoading: Bool
    let refreshHelp: String
    let refresh: () -> Void

    var body: some View {
        HStack {
            Text(title)
                .font(.callout.weight(.semibold))
            Spacer()
            if isLoading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button(action: refresh) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(refreshHelp)
            }
        }
    }
}

struct PCodeSectionFootnote: View {
    let text: String
    var color: Color = .secondary

    init(_ text: String, color: Color = .secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: Profiles > Rate-Limit Backups

/// Per-profile ordered backup models or `/chain`s used automatically when a turn
/// hits a rate limit or quota error.
private struct PCodeProfileFallbacksSection: View {
    @ObservedObject var store: PCodeProfileStore
    let profile: PCodeProfile

    @State private var showingAdd = false

    private var catalog: PCodeFallbackCatalog? { store.fallbackCatalogByProfile[profile.id] }
    private var isLoading: Bool { store.loadingFallbackCatalogProfiles.contains(profile.id) }
    private var entries: [String] { store.profile(id: profile.id)?.fallbackModels ?? profile.fallbackModels }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PCodeSectionHeader(
                title: "Rate-Limit Backups",
                isLoading: isLoading,
                refreshHelp: "Refresh backups and available models",
                refresh: {
                    store.reload()
                    store.refreshFallbackCatalog(for: profile.id)
                }
            )

            if !entries.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element) { idx, spec in
                        if idx > 0 { Divider() }
                        backupRow(spec: spec, index: idx, count: entries.count)
                    }
                }
                .background(PCodeSettingsListBackground())
            } else {
                PCodeSectionFootnote(
                    "No backup models configured. Add one or more models or /chains to use automatically when rate limited."
                )
            }

            HStack {
                Button("Add Backup…") {
                    if catalog == nil, !isLoading {
                        store.refreshFallbackCatalog(for: profile.id)
                    }
                    showingAdd = true
                }
                .controlSize(.small)
                Spacer()
            }

            if let err = store.fallbackCatalogErrorByProfile[profile.id] {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }

            PCodeSectionFootnote(
                "When a turn hits a rate limit or quota error, pcode automatically tries these in order, skipping the model that just failed. Add multiple so another backup is available if you're already using the first."
            )
        }
        .sheet(isPresented: $showingAdd) {
            PCodeAddFallbackSheet(store: store, profileID: profile.id)
        }
    }

    private func backupRow(spec: String, index: Int, count: Int) -> some View {
        let display = PCodeProfileStore.formatFallbackDisplay(spec, catalog: catalog)
        return HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 14, alignment: .trailing)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if display.isChain {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(display.title)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !display.subtitle.isEmpty {
                    Text(display.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .help(spec)

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                Button {
                    store.moveFallbackModel(at: index, by: -1, in: profile.id)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption2)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help("Move up")
                .accessibilityLabel("Move \(spec) up")

                Button {
                    store.moveFallbackModel(at: index, by: 1, in: profile.id)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .disabled(index >= count - 1)
                .help("Move down")
                .accessibilityLabel("Move \(spec) down")
            }

            Button {
                store.removeFallbackModel(spec, from: profile.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Remove backup")
            .accessibilityLabel("Remove \(spec)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// Searchable list of a profile's available models and `/chain`s, plus a field
/// for typing any valid spec. Shared by the backup sheet and the team sheet.
/// `team:` specs are never listed or accepted.
private struct PCodeModelSpecPicker: View {
    @ObservedObject var store: PCodeProfileStore
    let profileID: UUID
    @Binding var query: String
    /// Label on the button that takes the typed spec, and on unchosen rows.
    let actionTitle: String
    /// Label on rows already chosen.
    let chosenTitle: String
    let isChosen: (String) -> Bool
    /// A non-error note that also blocks taking the typed spec (for example a duplicate).
    var blockedNotice: (String) -> String? = { _ in nil }
    let onPick: (String) -> Void
    var listHeight: CGFloat = 240

    private var catalog: PCodeFallbackCatalog? { store.fallbackCatalogByProfile[profileID] }
    private var isLoading: Bool { store.loadingFallbackCatalogProfiles.contains(profileID) }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var knownProviders: Set<String> {
        if let providers = catalog?.providers {
            return PCodeProfileStore.knownProviderNames.union(providers.keys)
        }
        return PCodeProfileStore.knownProviderNames
    }

    private var canTakeCustom: Bool {
        PCodeProfileStore.isValidFallbackSpec(trimmedQuery, knownProviders: knownProviders)
            && blockedNotice(trimmedQuery) == nil
    }

    private var customNotice: (text: String, isError: Bool)? {
        guard !trimmedQuery.isEmpty else { return nil }
        if let note = blockedNotice(trimmedQuery) {
            return (note, false)
        }
        if trimmedQuery.hasPrefix("team:") {
            return ("A team can't be used here. Pick a model or chain:NAME.", true)
        }
        if trimmedQuery.contains(":"),
           !PCodeProfileStore.isValidFallbackSpec(trimmedQuery, knownProviders: knownProviders)
        {
            return (
                "Use a known provider:model (for example claude:claude-opus-4-6, antigravity:gemini-4-neon, or openai-codex:gpt-5.4) or chain:NAME without spaces.",
                true
            )
        }
        return nil
    }

    private var filteredChains: [PCodeFallbackChainInfo] {
        let all = catalog?.chains ?? []
        guard !trimmedQuery.isEmpty else { return all }
        let needle = trimmedQuery.lowercased()
        return all.filter { chain in
            chain.spec.lowercased().contains(needle)
                || chain.name.lowercased().contains(needle)
                || chain.members.joined(separator: " ").lowercased().contains(needle)
        }
    }

    private var filteredModels: [String] {
        let all = (catalog?.models ?? []).filter { !$0.hasPrefix("team:") }
        guard !trimmedQuery.isEmpty else { return all }
        let needle = trimmedQuery.lowercased()
        let providers = catalog?.providers ?? PCodeProfileStore.fallbackProviderLabels
        return all.filter { spec in
            if spec.lowercased().contains(needle) { return true }
            let provider = spec.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            if let label = providers[provider], label.lowercased().contains(needle) {
                return true
            }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                TextField("Search models or /chains, or type provider:model", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { takeCustomIfValid() }
                Button(actionTitle) { takeCustomIfValid() }
                    .disabled(!canTakeCustom)
                    .help("Use typed model or chain spec")
            }

            if let notice = customNotice {
                PCodeSectionFootnote(notice.text, color: notice.isError ? .red : .secondary)
            }

            if let err = store.fallbackCatalogErrorByProfile[profileID], catalog != nil {
                HStack(spacing: 6) {
                    PCodeSectionFootnote(err, color: .red)
                    Spacer(minLength: 4)
                    Button("Retry") { store.refreshFallbackCatalog(for: profileID) }
                        .controlSize(.mini)
                        .disabled(isLoading)
                }
            }

            Group {
                if isLoading, catalog == nil {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading models for this profile…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: listHeight - 20)
                } else if let err = store.fallbackCatalogErrorByProfile[profileID], catalog == nil {
                    VStack(spacing: 8) {
                        Text("Could not load available models")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                        Button("Retry") { store.refreshFallbackCatalog(for: profileID) }
                            .controlSize(.small)
                            .disabled(isLoading)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, minHeight: listHeight - 20)
                } else if filteredChains.isEmpty, filteredModels.isEmpty {
                    VStack(spacing: 6) {
                        Text(trimmedQuery.isEmpty ? "No active models found for this profile." : "No matching models or chains.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text("You can type any provider:model (for example claude:claude-opus-4-6, antigravity:gemini-4-neon, or openai-codex:gpt-5.4) or chain:NAME above.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, minHeight: listHeight - 20)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if !filteredChains.isEmpty {
                                sectionLabel("Fallback Chains")
                                ForEach(Array(filteredChains.enumerated()), id: \.element.id) { idx, chain in
                                    if idx > 0 { Divider() }
                                    pickerRow(
                                        spec: chain.spec,
                                        title: chain.spec,
                                        subtitle: chain.members.joined(separator: " → "),
                                        isChain: true
                                    )
                                }
                            }
                            if !filteredModels.isEmpty {
                                if !filteredChains.isEmpty { Divider() }
                                sectionLabel("Available Models")
                                ForEach(Array(filteredModels.enumerated()), id: \.element) { idx, spec in
                                    if idx > 0 { Divider() }
                                    let display = PCodeProfileStore.formatFallbackDisplay(spec, catalog: catalog)
                                    pickerRow(
                                        spec: spec,
                                        title: display.title,
                                        subtitle: display.subtitle,
                                        isChain: false
                                    )
                                }
                            }
                        }
                    }
                    .frame(height: listHeight)
                }
            }
            .background(PCodeSettingsListBackground())
        }
        .onAppear {
            if !isLoading {
                store.refreshFallbackCatalog(for: profileID)
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
    }

    private func pickerRow(spec: String, title: String, subtitle: String, isChain: Bool) -> some View {
        let chosen = isChosen(spec)
        return Button {
            onPick(spec)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if isChain {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(title)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if chosen {
                    Label(chosenTitle, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text(actionTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(spec)
    }

    private func takeCustomIfValid() {
        guard canTakeCustom else { return }
        onPick(trimmedQuery)
        query = ""
    }
}

/// Picker sheet for adding backup models (`provider:model`) or `/chain`s to a profile.
private struct PCodeAddFallbackSheet: View {
    @ObservedObject var store: PCodeProfileStore
    let profileID: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var existing: Set<String> { Set(store.profile(id: profileID)?.fallbackModels ?? []) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Rate-Limit Backup")
                .font(.headline)

            PCodeModelSpecPicker(
                store: store,
                profileID: profileID,
                query: $query,
                actionTitle: "Add",
                chosenTitle: "Added",
                isChosen: { existing.contains($0) },
                blockedNotice: { spec in
                    existing.contains(spec) ? "\(spec) is already in this profile's backups." : nil
                },
                onPick: { spec in
                    if existing.contains(spec) {
                        store.removeFallbackModel(spec, from: profileID)
                    } else {
                        store.addFallbackModel(spec, to: profileID)
                    }
                }
            )

            HStack {
                if let count = store.profile(id: profileID)?.fallbackModels.count, count > 0 {
                    Text("\(count) backup\(count == 1 ? "" : "s") configured")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

// MARK: Profiles > Model Teams

/// Named lead/worker model pairs, picked as `team:NAME` in the model picker
/// (`pcode --profile-auth team-save` / `team-remove`).
private struct PCodeProfileTeamsSection: View {
    @ObservedObject var store: PCodeProfileStore
    let profile: PCodeProfile
    var compactHeader: Bool = false

    /// `nil` = closed; `.some(nil)` = adding; `.some(team)` = editing that team.
    @State private var sheetTeam: PCodeModelTeamInfo??
    @State private var removingTeams: Set<String> = []

    private var catalog: PCodeFallbackCatalog? { store.fallbackCatalogByProfile[profile.id] }
    private var isLoading: Bool { store.loadingFallbackCatalogProfiles.contains(profile.id) }
    private var teams: [PCodeModelTeamInfo] { catalog?.teams ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if compactHeader {
                HStack {
                    PCodeSectionFootnote(
                        "Pick a saved team in the model picker as team:NAME."
                    )
                    Spacer()
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button {
                            store.refreshFallbackCatalog(for: profile.id)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh teams and available models")
                    }
                }
            } else {
                PCodeSectionHeader(
                    title: "Model Teams",
                    isLoading: isLoading,
                    refreshHelp: "Refresh teams and available models",
                    refresh: { store.refreshFallbackCatalog(for: profile.id) }
                )

                PCodeSectionFootnote(
                    "A lead model plans and checks the work while a second model carries it out. Pick a team in the model picker as team:NAME."
                )
            }

            if !teams.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(teams.enumerated()), id: \.element.id) { idx, team in
                        if idx > 0 { Divider() }
                        teamRow(team)
                    }
                }
                .background(PCodeSettingsListBackground())
            } else if catalog != nil {
                PCodeSectionFootnote("No model teams yet. Add one to pair a lead model with a worker model.")
            }

            HStack {
                Button("Add Team…") {
                    if catalog == nil, !isLoading {
                        store.refreshFallbackCatalog(for: profile.id)
                    }
                    store.clearTeamError(for: profile.id)
                    sheetTeam = .some(nil)
                }
                .controlSize(.small)
                Spacer()
            }

            if let err = store.teamErrorByProfile[profile.id] {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if let err = store.fallbackCatalogErrorByProfile[profile.id] {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .sheet(isPresented: optionalPresence($sheetTeam)) {
            if let editing = sheetTeam {
                PCodeTeamSheet(store: store, profileID: profile.id, editing: editing)
            }
        }
    }

    private func teamRow(_ team: PCodeModelTeamInfo) -> some View {
        let display = PCodeProfileStore.formatTeamDisplay(team)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Image(systemName: "person.2")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(display.title)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(display.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help("Lead: \(team.lead)\nWorker: \(team.worker)")

            Spacer(minLength: 4)

            Button {
                store.clearTeamError(for: profile.id)
                sheetTeam = .some(team)
            } label: {
                Image(systemName: "pencil")
                    .font(.caption)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.borderless)
            .help("Edit team")
            .accessibilityLabel("Edit \(display.title)")

            Button {
                guard !removingTeams.contains(team.name) else { return }
                removingTeams.insert(team.name)
                let task = store.removeTeam(team.name, profileID: profile.id)
                Task { @MainActor in
                    _ = await task.value
                    removingTeams.remove(team.name)
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .disabled(removingTeams.contains(team.name))
            .help("Remove team")
            .accessibilityLabel("Remove \(display.title)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// Add or edit one model team: a name plus a lead and a worker spec, each picked
/// from the profile's models and `/chain`s.
private struct PCodeTeamSheet: View {
    @ObservedObject var store: PCodeProfileStore
    let profileID: UUID
    /// The team being edited (name fixed), or `nil` when adding.
    let editing: PCodeModelTeamInfo?

    private enum Role: String, CaseIterable, Identifiable {
        case lead = "Lead"
        case worker = "Worker"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var lead = ""
    @State private var worker = ""
    @State private var role: Role = .lead
    @State private var query = ""
    @State private var saving = false
    @State private var saveError: String?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var existingNames: Set<String> {
        Set((store.fallbackCatalogByProfile[profileID]?.teams ?? []).map(\.name))
    }
    private var knownProviders: Set<String> {
        let catalogProviders = store.fallbackCatalogByProfile[profileID]?.providers.keys
        return PCodeProfileStore.knownProviderNames.union(catalogProviders.map(Array.init) ?? [])
    }

    private var nameNotice: (text: String, isError: Bool)? {
        guard editing == nil, !trimmedName.isEmpty else { return nil }
        if !PCodeProfileStore.isValidTeamName(trimmedName) {
            return ("Use letters, digits, - or _, starting with a letter or digit (up to 64 characters).", true)
        }
        if existingNames.contains(trimmedName) {
            return ("team:\(trimmedName) already exists. Saving will replace it.", false)
        }
        return nil
    }

    private var canSave: Bool {
        !saving
            && PCodeProfileStore.isValidTeamName(trimmedName)
            && PCodeProfileStore.isValidFallbackSpec(lead, knownProviders: knownProviders)
            && PCodeProfileStore.isValidFallbackSpec(worker, knownProviders: knownProviders)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editing == nil ? "Add Model Team" : "Edit team:\(editing?.name ?? "")")
                .font(.headline)

            if editing == nil {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Team name", text: $name)
                        .textFieldStyle(.roundedBorder)
                    if let notice = nameNotice {
                        PCodeSectionFootnote(notice.text, color: notice.isError ? .red : .secondary)
                    }
                }
            }

            VStack(spacing: 0) {
                roleRow(.lead, spec: lead, caption: "Plans, delegates and checks the work")
                Divider()
                roleRow(.worker, spec: worker, caption: "Carries out the delegated work")
            }
            .background(PCodeSettingsListBackground())

            Picker("Choosing", selection: $role) {
                ForEach(Role.allCases) { Text("Choose \($0.rawValue)").tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            PCodeModelSpecPicker(
                store: store,
                profileID: profileID,
                query: $query,
                actionTitle: "Use",
                chosenTitle: "Selected",
                isChosen: { $0 == (role == .lead ? lead : worker) },
                onPick: pick,
                listHeight: 200
            )

            if let saveError {
                PCodeSectionFootnote(saveError, color: .red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            if let editing {
                name = editing.name
                lead = editing.lead
                worker = editing.worker
            }
        }
    }

    private func roleRow(_ rowRole: Role, spec: String, caption: String) -> some View {
        let selected = role == rowRole
        return Button {
            role = rowRole
        } label: {
            HStack(spacing: 8) {
                Text(rowRole.rawValue)
                    .font(.callout.weight(.semibold))
                    .frame(width: 52, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    Text(spec.isEmpty ? "Not chosen" : spec)
                        .font(.callout.monospaced())
                        .foregroundStyle(spec.isEmpty ? HierarchicalShapeStyle.tertiary : HierarchicalShapeStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "chevron.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .help("Choosing from the list below")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Choose \(rowRole.rawValue.lowercased()) model")
    }

    private func pick(_ spec: String) {
        switch role {
        case .lead:
            lead = spec
            if worker.isEmpty { role = .worker }
        case .worker:
            worker = spec
        }
        query = ""
    }

    private func save() {
        guard canSave else { return }
        saving = true
        saveError = nil
        let task = store.saveTeam(
            name: trimmedName, lead: lead, worker: worker, profileID: profileID, recordError: false
        )
        Task { @MainActor in
            let error = await task.value
            saving = false
            if let error {
                saveError = error
            } else {
                dismiss()
            }
        }
    }
}

// MARK: Profiles > MCP Servers

/// MCP servers for one profile: shared definitions from mcp.json, per-profile
/// sign-ins and default-on state (`pcode --profile-auth mcp-*`).
private struct PCodeProfileMCPSection: View {
    @ObservedObject var store: PCodeProfileStore
    let profile: PCodeProfile

    @State private var showingAdd = false
    @State private var pendingRemove: PCodeMCPServer?

    private var status: PCodeMCPStatus? { store.mcpStatusByProfile[profile.id] }
    private var isLoading: Bool { store.loadingMCPProfiles.contains(profile.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PCodeSectionHeader(
                title: "MCP Servers",
                isLoading: isLoading,
                refreshHelp: "Refresh MCP servers",
                refresh: { store.refreshMCPStatus(for: profile.id) }
            )

            if let configError = status?.error {
                PCodeSectionFootnote(configError, color: .red)
            }

            if let servers = status?.servers, !servers.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(servers.enumerated()), id: \.element.id) { idx, server in
                        if idx > 0 { Divider() }
                        serverRow(server)
                    }
                }
                .background(PCodeSettingsListBackground())
            } else if status != nil {
                PCodeSectionFootnote("No MCP servers configured.")
            } else if isLoading {
                PCodeSectionFootnote("Checking…")
            }

            HStack(spacing: 8) {
                Button("Add Remote Server…") { showingAdd = true }
                    .controlSize(.small)
                Button("Open mcp.json") { openConfig() }
                    .controlSize(.small)
                    .disabled(status == nil)
                    .help("Edit local (stdio) servers and advanced options")
                Spacer()
            }

            if let msg = store.mcpSignInMessage, store.activeMCPSignIn?.profileID == profile.id {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if let err = store.mcpErrorByProfile[profile.id] {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            PCodeSectionFootnote(
                profile.isDefault
                    ? "Server definitions are shared by all profiles. On Default, \"Default on\" edits mcp.json, which every profile without its own choice follows. Sign-ins are per profile."
                    : "Server definitions are shared by all profiles. Sign-ins and which servers start on by default are per profile."
            )
        }
        .sheet(isPresented: $showingAdd) {
            PCodeAddMCPServerSheet(
                store: store,
                profileID: profile.id,
                envVarNames: (store.envVarsByProfile[profile.id] ?? []).map(\.name)
            )
        }
        .confirmationDialog(
            "Remove “\(pendingRemove?.name ?? "")”?",
            isPresented: optionalPresence($pendingRemove),
            presenting: pendingRemove
        ) { server in
            Button("Remove Server", role: .destructive) {
                store.removeMCPServer(server.name, profileID: profile.id)
            }
        } message: { _ in
            Text("It is removed from mcp.json for every profile.")
        }
    }

    private func serverRow(_ server: PCodeMCPServer) -> some View {
        let isSigningInThis = store.activeMCPSignIn?.profileID == profile.id
            && store.activeMCPSignIn?.server == server.name
        let isAnySigningIn = store.activeMCPSignIn != nil

        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(server.name)
                    .font(.callout)
                if let description = server.description, !description.isEmpty {
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text(server.transport == "stdio" ? "stdio (local command)" : (server.url ?? server.transport))
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if server.oauth {
                    Text(server.signedIn == true ? "OAuth · Signed in" : "OAuth · Not signed in")
                        .font(.caption)
                        .foregroundStyle(server.signedIn == true ? .secondary : .tertiary)
                }
                if !profile.isDefault {
                    HStack(spacing: 4) {
                        Text(server.defaultIsProfileOverride
                             ? "Default set for this profile"
                             : "Default inherited from mcp.json")
                        if server.defaultIsProfileOverride {
                            Button("Reset") {
                                store.setMCPDefault(nil, server: server.name, profileID: profile.id)
                            }
                            .buttonStyle(.link)
                            .foregroundStyle(Color.accentColor)
                            .help("Inherit the default from mcp.json")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    Toggle(
                        "Default on",
                        isOn: Binding(
                            get: { server.defaultOn },
                            set: { store.setMCPDefault($0, server: server.name, profileID: profile.id) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .help("Start this server enabled in new sessions using this profile")

                    Menu {
                        if server.defaultIsProfileOverride, !profile.isDefault {
                            Button("Reset Default to Inherited") {
                                store.setMCPDefault(nil, server: server.name, profileID: profile.id)
                            }
                        }
                        Button("Remove…", role: .destructive) { pendingRemove = server }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("More")
                }
                if server.oauth {
                    HStack(spacing: 6) {
                        if isSigningInThis {
                            ProgressView()
                                .controlSize(.small)
                            Button("Cancel") { store.cancelMCPSignIn() }
                                .controlSize(.small)
                        } else if server.signedIn == true {
                            Button("Sign Out") {
                                store.mcpSignOut(server: server.name, profileID: profile.id)
                            }
                            .controlSize(.small)
                            .disabled(isAnySigningIn)
                        } else {
                            Button("Sign In") {
                                store.mcpSignIn(server: server.name, profileID: profile.id)
                            }
                            .controlSize(.small)
                            .disabled(isAnySigningIn)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func openConfig() {
        guard let path = status?.configPath, !path.isEmpty else { return }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            // Not created yet: show where it goes.
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}

/// Adds a remote (HTTP) MCP server to the shared mcp.json.
private struct PCodeAddMCPServerSheet: View {
    @ObservedObject var store: PCodeProfileStore
    let profileID: UUID
    let envVarNames: [String]

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var oauth = false
    @State private var clientID = ""
    @State private var clientSecretVar = ""
    @State private var description = ""
    @State private var error: String?
    @State private var saving = false

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedSecretVar: String { clientSecretVar.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var validationMessage: String? {
        if !trimmedName.isEmpty, !PCodeProfileStore.isValidMCPServerName(trimmedName) {
            return "Names start with a letter and use letters, digits, _ or - (up to 32)."
        }
        if !trimmedURL.isEmpty, !(trimmedURL.hasPrefix("https://") || trimmedURL.hasPrefix("http://")) {
            return "The URL must start with https:// or http://."
        }
        if oauth, !trimmedSecretVar.isEmpty, !PCodeProfileStore.isValidEnvVarName(trimmedSecretVar) {
            return "Variable names use letters, digits and _, and don't start with a digit."
        }
        return nil
    }

    private var canSubmit: Bool {
        !saving && !trimmedName.isEmpty && !trimmedURL.isEmpty && validationMessage == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Remote MCP Server")
                .font(.headline)

            Form {
                TextField("Name", text: $name, prompt: Text("e.g. linear"))
                TextField("URL", text: $url, prompt: Text("https://example.com/mcp"))
                TextField("Description", text: $description, prompt: Text("Optional"))
                Toggle("Uses OAuth sign-in", isOn: $oauth)
                if oauth {
                    TextField("Client ID", text: $clientID, prompt: Text("Optional"))
                    HStack(spacing: 4) {
                        TextField("Client secret variable", text: $clientSecretVar, prompt: Text("Optional"))
                        if !envVarNames.isEmpty {
                            Menu {
                                ForEach(envVarNames, id: \.self) { varName in
                                    Button(varName) { clientSecretVar = varName }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Pick one of this profile's variables")
                        }
                    }
                }
            }

            if oauth {
                PCodeSectionFootnote(
                    "The client secret is read from the named variable in Environment & Secrets (written as $\u{2060}{VAR} in mcp.json)."
                )
            }

            if let message = validationMessage ?? error {
                PCodeSectionFootnote(message, color: .red)
            }

            HStack {
                Spacer()
                if saving {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func submit() {
        guard canSubmit else { return }
        saving = true
        error = nil
        Task { @MainActor in
            let failure = await store.addMCPServer(
                name: trimmedName,
                url: trimmedURL,
                oauth: oauth,
                clientID: oauth ? clientID : nil,
                clientSecretVar: oauth ? trimmedSecretVar : nil,
                description: description,
                profileID: profileID
            )
            saving = false
            if let failure {
                error = failure
            } else {
                dismiss()
            }
        }
    }
}

// MARK: Profiles > Environment & Secrets

/// Per-profile environment variables. Only names are shown; values go to the
/// CLI over stdin and are never read back.
private struct PCodeProfileEnvSection: View {
    @ObservedObject var store: PCodeProfileStore
    let profile: PCodeProfile

    @State private var editor: PCodeEnvVarSheet.Mode?
    @State private var pendingDelete: PCodeProfileEnvVar?

    private var vars: [PCodeProfileEnvVar]? { store.envVarsByProfile[profile.id] }
    private var isLoading: Bool { store.loadingEnvProfiles.contains(profile.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PCodeSectionHeader(
                title: "Environment & Secrets",
                isLoading: isLoading,
                refreshHelp: "Refresh variables",
                refresh: { store.refreshEnvVars(for: profile.id) }
            )

            if let vars, !vars.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(vars.enumerated()), id: \.element.id) { idx, envVar in
                        if idx > 0 { Divider() }
                        varRow(envVar)
                    }
                }
                .background(PCodeSettingsListBackground())
            } else if vars != nil {
                PCodeSectionFootnote("No variables. Add API keys or tokens this profile's sessions need.")
            } else if isLoading {
                PCodeSectionFootnote("Checking…")
            }

            HStack {
                Button("Add Variable…") { editor = .add }
                    .controlSize(.small)
                Spacer()
            }

            if let err = store.envErrorByProfile[profile.id] {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            PCodeSectionFootnote(
                "Hidden variables are still available to pcode itself (for example provider API keys and $\u{2060}{VAR} in mcp.json), but not to commands the agent runs. Values are never shown. Changes apply to new sessions."
            )
        }
        .sheet(item: $editor) { mode in
            PCodeEnvVarSheet(
                store: store,
                profileID: profile.id,
                mode: mode,
                existingNames: Set((vars ?? []).map(\.name))
            )
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.name ?? "")”?",
            isPresented: optionalPresence($pendingDelete),
            presenting: pendingDelete
        ) { envVar in
            Button("Delete Variable", role: .destructive) {
                store.unsetEnvVar(envVar.name, profileID: profile.id)
            }
        } message: { _ in
            Text("New sessions using “\(profile.name)” will no longer get it.")
        }
    }

    private func varRow(_ envVar: PCodeProfileEnvVar) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(envVar.name)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                Toggle(
                    "Visible to shell commands",
                    isOn: Binding(
                        get: { envVar.shell },
                        set: { store.setEnvVarShellVisible($0, name: envVar.name, profileID: profile.id) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
            }
            Spacer(minLength: 8)
            Button("Edit…") { editor = .edit(envVar) }
                .controlSize(.small)
                .help("Replace the value")
            Button {
                pendingDelete = envVar
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete variable")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// Only extract the requested property. Never display or log the file, path or parse errors.
enum PCodeOAuthDownload {
    static func clientSecret(_ data: Data) -> String? {
        guard data.count <= 65536,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let clients = ["installed", "web"].compactMap { object[$0] as? [String: Any] }
        guard clients.count == 1, let secret = clients[0]["client_secret"] as? String,
              !secret.isEmpty, !secret.contains(where: { $0.isNewline }) else { return nil }
        return secret
    }
}

/// Adds a variable or replaces one's value. The value lives only in this sheet's
/// state until submit, is passed to the CLI over stdin, and is then cleared.
private struct PCodeEnvVarSheet: View {
    enum Mode: Identifiable {
        case add
        case edit(PCodeProfileEnvVar)

        var id: String {
            switch self {
            case .add: return "\u{0}add"
            case .edit(let envVar): return envVar.name
            }
        }
    }

    @ObservedObject var store: PCodeProfileStore
    let profileID: UUID
    let mode: Mode
    let existingNames: Set<String>

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var value = ""
    @State private var shell = false
    @State private var error: String?
    @State private var saving = false

    private var editing: PCodeProfileEnvVar? {
        if case .edit(let envVar) = mode { return envVar }
        return nil
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var validationMessage: String? {
        if !trimmedName.isEmpty, !PCodeProfileStore.isValidEnvVarName(trimmedName) {
            return "Names use letters, digits and _, and don't start with a digit."
        }
        return nil
    }

    private var canSubmit: Bool {
        !saving && !trimmedName.isEmpty && !value.isEmpty && validationMessage == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editing == nil ? "Add Variable" : "Replace Value of \(editing?.name ?? "")")
                .font(.headline)

            Form {
                if editing == nil {
                    TextField("Name", text: $name, prompt: Text("e.g. GITHUB_TOKEN"))
                }
                SecureField("Value", text: $value, prompt: Text(editing == nil ? "" : "New value"))
                Button("Import client secret from OAuth JSON…") { importSecret() }
                    .disabled(saving)
                if editing == nil {
                    Toggle("Visible to shell commands", isOn: $shell)
                }
            }

            if editing == nil, existingNames.contains(trimmedName) {
                PCodeSectionFootnote("This replaces the existing value of \(trimmedName).")
            }
            if let message = validationMessage ?? error {
                PCodeSectionFootnote(message, color: .red)
            }

            HStack {
                Spacer()
                if saving {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Add" : "Save") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear {
            if let editing {
                name = editing.name
                shell = editing.shell
            }
        }
        .onDisappear { value = "" }
    }

    private func importSecret() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        value = ""
        error = "Choose an OAuth client JSON file containing a client secret."
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 65537),
              let secret = PCodeOAuthDownload.clientSecret(data) else { return }
        error = nil
        value = secret
    }

    private func submit() {
        guard canSubmit else { return }
        let secret = value
        value = ""
        saving = true
        error = nil
        let varName = trimmedName
        let visible = shell
        Task { @MainActor in
            let failure = await store.setEnvVar(name: varName, value: secret, shell: visible, profileID: profileID)
            saving = false
            if let failure {
                error = failure
            } else {
                dismiss()
            }
        }
    }
}

// MARK: - Browser

/// The side-pane browser's settings: which sites the agent may open, and the
/// address bar's search engine (`PCodeBrowserSettingsStore`). Profiles are
/// managed in the unified Profiles tab.
private struct PCodeBrowserSettingsPane: View {
    @ObservedObject var store: PCodeBrowserSettingsStore = .shared
    var onManageProfiles: () -> Void = {}

    @State private var newTrusted = ""
    @State private var newBlocked = ""
    @State private var newAllowlistedSite = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PCodeSettingRow(label: "Profiles") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Browser profiles are unified with account profiles. New tabs in a project default to that project's profile.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Manage Profiles…") {
                        onManageProfiles()
                    }
                    .controlSize(.small)
                }
            }
            Divider()
            PCodeSettingRow(label: "Open Links In") { openLinksIn }
            Divider()
            PCodeSettingRow(label: "Archive Tabs") { autoArchive }
            Divider()
            PCodeSettingRow(label: "Downloads") { downloads }
            Divider()
            PCodeSettingRow(label: "Content Blocking") { contentBlocking }
            Divider()
            PCodeSettingRow(label: "Agent Sites") { trust }
            Divider()
            PCodeSettingRow(label: "Search") { search }
            Divider()
            PCodeSettingRow(label: "Extensions") { PCodeBrowserExtensionsSettingsView(store: store) }
        }
        .padding(20)
        .frame(width: 480)
    }

    // MARK: Links

    private var openLinksIn: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("", selection: Binding(get: { store.openLinksIn }, set: { store.setOpenLinksIn($0) })) {
                ForEach(PCodeBrowserLinkTarget.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            Text(store.openLinksIn == .pcode
                ? "Web links clicked in a session open in its browser tab, using that session's profile."
                : "Web links clicked in a session open in your macOS default browser.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Archive

    private var autoArchive: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("", selection: Binding(get: { store.autoArchive }, set: { store.setAutoArchive($0) })) {
                ForEach(PCodeBrowserAutoArchive.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            Text(store.autoArchive == .never
                ? "Browser tabs stay open until you close them."
                : "Unpinned Browser tabs you haven't used for this long close into the Archive. Favourites, pinned tabs and tabs a session or agent is using are never archived.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Downloads

    private var downloads: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(
                "Save downloads automatically to Downloads folder",
                isOn: Binding(get: { store.autoSaveDownloads }, set: { store.setAutoSaveDownloads($0) })
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            Text(store.autoSaveDownloads
                ? "Your downloads save straight to Downloads with unique filenames. Agent-triggered downloads still ask where to save."
                : "Ask where to save every download.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Content Blocking

    private var contentBlocking: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(
                "Block ads and trackers",
                isOn: Binding(
                    get: { store.contentBlocking.enabled },
                    set: { store.setContentBlockingEnabled($0) }
                )
            )
            .toggleStyle(.checkbox)

            Text("Blocks common third-party ad networks and trackers using WebKit content rules. Localhost and loopback pages are never blocked.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if store.contentBlocking.enabled {
                hostList(
                    "Disabled on Sites",
                    entries: store.contentBlocking.allowlistedHosts,
                    text: $newAllowlistedSite,
                    showSharedHostNote: false,
                    validate: { PCodeBrowserContentBlocking.normalizedSiteHost($0) != nil },
                    add: { store.addContentBlockingAllowlist($0) },
                    remove: { store.removeContentBlockingAllowlist($0) }
                )
            }
        }
    }

    // MARK: Trusted sites

    private var trust: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(
                "",
                selection: Binding(get: { store.trust.mode }, set: { store.setTrustMode($0) })
            ) {
                ForEach(PCodeBrowserTrust.Mode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()

            Text(store.trust.mode == .defaultUntrusted
                ? "The agent asks before opening a site that isn't trusted. Your own browsing is never checked."
                : "The agent opens any site except blocked ones, which ask first. Your own browsing is never checked.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            hostList(
                "Trusted", entries: store.trust.trusted, text: $newTrusted,
                showSharedHostNote: true,
                add: { store.addTrusted($0) }, remove: { store.removeTrusted($0) })
            hostList(
                "Blocked", entries: store.trust.blocked, text: $newBlocked,
                showSharedHostNote: false,
                add: { store.addBlocked($0) }, remove: { store.removeBlocked($0) })

            Text("An entry covers its subdomains. localhost, 127.0.0.1 and [::1] are always allowed.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func hostList(
        _ title: String,
        entries: [String],
        text: Binding<String>,
        showSharedHostNote: Bool,
        validate: (String) -> Bool = { PCodeBrowserTrust.normalizedEntry($0) != nil },
        add: @escaping (String) -> Bool,
        remove: @escaping (String) -> Void
    ) -> some View {
        let canAdd = validate(text.wrappedValue)
        let submit = {
            if add(text.wrappedValue) { text.wrappedValue = "" }
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if entries.isEmpty {
                        Text("None")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    }
                    ForEach(entries, id: \.self) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry)
                                    .font(.callout.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if showSharedHostNote && PCodeDomainSuffix.isWildcardSharedHostingEntry(entry) {
                                    Text("Allows all subdomains on this shared host")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 4)
                            Button {
                                remove(entry)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove \(entry)")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 330, height: entries.count > 3 ? 92 : nil)
            .fixedSize(horizontal: false, vertical: entries.count <= 3)
            .background(listBackground)
            HStack(spacing: 6) {
                TextField("example.com", text: text)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 276)
                    .onSubmit { if canAdd { submit() } }
                Button("Add", action: submit)
                    .controlSize(.small)
                    .disabled(!canAdd)
            }
        }
    }

    // MARK: Search

    private var search: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(
                "",
                selection: Binding(
                    get: { store.searchEngine.preset },
                    set: { preset in
                        var engine = store.searchEngine
                        engine.preset = preset
                        store.setSearchEngine(engine)
                    }
                )
            ) {
                ForEach(PCodeBrowserSearchEngine.Preset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()

            if store.searchEngine.preset == .custom {
                TextField(
                    "https://example.com/search?q=%s",
                    text: Binding(
                        get: { store.searchEngine.customTemplate },
                        set: { template in
                            var engine = store.searchEngine
                            engine.customTemplate = template
                            store.setSearchEngine(engine)
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 330)

                let problem = PCodeBrowserSearchEngine.validationError(
                    forTemplate: store.searchEngine.customTemplate)
                Text(problem.map { "\($0) Searches use Google until it's fixed." }
                    ?? "%s is replaced by your search terms.")
                    .font(.caption)
                    .foregroundStyle(problem == nil ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Address bar text that isn't a URL searches here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Helpers

    private var listBackground: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
    }

    private func isPresent<Item>(_ item: Binding<Item?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}

/// Searchable system font family picker presented in a popover.
private struct PCodeFontFamilyPicker: View {
    @Binding var selection: String?
    let defaultLabel: String
    /// Family the default (`nil`) row renders in; picking it explicitly stores `nil`.
    let defaultFamily: String?
    let primaryFamilies: [String]
    let allFamilies: [String]
    let supportsMonospaceFilter: Bool

    @State private var isPresented = false
    @State private var query = ""
    @State private var showAllFonts = false

    private var activeFamilies: [String] {
        let source = (supportsMonospaceFilter && !showAllFonts) ? primaryFamilies : allFamilies
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return source }
        return source.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    private var buttonTitle: String {
        selection ?? defaultLabel
    }

    var body: some View {
        Button {
            if !isPresented {
                query = ""
                if supportsMonospaceFilter, let selection, !primaryFamilies.contains(selection) {
                    showAllFonts = true
                }
            }
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(buttonTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 240, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search fonts…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

                if supportsMonospaceFilter {
                    HStack {
                        Toggle("Show all system fonts", isOn: $showAllFonts)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                }

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            fontRow(label: defaultLabel, family: nil, isSelected: selection == nil)
                            Divider().padding(.vertical, 3)
                        }

                        if activeFamilies.isEmpty {
                            Text("No matching fonts")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(activeFamilies, id: \.self) { family in
                                fontRow(
                                    label: family,
                                    family: family,
                                    isSelected: selection == family
                                        || (selection == nil && family == defaultFamily)
                                )
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(height: 260)
            }
            .frame(width: 280)
        }
    }

    private func fontRow(label: String, family: String?, isSelected: Bool) -> some View {
        Button {
            selection = family == defaultFamily ? nil : family
            isPresented = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 12)

                Text(label)
                    .font(previewFont(for: family ?? defaultFamily))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func previewFont(for family: String?) -> Font {
        guard let family else { return .callout }
        if let nsFont = PCodeTypographySnapshot.resolveFamilyNSFont(
            family: family, size: 13, weight: .regular, italic: false)
        {
            return Font(nsFont as CTFont)
        }
        return .callout
    }
}
