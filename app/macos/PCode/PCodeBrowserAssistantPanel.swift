import AppKit
import SwiftUI

/// The browser assistant's side panel: a conversation about the tabs the user shares, with
/// the approval card for page-changing actions and Pause/Stop while a request runs.
/// Visibility is `workspace.browserAssistant.isPresented`; the host view decides placement.
struct BrowserAssistantPanel: View {
    @ObservedObject private var assistant: PCodeBrowserAssistant

    private let workspace: PCodeWorkspace?

    init(workspace: PCodeWorkspace) {
        self.workspace = workspace
        _assistant = ObservedObject(wrappedValue: workspace.browserAssistant)
    }

    init(assistant: PCodeBrowserAssistant) {
        workspace = nil
        _assistant = ObservedObject(wrappedValue: assistant)
    }

    @State private var showingHistory = false
    @State private var showingModelPicker = false

    var body: some View {
        VStack(spacing: 0) {
            BrowserAssistantHeader(
                assistant: assistant,
                showingHistory: $showingHistory,
                showingModelPicker: $showingModelPicker
            )
            Divider()
            if assistant.needsModelOverride, let message = assistant.defaultModelError {
                BrowserAssistantModelRecoveryBanner(
                    message: message,
                    onChooseModel: { showingModelPicker = true },
                    onOpenProfiles: { PCodeSettingsController.shared.show(tab: "profiles") }
                )
                Divider()
            } else if case .failed(let message) = assistant.connection {
                BrowserAssistantConnectionBanner(message: message)
                Divider()
            }
            if let warning = assistant.modelSwitchWarning {
                BrowserAssistantModelWarningBanner(
                    message: warning,
                    onDismiss: { assistant.dismissModelSwitchWarning() }
                )
                Divider()
            }
            if showingHistory {
                BrowserAssistantHistory(assistant: assistant, isShown: $showingHistory)
            } else {
                BrowserAssistantTranscript(assistant: assistant, workspace: workspace)
            }
            if let approval = assistant.pendingApproval, !assistant.isPaused {
                BrowserAssistantApprovalCard(approval: approval) { assistant.respond($0) }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            Divider()
            if let workspace {
                BrowserAssistantWorkspaceComposer(assistant: assistant, workspace: workspace)
            } else {
                BrowserAssistantComposer(
                    assistant: assistant,
                    scope: BrowserAssistantScopeSnapshot(assistant: assistant)
                )
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeOut(duration: 0.18), value: assistant.pendingApproval)
        .onAppear { assistant.warmUp() }
    }
}

// MARK: - Header

private struct BrowserAssistantHeader: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    @Binding var showingHistory: Bool
    @Binding var showingModelPicker: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Browser Assistant")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                modelButton
            }
            .frame(minWidth: 0, alignment: .leading)
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                Button {
                    showingHistory.toggle()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .buttonStyle(.borderless)
                .help("Conversation history")
                Button {
                    showingHistory = false
                    assistant.newConversation()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .help("New conversation")
                .disabled(assistant.turns.isEmpty)
                Button {
                    assistant.isPresented = false
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Close")
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var modelButton: some View {
        Button {
            showingModelPicker.toggle()
        } label: {
            HStack(spacing: 3) {
                if assistant.needsModelOverride {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.orange)
                }
                Text(modelButtonTitle)
                    .font(.system(size: 10.5, weight: assistant.needsModelOverride ? .medium : .regular))
                    .foregroundStyle(assistant.needsModelOverride ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(
                    assistant.needsModelOverride
                        ? Color.orange.opacity(0.14)
                        : Color.primary.opacity(0.06)
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(assistant.isBusy)
        .help(modelButtonHelp)
        .popover(isPresented: $showingModelPicker, arrowEdge: .bottom) {
            BrowserAssistantModelPopover(assistant: assistant, isPresented: $showingModelPicker)
        }
    }

    private var modelButtonTitle: String {
        if let selected = assistant.selectedModel {
            return PCodeBrowserAssistant.shortModelName(selected)
        }
        if assistant.needsModelOverride {
            return "Choose model"
        }
        switch assistant.connection {
        case .idle: return "Default model"
        case .starting: return "Starting…"
        case .ready(let model): return model.map(PCodeBrowserAssistant.shortModelName) ?? "Default model"
        case .failed: return "Choose model"
        }
    }

    private var modelButtonHelp: String {
        if assistant.isBusy {
            return "Stop the current request to change model"
        }
        if let selected = assistant.selectedModel {
            return "Browser Assistant model override: \(selected) (click to change)"
        }
        if let error = assistant.defaultModelError {
            return error
        }
        if case .failed(let message) = assistant.connection {
            return message
        }
        if let model = assistant.defaultModel {
            return "Using saved default model: \(model) (click to change)"
        }
        return "Choose a model for Browser Assistant"
    }
}

private struct BrowserAssistantModelRecoveryBanner: View {
    let message: String
    let onChooseModel: () -> Void
    let onOpenProfiles: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text(message)
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button("Choose Model…", action: onChooseModel)
                Button("Profiles…", action: onOpenProfiles)
            }
            .controlSize(.small)
            .padding(.leading, 17)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
    }
}

private struct BrowserAssistantConnectionBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.red.opacity(0.06))
    }
}

private struct BrowserAssistantModelWarningBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.06))
    }
}

