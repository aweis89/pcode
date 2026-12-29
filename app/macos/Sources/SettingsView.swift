import AppKit
import SwiftUI

/// Coordinates ⌘F / Edit > Find requests from `SettingsController` to `SettingsView`.
@MainActor
final class SettingsSearchFocus: ObservableObject {
    static let shared = SettingsSearchFocus()
    @Published private(set) var requestCount = 0

    func requestFocus() {
        requestCount &+= 1
    }
}

/// Presents the native macOS Pcode Settings window (⌘,).
@MainActor
final class SettingsController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    static let shared = SettingsController()

    /// The window opens at this size and can grow; panes scroll rather than resize it.
    static let defaultContentSize = NSSize(width: 780, height: 580)
    static let minimumContentSize = NSSize(width: 680, height: 440)

    private init() {
        let hostingController = NSHostingController(rootView: SettingsView())
        // A fixed frame: the window must not jump in size when the pane changes.
        hostingController.sizingOptions = []
        let window = NSWindow(contentViewController: hostingController)
        // The title names the pane, as System Settings does. A callback, not
        // `Self.shared`, which is still initializing when the view first appears.
        hostingController.rootView = SettingsView(onPaneChange: { [weak window] pane in
            window?.title = pane.title
        })
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.isRestorable = false
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.contentMinSize = Self.minimumContentSize
        window.setFrameAutosaveName("PCodeSettingsWindow")
        if !window.setFrameUsingName("PCodeSettingsWindow") {
            window.setContentSize(Self.defaultContentSize)
            window.center()
        }

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Opens Settings on `tab`: a pane tag, or a search entry id such as `general.sandbox`,
    /// which also scrolls to and highlights that row.
    func show(tab: String? = nil) {
        if let tab {
            if let entry = SettingsSearch.entry(id: tab), entry.anchor != nil {
                SettingsNavigator.shared.open(entry)
            } else {
                UserDefaults.standard.set(SettingsPane(tag: tab).rawValue, forKey: SettingsPane.storageKey)
            }
        }
        present()
    }

    /// Opens Settings at a search hit (the ⌘K palette's Settings rows).
    func show(_ entry: SettingsSearch.Entry) {
        SettingsNavigator.shared.open(entry)
        present()
    }

    private func present() {
        ProfileStore.shared.reload()
        AgentSettingsStore.shared.reload()
        guard let window else { return }
        // A harness-launched test app (PCODE_BACKGROUND_LAUNCH) stays behind the user's
        // apps, as `WorkspaceController` does, so deep links can be checked unseen.
        if ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil && !NSApp.isActive {
            window.orderBack(nil)
            return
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
        Typography.shared.increaseSize()
    }

    @IBAction func decreaseFontSize(_ sender: Any?) {
        Typography.shared.decreaseSize()
    }

    @IBAction func resetFontSize(_ sender: Any?) {
        Typography.shared.resetSize()
    }

    @IBAction func find(_ sender: Any?) {
        SettingsSearchFocus.shared.requestFocus()
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSControl)?.tag
        guard tag == nil || tag == Int(NSTextFinder.Action.showFindInterface.rawValue) else { return }
        SettingsSearchFocus.shared.requestFocus()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(performFindPanelAction(_:)) {
            return menuItem.tag == Int(NSTextFinder.Action.showFindInterface.rawValue)
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        hide()
    }

    @objc func cancel(_ sender: Any?) {
        hide()
    }
}

/// One page of Settings. The raw value is the tag `show(tab:)` and
/// `UserDefaults["PCodeSettingsTab"]` use, so keep existing ones stable.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case appearance
    case transcript
    case editor
    case speech
    case shortcuts
    case providers
    case extensions
    case profiles
    case agents
    case memory
    case browser
    case notifications
    case phone
    case languageServers

    static let storageKey = "PCodeSettingsTab"

    /// Sidebar groups, separated by a gap: providers first, since nothing works without one,
    /// then the app, who answers, and what's around it.
    static let groups: [[SettingsPane]] = [
        [.providers],
        [.general, .appearance, .transcript, .editor, .speech, .shortcuts],
        [.profiles, .agents, .memory, .browser],
        [.phone, .extensions, .notifications, .languageServers],
    ]

    /// Resolves any saved or requested tag, including retired ones, to a pane.
    init(tag: String) {
        let normalized = AgentSettings.normalizedSettingsTab(tag)
        switch normalized {
        case "advanced": self = .editor
        default: self = SettingsPane(rawValue: normalized) ?? .general
        }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .transcript: "Transcript"
        case .editor: "Editor"
        case .speech: "Speech"
        case .shortcuts: "Keyboard Shortcuts"
        case .providers: "Providers"
        case .profiles: "Profiles"
        case .agents: "Agents"
        case .memory: "Memory"
        case .browser: "Browser"
        case .extensions: "Extensions"
        case .notifications: "Notifications"
        case .phone: "Phone"
        case .languageServers: "Language Servers"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "textformat"
        case .transcript: "text.bubble"
        case .editor: "keyboard"
        case .speech: "mic"
        case .shortcuts: "command"
        case .providers: "sparkles"
        case .profiles: "person.crop.circle"
        case .agents: "person.2"
        case .memory: "brain"
        case .browser: "globe"
        case .extensions: "puzzlepiece.extension"
        case .notifications: "bell.badge"
        case .phone: "iphone"
        case .languageServers: "curlybraces"
        }
    }

    /// The sidebar icon's tile colour, as System Settings does.
    var tint: Color {
        switch self {
        case .general: .gray
        case .appearance: .blue
        case .transcript: .indigo
        case .editor: .teal
        case .speech: .pink
        case .shortcuts: .mint
        case .providers: .blue
        case .profiles: .orange
        case .agents: .purple
        case .memory: .pink
        case .browser: .cyan
        case .extensions: .brown
        case .notifications: .red
        case .phone: .green
        case .languageServers: .gray
        }
    }
}

