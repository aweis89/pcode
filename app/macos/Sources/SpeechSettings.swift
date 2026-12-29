import AppKit
import Combine
import SwiftUI

/// Dictation preferences, app-wide in `UserDefaults`.
final class SpeechPreferences: ObservableObject {
    static let shared = SpeechPreferences()

    enum Key {
        static let enabled = "PCodeSpeechEnabled"
        static let cleanup = "PCodeSpeechCleanup"
        static let builtInTerms = "PCodeSpeechBuiltInTerms"
        static let customTerms = "PCodeSpeechCustomTerms"
        static let corrections = "PCodeSpeechCorrections"
        static let waveformStyle = "PCodeSpeechWaveformStyle"
        static let keepDictations = "PCodeSpeechKeepDictations"
    }

    private let defaults: UserDefaults

    /// Show the microphone in composers and answer the Dictate shortcut.
    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: Key.enabled) } }
    /// Run the on-device model over each dictation to fix names and drop fillers.
    @Published var cleanup: Bool { didSet { defaults.set(cleanup, forKey: Key.cleanup) } }
    /// Include `SpeechCleanup.builtInTerms` with the user's own.
    @Published var useBuiltInTerms: Bool { didSet { defaults.set(useBuiltInTerms, forKey: Key.builtInTerms) } }
    /// Names the user wants spelled their way ("Tango Dark", a teammate, an internal tool).
    @Published private(set) var customTerms: [String] { didSet { defaults.set(customTerms, forKey: Key.customTerms) } }
    /// How the dictation bar draws input levels.
    @Published var waveformStyle: DictationWaveformStyle {
        didSet { defaults.set(waveformStyle.rawValue, forKey: Key.waveformStyle) }
    }

    /// Save each dictation with its audio (`DictationLog`). Off unless the user asks.
    @Published var keepDictations: Bool { didSet { defaults.set(keepDictations, forKey: Key.keepDictations) } }

    /// Fixes learned from the user correcting dictated text (`SpeechCorrection`).
    @Published private(set) var corrections: [SpeechCorrection] {
        didSet { defaults.set(try? JSONEncoder().encode(corrections), forKey: Key.corrections) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.object(forKey: Key.enabled) as? Bool ?? true
        cleanup = defaults.object(forKey: Key.cleanup) as? Bool ?? true
        useBuiltInTerms = defaults.object(forKey: Key.builtInTerms) as? Bool ?? true
        customTerms = defaults.stringArray(forKey: Key.customTerms) ?? []
        waveformStyle = defaults.string(forKey: Key.waveformStyle).flatMap(DictationWaveformStyle.init) ?? .bars
        keepDictations = defaults.object(forKey: Key.keepDictations) as? Bool ?? false
        corrections = defaults.data(forKey: Key.corrections)
            .flatMap { try? JSONDecoder().decode([SpeechCorrection].self, from: $0) } ?? []
    }

    /// Remembers `heard` → `meant`, replacing any earlier fix for the same heard words.
    func addCorrection(heard: String, meant: String, contextual: Bool) {
        let correction = SpeechCorrection(heard: heard, meant: meant, contextual: contextual)
        guard !correction.heardKey.isEmpty, correction.heardKey != correction.meantKey else { return }
        corrections.removeAll { $0.heardKey == correction.heardKey }
        corrections.append(correction)
    }

    func removeCorrection(_ correction: SpeechCorrection) {
        corrections.removeAll { $0 == correction }
    }

    /// Whether every heard word is an ordinary dictionary word, so the fix must be
    /// contextual (`SpeechCorrection.contextual`). Main thread: it asks the spell checker.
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

    /// Remembers a fix the user made to dictated text. A name that isn't listed yet also joins
    /// Custom terms, so other ways of mishearing it are caught too. True when the swap depends
    /// on context.
    @discardableResult
    func learn(heard: String, meant: String) -> Bool {
        let contextual = Self.isOrdinary(heard)
        addCorrection(heard: heard, meant: meant, contextual: contextual)
        // Listed already, in whatever capitals: keep that spelling.
        let listed = terms().contains { $0.caseInsensitiveCompare(meant) == .orderedSame }
        if !listed, Self.isName(meant) { addTerm(meant) }
        return contextual
    }

    /// Whether `text` is a name rather than ordinary words: it isn't in the dictionary, has a
    /// capital inside it ("GitLab"), or is several words that all start with one.
    static func isName(_ text: String) -> Bool {
        let words = text.split(separator: " ")
        return !isOrdinary(text)
            || words.contains { $0.dropFirst().contains(where: \.isUppercase) && $0 != $0.uppercased() }
            || (words.count > 1 && words.allSatisfy { $0.first?.isUppercase == true })
    }

    /// Every name to look for: `terms`, names from learned corrections and, with the built-in
    /// list on, other popular ones.
    func listedNames() -> [String] {
        var seen = Set<String>()
        return (terms() + corrections.map(\.meant).filter(Self.isName) + (useBuiltInTerms ? SpeechNames.popular : []))
            .filter { seen.insert($0.lowercased()).inserted }
    }

    /// The names that may replace a real word that sounds like them. Learned ones may not:
    /// "Calendly" would swallow "calendar". They still replace what isn't a word.
    func soundAlikeNames() -> [String] {
        let learned = Set(corrections.map(\.meantKey))
        return terms().filter { term in
            !Self.isOrdinary(term) && !learned.contains(SpeechGuard.tokens(term).map(\.key).joined())
        }
    }

    /// The keys of the words in `heard` that aren't in the dictionary, leaving out "2nd",
    /// "and/or" and other tokens that aren't plain letters. Main thread.
    static func unknownWords(in heard: String, locale: Locale = .current) -> Set<String> {
        Set(SpeechGuard.tokens(heard).filter {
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

    /// Whether any configurable speech preference differs from its default (excluding user terms and corrections).
    var hasCustomPreferences: Bool {
        !enabled || !cleanup || waveformStyle != .bars || !useBuiltInTerms || keepDictations
    }

    /// Return configurable speech preferences to defaults while keeping custom terms and learned corrections.
    func resetPreferences() {
        enabled = true
        cleanup = true
        waveformStyle = .bars
        useBuiltInTerms = true
        keepDictations = false
    }

    /// The names cleanup may spell: the user's first, then the built-in list, without duplicates.
    /// (Project folder names stay out: "server" or "docs" would let common words be replaced.)
    func terms() -> [String] {
        var seen = Set<String>()
        return (customTerms + (useBuiltInTerms ? SpeechCleanup.builtInTerms : []))
            .filter { seen.insert($0.lowercased()).inserted }
    }
}

/// Settings › Speech: dictation on or off, cleanup, and the custom terms list.
struct SpeechSettingsPane: View {
    @ObservedObject private var prefs = SpeechPreferences.shared
    @ObservedObject private var holdPrefs = DictationHoldKeyPreferences.shared
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @State private var newTerm = ""

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $prefs.enabled) {
                    SettingLabel(
                        "Dictation",
                        detail: dictationDetail)
                }
                .disabled(!Dictation.isSupported)
                .settingsAnchor("speech.enabled")
                Toggle(isOn: $prefs.cleanup) {
                    SettingLabel(
                        "Fix names and filler words",
                        detail: SpeechCleanup.isAvailable
                            ? "Swaps misheard names for popular ones and the ones you add below. Apple Intelligence then tidies the rest on "
                                + "this Mac: misspellings, spoken symbols, repeats and filler words."
                            : "Swaps misheard names for popular ones and the ones you add below. To tidy filler words and repeats too, turn "
                                + "on Apple Intelligence in System Settings.")
                }
                .disabled(!prefs.enabled || !Dictation.isSupported)
                .settingsAnchor("speech.cleanup")
                Picker(selection: $prefs.waveformStyle) {
                    ForEach(DictationWaveformStyle.allCases) { Text($0.title).tag($0) }
                } label: {
                    SettingLabel("Level display", detail: "How the dictation bar shows your voice.")
                }
                .disabled(!prefs.enabled || !Dictation.isSupported)
                .settingsAnchor("speech.waveformStyle")
            } header: {
                Text("Dictation")
            } footer: {
                Text("Speech is transcribed on this Mac, and audio isn't saved unless you turn on Keep my dictations. "
                    + "What you send still goes to your model as usual.")
                    .settingsFooter()
            }

            Section {
                DictationHoldKeySettings()
            } header: {
                Text("Hold to talk")
            }
            .disabled(!prefs.enabled || !Dictation.isSupported)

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
                    SettingLabel(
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
            .disabled(!prefs.enabled || !Dictation.isSupported)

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
            .disabled(!prefs.enabled || !Dictation.isSupported)

            DictationLogSettings()

            Section {
                SettingsResetRow(
                    title: "Reset speech settings",
                    detail: "Return dictation, hold-to-talk, and log preferences to their defaults. Custom terms, learned corrections, and saved recordings are kept.",
                    disabled: Self.isAtDefaults(prefs: prefs, holdPrefs: holdPrefs)
                ) {
                    Self.resetDefaults(prefs: prefs, holdPrefs: holdPrefs)
                }
            }
        }
        .formStyle(.grouped)
    }

    @MainActor
    static func isAtDefaults(prefs: SpeechPreferences, holdPrefs: DictationHoldKeyPreferences) -> Bool {
        !prefs.hasCustomPreferences && holdPrefs.holdKey == .quickKeys && !holdPrefs.everywhere
    }

    @MainActor
    static func resetDefaults(prefs: SpeechPreferences, holdPrefs: DictationHoldKeyPreferences) {
        prefs.resetPreferences()
        holdPrefs.holdKey = .quickKeys
        holdPrefs.everywhere = false
    }

    private var dictationDetail: String {
        guard Dictation.isSupported else { return "Needs macOS 26 or later on a Mac with on-device speech." }
        let chord = shortcuts.label(.dictate)
        let start = chord.isEmpty ? "Click the microphone in the composer" : "Press \(chord) or click the microphone"
        return "\(start) to dictate while a composer has the keyboard. Hold the shortcut to talk, release to stop; "
            + "Esc cancels, Return finishes, ⌘Return finishes and sends."
    }

    private func addTerm() {
        if prefs.addTerm(newTerm) { newTerm = "" }
    }
}

