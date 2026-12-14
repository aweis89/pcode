import AppKit
import SwiftUI

/// Settings › Keyboard Shortcuts: rebind every app-wide shortcut in `PCodeShortcutAction`.
/// Menus, hidden key buttons, and the hints throughout the app follow the change at once.
struct PCodeShortcutsSettingsPane: View {
    static let tab = "shortcuts"

    @ObservedObject private var store = PCodeShortcutStore.shared
    /// The action whose recorder is listening, if any.
    @State private var recording: PCodeShortcutAction?

    var body: some View {
        Form {
            Section {
                PCodeSettingLabel(
                    "Click a shortcut, then press the new keys. It needs ⌘ or ⌃. "
                        + "Esc cancels; Delete leaves the action with no shortcut.")
            }
            ForEach(PCodeShortcutAction.Group.allCases) { group in
                Section {
                    ForEach(PCodeShortcutAction.allCases.filter { $0.group == group }) { action in
                        row(action)
                    }
                } header: {
                    Text(group.rawValue)
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button("Restore Defaults") {
                        recording = nil
                        store.resetAll()
                    }
                    .disabled(store.overrides.isEmpty)
                }
            } footer: {
                Text("Ghostty's own menu shortcuts (such as ⌘N and ⌘W) and the composer's Ctrl chords "
                    + "(set by pcode's key_prefix) are configured separately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onDisappear { recording = nil }
    }

    private func row(_ action: PCodeShortcutAction) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                PCodeShortcutRecorder(
                    shortcut: store.shortcut(for: action),
                    isRecording: Binding(
                        get: { recording == action },
                        set: { recording = $0 ? action : (recording == action ? nil : recording) }),
                    onRecord: { store.set($0, for: action) })
                Button {
                    store.reset(action)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help("Restore \(action.defaultShortcut.label)")
                .opacity(store.isCustomized(action) ? 1 : 0)
                .disabled(!store.isCustomized(action))
            }
        } label: {
            PCodeSettingLabel(action.title, detail: warning(for: action), detailColor: .orange)
        }
    }

    private func warning(for action: PCodeShortcutAction) -> String? {
        let clashes = store.conflicts(for: action)
        if !clashes.isEmpty {
            return "Also used by " + clashes.map(\.title).joined(separator: ", ")
        }
        if let shortcut = store.shortcut(for: action), let title = store.foreignMenuItemTitle(for: shortcut) {
            return "Also the menu shortcut for \(title)"
        }
        return nil
    }
}

/// A keycap button that, once clicked, records the next chord typed.
private struct PCodeShortcutRecorder: View {
    let shortcut: PCodeShortcut?
    @Binding var isRecording: Bool
    let onRecord: (PCodeShortcut?) -> Void
    @State private var monitor: Any?
    @State private var resignObserver: NSObjectProtocol?

    var body: some View {
        Button {
            isRecording.toggle()
        } label: {
            Text(isRecording ? "Type shortcut…" : (shortcut?.label ?? "None"))
                .font(.system(.body, design: .rounded).monospacedDigit())
                .foregroundStyle(isRecording ? Color.accentColor : (shortcut == nil ? .secondary : .primary))
                .frame(minWidth: 96)
        }
        .accessibilityLabel(isRecording ? "Recording shortcut" : "Shortcut \(shortcut?.label ?? "none")")
        .onChange(of: isRecording) { _, now in now ? start() : stop() }
        .onDisappear(perform: stop)
    }

    private func start() {
        stop()
        // Settings is key: the recorder was just clicked. Only its keys are taken, and
        // recording ends once it isn't key, so a recorder left listening behind a closed
        // or background Settings window can't swallow typing elsewhere (the hosting view
        // stays alive when the window closes, so onDisappear isn't enough).
        guard let window = NSApp.keyWindow else {
            isRecording = false
            return
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated { finish() }
        }
        // A local monitor sees the key before menus and key buttons do, so recording
        // ⌘L doesn't also open the model picker.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === window else { return event }
            if event.isARepeat { return nil }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53, mods.isEmpty {  // Escape
                finish()
            } else if (event.keyCode == 51 || event.keyCode == 117), mods.isEmpty {  // Delete, Forward Delete
                finish(recording: nil)
            } else if let chord = PCodeShortcut.recorded(from: event) {
                finish(recording: chord)
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    /// Stop listening at once (no second record from a queued key), then save.
    private func finish() {
        stop()
        isRecording = false
    }

    /// As `finish()`, saving `chord` (nil leaves the action unbound).
    private func finish(recording chord: PCodeShortcut?) {
        stop()
        onRecord(chord)
        isRecording = false
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
    }
}
