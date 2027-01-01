import AppKit
import SwiftUI

/// A view that shows something running elsewhere and passes the user's input to it: the live
/// browser's page or a GUI Sandbox app. Swipes and Escape over it are not Pcode's.
protocol LiveSurface: NSView {}

/// Who is driving a live surface, and the button that changes it.
struct LiveDriverControl: View {
    let held: Bool
    let userDriving: Bool
    let agentActive: Bool
    /// No room to name the driver; the outline around the page still shows it.
    var compact = false
    let takeOver: () -> Void
    let handBack: () -> Void

    var body: some View {
        if held {
            Button(action: handBack) { Label("Hand Back", systemImage: "arrow.uturn.backward") }
                .buttonStyle(.borderedProminent).tint(.orange).controlSize(.small)
                .help("Let the agent carry on from here")
        } else {
            HStack(spacing: 6) {
                if !compact, userDriving || agentActive {
                    HStack(spacing: 4) {
                        Circle().fill(userDriving ? Color.orange : .accentColor).frame(width: 6, height: 6)
                        Text(userDriving ? "You" : "Agent")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .help(userDriving ? "The agent waits while you click and type" : "The agent is working here. Click or type to cut in.")
                    .transition(.opacity)
                }
                Button("Take Over", action: takeOver)
                    .controlSize(.small)
                    .help("Keep the agent off until you hand it back. Clicking or typing holds it off for a moment.")
            }
            .animation(.easeOut(duration: 0.15), value: agentActive)
            .fixedSize()
        }
    }
}

/// Outlines a live page while the agent is at work in it or the user holds it. GUI Sandbox
/// apps don't fill their view, so `GUISandboxSurface` outlines their picture instead.
struct LiveStageBorder: View {
    let held: Bool
    let agentActive: Bool

    var body: some View {
        Rectangle()
            .strokeBorder(held ? Color.orange : .accentColor, lineWidth: 2)
            .opacity(held || agentActive ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: agentActive)
            .allowsHitTesting(false)
    }
}

struct LiveStageButton: View {
    let image: String
    let help: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 13, weight: .medium)).frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(LiveStageButtonStyle(active: active))
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct LiveStageButtonStyle: ButtonStyle {
    let active: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? Color.accentColor : .primary)
            .opacity(enabled ? 1 : 0.35)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(.primary.opacity(configuration.isPressed ? 0.14 : hovering && enabled ? 0.08 : 0)))
            .onHover { hovering = $0 }
    }
}
