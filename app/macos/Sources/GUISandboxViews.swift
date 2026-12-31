import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Apps segment of the title bar's panel switcher, shown only while this pane's session has apps on the
/// GUI Sandbox.
struct GUISandboxTabButton<Content: View>: View {
    @ObservedObject private var sandbox = GUISandbox.shared
    let paneKey: String
    @ViewBuilder let content: (_ apps: Int, _ agentActive: Bool) -> Content

    var body: some View {
        if let session = sandbox.sessions[paneKey] {
            Observed(session: session, content: content)
        }
    }

    private struct Observed: View {
        @ObservedObject var session: GUISandboxSession
        let content: (Int, Bool) -> Content

        var body: some View {
            if !session.apps.isEmpty { content(session.apps.count, session.agentActive) }
        }
    }
}

/// The Apps tab: the agent's apps, live and clickable (streaming only while shown), and who
/// is driving them.
struct GUISandboxInspectorView: View {
    @ObservedObject private var sandbox = GUISandbox.shared
    let paneKey: String
    /// Makes the panel this wide, which shows the apps at their own size.
    let fit: (CGFloat) -> Void
    /// Goes back to that after the user made it another width; nil when they haven't.
    let refit: (() -> Void)?

    var body: some View {
        if let session = sandbox.sessions[paneKey] {
            Observed(session: session, fit: fit, refit: refit) { empty }
        } else {
            empty
        }
    }

    /// Watches the session itself, so apps coming and going while the tab shows update it.
    private struct Observed<Empty: View>: View {
        @ObservedObject var session: GUISandboxSession
        let fit: (CGFloat) -> Void
        let refit: (() -> Void)?
        @ViewBuilder let empty: () -> Empty

        var body: some View {
            if !session.apps.isEmpty {
                GUISandboxSessionView(session: session, fit: fit, refit: refit)
            } else if let closed = session.lastClosed {
                // The panel is about to go (`SessionPane.appsChanged`).
                Text(closed).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                empty()
            }
        }
    }

