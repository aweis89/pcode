import SwiftUI

/// Settings › Advanced: the prompt editor's vi settings (`PCodeViSettings`), which the
/// terminal prompt shares from `preferences.json`. Open composers apply a change at once;
/// the terminal prompt reads it on its next launch.
struct PCodeAdvancedSettingsPane: View {
    static let tab = "advanced"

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

    @State private var saved = PCodeViSettings.load()
    @State private var enabled = false
    @State private var leaderChoice = LeaderChoice.off
    @State private var customLeader = ""
    @State private var useSequence = false
    @State private var sequence = ""
    @State private var wrappedRows = true

    /// The text fields save on Return or when focus leaves them, never mid-word:
    /// a half-typed `jk` must not leave `j` as the escape sequence.
    private enum Field { case leader, sequence }
    @FocusState private var focused: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PCodeSettingRow(label: "Editing") {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("", selection: $enabled) {
                        Text("Emacs").tag(false)
                        Text("Vi").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    PCodeSectionFootnote(
                        "Key bindings for the composer and the terminal prompt (editing_mode). "
                            + "Open composers switch now; the terminal prompt on its next launch.")
                }
            }
            Divider()
            Group {
                PCodeSettingRow(label: "Leader") { leader }
                PCodeSettingRow(label: "Leave Insert") { escape }
                PCodeSettingRow(label: "j / k") {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Move by wrapped row, as vim's gj / gk", isOn: $wrappedRows)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        PCodeSectionFootnote("Off moves by whole line (vi_wrapped_rows).")
                    }
                }
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.5)
        }
        .padding(20)
        .frame(width: 480)
        .onAppear(perform: reload)
        .onChange(of: enabled) { _, _ in save() }
        .onChange(of: leaderChoice) { _, _ in save() }
        .onChange(of: useSequence) { _, _ in save() }
        .onChange(of: wrappedRows) { _, _ in save() }
        .onChange(of: focused) { old, _ in if old != nil { save() } }
        .onDisappear(perform: save)
    }

    private var leader: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Picker("", selection: $leaderChoice) {
                    ForEach(LeaderChoice.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                if leaderChoice == .custom {
                    TextField("", text: $customLeader, prompt: Text(","))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 44)
                        .multilineTextAlignment(.center)
                        .focused($focused, equals: .leader)
                        .onSubmit(save)
                }
            }
            if leaderChoice == .custom, !customLeader.isEmpty, PCodeViSettings.leader(customLeader) == nil {
                PCodeSectionFootnote("One printable character, such as , or \\.", color: .red)
            } else {
                PCodeSectionFootnote(
                    "In normal mode, the leader then a key runs that key's /bind shortcut "
                        + "(vi_key_prefix).")
            }
        }
    }

    private var escape: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Picker("", selection: $useSequence) {
                    Text("Escape").tag(false)
                    Text("Escape or Typing").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                if useSequence {
                    TextField("", text: $sequence, prompt: Text("jj"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 60)
                        .focused($focused, equals: .sequence)
                        .onSubmit(save)
                }
            }
            if useSequence, !sequence.isEmpty, !PCodeViSettings.isValidEscapeSequence(sequence) {
                PCodeSectionFootnote("Printable characters without spaces, such as jj or jk.", color: .red)
            } else {
                PCodeSectionFootnote(
                    "Typed quickly in insert mode, a sequence such as jj leaves it too; "
                        + "Escape and Ctrl+[ always do (vi_escape_sequence).")
            }
        }
    }

    /// Fill the controls from `preferences.json`, which the terminal may have changed.
    private func reload() {
        saved = PCodeViSettings.load()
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
    private var requested: PCodeViSettings? {
        var settings = PCodeViSettings(enabled: enabled, wrappedRows: wrappedRows)
        switch leaderChoice {
        case .off: settings.leader = nil
        case .space: settings.leader = " "
        case .custom where customLeader.isEmpty: settings.leader = nil
        case .custom:
            guard let key = PCodeViSettings.leader(customLeader) else { return nil }
            settings.leader = key
        }
        if useSequence, !sequence.isEmpty {
            guard PCodeViSettings.isValidEscapeSequence(sequence) else { return nil }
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
