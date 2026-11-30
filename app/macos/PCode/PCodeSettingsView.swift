import AppKit
import SwiftUI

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

    func show() {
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

struct PCodeSettingsView: View {
    @ObservedObject var typography: PCodeTypography = .shared
    @ObservedObject var modelAccess: PCodeModelAccess = .shared

    @State private var monoFamilies: [String] = []
    @State private var allFamilies: [String] = []
    @State private var sandboxDefaultOn: Bool = PCodeSandboxState.fromPreferences().defaultEnabled

    /// The tab shown last, so Settings reopens where it was left.
    @AppStorage("PCodeSettingsTab") private var selectedTab = "general"

    var body: some View {
        TabView(selection: $selectedTab) {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            PCodeBrowserSettingsPane()
                .tabItem { Label("Browser", systemImage: "globe") }
                .tag("browser")
        }
        .padding(.top, 8)
    }

    private var generalTab: some View {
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
                        primaryFamilies: monoFamilies,
                        allFamilies: allFamilies,
                        supportsMonospaceFilter: true
                    )
                }

                settingRow("Prose Font") {
                    VStack(alignment: .leading, spacing: 4) {
                        PCodeFontFamilyPicker(
                            selection: $typography.proseFamily,
                            defaultLabel: "System (SF Pro)",
                            primaryFamilies: allFamilies,
                            allFamilies: allFamilies,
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
            }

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
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            sandboxDefaultOn = PCodeSandboxState.fromPreferences().defaultEnabled
            if allFamilies.isEmpty {
                let discovered = PCodeTypography.discoverSystemFontFamilies()
                allFamilies = discovered.all
                monoFamilies = discovered.monospace
            }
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

    private var isAtDefaults: Bool {
        typography.style == .sansAndMono
            && typography.size == PCodeTypography.defaultSize
            && typography.weight == .medium
            && typography.proseFamily == nil
            && typography.codeFamily == nil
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

    private func settingRow<Content: View>(
        _ label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        PCodeSettingRow(label: label, content: content)
    }
}

/// A right-aligned label and its control, as every settings tab lays them out.
private struct PCodeSettingRow<Content: View>: View {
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

// MARK: - Browser

/// The side-pane browser's settings: profiles, which sites the agent may
/// open, and the address bar's search engine (`PCodeBrowserSettingsStore`).
private struct PCodeBrowserSettingsPane: View {
    @ObservedObject var store: PCodeBrowserSettingsStore = .shared

    @State private var renaming: PCodeBrowserProfile?
    @State private var renameText = ""
    @State private var pendingDelete: PCodeBrowserProfile?
    @State private var pendingClear: PCodeBrowserProfile?
    @State private var newTrusted = ""
    @State private var newBlocked = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PCodeSettingRow(label: "Profiles") { profiles }
            Divider()
            PCodeSettingRow(label: "Agent Sites") { trust }
            Divider()
            PCodeSettingRow(label: "Search") { search }
        }
        .padding(20)
        .frame(width: 480)
        .alert("Rename Profile", isPresented: isPresent($renaming)) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let renaming { store.renameProfile(renaming.id, to: renameText) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.name ?? "")”?",
            isPresented: isPresent($pendingDelete),
            presenting: pendingDelete
        ) { profile in
            Button("Delete Profile", role: .destructive) { store.deleteProfile(profile.id) }
        } message: { _ in
            Text("Its cookies, site data and browsing history are deleted.")
        }
        .confirmationDialog(
            "Clear browsing history for “\(pendingClear?.name ?? "")”?",
            isPresented: isPresent($pendingClear),
            presenting: pendingClear
        ) { profile in
            Button("Clear History", role: .destructive) {
                PCodeBrowserHistory.shared.clear(profileID: profile.id)
            }
        } message: { _ in
            Text("Address bar suggestions start over. Cookies and logins are kept.")
        }
    }

    // MARK: Profiles

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(spacing: 0) {
                ForEach(Array(store.profiles.enumerated()), id: \.element.id) { index, profile in
                    if index > 0 { Divider() }
                    profileRow(profile)
                }
            }
            .frame(width: 330)
            .background(listBackground)

            Button("Add Profile") {
                if let profile = store.addProfile(name: "") {
                    startRename(profile)
                }
            }
            .controlSize(.small)
            .disabled(!store.canCreateProfiles)

            Text(store.canCreateProfiles
                ? "Each profile keeps its own cookies, logins and history. Turn off Agent to keep the agent out of a profile's tabs."
                : "Extra profiles need macOS 14 or later.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func profileRow(_ profile: PCodeBrowserProfile) -> some View {
        HStack(spacing: 8) {
            Text(profile.name)
                .lineLimit(1)
                .truncationMode(.tail)
            if profile.isDefault {
                Text("Built-in")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            Toggle(
                "Agent",
                isOn: Binding(
                    get: { store.profile(id: profile.id)?.allowAgent ?? true },
                    set: { store.setAllowAgent($0, forProfile: profile.id) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Let the agent control this profile's tabs")
            Menu {
                Button("Rename…") { startRename(profile) }
                Button("Clear Browsing History…") { pendingClear = profile }
                if !profile.isDefault {
                    Divider()
                    Button("Delete…", role: .destructive) { pendingDelete = profile }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func startRename(_ profile: PCodeBrowserProfile) {
        renameText = profile.name
        renaming = profile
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
                add: { store.addTrusted($0) }, remove: { store.removeTrusted($0) })
            hostList(
                "Blocked", entries: store.trust.blocked, text: $newBlocked,
                add: { store.addBlocked($0) }, remove: { store.removeBlocked($0) })

            Text("An entry covers its subdomains. localhost and 127.0.0.1 are always allowed.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func hostList(
        _ title: String,
        entries: [String],
        text: Binding<String>,
        add: @escaping (String) -> Bool,
        remove: @escaping (String) -> Void
    ) -> some View {
        let canAdd = PCodeBrowserTrust.normalizedEntry(text.wrappedValue) != nil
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
                            Text(entry)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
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
            selection = family
            isPresented = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 12)

                Text(label)
                    .font(previewFont(for: family))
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
