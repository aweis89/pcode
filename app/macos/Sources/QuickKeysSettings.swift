import SwiftUI

/// Settings › Keyboard Shortcuts › Quick Keys: how to start, how soon the panel shows, and
/// what each sequence is.
struct QuickKeysSettings: View {
    @ObservedObject private var store = QuickKeysStore.shared
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @ObservedObject private var extensions = ExtensionStore.shared

    private var triggerDetail: String {
        let chord = ShortcutAction.quickKeys.hint
        guard store.trigger != .off else {
            return chord.map { "Only \($0) starts Quick Keys." } ?? "Nothing starts Quick Keys but its menu item."
        }
        return "Press and let go, then press a letter. Shortcuts that hold \(store.trigger.symbol) work as before."
            + (chord.map { " \($0) does the same." } ?? "")
    }

    var body: some View {
        Section {
            Picker(selection: $store.trigger) {
                ForEach(QuickTrigger.allCases) { Text($0.title).tag($0) }
            } label: {
                SettingLabel("Tap to start", detail: triggerDetail)
            }
            .settingsAnchor(SettingsSearch.Anchor.quickKeys("trigger"))
            Picker(selection: $store.delay) {
                Text("At once").tag(0.0)
                Text("Short pause").tag(QuickKeysStore.defaultDelay)
                Text("Half a second").tag(0.5)
                Text("One second").tag(1.0)
            } label: {
                SettingLabel("Show the panel", detail: "Keys work before it appears, so a sequence you know never waits.")
            }
            .settingsAnchor(SettingsSearch.Anchor.quickKeys("delay"))
            Toggle(isOn: $store.showsHints) {
                SettingLabel("Show key hints", detail: extensions.isAdded(.board)
                    ? "The title bar button and the line of keys under the Board." : "The title bar button.")
            }
            .settingsAnchor(SettingsSearch.Anchor.quickKeys("hints"))
            DisclosureGroup("Change keys") {
                // Terminal's keys also work in the shell drawer, which is always there.
                ForEach(QuickScope.all.filter { $0 != .surface(.board) || extensions.isAdded(.board) }, id: \.self) { scope in
                    Text(scope.title).font(.headline).padding(.top, 6)
                    ForEach(QuickKeyMap.defaults.filter { $0.scope == scope && $0.command.isOffered }) { binding in
                        QuickKeyRow(binding: binding, store: store)
                    }
                }
                Button("Restore Default Keys") { store.resetBindings() }
                    .disabled(store.map.overrides.isEmpty)
            }
            .settingsAnchor(SettingsSearch.Anchor.quickKeys("bindings"))
        } header: {
            Text("Quick Keys")
        } footer: {
            Text("Add your own with /bind: they appear under \(QuickKeyMap.customPrefix), and /bind f /worktree finish makes "
                + "\(QuickKeyMap.customPrefix) f finish the worktree.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct QuickKeyRow: View {
    let binding: QuickBinding
    @ObservedObject var store: QuickKeysStore
    @State private var draft = ""
    @State private var problem: String?
    @FocusState private var editing: Bool

    private var current: String { store.map.keys(for: binding) }

    /// "Panes & windows: Browser", since titles inside a group lean on its name.
    private var title: String {
        let group = QuickKeyMap.groups.first {
            $0.scope == binding.scope && $0.keys == String(binding.defaultKeys.dropLast())
        }
        return group.map { "\($0.title): \(binding.title)" } ?? binding.title
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                TextField("", text: $draft, prompt: Text("None"))
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .frame(width: 64)
                    .focused($editing)
                    .onSubmit(save)
                    .onChange(of: editing) { _, editing in if !editing { save() } }
                    .accessibilityLabel("Keys for \(title)")
                Button {
                    problem = store.set(binding.defaultKeys, for: binding)
                    draft = current
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help("Restore \(binding.defaultKeys)")
                .opacity(current == binding.defaultKeys ? 0 : 1)
                .disabled(current == binding.defaultKeys)
            }
        } label: {
            SettingLabel(
                title,
                detail: problem,
                detailColor: ShortcutsSettingsPane.warningColor,
                detailSymbol: problem == nil ? nil : ShortcutsSettingsPane.warningSymbol
            )
        }
        .onChange(of: current, initial: true) { _, keys in
            draft = keys
            problem = nil
        }
    }

    /// Rejected keys stay in the field beside the reason, to be corrected.
    private func save() {
        let keys = draft.trimmingCharacters(in: .whitespaces)
        problem = keys == current ? nil : store.set(keys, for: binding)
    }
}

extension QuickKeysStore {
    /// Whether any Quick Keys preference or key sequence differs from its default.
    var hasCustomizations: Bool {
        trigger != .control
            || delay != Self.defaultDelay
            || !showsHints
            || !map.overrides.isEmpty
    }

    /// Return Quick Keys trigger, panel delay, key hints, and custom key sequences to defaults.
    func resetAll() {
        trigger = .control
        delay = Self.defaultDelay
        showsHints = true
        resetBindings()
    }
}
