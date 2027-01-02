import AVFoundation
import Foundation
import Speech

/// What turns the microphone into text: `SpeechEngine`, `AssemblyAIEngine`, or a stand-in in tests.
@MainActor
protocol SpeechTranscribing: AnyObject, Sendable {
    /// Returns once transcription runs. The microphone may be listening well before that.
    func start() async throws
    /// Stops listening and returns all the text, waiting for `start` if it is still going.
    func finish() async throws -> String
    func cancel() async
    /// How long `finish` may take before what was shown so far is used instead.
    var finishDeadline: TimeInterval { get }
    /// `finish` returns text with names, fillers and punctuation already seen to, so it needs
    /// no cleanup here.
    var writesFinishedText: Bool { get }
}

extension SpeechTranscribing {
    var finishDeadline: TimeInterval { 3 }
    var writesFinishedText: Bool { false }
}

/// Why an engine stopped listening by itself.
enum SpeechInterruption {
    /// The audio route changed and the microphone stopped.
    case microphoneChanged
    /// As long as the user, or the provider, lets one dictation be.
    case tooLong
    /// The provider couldn't be reached to begin with.
    case unreachable
}

/// What an engine reports while it runs. `level` comes from the audio thread.
struct SpeechEvents {
    /// The microphone is picking up sound, or closed again while the language model downloads.
    let listening: @MainActor (Bool) -> Void
    let text: @MainActor @Sendable (_ finalized: String, _ volatile: String) -> Void
    let level: @Sendable (Float) -> Void
    /// The audio as the recogniser gets it, off the main thread. Nil unless it is being kept.
    let audio: (@Sendable (AVAudioPCMBuffer) -> Void)?
    /// What was heard is still there to `finish`.
    let interrupted: @MainActor (SpeechInterruption) -> Void
}

/// Live on-device transcription: `SpeechInput` into a `SpeechAnalyzer` running
/// `SpeechTranscriber`. Nothing leaves the device, and no audio is kept unless the user
/// turned on the dictation log (`DictationLog`).
///
/// The microphone opens first and what it hears is queued until the model has loaded, so the
/// opening words aren't lost. `events` gets the finalized text so far plus the volatile tail
/// the recogniser may still revise, and the input level (0...1) for each audio buffer. State
/// lives on the main actor so `start`, `finish` and `cancel` never race.
@available(macOS 26.0, *)
@MainActor
final class SpeechEngine: SpeechTranscribing {
    enum Failure: LocalizedError {
        case unsupportedLocale
        case noMicrophone
        case noAudioFormat

        var errorDescription: String? {
            switch self {
            case .unsupportedLocale: "Dictation doesn't support this language yet."
            case .noMicrophone: "No microphone is available."
            case .noAudioFormat: "The microphone's audio format isn't supported."
            }
        }
    }

    private let microphone: SpeechInput
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var startup: Task<Void, Error>?
    /// Hands queued and live audio to the analyzer in its own format, then ends `input`.
    private var pump: Task<Void, Never>?
    private var results: Task<String, Error>?
    private var finishing = false
    private var cancelled = false
    private let events: SpeechEvents

    nonisolated static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    init(events: SpeechEvents) {
        self.events = events
        microphone = SpeechInput(events: events)
    }

    private func checkCancelled() throws {
        if cancelled || Task.isCancelled { throw CancellationError() }
    }

    func start() async throws {
        let startup = Task { try await run() }
        self.startup = startup
        try await startup.value
    }

    private func run() async throws {
        try checkCancelled()
        guard !finishing else { return }
        var (audio, natural) = try await microphone.open()
        try checkCancelled()
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else { throw Failure.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            // First use: this can take minutes, so don't record through it.
            await microphone.close()
            try checkCancelled()
            guard !finishing else { return }
            events.listening(false)
            try await request.downloadAndInstall()
            try checkCancelled()
            guard !finishing else { return }
            (audio, natural) = try await microphone.open()
        }
        try checkCancelled()

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: natural)
        else { throw Failure.noAudioFormat }
        try checkCancelled()

        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        input = continuation
        // Lingering keeps the model loaded for a while, so the next dictation starts at once.
        let analyzer = SpeechAnalyzer(
            modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .lingering))
        self.analyzer = analyzer
        let onText = events.text
        results = Task { @MainActor in
            var finalized = ""
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    finalized += text
                    onText(finalized, "")
                } else {
                    onText(finalized, text)
                }
            }
            return finalized
        }
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: stream)
        try checkCancelled()
        let converted = try SpeechInput.pump(audio, from: natural, to: format, onAudio: events.audio) {
            continuation.yield(AnalyzerInput(buffer: $0.buffer))
        }
        pump = Task {
            await converted.value
            continuation.finish()
        }
    }

    /// Stops listening and returns the finalized text, first letting the model load and catch
    /// up with what was said. Callers bound the wait with a deadline and keep what was on
    /// screen as a fallback.
    func finish() async -> String {
        finishing = true
        await microphone.close()
        guard let startup, (try? await startup.value) != nil else { return "" }
        await pump?.value
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            // A cancelled results stream can return a prefix. Never mark it complete.
            results?.cancel()
            return ""
        }
        return (try? await results?.value) ?? ""
    }

    /// Stops listening and drops whatever was heard. Safe to call at any point, including
    /// while `start` is still running: `start` stops at its next check.
    func cancel() async {
        cancelled = true
        await microphone.close()
        pump?.cancel()
        input?.finish()
        results?.cancel()
        await analyzer?.cancelAndFinishNow()
    }
}
