import SwiftUI

/// Settings › Editor: emacs or vi key bindings, and the vi settings (`ViSettings`), which the
/// terminal prompt shares from `preferences.json`. Open composers apply a change at once;
/// the terminal prompt reads it on its next launch.
struct EditorSettingsPane: View {
    static let tab = "editor"

    enum LeaderChoice: String, CaseIterable, Identifiable {
        case off, space, custom
        var id: String { rawValue }
        var label: String {
            switch self {
            case .off: "Off"
            case .space: "Space"
            case .custom: "Key"
            }
        }
    }

    @State private var saved = ViSettings.load()
    @State private var enabled = false
    @State private var leaderChoice = LeaderChoice.off
    @State private var customLeader = ""
    @State private var useSequence = false
    @State private var sequence = ""
    @State private var wrappedRows = true
    @AppStorage(ModelPlacement.key) private var placement = ModelPlacement.aboveEditor
    @AppStorage(ComposerStyle.key) private var composerStyle = ComposerStyle.classic

    /// The text fields save on Return or when focus leaves them, never mid-word:
    /// a half-typed `jk` must not leave `j` as the escape sequence.
    private enum Field { case leader, sequence }
    @FocusState private var focused: Field?

    var body: some View {
        Form {
            Section {
                Picker(selection: $enabled) {
                    Text("Emacs").tag(false)
                    Text("Vi").tag(true)
                } label: {
                    SettingLabel(
                        "Key bindings",
                        detail: "For the composer and the terminal prompt (editing_mode). Open composers "
                            + "switch now; the terminal prompt on its next launch.")
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .settingsAnchor("editor.keyBindings")

                EditorPreview(settings: requested ?? saved)
            } header: {
                Text("Editing")
            } footer: {
                SettingsScopeNote(.userWithProjectOverride)
            }

            Section {
                ComposerStylePicker(selection: $composerStyle)
                    .settingsAnchor("editor.composerStyle")

                Picker(selection: $placement) {
                    Text(ModelPlacement.aboveEditor.label).tag(ModelPlacement.aboveEditor)
                    Text(ModelPlacement.titleBar.label).tag(ModelPlacement.titleBar)
                } label: {
                    SettingLabel("Model and effort", detail: "Panes without a dedicated title bar keep these controls with the editor.")
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .settingsAnchor("editor.modelPlacement")
            } header: {
                Text("Composer")
            }

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if leaderChoice == .custom {
                            TextField("Leader key", text: $customLeader, prompt: Text(","))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 44)
                                .multilineTextAlignment(.center)
                                .focused($focused, equals: .leader)
                                .onSubmit(save)
                        }
                        Picker("Leader", selection: $leaderChoice) {
                            ForEach(LeaderChoice.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                } label: {
                    if leaderChoice == .custom, !customLeader.isEmpty, ViSettings.leader(customLeader) == nil {
                        SettingLabel("Leader", detail: "One printable character, such as , or \\.", detailColor: .red)
                    } else {
                        SettingLabel(
                            "Leader",
                            detail: "In normal mode, the leader then a key runs that key's /bind shortcut (vi_key_prefix).")
                    }
                }
                .settingsAnchor("editor.leader")

                LabeledContent {
                    HStack(spacing: 8) {
                        if useSequence {
                            TextField("Escape sequence", text: $sequence, prompt: Text("jj"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                                .focused($focused, equals: .sequence)
                                .onSubmit(save)
                        }
                        Picker("Leave insert mode", selection: $useSequence) {
                            Text("Escape").tag(false)
                            Text("Escape or Typing").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                } label: {
                    if useSequence, !sequence.isEmpty, !ViSettings.isValidEscapeSequence(sequence) {
                        SettingLabel(
                            "Leave insert mode", detail: "Printable characters without spaces, such as jj or jk.",
                            detailColor: .red)
                    } else {
                        SettingLabel(
                            "Leave insert mode",
                            detail: "Typed quickly in insert mode, a sequence such as jj leaves it too; "
                                + "Escape and Ctrl+[ always do (vi_escape_sequence).")
                    }
                }
                .settingsAnchor("editor.escape")

                Toggle(isOn: $wrappedRows) {
                    SettingLabel(
                        "j and k move by wrapped row",
                        detail: "As vim's gj and gk. Off moves by whole line (vi_wrapped_rows).")
                }
                .settingsAnchor("editor.wrappedRows")
            } header: {
                Text("Vi Mode")
            }
            .disabled(!enabled)
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onChange(of: enabled) { _, _ in save() }
        .onChange(of: leaderChoice) { _, _ in save() }
        .onChange(of: useSequence) { _, _ in save() }
        .onChange(of: wrappedRows) { _, _ in save() }
        .onChange(of: focused) { old, _ in if old != nil { save() } }
        .onDisappear(perform: save)
    }

    /// Fill the controls from `preferences.json`, which the terminal may have changed.
    private func reload() {
        saved = ViSettings.load()
        enabled = saved.enabled
        switch saved.leader {
        case nil: leaderChoice = .off
        case " ": leaderChoice = .space
        case let key?: leaderChoice = .custom; customLeader = key
        }
        useSequence = saved.escapeSequence != nil
        sequence = saved.escapeSequence ?? sequence
        wrappedRows = saved.wrappedRows
    }

    /// What the controls ask for, or nil while a typed value is invalid (the saved
    /// setting stays until it is fixed). An empty field means none: no leader, or
    /// Escape alone.
    private var requested: ViSettings? {
        var settings = ViSettings(enabled: enabled, wrappedRows: wrappedRows)
        switch leaderChoice {
        case .off: settings.leader = nil
        case .space: settings.leader = " "
        case .custom where customLeader.isEmpty: settings.leader = nil
        case .custom:
            guard let key = ViSettings.leader(customLeader) else { return nil }
            settings.leader = key
        }
        if useSequence, !sequence.isEmpty {
            guard ViSettings.isValidEscapeSequence(sequence) else { return nil }
            settings.escapeSequence = sequence
        }
        return settings
    }

    private func save() {
        guard let requested, requested != saved else { return }
        requested.save(over: saved)
        saved = requested
    }
}
