import Foundation
import Observation

/// Who turns speech into text.
enum SpeechProvider: String, CaseIterable, Identifiable {
    /// Apple's recogniser, on this device.
    case apple
    /// AssemblyAI's Dictation API, with the user's own key.
    case assemblyAI

    var id: Self { self }

    var title: String {
        switch self {
        #if os(macOS)
        case .apple: "Apple, on this Mac"
        #else
        case .apple: "Apple, on this device"
        #endif
        case .assemblyAI: "AssemblyAI"
        }
    }

    /// API keys, by provider. Per app, so a test build never reads the real one's.
    static var keys: Keychain { Keychain(service: (Bundle.main.bundleIdentifier ?? "com.pcode") + ".speech") }
}

/// Where both apps keep what the user chose, in `UserDefaults`.
enum SpeechSettingKey {
    static let provider = "PCodeSpeechProvider"
    static let livePreview = "PCodeSpeechLivePreview"
    static let cleanup = "PCodeSpeechCleanup"
    static let maxMinutes = "PCodeSpeechMaxMinutes"
}

/// The longest one dictation with a paid provider may get, so a microphone left on doesn't
/// run up a bill.
enum SpeechLimit {
    /// AssemblyAI takes 20 minutes at most.
    static let choices = [1, 2, 5, 10, 20]
    static let standard = 5

    static func label(_ minutes: Int) -> String { minutes == 1 ? "1 minute" : "\(minutes) minutes" }

    static func saved(in defaults: UserDefaults = .standard) -> Int {
        let minutes = defaults.integer(forKey: SpeechSettingKey.maxMinutes)
        return choices.contains(minutes) ? minutes : standard
    }
}

extension AssemblyAISession.Settings {
    /// As the user set them, or nil without a key.
    static func saved(
        terms: [String], in defaults: UserDefaults = .standard, keys: Keychain = SpeechProvider.keys
    ) -> Self? {
        guard case .found(let key) = keys.read(SpeechProvider.assemblyAI.rawValue) else { return nil }
        return .init(
            key: key, terms: terms,
            cleanup: defaults.object(forKey: SpeechSettingKey.cleanup) as? Bool ?? true,
            preview: defaults.object(forKey: SpeechSettingKey.livePreview) as? Bool ?? true,
            maxMinutes: SpeechLimit.saved(in: defaults))
    }
}

/// The AssemblyAI key as a settings screen shows it: tried with AssemblyAI before it is saved.
@MainActor @Observable
final class AssemblyAIKey {
    enum Status: Equatable {
        case missing, saved, checking
        case failed(String)
    }

    static let dashboard = URL(string: "https://www.assemblyai.com/dashboard/api-keys")!
    private static let account = SpeechProvider.assemblyAI.rawValue

    /// What is in the field.
    var entry = ""
    private(set) var status = Status.missing
    private(set) var isSaved = false
    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private let keys: Keychain

    init(keys: Keychain = SpeechProvider.keys) {
        self.keys = keys
    }

    var canSave: Bool { !trimmed.isEmpty && status != .checking }

    var hasFailed: Bool { if case .failed = status { true } else { false } }

    var detail: String {
        switch status {
        case .missing: "Dictation needs a key from your AssemblyAI account."
        case .saved: "Saved in your Keychain."
        case .checking: "Checking the key…"
        case .failed(let reason): reason
        }
    }

    private var trimmed: String { entry.trimmingCharacters(in: .whitespacesAndNewlines) }

    func load() {
        if case .found = keys.read(Self.account) { isSaved = true } else { isSaved = false }
        status = isSaved ? .saved : .missing
    }

    func save() {
        guard canSave else { return }
        let key = trimmed
        status = .checking
        check = Task {
            // Opening a session and dropping it costs nothing.
            let session = AssemblyAISession(settings: .init(key: key, preview: false))
            defer { Task { await session.cancel() } }
            do {
                try await session.open()
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed(error.localizedDescription)
                return
            }
            guard !Task.isCancelled else { return }
            guard keys.write(key, for: Self.account) else {
                status = .failed("The key works, but your Keychain didn't save it.")
                return
            }
            entry = ""
            isSaved = true
            status = .saved
        }
    }

    func remove() {
        keys.delete(Self.account)
        load()
    }

    /// The screen went away.
    func stop() { check?.cancel() }
}
