import AppKit
import SwiftUI

/// Settings › Keyboard Shortcuts: rebind every app-wide shortcut in `ShortcutAction`.
/// Menus, hidden key buttons, and the hints throughout the app follow the change at once.
struct ShortcutsSettingsPane: View {
    static let tab = "shortcuts"
    /// Adaptive warning color for shortcut conflict and registration refusal captions.
    static let warningColor: Color = .pcodeAttention
    /// Leading SF Symbol paired with shortcut warning captions so conflicts don't rely on color alone.
    static let warningSymbol = "exclamationmark.triangle.fill"

    @ObservedObject private var store = ShortcutStore.shared
    @ObservedObject private var globals = GlobalHotkeys.shared
    @ObservedObject private var quickKeys = QuickKeysStore.shared
    /// Adding or removing one changes which shortcuts there are.
    @ObservedObject private var extensions = ExtensionStore.shared
    /// The recorder that is listening, if any.
    @State private var recording: Recorder?
    @State private var filter = Filter.all
    @ObservedObject private var navigator = SettingsNavigator.shared

    enum Filter: Hashable { case all, conflicts }

    private enum Recorder: Hashable {
        case action(ShortcutAction)
        case global(GlobalAction)
    }

    var body: some View {
        Form {
            Section {
                SettingLabel(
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
            if filter == .all { QuickKeysSettings() }
            let globalActions = visibleGlobals
            // Spaces and the question panel only exist in workspace mode.
            if WorkspaceMode.enabled, !globalActions.isEmpty {
                Section {
                    ForEach(globalActions, id: \.self) { action in
                        globalRow(action)
                    }
                } header: {
                    Text("Global")
                } footer: {
                    Text("These work from any app. The Show shortcuts bring Pcode forward on that page. "
                        + "Answer Question opens the question at the top of the screen, and is only taken while one is waiting. "
                        + "Take Screenshot adds the picture to the open session's message. "
                        + "All need two of ⌘, ⌥ and ⌃, and take priority over the same keys in other apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            let actions = visibleActions
            ForEach(ShortcutAction.Group.allCases.filter { group in actions.contains { $0.group == group } }) { group in
                Section {
                    ForEach(actions.filter { $0.group == group }) { action in
                        row(action)
                    }
                } header: {
                    Text(group.rawValue)
                }
            }
            Section {
                SettingsResetRow(
                    title: "Reset keyboard shortcuts",
                    detail: "Return all app shortcuts, global hotkeys, and Quick Keys settings to their defaults.",
                    disabled: !Self.hasCustomizations(store: store, globals: globals, quickKeys: quickKeys)
                ) {
                    recording = nil
                    Self.resetAll(store: store, globals: globals, quickKeys: quickKeys)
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

    /// Whether any shortcut shown in this pane (app, global, or Quick Keys) differs from its default.
    @MainActor
    static func hasCustomizations(
        store: ShortcutStore,
        globals: GlobalHotkeys,
        quickKeys: QuickKeysStore,
        includesGlobals: Bool = WorkspaceMode.enabled
    ) -> Bool {
        store.hasCustomizations
            || (includesGlobals && globals.hasCustomizations)
            || quickKeys.hasCustomizations
    }

    /// Reset all shortcuts shown in this pane (app, global, and Quick Keys) back to defaults.
    @MainActor
    static func resetAll(
        store: ShortcutStore,
        globals: GlobalHotkeys,
        quickKeys: QuickKeysStore,
        includesGlobals: Bool = WorkspaceMode.enabled
    ) {
        store.resetAll()
        if includesGlobals { globals.resetAll() }
        quickKeys.resetAll()
    }

    private var warnings: ShortcutWarnings {
        ShortcutWarnings(store: store, globals: globals)
    }

    private var conflictsFilterTitle: String {
        let count = warnings.count
        return count == 0 ? "Conflicts" : "Conflicts (\(count))"
    }

    private var visibleGlobals: [GlobalAction] {
        filter == .conflicts ? warnings.flaggedGlobals : GlobalAction.allCases.filter(\.isOffered)
    }

    private var visibleActions: [ShortcutAction] {
        filter == .conflicts ? warnings.flaggedActions : ShortcutAction.allCases.filter(\.isOffered)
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

    private func globalRow(_ action: GlobalAction) -> some View {
        let bound = globals.hotkey(for: action) != nil
        let customized = globals.isCustomized(action)
        return LabeledContent {
            HStack(spacing: 6) {
                ShortcutRecorder(
                    shortcut: globals.hotkey(for: action)?.shortcut,
                    isRecording: binding(.global(action)),
                    onRecord: { shortcut, keyCode in
                        guard let shortcut, let keyCode else { return globals.set(nil, for: action) }
                        let hotkey = GlobalHotkey(shortcut: shortcut, keyCode: keyCode)
                        guard hotkey.isSafe else { return NSSound.beep() }
                        globals.set(hotkey, for: action)
                    })
                // Same slot as the other rows' reset button, so the keycaps line up.
                if let defaultHotkey = action.defaultHotkey {
                    Button {
                        globals.reset(action)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.borderless)
                    .help("Restore \(defaultHotkey.shortcut.label)")
                    .opacity(customized ? 1 : 0)
                    .disabled(!customized)
                } else {
                    Button {
                        globals.set(nil, for: action)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove")
                    .opacity(bound ? 1 : 0)
                    .disabled(!bound)
                }
            }
        } label: {
            SettingLabel(
                action.title,
                detail: globalWarning(for: action),
                detailColor: Self.warningColor,
                detailSymbol: Self.warningSymbol)
        }
        .settingsAnchor(SettingsSearch.Anchor.globalShortcut(action))
    }

    private func globalWarning(for action: GlobalAction) -> String? {
        warnings.warning(for: action)
    }

    private func row(_ action: ShortcutAction) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                ShortcutRecorder(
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
            SettingLabel(
                action.title,
                detail: warning(for: action),
                detailColor: Self.warningColor,
                detailSymbol: Self.warningSymbol)
        }
        .settingsAnchor(SettingsSearch.Anchor.shortcut(action))
    }

    private func warning(for action: ShortcutAction) -> String? {
        warnings.warning(for: action)
    }
}

/// Why a shortcut row needs attention. The rows show these under their titles, and
/// the Conflicts filter lists the rows that have one.
@MainActor
struct ShortcutWarnings {
    let store: ShortcutStore
    let globals: GlobalHotkeys
    /// Global hotkeys exist only in workspace mode; elsewhere their rows aren't shown.
    var includesGlobals: Bool
    /// The title of a menu item outside the store that already uses a chord.
    var menuTitle: (Shortcut) -> String?

    init(
        store: ShortcutStore,
        globals: GlobalHotkeys,
        includesGlobals: Bool = WorkspaceMode.enabled,
        menuTitle: ((Shortcut) -> String?)? = nil
    ) {
        self.store = store
        self.globals = globals
        self.includesGlobals = includesGlobals
        self.menuTitle = menuTitle ?? { store.foreignMenuItemTitle(for: $0) }
    }

    func warning(for global: GlobalAction) -> String? {
        guard let hotkey = globals.hotkey(for: global) else { return nil }
        let clashes = globals.conflicts(for: global)
        if !clashes.isEmpty {
            return "Also used by " + clashes.map(\.title).joined(separator: ", ")
        }
        if globals.failed.contains(global) {
            return "macOS refused it; another app may already use it"
        }
        // The matching Show action does the same thing, so sharing its keys is fine.
        let actions = ShortcutAction.allCases.filter {
            $0.isOffered && $0 != global.inAppAction && store.shortcut(for: $0) == hotkey.shortcut
        }
        if !actions.isEmpty {
            return "Replaces " + actions.map(\.title).joined(separator: ", ") + " in Pcode"
        }
        if let title = menuTitle(hotkey.shortcut) {
            return "Replaces the menu shortcut for \(title)"
        }
        return nil
    }

    func warning(for action: ShortcutAction) -> String? {
        let clashes = store.conflicts(for: action).filter(\.isOffered)
        if !clashes.isEmpty {
            return "Also used by " + clashes.map(\.title).joined(separator: ", ")
        }
        guard let shortcut = store.shortcut(for: action) else { return nil }
        if let global = GlobalAction.allCases.first(where: {
            $0.isOffered && $0.inAppAction != action && globals.hotkey(for: $0)?.shortcut == shortcut
        }) {
            return "Taken by the global \(global.title) shortcut"
        }
        if let title = menuTitle(shortcut) {
            return "Also the menu shortcut for \(title)"
        }
        return nil
    }

    var flaggedGlobals: [GlobalAction] {
        includesGlobals ? GlobalAction.allCases.filter { $0.isOffered && warning(for: $0) != nil } : []
    }

    var flaggedActions: [ShortcutAction] {
        ShortcutAction.allCases.filter { $0.isOffered && warning(for: $0) != nil }
    }

    var count: Int { flaggedGlobals.count + flaggedActions.count }
}

/// A keycap button that, once clicked, records the next chord typed.
private struct ShortcutRecorder: View {
    let shortcut: Shortcut?
    @Binding var isRecording: Bool
    /// The chord (nil to unbind) and the key code it was typed with.
    let onRecord: (Shortcut?, UInt16?) -> Void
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
            } else if let chord = Shortcut.recorded(from: event) {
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
    private func finish(recording chord: Shortcut?, keyCode: UInt16?) {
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
