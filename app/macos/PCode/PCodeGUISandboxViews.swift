import AppKit
import SwiftUI

/// The Inspector's GUI tab button, shown only while this pane's session has apps on the
/// GUI Sandbox.
struct PCodeGUISandboxTabButton<Content: View>: View {
    @ObservedObject private var sandbox = PCodeGUISandbox.shared
    let paneKey: String
    @ViewBuilder let content: (Int) -> Content

    var body: some View {
        if let session = sandbox.sessions[paneKey] {
            Observed(session: session, content: content)
        }
    }

    private struct Observed: View {
        @ObservedObject var session: PCodeGUISandboxSession
        let content: (Int) -> Content

        var body: some View {
            if !session.apps.isEmpty { content(session.apps.count) }
        }
    }
}

/// The GUI tab: a live preview of the virtual display (streaming only while shown) and
/// the user's controls over the agent's apps.
struct PCodeGUISandboxInspectorView: View {
    @ObservedObject private var sandbox = PCodeGUISandbox.shared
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
        @ObservedObject var session: PCodeGUISandboxSession
        let preview: PCodeVirtualDisplayPreview
        @ViewBuilder let empty: () -> Empty

        var body: some View {
            if session.apps.isEmpty { empty() } else { PCodeGUISandboxSessionView(session: session, preview: preview) }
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

private struct PCodeGUISandboxSessionView: View {
    @ObservedObject var session: PCodeGUISandboxSession
    @ObservedObject var preview: PCodeVirtualDisplayPreview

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
            if session.takenOver {
                Button("Hand Back") { PCodeGUISandbox.shared.handBack(session) }
                    .help("Put the apps back on the GUI Sandbox and let the agent continue")
            } else {
                Toggle("Pause Agent", isOn: $session.paused)
                    .toggleStyle(.button)
                    .help("Refuse the agent's clicks, typing and screenshots until resumed")
                Button("Take Over") { PCodeGUISandbox.shared.takeOver(session) }
                    .help("Bring the apps to your main display and pause the agent")
            }
            Spacer()
            Button("Rescue Windows") { PCodeGUISandbox.shared.rescueAll() }
                .help("Bring every GUI Sandbox window to the main display")
        }
        .controlSize(.small)
    }
}

/// Settings > Agents > GUI Sandbox: the opt-in, the Simulator toggle, and the two
/// permissions with buttons to grant them. Never prompts on its own.
struct PCodeGUISandboxSettingsSection: View {
    @ObservedObject private var sandbox = PCodeGUISandbox.shared
    @State private var accessibility = PCodeGUISandbox.hasAccessibility
    @State private var screenRecording = PCodeVirtualDisplayCapture.hasScreenRecording

    var body: some View {
        Section {
            Toggle(isOn: $sandbox.enabled) {
                PCodeSettingLabel(
                    "Let agents use the GUI Sandbox",
                    detail: "Agents can launch dev apps on a hidden virtual display and click, type and take "
                        + "screenshots in the apps they launched. Each session asks once first.")
            }
            .settingsAnchor("agents.guiSandbox.enabled")
            Toggle(isOn: $sandbox.allowSimulator) {
                PCodeSettingLabel(
                    "Allow iOS Simulator",
                    detail: "Lets an agent attach to Simulator, which is shared by every session.")
            }
            .disabled(!sandbox.enabled)
            .settingsAnchor("agents.guiSandbox.simulator")
            if sandbox.enabled {
                permissionRow(
                    "Accessibility", granted: accessibility,
                    detail: "Needed to move, read and drive the agent's windows.",
                    request: PCodeGUISandbox.requestAccessibility,
                    anchor: "Privacy_Accessibility")
                permissionRow(
                    "Screen Recording", granted: screenRecording,
                    detail: "Needed for screenshots and the Inspector preview. Only the virtual display is captured.",
                    request: PCodeGUISandbox.requestScreenRecording,
                    anchor: "Privacy_ScreenCapture")
            }
            LabeledContent {
                Button("Rescue Windows") { sandbox.rescueAll() }
            } label: {
                PCodeSettingLabel("Stranded windows", detail: "Bring every GUI Sandbox window to the main display.")
            }
            .settingsAnchor("agents.guiSandbox.rescue")
        } header: {
            Text("GUI Sandbox")
        } footer: {
            Text("A locally signed build may need its permissions granted again after each rebuild.")
                .settingsFooter()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibility = PCodeGUISandbox.hasAccessibility
            screenRecording = PCodeVirtualDisplayCapture.hasScreenRecording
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
                    PCodeGUISandbox.openPrivacyPane(anchor)
                }
            }
        } label: {
            PCodeSettingLabel(name, detail: detail)
        }
    }
}
