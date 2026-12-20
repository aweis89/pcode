import Combine
import SwiftUI

/// Dictation preferences, app-wide in `UserDefaults`.
final class PCodeSpeechPreferences: ObservableObject {
    static let shared = PCodeSpeechPreferences()

    enum Key {
        static let enabled = "PCodeSpeechEnabled"
        static let cleanup = "PCodeSpeechCleanup"
        static let builtInTerms = "PCodeSpeechBuiltInTerms"
        static let customTerms = "PCodeSpeechCustomTerms"
    }

    private let defaults: UserDefaults

    /// Show the microphone in composers and answer the Dictate shortcut.
    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: Key.enabled) } }
    /// Run the on-device model over each dictation to fix names and drop fillers.
    @Published var cleanup: Bool { didSet { defaults.set(cleanup, forKey: Key.cleanup) } }
    /// Include `PCodeSpeechCleanup.builtInTerms` with the user's own.
    @Published var useBuiltInTerms: Bool { didSet { defaults.set(useBuiltInTerms, forKey: Key.builtInTerms) } }
    /// Names the user wants spelled their way ("Tango Dark", a teammate, an internal tool).
    @Published private(set) var customTerms: [String] { didSet { defaults.set(customTerms, forKey: Key.customTerms) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.object(forKey: Key.enabled) as? Bool ?? true
        cleanup = defaults.object(forKey: Key.cleanup) as? Bool ?? true
        useBuiltInTerms = defaults.object(forKey: Key.builtInTerms) as? Bool ?? true
        customTerms = defaults.stringArray(forKey: Key.customTerms) ?? []
    }

    /// Adds `term` unless it is blank or already listed (case-insensitively). True when added.
    @discardableResult
    func addTerm(_ term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !customTerms.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
        else { return false }
        customTerms.append(trimmed)
        return true
    }

    func removeTerm(_ term: String) {
        customTerms.removeAll { $0 == term }
    }

    /// The names cleanup may spell: the user's first, then the project's folder name, then
    /// the built-in list, without duplicates.
    func terms(projectDirectory: String?) -> [String] {
        var all = customTerms
        if let projectDirectory {
            let name = (projectDirectory as NSString).lastPathComponent
            if name.count > 2 { all.append(name) }
        }
        if useBuiltInTerms { all += PCodeSpeechCleanup.builtInTerms }
        var seen = Set<String>()
        return all.filter { seen.insert($0.lowercased()).inserted }
    }
}

/// Settings › Speech: dictation on or off, cleanup, and the custom terms list.
struct PCodeSpeechSettingsPane: View {
    @ObservedObject private var prefs = PCodeSpeechPreferences.shared
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    @State private var newTerm = ""

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $prefs.enabled) {
                    PCodeSettingLabel(
                        "Dictation",
                        detail: dictationDetail)
                }
                .disabled(!PCodeDictation.isSupported)
                .settingsAnchor("speech.enabled")
                Toggle(isOn: $prefs.cleanup) {
                    PCodeSettingLabel(
                        "Fix names and filler words",
                        detail: PCodeSpeechCleanup.isAvailable
                            ? "Apple Intelligence tidies each dictation on this Mac. It can only respell terms, "
                                + "spoken symbols and repeats; it never adds words you didn't say."
                            : "Needs Apple Intelligence turned on in System Settings.")
                }
                .disabled(!prefs.enabled || !PCodeDictation.isSupported)
                .settingsAnchor("speech.cleanup")
            } header: {
                Text("Dictation")
            } footer: {
                Text("Speech is transcribed on this Mac and audio is never saved. What you send still goes to "
                    + "your model as usual.")
                    .settingsFooter()
            }

            Section {
                ForEach(prefs.customTerms, id: \.self) { term in
                    HStack {
                        Text(term)
                        Spacer()
                        Button {
                            prefs.removeTerm(term)
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(term)")
                        .accessibilityLabel("Remove \(term)")
                    }
                }
                HStack {
                    TextField("Add a term, as it should be spelled", text: $newTerm)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addTerm)
                    Button("Add", action: addTerm)
                        .disabled(newTerm.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .settingsAnchor("speech.customTerms")
                Toggle(isOn: $prefs.useBuiltInTerms) {
                    PCodeSettingLabel(
                        "Include common developer terms",
                        detail: "GitHub, pytest, tmux, Kubernetes and similar names.")
                }
                .settingsAnchor("speech.builtInTerms")
            } header: {
                Text("Custom terms")
            } footer: {
                Text("Product names, tools and people the recogniser tends to mishear, such as \"chezmoi\" or "
                    + "\"Tango Dark\". The project's folder name is always included.")
                    .settingsFooter()
            }
            .disabled(!prefs.enabled || !PCodeDictation.isSupported)
        }
        .formStyle(.grouped)
    }

    private var dictationDetail: String {
        guard PCodeDictation.isSupported else { return "Needs macOS 26 or later on a Mac with on-device speech." }
        let chord = shortcuts.label(.dictate)
        let start = chord.isEmpty ? "Click the microphone in the composer" : "Press \(chord) or click the microphone"
        return "\(start) to dictate. Hold the shortcut to talk, release to stop; Esc cancels, Return finishes, "
            + "⌘Return finishes and sends."
    }

    private func addTerm() {
        if prefs.addTerm(newTerm) { newTerm = "" }
    }
}
