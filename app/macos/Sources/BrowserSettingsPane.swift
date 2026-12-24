import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Browser

/// The side-pane browser's settings: where links open, tab archiving, which
/// sites the agent may open, and the address bar's search engine
/// (`BrowserSettingsStore`). Profiles are managed in the unified Profiles pane.
struct BrowserSettingsPane: View {
    @ObservedObject var store: BrowserSettingsStore = .shared
    @ObservedObject var filterLists: BrowserFilterListStore = .shared
    var onManageProfiles: () -> Void = {}

    @State private var newTrusted = ""
    @State private var newBlocked = ""
    @State private var newAllowlistedSite = ""
    /// Unapplied edits to the custom rules; nil shows the saved rules.
    @State private var customRulesDraft: String?
    /// Parsed rule/skipped counts for the custom-rules editor, updated off the main thread.
    @State private var customRulesSummary: (ruleCount: Int, skipped: Int) = (0, 0)
    /// Detected browser bookmark files, loaded once off the main thread.
    @State private var bookmarkLocations: [BrowserBookmarkLocation] = []

    @State private var installedProviders: [CredentialProviderKind] = []

    private var cliFillSettings: some View {
        Group {
            Picker("Fill logins with", selection: Binding(
                get: { store.settings.loginChoice }, set: { store.setLoginChoice($0) }
            )) {
                ForEach(BrowserLoginChoice.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .onAppear { installedProviders = CredentialService.availableProviders() }
            if store.settings.loginChoice != .manual && store.settings.loginChoice.providers(available: installedProviders).isEmpty {
                Label("No matching CLI found. Install a CLI and restart Pcode, or sign in manually.", systemImage: "info.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(CredentialProviderKind.allCases, id: \.self) { provider in
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 3) {
                        let installed = installedProviders.contains(provider)
                        Label(installed ? "CLI detected" : "CLI not found", systemImage: installed ? "checkmark.circle" : "minus.circle")
                            .font(.caption).foregroundStyle(.secondary)
                        Link("Setup guide", destination: provider == .bitwarden
                            ? URL(string: "https://bitwarden.com/help/cli/")!
                            : URL(string: "https://developer.1password.com/docs/cli/app-integration/")!)
                            .accessibilityLabel("\(provider.displayName) setup guide")
                    }
                } label: {
                    SettingLabel(provider.displayName, detail: provider == .bitwarden
                        ? "Sign in to the Bitwarden CLI (bw) in your own terminal. For Touch ID, we recommend CLI 2026.11.2+ and enabling biometrics in Bitwarden Desktop 2026.9.0+."
                        : "Install the 1Password CLI (op) and enable CLI integration in the 1Password desktop app.")
                }
            }
        }
    }

    private var passwordsSection: some View {
        Section {
            if #available(macOS 15.4, *) {
                BitwardenProfileSetting()
            }
            Toggle("Enable CLI Fill fallback", isOn: Binding(
                get: { store.settings.cliFillEnabled }, set: { store.setCLIFillEnabled($0) }
            ))
            .settingsAnchor("browser.passwords")
            if store.settings.cliFillEnabled {
                cliFillSettings
            }
        } header: {
            Text("Passwords & Login")
        } footer: {
            if store.settings.cliFillEnabled {
                Text("In regular tabs, use the key or right-click to Fill. This pauses the agent and asks only the selected CLI. Bitwarden unlock lasts for one Fill. Native Fill never asks for your vault password.")
                    .settingsFooter()
            }
        }
    }