/// Mouse clicks, search edits and field arrows all select *and* reveal a row. A List
/// won't write its binding again when the user clicks an already selected result.
@MainActor
struct SettingsResultSelection {
    private(set) var id: String?

    enum Action {
        case first, move(Int), pick(String?), submit
    }

    mutating func apply(
        _ action: Action, results: [SettingsSearch.Entry], changes: [SettingsChange]?,
        open: (SettingsSearch.Entry) -> Void
    ) {
        // Changed rows have their own ids: several can point to one setting.
        let rows = changes?.map { (id: $0.id, entry: $0.entry) } ?? results.map { (id: $0.id, entry: $0) }
        let index: Int?
        switch action {
        case .first: index = rows.indices.first
        case .move(let delta):
            guard !rows.isEmpty else { id = nil; return }
            let current = rows.firstIndex { $0.id == id } ?? (delta > 0 ? -1 : 0)
            index = ((current + delta) % rows.count + rows.count) % rows.count
        case .pick(let picked): index = rows.firstIndex { $0.id == picked }
        case .submit: index = rows.firstIndex { $0.id == id }
        }
        let row = index.map { rows[$0] }
        id = row?.id
        if let row { open(row.entry) }
    }
}

/// Settings: a sidebar of panes, each a grouped form filling the detail column.
struct SettingsView: View {
    /// The pane shown last, so Settings reopens where it was left.
    @AppStorage(SettingsPane.storageKey) private var selectedTag = SettingsPane.general.rawValue
    var onPaneChange: (SettingsPane) -> Void = { _ in }
    @ObservedObject private var navigator = SettingsNavigator.shared
    @ObservedObject private var searchFocus: SettingsSearchFocus
    @StateObject private var lspModel = LSPSettingsModel()

    @State private var searchQuery = ""
    @FocusState private var isSearchFocused: Bool
    @State private var resultSelection = SettingsResultSelection()

    /// Rebuild the dynamic index when typing, not again on every selection or highlight.
    @State private var searchResults: [SettingsSearch.Entry] = []

    /// The Changed filter: list the settings that aren't at their defaults instead of the panes.
    @State private var showsChanges = false
    @State private var changes: [SettingsChange] = []

    @MainActor
    init(
        onPaneChange: @escaping (SettingsPane) -> Void = { _ in },
        searchFocus: SettingsSearchFocus = .shared
    ) {
        self.onPaneChange = onPaneChange
        self.searchFocus = searchFocus
    }

    private var visibleChanges: [SettingsChange] { SettingsChanges.matching(searchQuery, in: changes) }

    private var selection: Binding<SettingsPane?> {
        Binding(
            get: { SettingsPane(tag: selectedTag) },
            set: { if let pane = $0 { selectedTag = pane.rawValue } })
    }

