import AVFoundation
import SwiftUI

/// Multiple editors can overlap (e.g. a sheet over a session). Only the last one
/// to finish should let the display sleep again.
@MainActor
final class KeepAwake {
    private static var count = 0

    init() {
        Self.count += 1
        UIApplication.shared.isIdleTimerDisabled = true
    }

    isolated deinit {
        Self.count -= 1
        if Self.count == 0 { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

/// Time to finish something after the user leaves the app.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid
    /// It wasn't enough, and the app was suspended.
    private(set) var ranOut = false

    init() {
        id = UIApplication.shared.beginBackgroundTask { [weak self] in
            self?.ranOut = true
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// The preview stays separate until finish or interruption. Cancel discards it.
@MainActor @Observable
final class VoiceDraft {
    enum Phase { case idle, preparing, listening, finishing }
    private(set) var phase = Phase.idle
    private(set) var heard = ""
    private(set) var levels = [Float]()
    var problem: String?
    var active: Bool { phase != .idle }
    var listening: Bool { phase == .listening }

    /// The provider does the cleanup itself.
    var writesFinishedText: Bool { engine?.writesFinishedText ?? false }

    private var engine: SpeechTranscribing?
    private var generation = 0
    private var awake: KeepAwake?
    private var interruptedDraft: Binding<String>?
    /// Something cut this dictation short, so its text is for the user to check, not to send.
    private var interruption: String?

    func preview(_ draft: String) -> String {
        let words = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return draft }
        return draft + (draft.last?.isWhitespace == false ? " " : "") + words
    }

    func start(draft: Binding<String>) {
        guard !active else { return }
        let make: (SpeechEvents) -> SpeechTranscribing
        let provider = UserDefaults.standard.string(forKey: SpeechSettingKey.provider).flatMap(SpeechProvider.init)
        switch provider ?? .apple {
        case .apple:
            guard SpeechEngine.isAvailable else {
                problem = "On-device dictation isn't available on this device."
                return
            }
            make = { SpeechEngine(events: $0) }
        case .assemblyAI:
            guard let settings = AssemblyAISession.Settings.saved(terms: SpeechCleanup.builtInTerms + SpeechNames.popular)
            else {
                problem = "Add your AssemblyAI API key first: in the session list, More › Dictation."
                return
            }
            make = { AssemblyAIEngine(events: $0, settings: settings) }
        }
        problem = nil
        phase = .preparing
        let id = generation
        Task {
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard id == generation else { return }
            guard allowed else {
                cancel()
                problem = "Allow microphone access for Pcode in Settings to dictate."
                return
            }
            await record(draft: draft, make: make)
        }
    }

    func record(draft: Binding<String>? = nil, make: (SpeechEvents) -> SpeechTranscribing) async {
        let id = generation
        interruptedDraft = draft
        // From the start: locking the phone would end a first-use model download.
        awake = KeepAwake()
        let events = SpeechEvents(
            listening: { [weak self] open in
                guard let self, self.generation == id, self.phase != .finishing else { return }
                self.phase = open ? .listening : .preparing
            }, text: { [weak self] final, tail in
                guard let self, self.generation == id else { return }
                self.heard = final + tail
            }, level: { [weak self] level in
                Task { @MainActor in
                    guard let self, self.generation == id, self.listening else { return }
                    self.levels = Array(self.levels.suffix(15)) + [level]
                }
            }, audio: nil, interrupted: { [weak self] reason in
                guard let self, self.generation == id else { return }
                self.interrupt(reason)
            })
        let engine = make(events)
        self.engine = engine
        do {
            try await engine.start()
        } catch {
            guard id == generation else { return }
            cancel()
            problem = error.localizedDescription
        }
    }

    /// Keeps what was said in the draft, for the user to check.
    func interrupt(_ reason: SpeechInterruption? = nil) {
        guard active else { return }
        let message = switch reason {
        case .tooLong: "Dictation reached its longest length. Check the message before sending."
        case .unreachable: "Couldn't reach AssemblyAI, so dictation stopped. Check your internet connection."
        case .microphoneChanged, nil: "Dictation interrupted. Check the message before sending."
        }
        // The recording can still be finished, and there may be no live text to fall back on.
        if writesFinishedText, let draft = interruptedDraft, phase != .preparing {
            interruption = interruption ?? message
            guard listening else { return }  // already finishing
            Task { await finish(cleanup: false) { _ in draft.wrappedValue = preview(draft.wrappedValue) } }
            return
        }
        if let draft = interruptedDraft, !heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.wrappedValue = preview(draft.wrappedValue)
        }
        cancel()
        problem = message
    }

    /// The controls went away. Nobody chose to drop a dictation that was interrupted: its text
    /// still goes in the draft.
    func leave() {
        if interruption == nil { cancel() }
    }

    func cancel() {
        generation += 1
        if let engine { Task { await engine.cancel() } }
        engine = nil
        interruptedDraft = nil
        interruption = nil
        awake = nil
        phase = .idle
        heard = ""
        levels = []
    }

    /// Nil when it takes too long.
    private static func text(from engine: SpeechTranscribing) async -> Result<String, Error>? {
        await Deadline.run(seconds: max(10, engine.finishDeadline)) {
            do { return .success(try await engine.finish()) } catch { return .failure(error) }
        }
    }

    /// Never send a partial result automatically. Leave it in the field for review.
    func finish(cleanup: Bool, commit: (_ complete: Bool) -> Void) async {
        guard listening, let engine else { return }
        phase = .finishing
        let id = generation
        // Leaving the app shouldn't cut off an upload.
        let background = BackgroundTime()
        defer { background.end() }
        var final = await Self.text(from: engine)
        guard id == generation else { return }
        if background.ranOut, engine.writesFinishedText, (try? final?.get()) == nil {
            // Back in the app. The engine still has the recording.
            final = await Self.text(from: engine)
            guard id == generation else { return }
        }
        var words = "", failure: String?
        switch final {
        case .success(let text): words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .failure(let error): if engine.writesFinishedText { failure = error.localizedDescription }
        case nil: if engine.writesFinishedText { failure = "The transcription took too long." }
        }
        let isFinished = engine.writesFinishedText && !words.isEmpty
        if !words.isEmpty { heard = words }
        heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty else {
            cancel()
            problem = failure ?? "No speech detected. Try again."
            return
        }
        if cleanup, !isFinished {
            let terms = SpeechCleanup.builtInTerms
            let names = terms + SpeechNames.popular
            heard = SpeechNames.apply(heard, names: names, unknown: SpeechVocabulary.unknownWords(in: heard)).text
            if SpeechCleanup.isAvailable {
                let cleaned = await SpeechCleanup.clean(
                    heard, terms: terms, names: terms.filter { !SpeechVocabulary.isOrdinary($0) },
                    listed: names, unknown: SpeechVocabulary.unknownWords(in: heard))
                guard id == generation else { return }
                if let cleaned { heard = cleaned.kept }
            }
        }
        commit(!words.isEmpty && interruption == nil)
        if words.isEmpty {
            problem = failure.map { "\($0) This is the live text, so check it." }
                ?? "Dictation ended early. Check the message before sending."
        } else if let interruption {
            problem = interruption
        }
        cancel()
    }
}