    var body: some View {
        Form {
            Section("Profiles") {
                LabeledContent {
                    Button("Manage Profiles…") {
                        onManageProfiles()
                    }
                } label: {
                    SettingLabel(
                        "Browser profiles",
                        detail: "Browser profiles are unified with account profiles. "
                            + "New tabs in a project default to that project's profile.")
                }
                .settingsAnchor("browser.profiles")
            }

            Section("Appearance") {
                Picker(selection: Binding(get: { store.settings.addressPlacement }, set: { store.setAddressPlacement($0) })) {
                    Text("Automatic").tag(BrowserAddressPlacement.automatic)
                    Text("Sidebar").tag(BrowserAddressPlacement.alwaysSidebar)
                    Text("Integrated Toolbar").tag(BrowserAddressPlacement.toolbar)
                } label: {
                    SettingLabel(
                        "Address bar",
                        detail: "Automatic moves the address to the sidebar when the title bar is too narrow. Press ⌘L to edit.")
                }
                .pickerStyle(.menu)
                .settingsAnchor("browser.addressBar")
                if BrowserAdaptiveDark.isSupported {
                    Toggle(isOn: Binding(
                        get: { store.settings.adaptiveDarkMode.enabled },
                        set: { store.setAdaptiveDarkMode($0) }
                    )) {
                        SettingLabel(
                            "Darken light websites",
                            detail: "Uses Safari's Adaptive Dark Mode while Browser is dark. "
                                + "Use the moon in the address field to leave a site out.")
                    }
                    .settingsAnchor("browser.adaptiveDarkMode")
                }
            }

            Section("Links") {
                Picker(selection: Binding(get: { store.openLinksIn }, set: { store.setOpenLinksIn($0) })) {
                    ForEach(BrowserLinkTarget.allCases) { Text($0.label).tag($0) }
                } label: {
                    SettingLabel(
                        "Open links in",
                        detail: store.openLinksIn == .pcode
                            ? "Web links clicked in a session open as that session's tabs, using its profile and matching space."
                            : "Web links clicked in a session open in your macOS default browser.")
                }
                .pickerStyle(.menu)
                .settingsAnchor("browser.openLinks")
                if store.opensWebLinksInPcode {
                    Picker(selection: Binding(get: { store.sessionLinks }, set: { store.setSessionLinks($0) })) {
                        ForEach(SessionLinkMode.allCases) { Text($0.label).tag($0) }
                    } label: {
                        SettingLabel("Session links", detail: store.sessionLinks.detail)
                    }
                    .pickerStyle(.menu)
                }
                if store.openLinksIn == .pcode {
                    Toggle(isOn: Binding(get: { store.routeTerminalOpen }, set: { store.setRouteTerminalOpen($0) })) {
                        SettingLabel(
                            "Route terminal CLI commands ($BROWSER and open)",
                            detail: "Sets $BROWSER and shims open for http(s):// URLs in new Pcode terminals and agent "
                                + "shells (such as gcloud auth login and gh auth login). Non-URL open calls pass "
                                + "through to /usr/bin/open, and turning this off takes effect immediately.")
                    }
                }
            }

            Section("Idle Tabs") {
                Picker(selection: Binding(get: { store.autoArchive }, set: { store.setAutoArchive($0) })) {
                    ForEach(BrowserAutoArchive.allCases) { Text($0.label).tag($0) }
                } label: {
                    SettingLabel(
                        "Archive tabs",
                        detail: store.autoArchive == .never
                            ? "Browser tabs stay open until you close them."
                            : "Unpinned Browser tabs you haven't used for this long close into the Archive. "
                                + "Favourites, pinned tabs and tabs a session or agent is using are never archived.")
                }
                .pickerStyle(.menu)
                .settingsAnchor("browser.archiveTabs")
                Picker(selection: Binding(get: { store.autoUnload }, set: { store.setAutoUnload($0) })) {
                    ForEach(BrowserAutoUnload.allCases) { Text($0.label).tag($0) }
                } label: {
                    SettingLabel(
                        "Unload idle tabs",
                        detail: store.autoUnload == .never
                            ? "Tabs keep their pages in memory until you close or unload them."
                            : "Tabs you haven't used for this long, and background tabs when macOS runs low "
                                + "on memory, free their pages and reload when you go back. Tabs that are "
                                + "playing, downloading, on screen or in use by a session are left alone.")
                }
                .pickerStyle(.menu)
                .settingsAnchor("browser.unloadTabs")
            }

            Section("History") {
                Toggle(isOn: Binding(get: { store.saveAgentHistory }, set: { store.setSaveAgentHistory($0) })) {
                    SettingLabel(
                        "Save agent browsing history",
                        detail: "Save page URLs and titles separately for each profile, without address bar suggestions. "
                            + "Turning this off keeps past visits. Clear them in Profiles.")
                }
                .settingsAnchor("browser.agentHistory")
            }

            Section("Downloads") {
                Toggle(isOn: Binding(get: { store.autoSaveDownloads }, set: { store.setAutoSaveDownloads($0) })) {
                    SettingLabel(
                        "Save downloads automatically to Downloads folder",
                        detail: store.autoSaveDownloads
                            ? "Your downloads save straight to Downloads with unique filenames. Agent-triggered downloads still ask where to save."
                            : "Ask where to save every download.")
                }
                .settingsAnchor("browser.downloads")
            }

            Section("Content Blocking") {
                Toggle(isOn: Binding(
                    get: { store.contentBlocking.enabled },
                    set: { store.setContentBlockingEnabled($0) }
                )) {
                    SettingLabel(
                        "Block ads and trackers",
                        detail: "Blocks third-party ad networks and trackers and hides ad slots using WebKit content rules, "
                            + "plus any filter lists and custom rules below. Localhost and loopback pages are never blocked.")
                }
                .settingsAnchor("browser.contentBlocking")
            }
            if store.contentBlocking.enabled {
                filterListsSection
                customRulesSection
                hostSection(
                    "Blocking Disabled on Sites",
                    entries: store.contentBlocking.allowlistedHosts,
                    text: $newAllowlistedSite,
                    showSharedHostNote: false,
                    validate: { BrowserContentBlocking.normalizedSiteHost($0) != nil },
                    add: { store.addContentBlockingAllowlist($0) },
                    remove: { store.removeContentBlockingAllowlist($0) })
            }

            Section {
                Picker(selection: Binding(get: { store.trust.mode }, set: { store.setTrustMode($0) })) {
                    ForEach(BrowserTrust.Mode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                } label: {
                    SettingLabel(
                        "Agent access",
                        detail: store.trust.mode == .defaultUntrusted
                            ? "The agent asks before opening a site that isn't trusted."
                            : "The agent opens any site except blocked ones, which ask first.")
                }
                .pickerStyle(.segmented)
                .settingsAnchor("browser.agentAccess")
            } header: {
                Text("Agent Sites")
            } footer: {
                Text("Your own browsing is never checked.")
                    .settingsFooter()
            }

            hostSection(
                "Trusted Sites", entries: store.trust.trusted, text: $newTrusted,
                showSharedHostNote: true,
                add: { store.addTrusted($0) }, remove: { store.removeTrusted($0) })
            hostSection(
                "Blocked Sites", entries: store.trust.blocked, text: $newBlocked,
                showSharedHostNote: false,
                add: { store.addBlocked($0) }, remove: { store.removeBlocked($0) },
                footer: "An entry covers its subdomains. localhost, 127.0.0.1 and [::1] are always allowed.")

            searchSection

            bookmarksSection

            passwordsSection

            Section("Extensions") {
                BrowserExtensionsSettingsView(store: store)
                    .settingsAnchor("browser.extensions")
            }
        }
        .formStyle(.grouped)
        .task {
            bookmarkLocations = await Task.detached(priority: .utility) {
                BrowserBookmarkLocation.detected()
            }.value
        }
    }

    // MARK: Bookmarks

    private var bookmarksSection: some View {
        Section("Bookmarks") {
            LabeledContent {
                Menu("Import From") {
                    ForEach(Array(bookmarkLocations.enumerated()), id: \.offset) { _, location in
                        Button(location.displayName) { BrowserBookmarksController.importBookmarks(from: location) }
                    }
                    if !bookmarkLocations.isEmpty { Divider() }
                    Button("Bookmarks HTML File\u{2026}") { BrowserBookmarksController.importHTMLFile() }
                }
                .fixedSize()
            } label: {
                SettingLabel(
                    "Import bookmarks",
                    detail: "Bookmarks become pinned tabs in a new \u{201C}Imported from\u{201D} space, filed by their "
                        + "folders; Arc\u{2019}s favourites join your favourites. Pages you already pinned are skipped.")
            }
            .settingsAnchor("browser.bookmarks")
            LabeledContent {
                Button("Export\u{2026}") { BrowserBookmarksController.exportBookmarks() }
            } label: {
                SettingLabel(
                    "Export bookmarks",
                    detail: "Saves favourites and every space\u{2019}s pinned tabs as a bookmarks HTML file any browser can import.")
            }
        }
    }

    // MARK: Content blocking

    private var filterListsSection: some View {
        let subscribed = store.contentBlocking.filterLists
        let updating = subscribed.contains { filterLists.status[$0]?.isUpdating == true }
        return Section {
            ForEach(BrowserFilterList.allCases) { list in
                Toggle(isOn: Binding(
                    get: { store.contentBlocking.enabledFilterLists.contains(list.rawValue) },
                    set: { store.setFilterList(list, enabled: $0) }
                )) {
                    SettingLabel(list.title, detail: filterListDetail(list))
                }
            }
            LabeledContent {
                Button(updating ? "Updating…" : "Update Now") {
                    filterLists.updateNow(subscribed)
                }
                .disabled(updating || subscribed.isEmpty)
            } label: {
                SettingLabel(
                    "Update filter lists",
                    detail: "Subscribed lists also update automatically every few days.")
            }
        } header: {
            Text("Filter Lists")
        } footer: {
            if let error = filterLists.compileError {
                Text(error)
                    .settingsFooter(color: .red)
            } else {
                Text("Lists add to the built-in rules and also hide empty ad slots on the page.")
                    .settingsFooter()
            }
        }
    }

    private func filterListDetail(_ list: BrowserFilterList) -> String {
        let status = filterLists.status[list]
        var parts = [list.detail]
        if status?.isUpdating == true {
            parts.append("Downloading…")
        } else if let error = status?.error {
            parts.append("Last update failed: \(error)")
        } else if let updated = status?.lastUpdated {
            parts.append("Updated \(RelativeDateTimeFormatter().localizedString(for: updated, relativeTo: Date())).")
        } else if store.contentBlocking.enabledFilterLists.contains(list.rawValue) {
            parts.append("Not downloaded yet.")
        }
        return parts.joined(separator: " ")
    }

    private var customRulesSection: some View {
        let saved = store.contentBlocking.customRules
        let text = customRulesDraft ?? saved
        return Section {
            TextEditor(text: Binding(get: { text }, set: { customRulesDraft = $0 }))
                .font(.callout.monospaced())
                .frame(minHeight: 90)
                .accessibilityLabel("Custom content-blocking rules")
            HStack {
                if customRulesSummary.skipped > 0 {
                    Text("\(customRulesSummary.ruleCount) rules, \(customRulesSummary.skipped) not supported")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("\(customRulesSummary.ruleCount) rules")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Revert") { customRulesDraft = nil }
                    .disabled(text == saved)
                Button("Apply") {
                    store.setCustomContentRules(text)
                    customRulesDraft = nil
                }
                .disabled(text == saved)
            }
        } header: {
            Text("Custom Rules")
        } footer: {
            Text("Adblock Plus syntax, one rule per line: example.com or ||example.com^ blocks a domain, "
                + "@@||example.com^ allows it, example.com##.banner hides elements on a site, ##.banner hides them everywhere.")
                .settingsFooter()
        }
        .task(id: text) {
            let snapshot = text
            let isDraft = customRulesDraft != nil
            if isDraft {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if Task.isCancelled { return }
            }
            let summary = await Task.detached(priority: .utility) { () -> (Int, Int) in
                let output = BrowserFilterRuleConverter.convert(snapshot, bareHostsAsDomains: true)
                return (output.ruleCount, output.skipped)
            }.value
            guard !Task.isCancelled else { return }
            customRulesSummary = (ruleCount: summary.0, skipped: summary.1)
        }
    }

    // MARK: Trusted sites

    private func hostSection(
        _ title: String,
        entries: [String],
        text: Binding<String>,
        showSharedHostNote: Bool,
        validate: (String) -> Bool = { BrowserTrust.normalizedEntry($0) != nil },
        add: @escaping (String) -> Bool,
        remove: @escaping (String) -> Void,
        footer: String? = nil
    ) -> some View {
        let canAdd = validate(text.wrappedValue)
        let submit = {
            if add(text.wrappedValue) { text.wrappedValue = "" }
        }
        return Section {
            if entries.isEmpty {
                Text("None")
                    .foregroundStyle(.tertiary)
            }
            ForEach(entries, id: \.self) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if showSharedHostNote && DomainSuffix.isWildcardSharedHostingEntry(entry) {
                            Text("Allows all subdomains on this shared host")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 4)
                    Button {
                        remove(entry)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove \(entry)")
                    .accessibilityLabel("Remove \(entry)")
                }
            }
            HStack(spacing: 6) {
                TextField("Add site", text: text, prompt: Text("example.com"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if canAdd { submit() } }
                Button("Add", action: submit)
                    .disabled(!canAdd)
            }
        } header: {
            Text(title)
        } footer: {
            if let footer {
                Text(footer)
                    .settingsFooter()
            }
        }
    }

    // MARK: Search

    private var searchSection: some View {
        let problem = store.searchEngine.preset == .custom
            ? BrowserSearchEngine.validationError(forTemplate: store.searchEngine.customTemplate)
            : nil
        return Section {
            Picker(
                "Search engine",
                selection: Binding(
                    get: { store.searchEngine.preset },
                    set: { preset in
                        var engine = store.searchEngine
                        engine.preset = preset
                        store.setSearchEngine(engine)
                    }
                )
            ) {
                ForEach(BrowserSearchEngine.Preset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .pickerStyle(.menu)
            .settingsAnchor("browser.searchEngine")

            if store.searchEngine.preset == .custom {
                TextField(
                    "Search URL",
                    text: Binding(
                        get: { store.searchEngine.customTemplate },
                        set: { template in
                            var engine = store.searchEngine
                            engine.customTemplate = template
                            store.setSearchEngine(engine)
                        }
                    ),
                    prompt: Text("https://example.com/search?q=%s")
                )
            }
        } header: {
            Text("Search")
        } footer: {
            Group {
                if let problem {
                    Text("\(problem) Searches use Google until it's fixed.")
                        .settingsFooter(color: .red)
                } else if store.searchEngine.preset == .custom {
                    Text("Address bar text that isn't a URL searches here. %s is replaced by your search terms.")
                        .settingsFooter()
                } else {
                    Text("Address bar text that isn't a URL searches here.")
                        .settingsFooter()
                }
            }
        }
    }
}