private struct BrowserAssistantModelPopover: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    @Binding var isPresented: Bool
    @ObservedObject private var profileStore = PCodeProfileStore.shared

    @State private var query = ""
    @State private var cachedModels: [String] = []
    @State private var pendingSwitch: PendingSwitch?
    @State private var inlineError: String?

    private enum PendingSwitch: Equatable {
        case override(String)
        case savedDefault

        var rawModel: String? {
            switch self {
            case .override(let spec): return spec
            case .savedDefault: return nil
            }
        }
    }

    private let profileID = PCodeProfile.defaultID
    private var liveCatalog: PCodeFallbackCatalog? { profileStore.fallbackCatalogByProfile[profileID] }
    private var isLoadingCatalog: Bool { profileStore.loadingFallbackCatalogProfiles.contains(profileID) }
    private var catalogError: String? { profileStore.fallbackCatalogErrorByProfile[profileID] }

    private var compatible: (models: [String], chains: [PCodeFallbackChainInfo], providers: [String: String]) {
        PCodeBrowserAssistant.compatibleModels(catalog: liveCatalog, cachedModels: cachedModels)
    }

    private var knownProviders: Set<String> {
        PCodeProfileStore.knownProviderNames.union(compatible.providers.keys)
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var validationError: String? {
        if let inlineError { return inlineError }
        guard !trimmedQuery.isEmpty else { return nil }
        guard trimmedQuery.contains(":") || trimmedQuery.rangeOfCharacter(from: .whitespacesAndNewlines) != nil else {
            return nil
        }
        return PCodeBrowserAssistant.validateModelSpec(
            trimmedQuery,
            knownProviders: knownProviders,
            chains: compatible.chains
        )
    }

    private var canApplyTyped: Bool {
        !trimmedQuery.isEmpty
            && PCodeBrowserAssistant.validateModelSpec(
                trimmedQuery,
                knownProviders: knownProviders,
                chains: compatible.chains
            ) == nil
    }

    private var filteredChains: [PCodeFallbackChainInfo] {
        let all = compatible.chains
        guard !trimmedQuery.isEmpty else { return all }
        let needle = trimmedQuery.lowercased()
        return all.filter { chain in
            chain.spec.lowercased().contains(needle)
                || chain.name.lowercased().contains(needle)
                || chain.members.joined(separator: " ").lowercased().contains(needle)
        }
    }

    private var filteredModels: [String] {
        let all = compatible.models
        guard !trimmedQuery.isEmpty else { return all }
        let needle = trimmedQuery.lowercased()
        let providers = compatible.providers
        return all.filter { spec in
            if spec.lowercased().contains(needle) { return true }
            let provider = spec.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            if let label = providers[provider], label.lowercased().contains(needle) { return true }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            if let pending = pendingSwitch {
                pendingSwitchCard(for: pending)
            }
            inputRow
            if let error = validationError {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            defaultRow
            Divider()
            modelList
            Divider()
            Text("Applies to Browser Assistant only. Saved default and logins aren't changed.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 300)
        .onAppear {
            cachedModels = PCodeCatalogStore().load(workspace: NSHomeDirectory())?.models ?? []
            if liveCatalog == nil && !isLoadingCatalog {
                profileStore.refreshFallbackCatalog(for: profileID)
            }
        }
        .onChange(of: query) { _, _ in
            inlineError = nil
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text("Model")
                .font(.system(size: 12, weight: .semibold))
            if assistant.selectedModel != nil {
                Text("Override")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            Spacer()
            Button {
                profileStore.refreshFallbackCatalog(for: profileID)
            } label: {
                if isLoadingCatalog {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                }
            }
            .buttonStyle(.borderless)
            .disabled(isLoadingCatalog)
            .help("Refresh available models")
            Button("Profiles…") {
                isPresented = false
                PCodeSettingsController.shared.show(tab: "profiles")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .help("Manage provider logins in Settings")
        }
    }

    private func pendingSwitchCard(for pending: PendingSwitch) -> some View {
        let target = pending.rawModel ?? assistant.defaultModel
        let label = target.map(PCodeBrowserAssistant.shortModelName) ?? "the saved default"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text("Switch provider and start new chat?")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            Text("Switching to \(label) starts a new conversation so earlier messages aren't sent to another provider. Your current chat stays in History.")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Cancel") { pendingSwitch = nil }
                Spacer()
                Button("Start New Chat") { commitSelection(pending) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.3)))
        )
    }

    private var inputRow: some View {
        HStack(spacing: 6) {
            TextField("Search or type provider:model", text: $query)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
                .onSubmit { applyTypedSpec() }
            Button("Use") { applyTypedSpec() }
                .controlSize(.small)
                .disabled(!canApplyTyped)
                .help("Use typed provider:model or chain:NAME")
        }
    }

    @ViewBuilder
    private var defaultRow: some View {
        if let error = assistant.defaultModelError {
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(assistant.selectedModel == nil ? Color.orange : Color.secondary)
                    .padding(.top, 1)
                Text(
                    assistant.defaultModel.map {
                        "Saved default (\(PCodeBrowserAssistant.shortModelName($0))) can't be used here: \(error)"
                    } ?? error
                )
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        } else if let defaultModel = assistant.defaultModel {
            let isUsingDefault = assistant.selectedModel == nil
            Button {
                requestSelection(.savedDefault)
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Use saved default")
                            .font(.system(size: 11.5, weight: .medium))
                        Text(defaultModel)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if isUsingDefault {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isUsingDefault ? Color.accentColor.opacity(0.1) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .disabled(isUsingDefault)
        } else if assistant.selectedModel != nil {
            Button {
                requestSelection(.savedDefault)
            } label: {
                Text("Use saved default")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var modelList: some View {
        if filteredChains.isEmpty && filteredModels.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if isLoadingCatalog {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading available models…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                } else if !trimmedQuery.isEmpty {
                    Text("No matching models. Enter a full provider:model above to use it directly.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No model list loaded yet. Type provider:model above (for example claude:claude-sonnet-4-6 or openai:gpt-5), or sign in under Profiles.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let catalogError {
                        Text(catalogError)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 4)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !filteredChains.isEmpty {
                        Text("Fallback Chains")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.top, 2)
                        ForEach(filteredChains) { chain in
                            modelRow(spec: chain.spec)
                        }
                    }
                    if !filteredModels.isEmpty {
                        if !filteredChains.isEmpty {
                            Text("Models")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.top, 6)
                        }
                        ForEach(filteredModels, id: \.self) { spec in
                            modelRow(spec: spec)
                        }
                    }
                }
            }
            .frame(maxHeight: 220)
        }
    }

    private func modelRow(spec: String) -> some View {
        let info = PCodeProfileStore.formatFallbackDisplay(spec, catalog: liveCatalog)
        let isActive = assistant.selectedModel == spec
            || (assistant.selectedModel == nil && assistant.defaultModelError == nil && assistant.defaultModel == spec)
        return Button {
            requestSelection(.override(spec))
        } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.title)
                        .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !info.subtitle.isEmpty {
                        Text(info.subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? Color.accentColor.opacity(0.1) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .help(spec)
    }

    private func applyTypedSpec() {
        guard !trimmedQuery.isEmpty else { return }
        requestSelection(.override(trimmedQuery))
    }

    private func requestSelection(_ target: PendingSwitch) {
        inlineError = nil
        if let spec = target.rawModel,
           let error = PCodeBrowserAssistant.validateModelSpec(
               spec,
               knownProviders: knownProviders,
               chains: compatible.chains
           )
        {
            inlineError = error
            return
        }
        if assistant.requiresNewConversationForModel(target.rawModel) {
            pendingSwitch = target
            return
        }
        commitSelection(target)
    }

    private func commitSelection(_ target: PendingSwitch) {
        let outcome = assistant.selectModel(
            target.rawModel,
            knownProviders: knownProviders,
            chains: compatible.chains
        )
        switch outcome {
        case .applied, .startedNewConversation:
            pendingSwitch = nil
            inlineError = nil
            isPresented = false
        case .rejected(let message):
            pendingSwitch = nil
            inlineError = message
        }
    }
}

// MARK: - Transcript

private struct BrowserAssistantTranscript: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    let workspace: PCodeWorkspace?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if assistant.turns.isEmpty {
                        BrowserAssistantEmptyState(assistant: assistant)
                    }
                    if !assistant.restoredPages.isEmpty {
                        BrowserAssistantRestoredPages(assistant: assistant)
                    }
                    ForEach(assistant.turns) { turn in
                        BrowserAssistantTurnView(turn: turn, isPaused: assistant.isPaused && turn.id == assistant.activeTurnID)
                            .id(turn.id)
                        if let workspace, turn.state == .done, !turn.answer.isEmpty, !workspace.panes.isEmpty {
                            BrowserBriefButton(workspace: workspace, text: turn.answer)
                                .controlSize(.small)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(12)
            }
            .onChange(of: assistant.turns.last?.answer.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: assistant.turns.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
}

private struct BrowserAssistantEmptyState: View {
    @ObservedObject var assistant: PCodeBrowserAssistant

    private static let suggestions = [
        ("doc.text.magnifyingglass", "Summarize this page"),
        ("list.bullet.rectangle", "Pull out the key facts as a list"),
        ("questionmark.bubble", "What should I know before acting on this?"),
        ("rectangle.and.pencil.and.ellipsis", "Help me fill in this form"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask about the page you're on")
                .font(.system(size: 15, weight: .semibold))
            Text("The assistant sees only the tabs shown below the prompt, captured when you send. It asks before clicking, typing or opening pages.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Self.suggestions, id: \.1) { icon, text in
                    Button {
                        assistant.draft = text
                    } label: {
                        Label(text, systemImage: icon)
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 24)
    }
}

private struct BrowserAssistantTurnView: View {
    let turn: PCodeBrowserAssistant.Turn
    let isPaused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The request, right-aligned like a sent message.
            HStack {
                Spacer(minLength: 28)
                VStack(alignment: .trailing, spacing: 5) {
                    Text(turn.prompt)
                        .font(.system(size: 12.5))
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.14)))
                    if let selection = turn.selection {
                        Text("“\(selection)”")
                            .font(.system(size: 11))
                            .italic()
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    BrowserAssistantTabChips(tabs: turn.tabs)
                }
            }
            if !turn.steps.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(turn.steps) { step in
                        BrowserAssistantStepRow(step: step, running: turn.state == .running)
                    }
                }
                .padding(.leading, 2)
            }
            if !turn.answer.isEmpty {
                Text(Self.markdown(turn.answer))
                    .font(.system(size: 12.5))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            status
        }
    }

    @ViewBuilder private var status: some View {
        switch turn.state {
        case .running:
            HStack(spacing: 6) {
                if isPaused {
                    Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                    Text("Paused. Page actions wait until you resume.")
                } else {
                    ProgressView().controlSize(.mini)
                    Text(turn.answer.isEmpty ? "Working…" : "Writing…")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        case .done:
            EmptyView()
        case .cancelled:
            Label("Stopped", systemImage: "stop.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }

    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

private struct BrowserAssistantStepRow: View {
    let step: PCodeBrowserAssistant.Step
    let running: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Group {
                switch step.ok {
                case .some(true): Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .some(false): Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                case .none:
                    if running { Image(systemName: "circle.dotted").foregroundStyle(.secondary) }
                    else { Image(systemName: "circle").foregroundStyle(.tertiary) }
                }
            }
            .font(.system(size: 9.5))
            Text(step.name)
                .font(.system(size: 11, weight: .medium))
            if let summary = step.summary {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

private struct BrowserAssistantTabChips: View {
    let tabs: [PCodeBrowserAssistant.TabRef]
    var onRemove: ((UUID) -> Void)?
    var label: String?

    var body: some View {
        HStack(spacing: 4) {
            if let label {
                Text(label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if tabs.count <= 1 {
                chips
            } else {
                ViewThatFits(in: .horizontal) {
                    chips
                    ScrollView(.horizontal, showsIndicators: false) {
                        chips
                    }
                }
            }
        }
    }

    private var chips: some View {
        HStack(spacing: 4) {
            ForEach(tabs) { tab in
                HStack(spacing: 3) {
                    Image(systemName: "globe").font(.system(size: 9))
                    Text(tab.title).lineLimit(1).truncationMode(.tail)
                    if let onRemove {
                        Button {
                            onRemove(tab.id)
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .help("Don't share this tab")
                    }
                }
                .font(.system(size: 10.5))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .frame(maxWidth: 160)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .help(tab.host.isEmpty ? tab.title : "\(tab.title) — \(tab.host)")
            }
        }
    }
}

// MARK: - Approval

private struct BrowserAssistantApprovalCard: View {
    let approval: PCodeBrowserAssistant.Approval
    let respond: (PCodeBrowserAssistant.ApprovalChoice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("Allow this action?").font(.system(size: 12, weight: .semibold))
            }
            Text(approval.detail)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let tab = approval.tab {
                Text("in \(tab.title)\(tab.host.isEmpty ? "" : " · \(tab.host)")")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Button("Deny") { respond(.deny) }
                        .keyboardShortcut(.cancelAction)
                        .fixedSize()
                    Spacer(minLength: 4)
                    Button("Allow for This Request") { respond(.request) }
                        .fixedSize()
                    Button("Allow") { respond(.once) }
                        .keyboardShortcut(.defaultAction)
                        .fixedSize()
                }
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) {
                        Button("Deny") { respond(.deny) }
                            .keyboardShortcut(.cancelAction)
                        Spacer(minLength: 4)
                        Button("Allow") { respond(.once) }
                            .keyboardShortcut(.defaultAction)
                    }
                    Button("Allow for This Request") { respond(.request) }
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.orange.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.35)))
        )
    }
}

// MARK: - Composer

/// Captures the live tab scope the next Send will share so SwiftUI re-renders the scope
/// chips, blocked-profile notice, `+` menu, and Send button whenever the active store,
/// active tab, tab metadata, registry, or profile permissions change.
struct BrowserAssistantScopeSnapshot: Equatable {
    let nextScope: [PCodeBrowserAssistant.TabRef]
    let blockedScope: [PCodeBrowserAssistant.TabRef]
    let shareableTabs: [PCodeBrowserAssistant.TabRef]
    let isFollowingCurrentTab: Bool
    let canSend: Bool
    let canOpenBackgroundTab: Bool

    @MainActor
    init(assistant: PCodeBrowserAssistant) {
        nextScope = assistant.nextScope
        blockedScope = assistant.blockedScope
        shareableTabs = assistant.shareableTabs
        isFollowingCurrentTab = assistant.isFollowingCurrentTab
        canSend = assistant.canSend
        canOpenBackgroundTab = assistant.canOpenBackgroundTab
    }
}

private struct BrowserAssistantWorkspaceComposer: View {
    let assistant: PCodeBrowserAssistant
    @ObservedObject var workspace: PCodeWorkspace

    var body: some View {
        BrowserAssistantStoreComposer(
            assistant: assistant,
            registry: workspace.browserRegistry,
            store: workspace.displayedBrowserStore
        )
    }
}

private struct BrowserAssistantStoreComposer: View {
    let assistant: PCodeBrowserAssistant
    let registry: PCodeBrowserRegistry
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        BrowserAssistantLiveComposer(
            assistant: assistant,
            registry: registry,
            store: store,
            tab: store.activeTab,
            settings: store.settings
        )
    }
}

private struct BrowserAssistantLiveComposer: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    @ObservedObject var registry: PCodeBrowserRegistry
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore

    var body: some View {
        BrowserAssistantComposer(
            assistant: assistant,
            scope: BrowserAssistantScopeSnapshot(assistant: assistant)
        )
    }
}

private struct BrowserAssistantComposer: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    let scope: BrowserAssistantScopeSnapshot
    @FocusState private var focused: Bool
    @AppStorage(PCodeComposerStyle.key) private var style = PCodeComposerStyle.classic
    @ObservedObject private var typography = PCodeTypography.shared
    @Environment(\.colorScheme) private var colorScheme

    /// The panel's system colors, resolved for the appearance it is drawn in.
    private var theme: PCodeTranscriptTheme {
        func resolved(_ color: NSColor) -> NSColor {
            var result = color
            NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                result = color.usingColorSpace(.sRGB) ?? color
            }
            return result
        }
        return .make(background: resolved(.windowBackgroundColor), foreground: resolved(.labelColor))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let selection = assistant.selection {
                HStack(alignment: .top, spacing: 6) {
                    Rectangle().fill(Color.accentColor.opacity(0.6)).frame(width: 2)
                    Text(selection)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer(minLength: 0)
                    Button {
                        assistant.clearSelection()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Don't include the selection")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            composer
        }
        .padding(10)
        .onChange(of: assistant.focusToken, initial: true) { _, _ in focused = true }
    }

    private var composer: some View {
        // The shared tabs need the narrow panel's whole row, so the buttons stay by the text.
        let placement = PCodeComposerPlacement(style: style, scale: 1, buttonsFit: false)
        return PCodeComposerFrame(
            placement: placement,
            surface: PCodeComposerSurface(
                style: style, theme: theme, background: theme.background, focused: focused)
        ) {
            scopeRow.padding(.horizontal, 6)
        } leading: {
        } trailing: {
        } editor: {
            PCodeComposerEditorRow(placement: placement, height: .natural, onTap: { focused = true }) {
            } trailing: {
                buttons
            } editor: {
                TextField(assistant.isBusy ? "Working…" : "Ask about these tabs", text: $assistant.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Font(typography.snapshot.proseNSFont()))
                    .lineLimit(1...8)
                    .focused($focused)
                    .onKeyPress(.return, phases: .down) { press in
                        // Shift+Return keeps typing on a new line.
                        guard !press.modifiers.contains(.shift) else { return .ignored }
                        assistant.submit()
                        return .handled
                    }
                    .padding(.horizontal, PCodeComposerEditorView.horizontalInset + 5)
                    .padding(.vertical, style.verticalInset)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 5) {
            if assistant.isBusy {
                Button {
                    assistant.isPaused ? assistant.resume() : assistant.pause()
                } label: {
                    Image(systemName: assistant.isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.borderless)
                .help(assistant.isPaused ? "Resume page actions" : "Pause page actions")
                Button {
                    assistant.cancel()
                } label: {
                    PCodeComposerSendGlyph(symbol: "stop.fill", symbolSize: 9, filled: true)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(".", modifiers: .command)
                .help("Stop (⌘.)")
                .accessibilityLabel("Stop")
            } else {
                Button {
                    assistant.submit()
                } label: {
                    PCodeComposerSendGlyph(filled: scope.canSend)
                }
                .buttonStyle(.plain)
                .disabled(!scope.canSend)
                .help("Send (Return)")
                .accessibilityLabel("Send")
            }
        }
    }

    private var scopeRow: some View {
        HStack(spacing: 4) {
            let nextScope = scope.nextScope
            let blocked = scope.blockedScope
            if nextScope.isEmpty && !blocked.isEmpty {
                Label("This tab's profile doesn't allow agents", systemImage: "lock.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("Turn on agent control for the profile in Settings › Browser, or share another tab.")
            } else if nextScope.isEmpty {
                Text(scope.isFollowingCurrentTab ? "No tab to share. Open a page first." : "No tabs shared. Add one.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else if scope.isFollowingCurrentTab {
                BrowserAssistantTabChips(tabs: nextScope, label: "Current tab")
            } else {
                BrowserAssistantTabChips(tabs: nextScope, onRemove: { assistant.removeFromScope($0) }, label: "Sharing")
            }
            Menu {
                let shared = Set(nextScope.map(\.id))
                ForEach(scope.shareableTabs.filter { !shared.contains($0.id) && $0.agentAllowed }) { tab in
                    Button(tab.title) { assistant.addToScope(tab.id) }
                }
                Divider()
                Button("New Background Tab for Agent") { assistant.openBackgroundTabForAgent() }
                    .disabled(!scope.canOpenBackgroundTab)
                    .help(scope.canOpenBackgroundTab
                        ? "Open a blank tab behind this one and share only it"
                        : "This tab's profile doesn't allow agents")
                if !scope.isFollowingCurrentTab {
                    Divider()
                    Button("Use Current Tab Only") { assistant.followCurrentTab() }
                }
            } label: {
                Image(systemName: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .layoutPriority(1)
            .help("Share another tab")
            Spacer(minLength: 0)
        }
    }
}

// MARK: - History

/// Shown after resuming a saved conversation until the next Send: nothing it shared is
/// shared now, so its pages are offered for reopening and the user picks tabs again.
private struct BrowserAssistantRestoredPages: View {
    @ObservedObject var assistant: PCodeBrowserAssistant

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Resumed conversation", systemImage: "clock.arrow.circlepath")
                .font(.system(size: 11.5, weight: .semibold))
            Text("Earlier tabs and approvals aren't shared any more. Reopen a page or share a tab below to continue.")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(assistant.restoredPages, id: \.url) { page in
                HStack(spacing: 6) {
                    Image(systemName: "globe").font(.system(size: 9.5)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(page.title).font(.system(size: 11.5)).lineLimit(1).truncationMode(.tail)
                        Text(page.host).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button("Reopen") { assistant.reopen(page) }
                        .controlSize(.small)
                        .help("Open \(page.url) in a new tab (not shared until you add it)")
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}

/// Saved conversations: search, resume, delete one, or clear all.
private struct BrowserAssistantHistory: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    @ObservedObject var conversations: PCodeBrowserAssistantConversationStore
    @Binding var isShown: Bool
    @State private var query = ""
    @State private var confirmingClear = false

    init(assistant: PCodeBrowserAssistant, isShown: Binding<Bool>) {
        self.assistant = assistant
        conversations = assistant.conversations
        _isShown = isShown
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search conversations", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !conversations.records.isEmpty {
                    Button("Clear All") { confirmingClear = true }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    let matches = conversations.search(query)
                    if matches.isEmpty {
                        Text(conversations.records.isEmpty ? "No saved conversations yet." : "No matches.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                    ForEach(matches) { record in
                        row(record)
                    }
                    Text("Saved on this Mac. Resuming never re-shares tabs or approvals.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 6)
                }
                .padding(12)
            }
        }
        .confirmationDialog("Delete all saved conversations?", isPresented: $confirmingClear) {
            Button("Delete All", role: .destructive) { assistant.deleteAllConversations() }
        } message: {
            Text("This also clears the current conversation.")
        }
    }

    private func row(_ record: PCodeBrowserAssistantRecord) -> some View {
        let isCurrent = record.id == assistant.conversationID
        return HStack(alignment: .top, spacing: 6) {
            Button {
                assistant.resumeConversation(record.id)
                isShown = false
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(record.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        if isCurrent {
                            Text("Current").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.tint)
                        }
                    }
                    Text(Self.caption(record))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isCurrent ? "The conversation you're in" : "Resume this conversation")
            Button {
                assistant.deleteConversation(record.id)
            } label: {
                Image(systemName: "trash").font(.system(size: 10.5))
            }
            .buttonStyle(.borderless)
            .help("Delete this conversation")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(isCurrent ? 0.07 : 0.04)))
    }

    static func caption(_ record: PCodeBrowserAssistantRecord) -> String {
        let count = record.turns.count
        let when = RelativeDateTimeFormatter().localizedString(for: record.updatedAt, relativeTo: Date())
        let hosts = record.hosts.prefix(2).joined(separator: ", ")
        return (["\(count) message\(count == 1 ? "" : "s")", when] + (hosts.isEmpty ? [] : [hosts])).joined(separator: " · ")
    }
}