    var body: some View {
        let pane = SettingsPane(tag: selectedTag)
        HStack(spacing: 0) {
            sidebar
                .frame(width: 210)
            Divider()
            // Only the detail column: sidebar search rows share their entries' ids.
            ScrollViewReader { proxy in
                detail(for: pane)
                    .toggleStyle(.pcodeSettings)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .task(id: navigator.request) { await reveal(navigator.request, proxy: proxy) }
            }
        }
        .frame(
            minWidth: SettingsController.minimumContentSize.width,
            maxWidth: .infinity,
            minHeight: SettingsController.minimumContentSize.height,
            maxHeight: .infinity)
        .pcodePalette()
        .background {
            Button("Find") { focusSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .onAppear { onPaneChange(pane) }
        .onChange(of: selectedTag) { _, next in
            let resolved = SettingsPane(tag: next)
            if resolved.rawValue != next { selectedTag = resolved.rawValue }
            onPaneChange(resolved)
        }
        .onChange(of: searchFocus.requestCount) { _, _ in
            focusSearch()
        }
    }

    private func focusSearch() {
        isSearchFocused = true
        guard !searchQuery.isEmpty else { return }
        let expected = searchQuery
        DispatchQueue.main.async {
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.string == expected {
                editor.selectAll(nil)
                return
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.string == expected {
                    editor.selectAll(nil)
                }
            }
        }
    }

    /// Scrolls the requested row into view once the pane (and any disclosure it opened) has laid out.
    private func reveal(_ request: SettingsNavigator.Request?, proxy: ScrollViewProxy) async {
        guard let request else { return }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, request == navigator.request else { return }
        // A covered Settings window can drop an animated scroll altogether. Land immediately;
        // the row highlight supplies the visual cue, including when re-opening the same pane.
        proxy.scrollTo(request.anchor, anchor: .center)
        navigator.finish(request)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                SettingsSearchField(
                    query: $searchQuery,
                    isFocused: $isSearchFocused,
                    move: { select(.move($0)) },
                    submit: { select(.submit) })
                Toggle(isOn: $showsChanges) {
                    HStack(spacing: 4) {
                        Image(systemName: showsChanges
                            ? "line.3.horizontal.decrease.circle.fill"
                            : "line.3.horizontal.decrease")
                            .font(.system(size: 12, weight: showsChanges ? .semibold : .regular))
                        if showsChanges, !changes.isEmpty {
                            Text("\(changes.count)")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(showsChanges ? Color.white : Color.secondary)
                    .padding(.horizontal, showsChanges && !changes.isEmpty ? 7 : 0)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(
                        Capsule(style: .continuous)
                            .fill(showsChanges ? Color.accentColor : Color.clear)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .toggleStyle(.button)
                .buttonStyle(.plain)
                .help(showsChanges ? "Show all settings" : "Show only settings changed from their defaults")
                .accessibilityLabel("Changed settings only")
                .accessibilityValue(showsChanges ? (changes.isEmpty ? "On" : "On, \(changes.count) changed") : "Off")
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 6)
            if showsChanges {
                SettingsChangeList(
                    changes: visibleChanges,
                    isSearching: !PickMatch.terms(searchQuery).isEmpty,
                    selection: resultBinding,
                    onReset: { change in
                        SettingsChanges.reset(change)
                        reloadChanges()
                    })
                    .onReceive(SettingsChanges.updates) {
                        // The window lives on after it closes; coming back to it is an update too.
                        if SettingsController.shared.window?.isVisible == true { reloadChanges() }
                    }
            } else if PickMatch.terms(searchQuery).isEmpty {
                paneList
            } else {
                searchResultList
            }
        }
        .onChange(of: searchQuery) { _, query in
            searchResults = SettingsSearch.results(for: query, in: SettingsSearch.entries)
            selectFirstMatch()
        }
        .onChange(of: showsChanges) { _, shown in
            if shown { reloadChanges() }
            selectFirstMatch()
        }
    }

    private var paneList: some View {
        let activePane = SettingsPane(tag: selectedTag)
        return List(selection: selection) {
            ForEach(Array(SettingsPane.groups.enumerated()), id: \.offset) { _, group in
                Section {
                    ForEach(group) { pane in
                        SettingsSidebarRow(pane: pane, isSelected: pane == activePane).tag(pane)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private var resultBinding: Binding<String?> {
        Binding(get: { resultSelection.id }, set: { select(.pick($0)) })
    }

    private var searchResultList: some View {
        let results = searchResults
        return List(selection: resultBinding) {
            if results.isEmpty {
                Text("No Results")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .selectionDisabled()
            }
            ForEach(results) { entry in
                SettingsSearchResultRow(entry: entry).tag(entry.id)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Settings search results")
    }

    private func select(_ action: SettingsResultSelection.Action) {
        resultSelection.apply(action, results: searchResults, changes: showsChanges ? visibleChanges : nil) {
            navigator.open($0)
        }
    }

    private func selectFirstMatch() {
        select(showsChanges || !PickMatch.terms(searchQuery).isEmpty ? .first : .pick(nil))
    }

    private func reloadChanges() {
        let next = SettingsChanges.current()
        guard next != changes else { return }
        changes = next
        if let id = resultSelection.id, !visibleChanges.contains(where: { $0.id == id }) {
            select(.pick(nil))
        }
    }

    @ViewBuilder
    private func detail(for pane: SettingsPane) -> some View {
        switch pane {
        case .general: GeneralSettingsPane()
        case .appearance: AppearanceSettingsPane()
        case .transcript: TranscriptSettingsPane()
        case .editor: EditorSettingsPane()
        case .speech: SpeechSettingsPane()
        case .shortcuts: ShortcutsSettingsPane()
        case .providers: ProvidersSettingsPane()
        case .profiles: ProfilesSettingsPane()
        case .agents: AgentsSettingsPane()
        case .memory: MemorySettingsPane()
        case .browser: BrowserSettingsPane()
        case .extensions: ExtensionsSettingsPane()
        case .notifications: NotificationSettingsPane()
        case .phone: PhoneSettingsPane()
        case .languageServers: LSPSettingsPane(model: lspModel)
        }
    }

}

/// A sidebar row: a white symbol on a coloured rounded tile, then the pane name.
private struct SettingsSidebarRow: View {
    let pane: SettingsPane
    let isSelected: Bool

    var body: some View {
        Label {
            Text(pane.title)
                .fontWeight(isSelected ? .medium : .regular)
        } icon: {
            SettingsPaneIcon(pane: pane)
        }
        .padding(.vertical, 1)
    }
}

/// A pane's symbol, white on its coloured rounded tile.
private struct SettingsPaneIcon: View {
    let pane: SettingsPane

    var body: some View {
        Image(systemName: pane.symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(pane.tint.gradient)
            )
    }
}

/// A search hit: the row's title over where it lives.
struct SettingsSearchResultRow: View {
    let entry: SettingsSearch.Entry

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                if entry.anchor != nil {
                    Text(entry.location)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } icon: {
            SettingsPaneIcon(pane: entry.pane)
        }
        .padding(.vertical, 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.anchor == nil ? "\(entry.title) pane" : "\(entry.title), \(entry.location)")
    }
}

/// The sidebar's search field. ↑/↓ reveal results and Return reveals the selection again; Escape
/// clears the search before it can close the window.
private struct SettingsSearchField: View {
    @Binding var query: String
    var isFocused: FocusState<Bool>.Binding
    let move: (Int) -> Void
    let submit: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search Settings", text: $query, prompt: Text("Search"))
                .textFieldStyle(.plain)
                .focused(isFocused)
                .onSubmit(submit)
                .onKeyPress(.downArrow) {
                    move(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    move(-1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !query.isEmpty else { return .ignored }
                    query = ""
                    return .handled
                }
                .accessibilityLabel("Search Settings")
                .accessibilityHint("Lists matching settings. Use the arrow keys to show each result.")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// A form row whose label carries a title and a secondary explanation, the way
/// grouped forms show a subtitle under a setting.
struct SettingLabel: View {
    let title: String
    let detail: String?
    var detailColor: Color = .secondary
    var detailSymbol: String? = nil
    var dimmedTitle = false

    init(
        _ title: String,
        detail: String? = nil,
        detailColor: Color = .secondary,
        detailSymbol: String? = nil,
        dimmedTitle: Bool = false
    ) {
        self.title = title
        self.detail = detail
        self.detailColor = detailColor
        self.detailSymbol = detailSymbol
        self.dimmedTitle = dimmedTitle
    }

    static func titleOpacity(dimmed: Bool) -> Double {
        dimmed ? SettingsToggleDimming.disabledOpacity : 1
    }

    /// Detail explanations keep full opacity even when `dimmedTitle` dims the row title,
    /// so disabled dependency notes stay legible at `.secondary` contrast.
    static let detailOpacity: Double = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .opacity(Self.titleOpacity(dimmed: dimmedTitle))
            if let detail {
                detailView(detail)
                    .opacity(Self.detailOpacity)
            }
        }
    }

    @ViewBuilder
    private func detailView(_ detail: String) -> some View {
        if let detailSymbol {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: detailSymbol)
                    .font(.caption)
                    .accessibilityHidden(true)
                Text(detail)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(detailColor)
        } else {
            Text(detail)
                .font(.caption)
                .foregroundStyle(detailColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A grouped-form toggle whose dependency explanation sits outside `.disabled(...)`,
/// so only the switch and title dim while the explanation stays readable at `.secondary` contrast.
struct SettingsToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var disabled = false
    var detail: String? = nil

    var body: some View {
        LabeledContent {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .disabled(disabled)
        } label: {
            SettingLabel(title, detail: detail, dimmedTitle: disabled)
        }
    }
}

/// `base`, dimmed while disabled: a grouped form's disabled switch keeps its bright knob and
/// full-strength label, so it reads as enabled. The Settings detail column applies the
/// automatic variant; a toggle that picks its own style uses `.pcodeSettingsSwitch` or
/// `.pcodeSettingsCheckbox` instead of `.switch` / `.checkbox`, which would drop the dimming.
struct SettingsToggleStyle<Base: ToggleStyle>: ToggleStyle {
    let base: Base

    func makeBody(configuration: Configuration) -> some View {
        DimmedToggle(configuration: configuration, base: base)
    }
}

enum SettingsToggleDimming {
    static let disabledOpacity = 0.45
}

private struct DimmedToggle<Base: ToggleStyle>: View {
    let configuration: ToggleStyleConfiguration
    let base: Base
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        styled.opacity(isEnabled ? 1 : SettingsToggleDimming.disabledOpacity)
    }

    @ViewBuilder private var styled: some View {
        if Base.self == DefaultToggleStyle.self {
            // `Toggle(configuration)` keeps whichever style sits underneath this one.
            Toggle(configuration)
        } else {
            Toggle(configuration).toggleStyle(base)
        }
    }
}

extension ToggleStyle where Self == SettingsToggleStyle<DefaultToggleStyle> {
    static var pcodeSettings: Self { .init(base: .automatic) }
}

extension ToggleStyle where Self == SettingsToggleStyle<SwitchToggleStyle> {
    static var pcodeSettingsSwitch: Self { .init(base: .switch) }
}

extension ToggleStyle where Self == SettingsToggleStyle<CheckboxToggleStyle> {
    static var pcodeSettingsCheckbox: Self { .init(base: .checkbox) }
}

/// The last row of a settings pane: a titled "Restore Defaults" row, worded and laid out the
/// same on every tab.
struct SettingsResetRow: View {
    let title: String
    let detail: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        LabeledContent {
            Button("Restore Defaults", action: action)
                .disabled(disabled)
        } label: {
            SettingLabel(title, detail: detail)
        }
    }
}

/// A text field with a preset menu, drawn as one bordered combo box with the chevron inside
/// the border (a `.roundedBorder` field plus a separate menu leaves it hanging outside).
/// `field` is a `TextField`; it is made borderless here.
struct SettingsComboBox<Field: View, Choices: View>: View {
    let help: String
    var showsMenu = true
    @ViewBuilder let field: () -> Field
    @ViewBuilder let choices: () -> Choices

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        HStack(spacing: 4) {
            field()
                .textFieldStyle(.plain)
            if showsMenu {
                Menu(content: choices) {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(help)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, showsMenu ? 2 : 6)
        .padding(.vertical, 3)
        .background(shape.fill(Color(nsColor: .textBackgroundColor)))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 1).allowsHitTesting(false))
    }
}

/// A slider with its current value shown to the right, for numeric form rows.
struct SettingSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var onEditingChanged: (Bool) -> Void = { _ in }
    let format: (Double) -> String

    var body: some View {
        HStack(spacing: 10) {
            // Snap in the binding rather than with `step:`, which draws a tick mark per step.
            Slider(
                value: Binding(
                    get: { value },
                    set: { raw in
                        guard let step else { value = raw; return }
                        value = min(range.upperBound, max(range.lowerBound, (raw / step).rounded() * step))
                    }),
                in: range,
                onEditingChanged: onEditingChanged
            )
            .controlSize(.small)
            .frame(minWidth: 140, maxWidth: 220)
            Text(format(value))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
        }
    }
}
