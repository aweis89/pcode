import AppKit
import SwiftUI

/// The Inspector's GUI tab button, shown only while this pane's session has apps on the
/// GUI Sandbox.
struct GUISandboxTabButton<Content: View>: View {
    @ObservedObject private var sandbox = GUISandbox.shared
    let paneKey: String
    @ViewBuilder let content: (Int) -> Content

    var body: some View {
        if let session = sandbox.sessions[paneKey] {
            Observed(session: session, content: content)
        }
    }

    private struct Observed: View {
        @ObservedObject var session: GUISandboxSession
        let content: (Int) -> Content

        var body: some View {
            if !session.apps.isEmpty { content(session.apps.count) }
        }
    }
}

/// The GUI tab: a live preview of the virtual display (streaming only while shown) and
/// the user's controls over the agent's apps.
struct GUISandboxInspectorView: View {
    @ObservedObject private var sandbox = GUISandbox.shared
    let paneKey: String

    var body: some View {
        if let session = sandbox.sessions[paneKey] {
            Observed(session: session, preview: sandbox.preview) { empty }
        } else {
            empty
        }
    }

    /// Watches the session itself, so apps coming and going while the tab shows update it.
    private struct Observed<Empty: View>: View {
        @ObservedObject var session: GUISandboxSession
        let preview: VirtualDisplayPreview
        @ViewBuilder let empty: () -> Empty

        var body: some View {
            if session.apps.isEmpty { empty() } else { GUISandboxSessionView(session: session, preview: preview) }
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
    @ObservedObject var preview: VirtualDisplayPreview

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            controls
            Group {
                if let frame = preview.frame {
                    Image(decorative: frame, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(alignment: .topTrailing) { badge }
                } else {
                    Text(preview.error ?? (session.takenOver ? "The apps are on your display." : "Starting preview…"))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            Text(session.apps.map { "\($0.name) (\($0.pid))" }.joined(separator: ", "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(10)
        .onAppear { preview.start() }
        .onDisappear { preview.stop() }
    }

    @ViewBuilder private var badge: some View {
        if session.paused {
            Text(session.takenOver ? "Taken over" : "Paused")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.orange.opacity(0.85), in: Capsule())
                .foregroundStyle(.white)
                .padding(6)
        }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if let recorder = session.recorder { GUIRecordingControl(recorder: recorder) }
            if session.takenOver {
                Button("Hand Back") { GUISandbox.shared.handBack(session) }
                    .help("Put the apps back on the GUI Sandbox and let the agent continue")
            } else {
                Toggle("Pause Agent", isOn: $session.paused)
                    .toggleStyle(.button)
                    .help("Refuse the agent's clicks, typing and screenshots until resumed")
                Button("Take Over") { GUISandbox.shared.takeOver(session) }
                    .help("Bring the apps to your main display and pause the agent")
            }
            Spacer()
            Button("Rescue Windows") { GUISandbox.shared.rescueAll() }
                .help("Bring every GUI Sandbox window to the main display")
        }
        .controlSize(.small)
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
            .help("The agent is recording its apps on the GUI Sandbox")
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
                    detail: "Lets an agent attach to Simulator, which is shared by every session.")
            }
            .disabled(!sandbox.enabled)
            .settingsAnchor("agents.guiSandbox.simulator")
            if sandbox.enabled {
                permissionRow(
                    "Accessibility", granted: accessibility,
                    detail: "Needed to move, read and drive the agent's windows.",
                    request: GUISandbox.requestAccessibility,
                    anchor: "Privacy_Accessibility")
                permissionRow(
                    "Screen Recording", granted: screenRecording,
                    detail: "Needed for screenshots, recordings and the Inspector preview. Only the virtual display is captured.",
                    request: GUISandbox.requestScreenRecording,
                    anchor: "Privacy_ScreenCapture")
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
            Text("A locally signed build may need its permissions granted again after each rebuild.")
                .settingsFooter()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibility = GUISandbox.hasAccessibility
            screenRecording = VirtualDisplayCapture.hasScreenRecording
        }
    }

    private func permissionRow(
        _ name: String, granted: Bool, detail: String, request: @escaping () -> Void, anchor: String
    ) -> some View {
        LabeledContent {
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Grant…") {
                    request()
                    GUISandbox.openPrivacyPane(anchor)
                }
            }
        } label: {
            SettingLabel(name, detail: detail)
        }
    }
}
