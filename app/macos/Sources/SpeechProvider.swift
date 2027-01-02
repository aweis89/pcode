import Foundation

/// Who turns speech into text (Settings › Speech).
enum SpeechProvider: String, CaseIterable, Identifiable {
    /// Apple's recogniser, on this Mac.
    case apple
    /// AssemblyAI's Dictation API, with the user's own key.
    case assemblyAI

    var id: Self { self }

    var title: String {
        switch self {
        case .apple: "Apple, on this Mac"
        case .assemblyAI: "AssemblyAI"
        }
    }
}

extension SpeechPreferences {
    /// API keys for speech providers, by `SpeechProvider`. Per app, so a test build never
    /// reads the real one's.
    static let keys = Keychain(service: (Bundle.main.bundleIdentifier ?? "com.pcode.terminal") + ".speech")

    /// What a dictation with AssemblyAI needs; nil without a key.
    var assemblyAI: AssemblyAISession.Settings? {
        guard case .found(let key) = Self.keys.read(SpeechProvider.assemblyAI.rawValue) else { return nil }
        return .init(key: key, terms: namesByImportance(), cleanup: cleanup, preview: livePreview)
    }
}