    private var empty: some View {
        Group {
            VStack(spacing: 8) {
                Image(systemName: "macwindow.on.rectangle").font(.title2).foregroundStyle(.secondary)
                Text("No apps on the GUI Sandbox").font(.callout)
                Text("Apps the agent opens with gui_launch show here.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Rescue Windows") { sandbox.rescueAll() }
                    .controlSize(.small)
                    .help("Bring every GUI Sandbox window to the main display")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Border state for the GUI Sandbox stage, matching Live Browser's `LiveStageBorder` rules.
struct GUISandboxStageBorderState: Equatable {
    let held: Bool
    let agentActive: Bool

    static func resolve(takenOver: Bool, paused: Bool, userDriving: Bool, agentActive: Bool) -> Self {
        guard !takenOver else { return Self(held: false, agentActive: false) }
        return Self(held: paused, agentActive: agentActive && !userDriving)
    }
}

/// Adaptive toolbar density for `GUISandboxToolbar` so narrow Inspector splits (~360pt)
/// keep the app title, driver control, and menu unclipped.
struct GUISandboxToolbarLayout: Equatable {
    /// Total toolbar width (including `PanelControls.width`) below which secondary badges hide
    /// and optional actions move to the overflow menu.
    static let compactThreshold: CGFloat = 440
    /// Total toolbar width below which the recording indicator goes icon-only.
    static let tightThreshold: CGFloat = 380

    let compactDriver: Bool
    let compactRecording: Bool
    let showAllowTypingInBar: Bool

    static func resolve(width: CGFloat) -> Self {
        let compact = width > 0 && width < compactThreshold
        let tight = width > 0 && width < tightThreshold
        return Self(
            compactDriver: compact,
            compactRecording: tight,
            showAllowTypingInBar: !compact
        )
    }
}

private struct GUISandboxSessionView: View {
    @ObservedObject var session: GUISandboxSession
    let fit: (CGFloat) -> Void
    let refit: (() -> Void)?
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @State private var tint: Color?

    private var icon: NSImage? { session.apps.last.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.icon } }

    private var borderState: GUISandboxStageBorderState {
        GUISandboxStageBorderState.resolve(
            takenOver: session.takenOver,
            paused: session.paused,
            userDriving: session.userDriving,
            agentActive: session.agentActive
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            GUISandboxToolbar(session: session, icon: icon, refit: refit)
            ZStack {
                LiveSurfaceHost(surface: session.surface)
                if let recorder = session.recorder {
                    GUITakeOverOffer(recorder: recorder, offered: session.offersTakeOver) { session.paused = true }
                }
                if session.takenOver {
                    message("The app is on your screen.") {
                        Button("Bring It Back") { GUISandbox.shared.handBack(session) }.buttonStyle(.borderedProminent)
                    }
                } else if let problem = session.streamProblem {
                    message(problem) {
                        if !VirtualDisplayCapture.hasScreenRecording {
                            Button("Open System Settings") {
                                GUISandboxPermission.screenRecording.openSettings()
                            }
                        }
                    }
                } else if !session.hasPicture {
                    GUISandboxOpening(name: session.apps.last?.name, icon: icon, hasWindows: session.hasWindows)
                }
            }
            .overlay {
                LiveStageBorder(held: borderState.held, agentActive: borderState.agentActive)
            }
        }
        .background { GUISandboxBackdrop(tint: tint) }
        .onReceive(session.$fitWidth) { width in
            if let width { fit(width) }
        }
        .task(id: session.apps.last?.pid) { tint = icon?.tint.map { Color(nsColor: $0) } }
    }

    private func message<Action: View>(_ text: String, @ViewBuilder action: () -> Action) -> some View {
        VStack(spacing: 10) {
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
            action()
        }
        .font(.callout)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceColors.background)
    }
}

struct GUISandboxToolbar: View {
    @ObservedObject var session: GUISandboxSession
    let icon: NSImage?
    let refit: (() -> Void)?
    @State private var toolbarWidth: CGFloat = 0

    private var layout: GUISandboxToolbarLayout {
        GUISandboxToolbarLayout.resolve(width: toolbarWidth)
    }

    var body: some View {
        HStack(spacing: layout.compactDriver ? 6 : 8) {
            if let icon {
                Image(nsImage: icon).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
            }
            Text(session.apps.map(\.name).joined(separator: ", "))
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, alignment: .leading)
                .help(session.apps.map { "\($0.name) (\($0.pid))" }.joined(separator: "\n"))
            Spacer(minLength: 4)
            if let recorder = session.recorder {
                GUIRecordingControl(recorder: recorder, compact: layout.compactRecording)
            }
            if layout.showAllowTypingInBar, session.inputLimited, !session.takenOver {
                Button("Allow Typing…") { GUISandboxPermission.accessibility.openSettings() }
                    .fixedSize()
                    .help("Only buttons and fields work here. \(GUISandboxPermission.accessibility.steps)")
            }
            if !session.takenOver {
                LiveDriverControl(
                    held: session.paused,
                    userDriving: session.userDriving,
                    agentActive: session.agentActive,
                    compact: layout.compactDriver,
                    takeOver: { session.paused = true },
                    handBack: { session.paused = false }
                )
                .fixedSize()
            }
            Menu {
                if !layout.showAllowTypingInBar, session.inputLimited, !session.takenOver {
                    Button("Allow Typing…") { GUISandboxPermission.accessibility.openSettings() }
                    Divider()
                }
                if !session.takenOver { Button("Move to My Screen") { GUISandbox.shared.takeOver(session) } }
                if let refit { Button("Fit Panel to App", action: refit) }
                Button("Rescue All Windows") { GUISandbox.shared.rescueAll() }
            } label: {
                Image(systemName: "ellipsis").frame(width: 26, height: 26)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("App options")
        }
        .controlSize(.small)
        .padding(.leading, 10)
        .panelControlsInset()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(toolbarWidth - width) > 0.5 { toolbarWidth = width }
        }
    }
}

/// What the app stands on: a soft light in its icon's color, falling off to the panel.
struct GUISandboxBackdrop: View {
    let tint: Color?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        ZStack {
            LinearGradient(
                colors: [.primary.opacity(dark ? 0.05 : 0.02), .primary.opacity(dark ? 0.02 : 0.06)],
                startPoint: .top, endPoint: .bottom)
            if let tint {
                EllipticalGradient(
                    colors: [tint.opacity(dark ? 0.12 : 0.18), tint.opacity(0.02)],
                    center: UnitPoint(x: 0.5, y: 0.4), startRadiusFraction: 0, endRadiusFraction: 0.75)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Until the first picture arrives. The spinner is only for an app that takes its time.
private struct GUISandboxOpening: View {
    let name: String?
    let icon: NSImage?
    let hasWindows: Bool
    @State private var slow = false
    /// Long enough that an app without a window isn't merely starting.
    @State private var settled = false

    private var isWindowless: Bool { settled && !hasWindows }

    var body: some View {
        VStack(spacing: 10) {
            if let icon { Image(nsImage: icon).resizable().frame(width: 64, height: 64).accessibilityHidden(true) }
            Text(isWindowless ? "\(name ?? "The app") has no open windows" : "Opening \(name ?? "the app")…").font(.callout).foregroundStyle(.secondary)
            ProgressView().controlSize(.small).opacity(slow && !isWindowless ? 1 : 0)
        }
        .allowsHitTesting(false)
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            slow = true
            try? await Task.sleep(for: .seconds(2))
            settled = true
        }
    }
}

/// Asks a user who clicked or typed during a recording whether they mean to take over: what
/// they did was held back, since it would have been in the video.
private struct GUITakeOverOffer: View {
    @ObservedObject var recorder: GUIRecorder
    let offered: Bool
    let takeOver: () -> Void

    var body: some View {
        VStack {
            Spacer()
            if offered, recorder.isRecording {
                HStack(spacing: 10) {
                    Image(systemName: "record.circle").foregroundStyle(.red).accessibilityHidden(true)
                    Text("The agent is recording.").lineLimit(1)
                    Button("Take Over", action: takeOver)
                        .buttonStyle(.borderedProminent).tint(.orange).controlSize(.small)
                        .help("Ends the recording and saves it, and keeps the agent off until you hand the app back")
                }
                .font(.callout)
                .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
                .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
                .padding(20)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.15), value: offered && recorder.isRecording)
    }
}

/// Shows that the agent is recording, and stops it; the agent still gets what was recorded.
private struct GUIRecordingControl: View {
    @ObservedObject var recorder: GUIRecorder
    var compact = false

    var body: some View {
        if recorder.isRecording {
            Button { recorder.finish(note: "The user stopped it.") } label: {
                if compact {
                    Image(systemName: "record.circle")
                        .foregroundStyle(.red)
                        .frame(width: 22, height: 22)
                } else {
                    Label("Stop Recording", systemImage: "record.circle").foregroundStyle(.red)
                }
            }
            .fixedSize()
            .accessibilityLabel("Stop Recording")
            .help("The agent is recording. Your clicks and keys wait until it's done or you take over.")
        }
    }
}

/// The apps the user decided about: each allowed, asked for or denied, whatever the setting
/// above says for the rest.
private struct GUISandboxAppRules: View {
    @ObservedObject var sandbox: GUISandbox
    @State private var refusal: String?
    /// Kept, not asked for at every redraw: each is a question to macOS.
    @State private var missing: [GUISandboxAppRule.ID: GUISandboxPermission] = [:]

    var body: some View {
        LabeledContent {
            Button("Add App…", action: add)
        } label: {
            SettingLabel(
                "Apps", detail: refusal ?? "Allow or deny single apps. Always Allow in a session adds one here.",
                detailColor: refusal == nil ? .secondary : .red)
        }
        .disabled(!sandbox.enabled)
        .settingsAnchor("agents.guiSandbox.apps")
        .onAppear(perform: check)
        .onChange(of: sandbox.appRules) { check() }
        .onChange(of: sandbox.access) { check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in check() }
        ForEach(sandbox.appRules.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { rule in
            LabeledContent {
                HStack(spacing: 8) {
                    if let permission = missing[rule.id] {
                        Button("Grant…") { sandbox.openSettings(permission) }
                            .help("Open \(permission.paneTitle) in System Settings")
                            .accessibilityLabel("Grant macOS permission for \(rule.name)")
                    }
                    Picker("\(rule.name)", selection: Binding(
                        get: { rule.choice },
                        set: { sandbox.setRule($0, bundleID: rule.bundleID, name: rule.name) }
                    )) {
                        ForEach(GUISandboxAppRule.Choice.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    Button { sandbox.removeRule(rule.id) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove \(rule.name), so the setting for every app applies")
                        .accessibilityLabel("Remove \(rule.name)")
                }
            } label: {
                HStack(spacing: 8) {
                    Image(nsImage: Self.icon(rule)).resizable().frame(width: 20, height: 20).accessibilityHidden(true)
                    if let permission = missing[rule.id] {
                        SettingLabel(rule.name, detail: Self.note(permission), detailColor: .orange)
                    } else {
                        Text(rule.name)
                    }
                }
                .help(rule.bundleID)
            }
            .disabled(!sandbox.enabled)
        }
    }

    private func check() { missing = sandbox.appsMissingPermission() }

    /// Only adding one more app is quick to explain. The rest is what the Accessibility row says.
    private static func note(_ permission: GUISandboxPermission) -> String {
        "Needs macOS permission. " + (permission.isLimitedToChosenApps ? permission.steps : "See Accessibility below for the steps.")
    }

    private static func icon(_ rule: GUISandboxAppRule) -> NSImage {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: rule.bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .application)
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = url.deletingPathExtension().lastPathComponent
        guard let id = Bundle(url: url)?.bundleIdentifier else { return refusal = "\(name) has no bundle ID to know it by." }
        guard !GUIRefusals.isRefused(bundleID: id) else { return refusal = "Agents can never use \(name)." }
        guard !GUIRefusals.showsSimulators(id) else { return refusal = "Use Allow iOS Simulator below for \(name)." }
        refusal = nil
        if !sandbox.appRules.contains(where: { $0.id == GUISandboxApp.key(id) }) {
            sandbox.setRule(.allow, bundleID: id, name: name)
        }
    }
}

/// Settings > Agents > GUI Sandbox: who may use it and with which apps, the Simulator toggle, and the two
/// permissions with buttons to grant them. Never prompts on its own.
struct GUISandboxSettingsSection: View {
    @ObservedObject private var sandbox = GUISandbox.shared
    @State private var accessibility = GUISandbox.hasAccessibility
    @State private var screenRecording = VirtualDisplayCapture.hasScreenRecording

    var body: some View {
        Section {
            Picker(selection: $sandbox.access) {
                ForEach(GUISandbox.Access.allCases) { Text($0.label).tag($0) }
            } label: {
                SettingLabel(
                    "Let agents use the GUI Sandbox",
                    detail: "Agents can open apps on a hidden virtual display, and see, click and type in those apps. "
                        + "If an app you have open allows only one copy, its windows move there until the agent is done.")
            }
            .pickerStyle(.menu)
            .settingsAnchor("agents.guiSandbox.access")
            GUISandboxAppRules(sandbox: sandbox)
            Toggle(isOn: $sandbox.allowSimulator) {
                SettingLabel(
                    "Allow iOS Simulator",
                    detail: "Lets an agent use a simulator, which is shared by every session. Real iPhones shown in Device Hub stay off limits.")
            }
            .disabled(!sandbox.enabled)
            .settingsAnchor("agents.guiSandbox.simulator")
            if sandbox.enabled {
                permissionRow(
                    .accessibility, granted: accessibility,
                    detail: "Lets agents click, type and scroll in the apps they use. On macOS 27.3 and later you can allow only chosen apps instead: agents can then press buttons and fill in fields there.")
                permissionRow(
                    .screenRecording, granted: screenRecording,
                    detail: "Needed for screenshots, recordings and showing apps in the Inspector. Only the virtual display is captured.")
            }
            LabeledContent {
                Button("Rescue Windows") { sandbox.rescueAll() }
            } label: {
                SettingLabel("Stranded windows", detail: "Bring every GUI Sandbox window to the main display.")
            }
            .settingsAnchor("agents.guiSandbox.rescue")
        } header: {
            Text("GUI Sandbox")
        } footer: {
            Text("The Homebrew app may need its permissions granted again after an update.")
                .settingsFooter()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibility = GUISandbox.hasAccessibility
            screenRecording = VirtualDisplayCapture.hasScreenRecording
        }
    }

    private func permissionRow(
        _ permission: GUISandboxPermission, granted: Bool, detail: String
    ) -> some View {
        LabeledContent {
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Grant…") { permission.openSettings() }
            }
        } label: {
            SettingLabel(
                permission.name,
                detail: granted ? detail : "\(detail) In \(permission.paneTitle): \(permission.steps)")
        }
    }
}
