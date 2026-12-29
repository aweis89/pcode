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

    struct ValidationMessage: Equatable {
        let text: String
        let isError: Bool
    }

    /// Adaptive Light/Dark colors for Vi validation captions (>= 4.5:1 on grouped form cards).
    static func validationColor(isError: Bool) -> Color {
        isError ? .pcodeError : .pcodeAttention
    }

    /// A segmented-picker form row whose outer `LabeledContent` spans the full row width so
    /// `.settingsAnchor(...)` highlights reach the trailing card border while only the picker
    /// itself stays at its intrinsic size.
    struct SegmentedRow<Selection: Hashable, Content: View>: View {
        let title: String
        let detail: String
        @Binding var selection: Selection
        @ViewBuilder let options: () -> Content

        var body: some View {
            LabeledContent {
                Picker(title, selection: $selection, content: options)
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
            } label: {
                SettingLabel(title, detail: detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func leaderValidation(choice: LeaderChoice, customLeader: String) -> ValidationMessage? {
        guard choice == .custom else { return nil }
        if customLeader.isEmpty {
            return ValidationMessage(
                text: "Enter one printable character, such as , or \\. While empty, no leader key is active.",
                isError: false)
        }
        if ViSettings.leader(customLeader) == nil {
            return ValidationMessage(
                text: "One printable character, such as , or \\. Until fixed, the previous leader stays active.",
                isError: true)
        }
        return nil
    }

    static func escapeSequenceValidation(useSequence: Bool, sequence: String) -> ValidationMessage? {
        guard useSequence else { return nil }
        if sequence.isEmpty {
            return ValidationMessage(
                text: "Enter a sequence such as jj or jk. While empty, only Escape and Ctrl+[ leave insert mode.",
                isError: false)
        }
        if !ViSettings.isValidEscapeSequence(sequence) {
            return ValidationMessage(
                text: "Printable characters without spaces (not “escape”), such as jj or jk. Until fixed, the previous sequence stays active.",
                isError: true)
        }
        return nil
    }

    static func isAtDefaults(
        saved: ViSettings,
        enabled: Bool,
        leaderChoice: LeaderChoice,
        useSequence: Bool,
        wrappedRows: Bool,
        composerStyle: ComposerStyle,
        placement: ModelPlacement
    ) -> Bool {
        let defaults = ViSettings()
        return saved == defaults
            && enabled == defaults.enabled
            && leaderChoice == .off
            && !useSequence
            && wrappedRows == defaults.wrappedRows
            && composerStyle == .classic
            && placement == .aboveEditor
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
                SegmentedRow(
                    title: "Key bindings",
                    detail: "For the composer and the terminal prompt (editing_mode). Open composers "
                        + "switch now; the terminal prompt on its next launch.",
                    selection: $enabled
                ) {
                    Text("Emacs").tag(false)
                    Text("Vi").tag(true)
                }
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

                SegmentedRow(
                    title: "Model and effort",
                    detail: "Panes without a dedicated title bar keep these controls with the editor.",
                    selection: $placement
                ) {
                    Text(ModelPlacement.aboveEditor.label).tag(ModelPlacement.aboveEditor)
                    Text(ModelPlacement.titleBar.label).tag(ModelPlacement.titleBar)
                }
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
                    if enabled, let warning = Self.leaderValidation(choice: leaderChoice, customLeader: customLeader) {
                        SettingLabel("Leader", detail: warning.text, detailColor: Self.validationColor(isError: warning.isError))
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
                    if enabled, let warning = Self.escapeSequenceValidation(useSequence: useSequence, sequence: sequence) {
                        SettingLabel("Leave insert mode", detail: warning.text, detailColor: Self.validationColor(isError: warning.isError))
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

            Section {
                SettingsResetRow(
                    title: "Reset editor",
                    detail: "Return key bindings, composer style and Vi mode settings to their defaults.",
                    disabled: isAtDefaults
                ) {
                    restoreDefaults()
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: SettingsChanges.didReset)) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: Preferences.didChange)) { _ in
            if focused == nil, ViSettings.load() != saved {
                reload()
            }
        }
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
        case nil:
            leaderChoice = .off
            customLeader = ""
        case " ":
            leaderChoice = .space
            customLeader = ""
        case let key?:
            leaderChoice = .custom
            customLeader = key
        }
        useSequence = saved.escapeSequence != nil
        sequence = saved.escapeSequence ?? ""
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

    private var isAtDefaults: Bool {
        Self.isAtDefaults(
            saved: saved,
            enabled: enabled,
            leaderChoice: leaderChoice,
            useSequence: useSequence,
            wrappedRows: wrappedRows,
            composerStyle: composerStyle,
            placement: placement)
    }

    private func restoreDefaults() {
        let defaults = ViSettings()
        focused = nil
        enabled = defaults.enabled
        leaderChoice = .off
        customLeader = ""
        useSequence = false
        sequence = ""
        wrappedRows = defaults.wrappedRows
        composerStyle = .classic
        placement = .aboveEditor
        if saved != defaults {
            defaults.save(over: saved)
            saved = defaults
        }
    }

    private func save() {
        guard let requested, requested != saved else { return }
        requested.save(over: saved)
        saved = requested
    }
}
