import AppKit
import SwiftUI

/// Settings › Keyboard Shortcuts: rebind every app-wide shortcut in `PCodeShortcutAction`.
/// Menus, hidden key buttons, and the hints throughout the app follow the change at once.
struct PCodeShortcutsSettingsPane: View {
    static let tab = "shortcuts"

    @ObservedObject private var store = PCodeShortcutStore.shared
    @ObservedObject private var globals = PCodeGlobalHotkeys.shared
    /// The recorder that is listening, if any.
    @State private var recording: Recorder?

    private enum Recorder: Hashable {
        case action(PCodeShortcutAction)
        case global(PCodeSpace)
    }

    var body: some View {
        Form {
            Section {
                PCodeSettingLabel(
                    "Click a shortcut, then press the new keys. It needs ⌘ or ⌃. "
                        + "Esc cancels; Delete leaves the action with no shortcut.")
            }
            // They open workspace spaces, which only exist in workspace mode.
            if PCodeWorkspaceMode.enabled {
                Section {
                    ForEach(PCodeSpace.allCases, id: \.self) { space in
                        globalRow(space)
                    }
                } header: {
                    Text("Global")
                } footer: {
                    Text("These work from any app, bringing Pcode forward on that page. "
                        + "They need two of ⌘, ⌥ and ⌃, and take priority over the same keys in other apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
        .onChange(of: recording) { _, now in globals.suspended = now != nil }
        .onDisappear {
            recording = nil
            globals.suspended = false
        }
    }

    private func binding(_ recorder: Recorder) -> Binding<Bool> {
        Binding(
            get: { recording == recorder },
            set: { recording = $0 ? recorder : (recording == recorder ? nil : recording) })
    }

    private func globalRow(_ space: PCodeSpace) -> some View {
        let bound = globals.hotkey(for: space) != nil
        return LabeledContent {
            HStack(spacing: 6) {
                PCodeShortcutRecorder(
                    shortcut: globals.hotkey(for: space)?.shortcut,
                    isRecording: binding(.global(space)),
                    onRecord: { shortcut, keyCode in
                        guard let shortcut, let keyCode else { return globals.set(nil, for: space) }
                        let hotkey = PCodeGlobalHotkey(shortcut: shortcut, keyCode: keyCode)
                        guard hotkey.isSafe else { return NSSound.beep() }
                        globals.set(hotkey, for: space)
                    })
                // Same slot as the other rows' reset button, so the keycaps line up.
                Button {
                    globals.set(nil, for: space)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove")
                .opacity(bound ? 1 : 0)
                .disabled(!bound)
            }
        } label: {
            PCodeSettingLabel("Show \(space.rawValue.capitalized)", detail: globalWarning(for: space), detailColor: .orange)
        }
        .settingsAnchor(PCodeSettingsSearch.Anchor.globalShortcut(space))
    }

    private func globalWarning(for space: PCodeSpace) -> String? {
        guard let hotkey = globals.hotkey(for: space) else { return nil }
        let clashes = globals.conflicts(for: space)
        if !clashes.isEmpty {
            return "Also used by Show " + clashes.map { $0.rawValue.capitalized }.joined(separator: ", ")
        }
        if globals.failed.contains(space) {
            return "macOS refused it; another app may already use it"
        }
        // The matching Show action does the same thing, so sharing its keys is fine.
        let actions = PCodeShortcutAction.allCases.filter {
            $0 != space.showAction && store.shortcut(for: $0) == hotkey.shortcut
        }
        if !actions.isEmpty {
            return "Replaces " + actions.map(\.title).joined(separator: ", ") + " in Pcode"
        }
        if let title = store.foreignMenuItemTitle(for: hotkey.shortcut) {
            return "Replaces the menu shortcut for \(title)"
        }
        return nil
    }

    private func row(_ action: PCodeShortcutAction) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                PCodeShortcutRecorder(
                    shortcut: store.shortcut(for: action),
                    isRecording: binding(.action(action)),
                    onRecord: { shortcut, _ in store.set(shortcut, for: action) })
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
        .settingsAnchor(PCodeSettingsSearch.Anchor.shortcut(action))
    }

    private func warning(for action: PCodeShortcutAction) -> String? {
        let clashes = store.conflicts(for: action)
        if !clashes.isEmpty {
            return "Also used by " + clashes.map(\.title).joined(separator: ", ")
        }
        guard let shortcut = store.shortcut(for: action) else { return nil }
        if let space = PCodeSpace.allCases.first(where: {
            $0.showAction != action && globals.hotkey(for: $0)?.shortcut == shortcut
        }) {
            return "Taken by the global Show \(space.rawValue.capitalized) shortcut"
        }
        if let title = store.foreignMenuItemTitle(for: shortcut) {
            return "Also the menu shortcut for \(title)"
        }
        return nil
    }
}

/// A keycap button that, once clicked, records the next chord typed.
private struct PCodeShortcutRecorder: View {
    let shortcut: PCodeShortcut?
    @Binding var isRecording: Bool
    /// The chord (nil to unbind) and the key code it was typed with.
    let onRecord: (PCodeShortcut?, UInt16?) -> Void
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
                finish(recording: nil, keyCode: nil)
            } else if let chord = PCodeShortcut.recorded(from: event) {
                finish(recording: chord, keyCode: event.keyCode)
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
    private func finish(recording chord: PCodeShortcut?, keyCode: UInt16?) {
        stop()
        onRecord(chord, keyCode)
        isRecording = false
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
    }
}
