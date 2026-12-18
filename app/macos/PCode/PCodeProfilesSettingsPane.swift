import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Profiles

/// Unified profiles: folders, AI provider logins, and browser data stores (`PCodeProfileStore`).
struct PCodeProfilesSettingsPane: View {
    @ObservedObject var store: PCodeProfileStore = .shared

    @State private var selectedID: UUID = PCodeProfile.defaultID
    @State private var nameDraft = ""
    @State private var pendingDelete: PCodeProfile?
    @State private var pendingClearHistory: PCodeProfile?
    @State private var antigravityCodeDraft = ""

    private var selectedProfile: PCodeProfile {
        store.profile(id: selectedID) ?? store.profiles.first ?? .defaultProfile
    }

    private var trimmedNameDraft: String {
        nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form {
            profileSection
            foldersSection
            loginsSection
            PCodeProfileFallbacksSection(store: store, profile: selectedProfile)
            PCodeProfileMCPSection(store: store, profile: selectedProfile)
            PCodeProfileEnvSection(store: store, profile: selectedProfile)
            browserSection
        }
        .formStyle(.grouped)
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
                PCodeBrowserHistory.shared.clearAllHistory(profileID: profile.id)
            }
        } message: { _ in
            Text("Your visits and saved agent visits are deleted. Address bar suggestions start over. Cookies and logins are kept.")
        }
    }

    // MARK: Sections

    /// Picks the profile the rest of the form edits, and adds, renames or deletes profiles.
    private var profileSection: some View {
        Section {
            // Not "Profile" again: that's the section header right above.
            Picker("Editing", selection: $selectedID) {
                ForEach(store.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            .pickerStyle(.menu)
            .settingsAnchor("profiles.profile")

            LabeledContent("Name") {
                HStack(spacing: 6) {
                    TextField("Name", text: $nameDraft, prompt: Text("Profile name"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                        .onSubmit { commitName() }
                    if trimmedNameDraft != selectedProfile.name, !trimmedNameDraft.isEmpty {
                        Button("Save") { commitName() }
                            .controlSize(.small)
                    }
                }
            }

            HStack {
                Button("Delete Profile…") {
                    if !selectedProfile.isDefault {
                        pendingDelete = selectedProfile
                    }
                }
                .disabled(selectedProfile.isDefault)
                .help(selectedProfile.isDefault ? "The Default profile can't be deleted" : "Delete selected profile")
                Spacer()
                Button("Add Profile") { addProfile() }
                    .help("Add profile")
            }
        } header: {
            Text("Profile")
        } footer: {
            Text("Each profile keeps its own folders, AI logins, MCP sign-ins, environment variables and browser data.")
                .settingsFooter()
        }
    }

    private var foldersSection: some View {
        Section {
            if selectedProfile.isDefault {
                // The folders row is one or the other, so both carry the anchor.
                Text("Used for projects that don't match any other profile's folders or overrides.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .settingsAnchor("profiles.folders")
            } else {
                ForEach(selectedProfile.directories, id: \.self) { dir in
                    folderRow(dir)
                }
                HStack {
                    Spacer()
                    Button("Add Folder…") { pickFolder(for: selectedProfile.id) }
                }
                .settingsAnchor("profiles.folders")
            }
        } header: {
            Text("Folders")
        } footer: {
            if !selectedProfile.isDefault {
                Text(
                    selectedProfile.directories.isEmpty
                        ? "No folders attached. Add a root directory (e.g. ~/work) so repos inside it automatically use this profile."
                        : "Deepest matching folder wins. Per-project overrides can be set from a project's right-click menu."
                )
                .settingsFooter()
            }
        }
    }

    private func folderRow(_ dir: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text(dir)
                .font(.callout.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .help(dir)
            Spacer(minLength: 4)
            Button {
                store.removeDirectory(dir, from: selectedProfile.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Remove folder")
            .accessibilityLabel("Remove \(dir)")
        }
        .contextMenu {
            Button("Remove Folder") { store.removeDirectory(dir, from: selectedProfile.id) }
        }
    }

    private var loginsSection: some View {
        Section {
            ForEach(PCodeProfileStore.orderedAuthProviders, id: \.id) { item in
                providerLoginRow(providerID: item.id, label: item.label)
                    .settingsAnchor(PCodeSettingsSearch.Anchor.login(item.id))
            }

            if store.pendingAntigravityCode, store.activeSignIn?.profileID == selectedProfile.id {
                HStack(spacing: 6) {
                    TextField(
                        "Authorization code",
                        text: $antigravityCodeDraft,
                        prompt: Text("Paste authorization code or callback URL")
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submitAntigravityCode() }
                    Button("Submit") { submitAntigravityCode() }
                        .disabled(antigravityCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            PCodeProfileFormHeader(
                title: "AI Logins",
                isLoading: store.loadingStatusProfiles.contains(selectedProfile.id),
                refreshHelp: "Refresh login status",
                refresh: { store.refreshAuthStatus(for: selectedProfile.id) }
            )
        } footer: {
            if let msg = store.signInMessage, store.activeSignIn?.profileID == selectedProfile.id {
                Text(msg)
                    .settingsFooter()
                    .lineLimit(2)
            } else if let err = store.signInError, store.signInErrorProfileID == selectedProfile.id {
                Text(err)
                    .settingsFooter(color: .red)
                    .lineLimit(2)
            }
        }
    }

    private var browserSection: some View {
        Section {
            Toggle(
                "Allow agent to control this profile's browser tabs",
                isOn: Binding(
                    get: { store.profile(id: selectedProfile.id)?.allowAgent ?? true },
                    set: { allow in
                        let id = selectedProfile.id
                        // Site sessions outlive the last choice of password manager.
                        if allow {
                            let alert = NSAlert()
                            alert.messageText = "Allow agent control of signed-in tabs?"
                            alert.informativeText = "Agents may use sites you’re signed in to in “\(selectedProfile.name)”. This also closes any protected view using this profile. Sign out first if you don’t want to share those sessions."
                            alert.addButton(withTitle: "Cancel")
                            alert.addButton(withTitle: "Allow Agent Control")
                            guard alert.runModal() == .alertSecondButtonReturn else { return }
                        }
                        store.setAllowAgent(allow, forProfile: id)
                    }
                )
            )
            .toggleStyle(.pcodeSettingsSwitch)
            .settingsAnchor("profiles.allowAgent")

            if PCodeBrowserSettingsStore.shared.requiresPageApproval(selectedProfile.id) {
                Text("This profile shares website logins with protected browsing. Agents need your approval for each page and each click, even after Bitwarden is removed.")
                    .settingsFooter()
            }

            LabeledContent {
                Button("Clear Browsing History…") {
                    pendingClearHistory = selectedProfile
                }
            } label: {
                PCodeSettingLabel("Browsing history", detail: "Includes your visits and saved agent visits. Cookies and logins are kept.")
            }
            .settingsAnchor("profiles.history")
        } header: {
            Text("Browser")
        } footer: {
            Text("Each profile keeps its own cookies, logins and history, and is used by default for new browser tabs in matching projects.")
                .settingsFooter()
        }
    }

    private func providerLoginRow(providerID: String, label: String) -> some View {
        let status = store.authStatusByProfile[selectedProfile.id]?[providerID]
        let isSigningInThis = store.activeSignIn?.profileID == selectedProfile.id
            && store.activeSignIn?.provider == providerID
        let isAnySigningIn = store.activeSignIn != nil

        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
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
    }

    // MARK: Actions

    private func addProfile() {
        let created = store.addProfile(name: "")
        selectedID = created.id
        nameDraft = created.name
        refreshStatus(for: created.id)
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
        let trimmed = trimmedNameDraft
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

    private func isPresent<T>(_ binding: Binding<T?>) -> Binding<Bool> {
        optionalPresence(binding)
    }
}

/// A grouped-form section header: the title, plus an optional refresh button that
/// becomes a spinner while loading.
private struct PCodeProfileFormHeader: View {
    let title: String
    var isLoading = false
    var refreshHelp = "Refresh"
    var refresh: (() -> Void)?

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if let refresh {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Button(action: refresh) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help(refreshHelp)
                    .accessibilityLabel(refreshHelp)
                }
            }
        }
    }
}

/// The rounded box settings lists sit in.
struct PCodeSettingsListBackground: View {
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
func optionalPresence<T>(_ binding: Binding<T?>) -> Binding<Bool> {
    Binding(
        get: { binding.wrappedValue != nil },
        set: { if !$0 { binding.wrappedValue = nil } }
    )
}

/// A section title with a refresh button that becomes a spinner while loading.
struct PCodeSectionHeader: View {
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
struct PCodeProfileFallbacksSection: View {
    @ObservedObject var store: PCodeProfileStore
    let profile: PCodeProfile

    @State private var showingAdd = false

    private var catalog: PCodeFallbackCatalog? { store.fallbackCatalogByProfile[profile.id] }
    private var isLoading: Bool { store.loadingFallbackCatalogProfiles.contains(profile.id) }
    private var entries: [String] { store.profile(id: profile.id)?.fallbackModels ?? profile.fallbackModels }

    var body: some View {
        Section {
            if entries.isEmpty {
                Text("No backup models configured. Add one or more models or /chains to use automatically when rate limited.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(entries.enumerated()), id: \.element) { idx, spec in
                    backupRow(spec: spec, index: idx, count: entries.count)
                }
            }

            HStack {
                Spacer()
                Button("Add Backup…") {
                    if catalog == nil, !isLoading {
                        store.refreshFallbackCatalog(for: profile.id)
                    }
                    showingAdd = true
                }
            }
            .settingsAnchor("profiles.fallbacks")
            .sheet(isPresented: $showingAdd) {
                PCodeAddFallbackSheet(store: store, profileID: profile.id)
            }
        } header: {
            PCodeProfileFormHeader(
                title: "Rate-Limit Backups",
                isLoading: isLoading,
                refreshHelp: "Refresh backups and available models",
                refresh: {
                    store.reload()
                    store.refreshFallbackCatalog(for: profile.id)
                }
            )
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let err = store.fallbackCatalogErrorByProfile[profile.id] {
                    Text(err)
                        .settingsFooter(color: .red)
                        .lineLimit(2)
                }
                Text(
                    "When a turn hits a rate limit or quota error, pcode automatically tries these in order, skipping the model that just failed. Add multiple so another backup is available if you're already using the first."
                )
                .settingsFooter()
            }
        }
    }

    private func backupRow(spec: String, index: Int, count: Int) -> some View {
        let display = PCodeProfileStore.formatFallbackDisplay(spec, catalog: catalog)
        return HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 14, alignment: .trailing)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if display.isChain {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption)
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
                        .font(.caption)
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
                        .font(.caption)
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
        .contextMenu {
            Button("Move Up") { store.moveFallbackModel(at: index, by: -1, in: profile.id) }
                .disabled(index == 0)
            Button("Move Down") { store.moveFallbackModel(at: index, by: 1, in: profile.id) }
                .disabled(index >= count - 1)
            Divider()
            Button("Remove Backup") { store.removeFallbackModel(spec, from: profile.id) }
        }
    }
}

/// Searchable list of a profile's available models and `/chain`s, plus a field
/// for typing any valid spec. Shared by the backup sheet and the team sheet.
/// `team:` specs are never listed or accepted.
struct PCodeModelSpecPicker: View {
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
struct PCodeAddFallbackSheet: View {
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
struct PCodeProfileTeamsSection: View {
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
struct PCodeTeamSheet: View {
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
struct PCodeProfileMCPSection: View {
    @ObservedObject var store: PCodeProfileStore
    let profile: PCodeProfile

    @State private var showingAdd = false
    @State private var pendingRemove: PCodeMCPServer?

    private var status: PCodeMCPStatus? { store.mcpStatusByProfile[profile.id] }
    private var isLoading: Bool { store.loadingMCPProfiles.contains(profile.id) }

    var body: some View {
        Section {
            if let configError = status?.error {
                Text(configError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let servers = status?.servers, !servers.isEmpty {
                ForEach(servers) { server in
                    serverRow(server)
                }
            } else if status != nil {
                Text("No MCP servers configured.")
                    .foregroundStyle(.secondary)
            } else if isLoading {
                Text("Checking…")
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Open mcp.json") { openConfig() }
                    .disabled(status == nil)
                    .help("Edit local (stdio) servers and advanced options")
                Spacer()
                Button("Add Remote Server…") { showingAdd = true }
            }
            .settingsAnchor("profiles.mcp")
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
        } header: {
            PCodeProfileFormHeader(
                title: "MCP Servers",
                isLoading: isLoading,
                refreshHelp: "Refresh MCP servers",
                refresh: { store.refreshMCPStatus(for: profile.id) }
            )
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let msg = store.mcpSignInMessage, store.activeMCPSignIn?.profileID == profile.id {
                    Text(msg)
                        .settingsFooter()
                        .lineLimit(2)
                } else if let err = store.mcpErrorByProfile[profile.id] {
                    Text(err)
                        .settingsFooter(color: .red)
                        .lineLimit(3)
                }
                Text(
                    profile.isDefault
                        ? "Server definitions are shared by all profiles. On Default, \"Default on\" edits mcp.json, which every profile without its own choice follows. Sign-ins are per profile."
                        : "Server definitions are shared by all profiles. Sign-ins and which servers start on by default are per profile."
                )
                .settingsFooter()
            }
        }
    }

    private func serverRow(_ server: PCodeMCPServer) -> some View {
        let isSigningInThis = store.activeMCPSignIn?.profileID == profile.id
            && store.activeMCPSignIn?.server == server.name
        let isAnySigningIn = store.activeMCPSignIn != nil

        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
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
                    .toggleStyle(.pcodeSettingsSwitch)
                    .controlSize(.mini)
                    .font(.caption)
                    .help("Start this server enabled in new sessions using this profile")

                    Menu {
                        serverMenuItems(server)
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
        .contextMenu { serverMenuItems(server) }
    }

    @ViewBuilder
    private func serverMenuItems(_ server: PCodeMCPServer) -> some View {
        if server.defaultIsProfileOverride, !profile.isDefault {
            Button("Reset Default to Inherited") {
                store.setMCPDefault(nil, server: server.name, profileID: profile.id)
            }
        }
        Button("Remove…", role: .destructive) { pendingRemove = server }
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
struct PCodeAddMCPServerSheet: View {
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
struct PCodeProfileEnvSection: View {
    @ObservedObject var store: PCodeProfileStore
    let profile: PCodeProfile

    @State private var editor: PCodeEnvVarSheet.Mode?
    @State private var pendingDelete: PCodeProfileEnvVar?

    private var vars: [PCodeProfileEnvVar]? { store.envVarsByProfile[profile.id] }
    private var isLoading: Bool { store.loadingEnvProfiles.contains(profile.id) }

    var body: some View {
        Section {
            if let vars, !vars.isEmpty {
                ForEach(vars) { envVar in
                    varRow(envVar)
                }
            } else if vars != nil {
                Text("No variables. Add API keys or tokens this profile's sessions need.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if isLoading {
                Text("Checking…")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Add Variable…") { editor = .add }
            }
            .settingsAnchor("profiles.env")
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
        } header: {
            PCodeProfileFormHeader(
                title: "Environment & Secrets",
                isLoading: isLoading,
                refreshHelp: "Refresh variables",
                refresh: { store.refreshEnvVars(for: profile.id) }
            )
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let err = store.envErrorByProfile[profile.id] {
                    Text(err)
                        .settingsFooter(color: .red)
                        .lineLimit(3)
                }
                Text(
                    "Hidden variables are still available to pcode itself (for example provider API keys and $\u{2060}{VAR} in mcp.json), but not to commands the agent runs. Values are never shown. Changes apply to new sessions."
                )
                .settingsFooter()
            }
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
                .toggleStyle(.pcodeSettingsSwitch)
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
            .accessibilityLabel("Delete \(envVar.name)")
        }
        .contextMenu {
            Button("Replace Value…") { editor = .edit(envVar) }
            Button("Delete…", role: .destructive) { pendingDelete = envVar }
        }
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
struct PCodeEnvVarSheet: View {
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
