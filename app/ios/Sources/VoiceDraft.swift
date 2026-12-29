import AVFoundation
import SwiftUI

/// The preview is separate from the draft. Only a successful finish edits or sends it.
@MainActor @Observable
final class VoiceDraft {
    enum Phase { case idle, preparing, listening, finishing }
    private(set) var phase = Phase.idle
    private(set) var heard = ""
    private(set) var levels = [Float]()
    var problem: String?
    var active: Bool { phase != .idle }
    var listening: Bool { phase == .listening }

    private var engine: SpeechTranscribing?
    private var generation = 0

    func preview(_ draft: String) -> String {
        let words = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return draft }
        return draft + (draft.last?.isWhitespace == false ? " " : "") + words
    }

    func start() {
        guard !active else { return }
        guard SpeechEngine.isAvailable else {
            problem = "On-device dictation isn't available on this device."
            return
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
            await record { SpeechEngine(events: $0) }
        }
    }

    func record(make: (SpeechEvents) -> SpeechTranscribing) async {
        let id = generation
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
            }, audio: nil, interrupted: { [weak self] in
                guard let self, self.generation == id else { return }
                self.interrupt()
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

    func interrupt() {
        guard active else { return }
        cancel()
        problem = "Dictation interrupted. Your original message is unchanged."
    }

    func cancel() {
        generation += 1
        if let engine { Task { await engine.cancel() } }
        engine = nil
        phase = .idle
        heard = ""
        levels = []
    }

    /// Never send a partial result automatically. Leave it in the field for review.
    func finish(cleanup: Bool, commit: (_ complete: Bool) -> Void) async {
        guard listening, let engine else { return }
        phase = .finishing
        let id = generation
        let final = await Deadline.run(seconds: 10) { await engine.finish() }
        guard id == generation else { return }
        let words = final?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !words.isEmpty { heard = words }
        heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty else {
            cancel()
            problem = "No speech detected. Try again."
            return
        }
        if cleanup {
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
        commit(!words.isEmpty)
        if words.isEmpty { problem = "Dictation ended early. Check the message before sending." }
        cancel()
    }
}