/// Settings › Speech › Dictation log: keep recordings or not, and the way to delete them.
/// Deleting works with dictation off too.
private struct DictationLogSettings: View {
    @ObservedObject private var prefs = SpeechPreferences.shared
    @ObservedObject private var log = DictationLog.shared
    @State private var confirmsDelete = false

    var body: some View {
        Section {
            Toggle(isOn: $prefs.keepDictations) {
                SettingLabel(
                    "Keep my dictations",
                    detail: "Saves each recording with what was heard, how it was cleaned up and the message you sent.")
            }
            .settingsAnchor("speech.keepDictations")
            HStack {
                Text(summary).foregroundStyle(.secondary)
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.open(log.directory) }
                Button("Delete All…") { confirmsDelete = true }
            }
            .disabled(log.usage.bytes == 0)
            if let problem = log.problem {
                Text("The last dictation couldn't be saved: \(problem)").foregroundStyle(.red)
            }
        } header: {
            Text("Dictation log")
        } footer: {
            Text("For tracing mistakes and trying fixes against your own voice. Stays on this Mac, and Pcode never "
                + "sends it anywhere. Entries are deleted after 90 days, or sooner past 1 GB.")
                .settingsFooter()
        }
        .onAppear { log.refresh() }
        .confirmationDialog("Delete all saved dictations?", isPresented: $confirmsDelete) {
            Button("Delete All", role: .destructive) { log.deleteAll() }
        } message: {
            Text("The recordings and their text are deleted. Sent messages and learned corrections are kept.")
        }
    }

    private var summary: String {
        guard log.usage.bytes > 0 else { return "Nothing saved" }
        let size = ByteCountFormatter.string(fromByteCount: Int64(log.usage.bytes), countStyle: .file)
        return "\(log.usage.count) saved, \(size)"
    }
}
