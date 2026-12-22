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
    @State private var filter = Filter.all
    @ObservedObject private var navigator = PCodeSettingsNavigator.shared

    enum Filter: Hashable { case all, conflicts }

    private enum Recorder: Hashable {
        case action(PCodeShortcutAction)
        case global(PCodeSurface)
    }

    var body: some View {
        Form {
            Section {
                PCodeSettingLabel(
                    "Click a shortcut, then press the new keys. It needs ⌘ or ⌃. "
                        + "Esc cancels; Delete leaves the action with no shortcut.")
                Picker("Show", selection: $filter) {
                    Text("All").tag(Filter.all)
                    Text(conflictsFilterTitle).tag(Filter.conflicts)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Show only shortcuts whose keys clash with another shortcut or menu item")
            }
            if filter == .conflicts, warnings.count == 0 {
                Section { noConflicts }
            }
            if filter == .all { PCodeQuickKeysSettings() }
            let spaces = visibleSpaces
            // They open workspace spaces, which only exist in workspace mode.
            if PCodeWorkspaceMode.enabled, !spaces.isEmpty {
                Section {
                    ForEach(spaces, id: \.self) { space in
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
            let actions = visibleActions
            ForEach(PCodeShortcutAction.Group.allCases.filter { group in actions.contains { $0.group == group } }) { group in
                Section {
                    ForEach(actions.filter { $0.group == group }) { action in
                        row(action)
                    }
                } header: {
                    Text(group.rawValue)
                }
            }
            Section {
                PCodeSettingsResetRow(
                    title: "Reset keyboard shortcuts",
                    detail: "Return every shortcut to its default.",
                    disabled: store.overrides.isEmpty
                ) {
                    recording = nil
                    store.resetAll()
                }
            } footer: {
                Text("Ghostty's own menu shortcuts (such as ⌘N and ⌘W) and the composer's Ctrl chords "
                    + "(set by pcode's key_prefix) are configured separately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: navigator.request, initial: true) { _, _ in
            // A filtered-out shortcut must be present before the search scroll request runs.
            if navigator.targets(disclosure: "shortcuts") { filter = .all }
        }
        .onChange(of: recording) { _, now in globals.suspended = now != nil }
        .onDisappear {
            recording = nil
            globals.suspended = false
        }
    }

    private var warnings: PCodeShortcutWarnings {
        PCodeShortcutWarnings(store: store, globals: globals)
    }

    private var conflictsFilterTitle: String {
        let count = warnings.count
        return count == 0 ? "Conflicts" : "Conflicts (\(count))"
    }

    private var visibleSpaces: [PCodeSurface] {
        filter == .conflicts ? warnings.flaggedSpaces : PCodeSurface.allCases
    }

    private var visibleActions: [PCodeShortcutAction] {
        filter == .conflicts ? warnings.flaggedActions : PCodeShortcutAction.allCases
    }

    /// Shown in place of the rows when the Conflicts filter has nothing to list.
    private var noConflicts: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.circle")
                .font(.title2)
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text("No conflicts")
                .font(.headline)
            Text("No two shortcuts share keys, and none clashes with a global shortcut or a menu item.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Show All Shortcuts") { filter = .all }
                .controlSize(.small)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }

    private func binding(_ recorder: Recorder) -> Binding<Bool> {
        Binding(
            get: { recording == recorder },
            set: { recording = $0 ? recorder : (recording == recorder ? nil : recording) })
    }

    private func globalRow(_ space: PCodeSurface) -> some View {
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

    private func globalWarning(for space: PCodeSurface) -> String? {
        warnings.warning(for: space)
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
        warnings.warning(for: action)
    }
}

/// Why a shortcut row needs attention. The rows show these under their titles, and
/// the Conflicts filter lists the rows that have one.
@MainActor
struct PCodeShortcutWarnings {
    let store: PCodeShortcutStore
    let globals: PCodeGlobalHotkeys
    /// Global hotkeys exist only in workspace mode; elsewhere their rows aren't shown.
    var includesGlobals: Bool
    /// The title of a menu item outside the store that already uses a chord.
    var menuTitle: (PCodeShortcut) -> String?

    init(
        store: PCodeShortcutStore,
        globals: PCodeGlobalHotkeys,
        includesGlobals: Bool = PCodeWorkspaceMode.enabled,
        menuTitle: ((PCodeShortcut) -> String?)? = nil
    ) {
        self.store = store
        self.globals = globals
        self.includesGlobals = includesGlobals
        self.menuTitle = menuTitle ?? { store.foreignMenuItemTitle(for: $0) }
    }

    func warning(for space: PCodeSurface) -> String? {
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
        if let title = menuTitle(hotkey.shortcut) {
            return "Replaces the menu shortcut for \(title)"
        }
        return nil
    }

    func warning(for action: PCodeShortcutAction) -> String? {
        let clashes = store.conflicts(for: action)
        if !clashes.isEmpty {
            return "Also used by " + clashes.map(\.title).joined(separator: ", ")
        }
        guard let shortcut = store.shortcut(for: action) else { return nil }
        if let space = PCodeSurface.allCases.first(where: {
            $0.showAction != action && globals.hotkey(for: $0)?.shortcut == shortcut
        }) {
            return "Taken by the global Show \(space.rawValue.capitalized) shortcut"
        }
        if let title = menuTitle(shortcut) {
            return "Also the menu shortcut for \(title)"
        }
        return nil
    }

    var flaggedSpaces: [PCodeSurface] {
        includesGlobals ? PCodeSurface.allCases.filter { warning(for: $0) != nil } : []
    }

    var flaggedActions: [PCodeShortcutAction] {
        PCodeShortcutAction.allCases.filter { warning(for: $0) != nil }
    }

    var count: Int { flaggedSpaces.count + flaggedActions.count }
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
        .accessibilityHint(isRecording ? "Press the new keys, Escape to cancel, or Delete to clear" : "Records a new shortcut")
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
