import AppKit
import SwiftUI

/// Presents the native macOS Pcode Settings window (⌘,).
@MainActor
final class PCodeSettingsController: NSWindowController, NSWindowDelegate {
    static let shared = PCodeSettingsController()

    /// The window opens at this size and can grow; panes scroll rather than resize it.
    static let defaultContentSize = NSSize(width: 780, height: 580)
    static let minimumContentSize = NSSize(width: 680, height: 440)

    private init() {
        let hostingController = NSHostingController(rootView: PCodeSettingsView())
        // A fixed frame: the window must not jump in size when the pane changes.
        hostingController.sizingOptions = []
        let window = NSWindow(contentViewController: hostingController)
        // The title names the pane, as System Settings does. A callback, not
        // `Self.shared`, which is still initializing when the view first appears.
        hostingController.rootView = PCodeSettingsView(onPaneChange: { [weak window] pane in
            window?.title = pane.title
        })
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.isRestorable = false
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.contentMinSize = Self.minimumContentSize
        window.setContentSize(Self.defaultContentSize)
        window.setFrameAutosaveName("PCodeSettingsWindow")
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
            UserDefaults.standard.set(PCodeSettingsPane(tag: tab).rawValue, forKey: PCodeSettingsPane.storageKey)
        }
        PCodeProfileStore.shared.reload()
        PCodeAgentSettingsStore.shared.reload()
        guard let window else { return }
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

/// One page of Settings. The raw value is the tag `show(tab:)` and
/// `UserDefaults["PCodeSettingsTab"]` use, so keep existing ones stable.
enum PCodeSettingsPane: String, CaseIterable, Identifiable {
    case general
    case appearance
    case transcript
    case editor
    case profiles
    case agents
    case browser
    case notifications
    case languageServers

    static let storageKey = "PCodeSettingsTab"

    /// Sidebar groups, separated by a gap: the app, who answers, what's around it.
    static let groups: [[PCodeSettingsPane]] = [
        [.general, .appearance, .transcript, .editor],
        [.profiles, .agents],
        [.browser, .notifications, .languageServers],
    ]

    /// Resolves any saved or requested tag, including retired ones, to a pane.
    init(tag: String) {
        let normalized = PCodeAgentSettings.normalizedSettingsTab(tag)
        switch normalized {
        case "advanced": self = .editor
        default: self = PCodeSettingsPane(rawValue: normalized) ?? .general
        }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .transcript: "Transcript"
        case .editor: "Editor"
        case .profiles: "Profiles"
        case .agents: "Agents"
        case .browser: "Browser"
        case .notifications: "Notifications"
        case .languageServers: "Language Servers"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "textformat"
        case .transcript: "text.bubble"
        case .editor: "keyboard"
        case .profiles: "person.crop.circle"
        case .agents: "person.2"
        case .browser: "globe"
        case .notifications: "bell.badge"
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
        case .profiles: .orange
        case .agents: .purple
        case .browser: .cyan
        case .notifications: .red
        case .languageServers: .green
        }
    }
}

/// Settings: a sidebar of panes, each a grouped form filling the detail column.
struct PCodeSettingsView: View {
    /// The pane shown last, so Settings reopens where it was left.
    @AppStorage(PCodeSettingsPane.storageKey) private var selectedTag = PCodeSettingsPane.general.rawValue
    var onPaneChange: (PCodeSettingsPane) -> Void = { _ in }

    private var selection: Binding<PCodeSettingsPane?> {
        Binding(
            get: { PCodeSettingsPane(tag: selectedTag) },
            set: { if let pane = $0 { selectedTag = pane.rawValue } })
    }

    var body: some View {
        let pane = PCodeSettingsPane(tag: selectedTag)
        HStack(spacing: 0) {
            sidebar
                .frame(width: 210)
            Divider()
            detail(for: pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .id(pane)
        }
        .frame(
            minWidth: PCodeSettingsController.minimumContentSize.width,
            maxWidth: .infinity,
            minHeight: PCodeSettingsController.minimumContentSize.height,
            maxHeight: .infinity)
        .onAppear { onPaneChange(pane) }
        .onChange(of: selectedTag) { _, next in
            let resolved = PCodeSettingsPane(tag: next)
            if resolved.rawValue != next { selectedTag = resolved.rawValue }
            onPaneChange(resolved)
        }
    }

    private var sidebar: some View {
        List(selection: selection) {
            ForEach(Array(PCodeSettingsPane.groups.enumerated()), id: \.offset) { _, group in
                Section {
                    ForEach(group) { pane in
                        PCodeSettingsSidebarRow(pane: pane).tag(pane)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private func detail(for pane: PCodeSettingsPane) -> some View {
        switch pane {
        case .general: PCodeGeneralSettingsPane()
        case .appearance: PCodeAppearanceSettingsPane()
        case .transcript: PCodeTranscriptSettingsPane()
        case .editor: PCodeEditorSettingsPane()
        case .profiles: PCodeProfilesSettingsPane()
        case .agents: PCodeAgentsSettingsPane()
        case .browser: PCodeBrowserSettingsPane(onManageProfiles: { selectedTag = PCodeSettingsPane.profiles.rawValue })
        case .notifications: PCodeNotificationSettingsPane()
        case .languageServers: PCodeLSPSettingsPane()
        }
    }

}

/// A sidebar row: a white symbol on a coloured rounded tile, then the pane name.
private struct PCodeSettingsSidebarRow: View {
    let pane: PCodeSettingsPane

    var body: some View {
        Label {
            Text(pane.title)
        } icon: {
            Image(systemName: pane.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(pane.tint.gradient)
                )
        }
        .padding(.vertical, 1)
    }
}

/// A form row whose label carries a title and a secondary explanation, the way
/// grouped forms show a subtitle under a setting.
struct PCodeSettingLabel: View {
    let title: String
    let detail: String?
    var detailColor: Color = .secondary

    init(_ title: String, detail: String? = nil, detailColor: Color = .secondary) {
        self.title = title
        self.detail = detail
        self.detailColor = detailColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A slider with its current value shown to the right, for numeric form rows.
struct PCodeSettingSlider: View {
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

/// A right-aligned label and its control. Retired with the tabbed layout; panes
/// use grouped `Form` rows instead.
struct PCodeSettingRow<Content: View>: View {
    let label: String
    let content: Content

    init(label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        LabeledContent(label) { content }
    }
}
