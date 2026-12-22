import SwiftUI

/// Settings › Keyboard Shortcuts › Quick Keys: how to start, how soon the panel shows, and
/// what each sequence is.
struct PCodeQuickKeysSettings: View {
    @ObservedObject private var store = PCodeQuickKeysStore.shared
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared

    private var triggerDetail: String {
        let chord = PCodeShortcutAction.quickKeys.hint
        guard store.trigger != .off else {
            return chord.map { "Only \($0) starts Quick Keys." } ?? "Nothing starts Quick Keys but its menu item."
        }
        return "Press and let go, then press a letter. Shortcuts that hold \(store.trigger.symbol) work as before."
            + (chord.map { " \($0) does the same." } ?? "")
    }

    var body: some View {
        Section {
            Picker(selection: $store.trigger) {
                ForEach(PCodeQuickTrigger.allCases) { Text($0.title).tag($0) }
            } label: {
                PCodeSettingLabel("Tap to start", detail: triggerDetail)
            }
            .settingsAnchor(PCodeSettingsSearch.Anchor.quickKeys("trigger"))
            Picker(selection: $store.delay) {
                Text("At once").tag(0.0)
                Text("Short pause").tag(PCodeQuickKeysStore.defaultDelay)
                Text("Half a second").tag(0.5)
                Text("One second").tag(1.0)
            } label: {
                PCodeSettingLabel("Show the panel", detail: "Keys work before it appears, so a sequence you know never waits.")
            }
            .settingsAnchor(PCodeSettingsSearch.Anchor.quickKeys("delay"))
            Toggle(isOn: $store.showsHints) {
                PCodeSettingLabel("Show key hints", detail: "The title bar button and the line of keys under the Board.")
            }
            .settingsAnchor(PCodeSettingsSearch.Anchor.quickKeys("hints"))
            DisclosureGroup("Change keys") {
                ForEach(PCodeQuickScope.all, id: \.self) { scope in
                    Text(scope.title).font(.headline).padding(.top, 6)
                    ForEach(PCodeQuickKeyMap.defaults.filter { $0.scope == scope }) { binding in
                        PCodeQuickKeyRow(binding: binding, store: store)
                    }
                }
                Button("Restore Default Keys") { store.resetBindings() }
                    .disabled(store.map.overrides.isEmpty)
            }
            .settingsAnchor(PCodeSettingsSearch.Anchor.quickKeys("bindings"))
        } header: {
            Text("Quick Keys")
        } footer: {
            Text("Add your own with /bind: they appear under \(PCodeQuickKeyMap.customPrefix), and /bind f /worktree finish makes "
                + "\(PCodeQuickKeyMap.customPrefix) f finish the worktree.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct PCodeQuickKeyRow: View {
    let binding: PCodeQuickBinding
    @ObservedObject var store: PCodeQuickKeysStore
    @State private var draft = ""
    @State private var problem: String?
    @FocusState private var editing: Bool

    private var current: String { store.map.keys(for: binding) }

    /// "Panes & windows: Browser", since titles inside a group lean on its name.
    private var title: String {
        let group = PCodeQuickKeyMap.groups.first {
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
            PCodeSettingLabel(title, detail: problem, detailColor: .orange)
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
