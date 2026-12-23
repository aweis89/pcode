import AppKit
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
        static let corrections = "PCodeSpeechCorrections"
        static let waveformStyle = "PCodeSpeechWaveformStyle"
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
    /// How the dictation bar draws input levels.
    @Published var waveformStyle: PCodeDictationWaveformStyle {
        didSet { defaults.set(waveformStyle.rawValue, forKey: Key.waveformStyle) }
    }

    /// Fixes learned from the user correcting dictated text (`PCodeSpeechCorrection`).
    @Published private(set) var corrections: [PCodeSpeechCorrection] {
        didSet { defaults.set(try? JSONEncoder().encode(corrections), forKey: Key.corrections) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.object(forKey: Key.enabled) as? Bool ?? true
        cleanup = defaults.object(forKey: Key.cleanup) as? Bool ?? true
        useBuiltInTerms = defaults.object(forKey: Key.builtInTerms) as? Bool ?? true
        customTerms = defaults.stringArray(forKey: Key.customTerms) ?? []
        waveformStyle = defaults.string(forKey: Key.waveformStyle).flatMap(PCodeDictationWaveformStyle.init) ?? .bars
        corrections = defaults.data(forKey: Key.corrections)
            .flatMap { try? JSONDecoder().decode([PCodeSpeechCorrection].self, from: $0) } ?? []
    }

    /// Remembers `heard` → `meant`, replacing any earlier fix for the same heard words.
    func addCorrection(heard: String, meant: String, contextual: Bool) {
        let correction = PCodeSpeechCorrection(heard: heard, meant: meant, contextual: contextual)
        guard !correction.heardKey.isEmpty, correction.heardKey != correction.meantKey else { return }
        corrections.removeAll { $0.heardKey == correction.heardKey }
        corrections.append(correction)
    }

    func removeCorrection(_ correction: PCodeSpeechCorrection) {
        corrections.removeAll { $0 == correction }
    }

    /// Whether every heard word is an ordinary dictionary word, so the fix must be
    /// contextual (`PCodeSpeechCorrection.contextual`). Main thread: it asks the spell checker.
    static func isOrdinary(_ heard: String, locale: Locale = .current) -> Bool {
        heard.replacingOccurrences(of: "’", with: "'").split(separator: " ").allSatisfy { word in
            let letters = String(word.filter { $0.isLetter || $0 == "'" || $0 == "-" })
            guard letters.count > 1 else { return true }
            return isWord(letters, locale: locale)
        }
    }

    /// Left to guess the language, the spell checker takes "gosti" for a word of another one,
    /// so English is asked for by name. A name is only a word with its capital ("Monday",
    /// "Paul"), and an acronym always counts: the checker knows few of them ("AWS").
    /// Other languages keep the guess.
    private static func isWord(_ word: String, locale: Locale) -> Bool {
        let checker = NSSpellChecker.shared
        guard locale.language.languageCode == .english else {
            return checker.checkSpelling(of: word, startingAt: 0).location == NSNotFound
        }
        if word == word.uppercased() { return true }
        return [word.lowercased(), word.capitalized].contains {
            checker.checkSpelling(
                of: $0, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
    }

    /// The keys of the words in `heard` that aren't in the dictionary, leaving out "2nd",
    /// "and/or" and other tokens that aren't plain letters. Main thread.
    static func unknownWords(in heard: String, locale: Locale = .current) -> Set<String> {
        Set(PCodeSpeechGuard.tokens(heard).filter {
            $0.text.trimmingCharacters(in: .punctuationCharacters).allSatisfy { $0.isLetter || "'’".contains($0) }
                && !isOrdinary($0.text, locale: locale)
        }.map(\.key))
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

    /// Adds `term`, replacing an entry that differs only in capitals ("fable" → "Fable").
    func setTerm(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        customTerms.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        customTerms.append(trimmed)
    }

    func removeTerm(_ term: String) {
        customTerms.removeAll { $0 == term }
    }

    /// The names cleanup may spell: the user's first, then the built-in list, without duplicates.
    /// (Project folder names stay out: "server" or "docs" would let common words be replaced.)
    func terms() -> [String] {
        var seen = Set<String>()
        return (customTerms + (useBuiltInTerms ? PCodeSpeechCleanup.builtInTerms : []))
            .filter { seen.insert($0.lowercased()).inserted }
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
                            ? "Apple Intelligence tidies each dictation on this Mac. It fixes misheard names and "
                                + "misspellings, spoken symbols and repeats, and leaves the rest as you said it."
                            : "Needs Apple Intelligence turned on in System Settings.")
                }
                .disabled(!prefs.enabled || !PCodeDictation.isSupported)
                .settingsAnchor("speech.cleanup")
                Picker(selection: $prefs.waveformStyle) {
                    ForEach(PCodeDictationWaveformStyle.allCases) { Text($0.title).tag($0) }
                } label: {
                    PCodeSettingLabel("Level display", detail: "How the dictation bar shows your voice.")
                }
                .disabled(!prefs.enabled || !PCodeDictation.isSupported)
                .settingsAnchor("speech.waveformStyle")
            } header: {
                Text("Dictation")
            } footer: {
                Text("Speech is transcribed on this Mac and audio is never saved. What you send still goes to "
                    + "your model as usual.")
                    .settingsFooter()
            }

            Section {
                PCodeDictationHoldKeySettings()
            } header: {
                Text("Hold to talk")
            }
            .disabled(!prefs.enabled || !PCodeDictation.isSupported)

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
                    + "\"Tango Dark\".")
                    .settingsFooter()
            }
            .disabled(!prefs.enabled || !PCodeDictation.isSupported)

            Section {
                Text(prefs.corrections.isEmpty
                    ? "Nothing learned yet."
                    : "\(prefs.corrections.count) learned from your corrections")
                    .foregroundStyle(.secondary)
                    .settingsAnchor("speech.corrections")
                ForEach(prefs.corrections) { correction in
                    HStack {
                        Text("\(correction.heard) → \(correction.meant)")
                        if correction.contextual {
                            Text("when it fits")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .help("These are ordinary words, so they are only swapped when the sentence calls for it.")
                        }
                        Spacer()
                        Button {
                            prefs.removeCorrection(correction)
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Forget this correction")
                        .accessibilityLabel("Forget \(correction.heard) to \(correction.meant)")
                    }
                }
            } header: {
                Text("Learned corrections")
            } footer: {
                Text("When you fix a word in dictated text, Pcode offers to remember it. Fixes for ordinary "
                    + "words apply only when the sentence calls for them, and need Apple Intelligence.")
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
        return "\(start) to dictate while a composer has the keyboard. Hold the shortcut to talk, release to stop; "
            + "Esc cancels, Return finishes, ⌘Return finishes and sends."
    }

    private func addTerm() {
        if prefs.addTerm(newTerm) { newTerm = "" }
    }
}
