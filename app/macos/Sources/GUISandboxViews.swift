import AppKit
import SwiftUI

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
            } else if let name = session.lastClosed {
                // The panel is about to go (`SessionPane.appsChanged`).
                Text("\(name) closed").font(.callout).foregroundStyle(.secondary)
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
                Text("Apps the agent starts with gui_launch show here.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Rescue Windows") { sandbox.rescueAll() }
                    .controlSize(.small)
                    .help("Bring every GUI Sandbox window to the main display")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct GUISandboxSessionView: View {
    @ObservedObject var session: GUISandboxSession
    let fit: (CGFloat) -> Void
    let refit: (() -> Void)?
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @State private var tint: Color?

    private var icon: NSImage? { session.apps.last.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.icon } }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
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

    private var toolbar: some View {
        HStack(spacing: 8) {
            if let icon {
                Image(nsImage: icon).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
            }
            Text(session.apps.map(\.name).joined(separator: ", "))
                .font(.callout.weight(.medium)).lineLimit(1)
                .help(session.apps.map { "\($0.name) (\($0.pid))" }.joined(separator: "\n"))
            Spacer(minLength: 4)
            if let recorder = session.recorder { GUIRecordingControl(recorder: recorder) }
            if session.inputLimited, !session.takenOver {
                Button("Allow Typing…") { GUISandboxPermission.accessibility.openSettings() }
                    .help("Only buttons and fields work here. \(GUISandboxPermission.accessibility.steps)")
            }
            if !session.takenOver {
                LiveDriverControl(
                    held: session.paused, userDriving: session.userDriving, agentActive: false,
                    takeOver: { session.paused = true }, handBack: { session.paused = false })
            }
            Menu {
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

    var body: some View {
        if recorder.isRecording {
            Button { recorder.finish(note: "The user stopped it.") } label: {
                Label("Stop Recording", systemImage: "record.circle").foregroundStyle(.red)
            }
            .help("The agent is recording. Your clicks and keys wait until it's done or you take over.")
        }
    }
}

/// Settings > Agents > GUI Sandbox: who may use it, the Simulator toggle, and the two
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
                    detail: "Agents can launch dev apps on a hidden virtual display and click, type and take "
                        + "screenshots in the apps they launched, and nothing else.")
            }
            .pickerStyle(.menu)
            .settingsAnchor("agents.guiSandbox.access")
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
                    detail: "Lets agents click, type and scroll in the apps they launch. On macOS 27.3 and later you can allow only chosen apps instead: agents can then press buttons and fill in fields there.")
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
