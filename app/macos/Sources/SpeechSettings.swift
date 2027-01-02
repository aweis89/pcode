import AppKit
import Combine
import SwiftUI

/// Dictation preferences, app-wide in `UserDefaults`.
final class SpeechPreferences: ObservableObject {
    static let shared = SpeechPreferences()

    enum Key {
        static let enabled = "PCodeSpeechEnabled"
        static let builtInTerms = "PCodeSpeechBuiltInTerms"
        static let customTerms = "PCodeSpeechCustomTerms"
        static let corrections = "PCodeSpeechCorrections"
        static let waveformStyle = "PCodeSpeechWaveformStyle"
        static let keepDictations = "PCodeSpeechKeepDictations"
    }

    private let defaults: UserDefaults

    /// Show the microphone in composers and answer the Dictate shortcut.
    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: Key.enabled) } }
    /// Who transcribes. Anything but Apple sends the audio off this Mac.
    @Published var provider: SpeechProvider { didSet { defaults.set(provider.rawValue, forKey: SpeechSettingKey.provider) } }
    /// Show draft text while talking, where the provider charges extra for it. Apple always does.
    @Published var livePreview: Bool { didSet { defaults.set(livePreview, forKey: SpeechSettingKey.livePreview) } }
    /// How long one dictation may be, where the provider bills for it (`SpeechLimit`).
    @Published var maxMinutes: Int { didSet { defaults.set(maxMinutes, forKey: SpeechSettingKey.maxMinutes) } }
    /// Fix names and drop fillers: the on-device model for Apple, else the provider's own cleanup.
    @Published var cleanup: Bool { didSet { defaults.set(cleanup, forKey: SpeechSettingKey.cleanup) } }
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
        provider = defaults.string(forKey: SpeechSettingKey.provider).flatMap(SpeechProvider.init) ?? .apple
        livePreview = defaults.object(forKey: SpeechSettingKey.livePreview) as? Bool ?? true
        maxMinutes = SpeechLimit.saved(in: defaults)
        cleanup = defaults.object(forKey: SpeechSettingKey.cleanup) as? Bool ?? true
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

    static func isOrdinary(_ heard: String, locale: Locale = .current) -> Bool {
        SpeechVocabulary.isOrdinary(heard, locale: locale)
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

    /// What a dictation with AssemblyAI needs; nil without a key.
    var assemblyAI: AssemblyAISession.Settings? { .saved(terms: namesByImportance(), in: defaults) }

    /// `listedNames`, but with the user's own ahead of the built-in ones: a provider takes only
    /// so many.
    func namesByImportance() -> [String] {
        var seen = Set<String>()
        return (customTerms + corrections.map(\.meant).filter(Self.isName) + listedNames())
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

    static func unknownWords(in heard: String, locale: Locale = .current) -> Set<String> {
        SpeechVocabulary.unknownWords(in: heard, locale: locale)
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
        !enabled || provider != .apple || !livePreview || maxMinutes != SpeechLimit.standard || !cleanup || waveformStyle != .bars || !useBuiltInTerms || keepDictations
    }

    /// Return configurable speech preferences to defaults while keeping custom terms and learned corrections.
    func resetPreferences() {
        enabled = true
        provider = .apple
        livePreview = true
        maxMinutes = SpeechLimit.standard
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
                SpeechProviderSettings()
                    .disabled(!prefs.enabled || !Dictation.canRecord)
                Toggle(isOn: $prefs.cleanup) {
                    SettingLabel(
                        "Fix names and filler words",
                        detail: prefs.provider == .assemblyAI
                            ? "AssemblyAI spells your terms right, drops filler words and repeats, and follows corrections like "
                                + "\u{201C}Thursday, no, Friday\u{201D}. Turn it off to get your exact words."
                            : SpeechCleanup.isAvailable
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
                Text(footer).settingsFooter()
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
                    + "words apply only when the sentence calls for them, and need Apple's transcription with Apple Intelligence.")
                    .settingsFooter()
            }
            .disabled(!prefs.enabled || !Dictation.isSupported)

            DictationLogSettings()

            Section {
                SettingsResetRow(
                    title: "Reset speech settings",
                    detail: "Return dictation, hold-to-talk, and log preferences to their defaults. API keys, custom terms, learned corrections, and saved recordings are kept.",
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

    private var footer: String {
        let audio = switch prefs.provider {
        case .apple:
            "Speech is transcribed on this Mac, and audio isn't saved unless you turn on Keep my dictations."
        case .assemblyAI:
            "While you dictate, your voice goes to AssemblyAI with your custom terms and learned names. It can use them to "
                + "train its models unless you opt out on its site, which needs a paid plan."
        }
        return audio + " What you send still goes to your model as usual."
    }

    private var dictationDetail: String {
        guard Dictation.canRecord else { return "Needs macOS 26 or later." }
        guard Dictation.isSupported else {
            return "This Mac has no on-device speech recognition. Choose AssemblyAI to dictate."
        }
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
