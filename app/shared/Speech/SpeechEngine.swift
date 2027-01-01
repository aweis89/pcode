import AVFoundation
import Foundation
import Speech

/// What turns the microphone into text: `SpeechEngine`, or a stand-in in tests.
@MainActor
protocol SpeechTranscribing: AnyObject, Sendable {
    /// Returns once transcription runs. The microphone may be listening well before that.
    func start() async throws
    /// Stops listening and returns all the text, waiting for `start` if it is still going.
    func finish() async -> String
    func cancel() async
}

/// What an engine reports while it runs. `level` comes from the audio thread.
struct SpeechEvents {
    /// The microphone is picking up sound, or closed again while the language model downloads.
    let listening: @MainActor (Bool) -> Void
    let text: @MainActor (_ finalized: String, _ volatile: String) -> Void
    let level: @Sendable (Float) -> Void
    /// The audio as the recogniser gets it, off the main thread. Nil unless it is being kept.
    let audio: (@Sendable (AVAudioPCMBuffer) -> Void)?
    /// The audio route changed and the microphone stopped.
    let interrupted: @MainActor () -> Void
}

/// Live on-device transcription: the `Microphone` into a `SpeechAnalyzer` running
/// `SpeechTranscriber`. Nothing leaves the device, and no audio is kept unless the user
/// turned on the dictation log (`DictationLog`).
///
/// The microphone opens first and what it hears is queued until the model has loaded, so the
/// opening words aren't lost. `events` gets the finalized text so far plus the volatile tail
/// the recogniser may still revise, and the input level (0...1) for each audio buffer. State
/// lives on the main actor so `start`, `finish` and `cancel` never race; only the
/// microphone's audio closure, which captures no state, runs off it.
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

    // A private copy handed off once, never mutated again after the microphone yields it.
    private struct Sample: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    /// How long an open microphone may stay silent before it counts as listening anyway: a
    /// muted one never makes a sound.
    private static let silenceLimit: TimeInterval = 3

    private var microphone: Microphone?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    /// Audio straight from the microphone, waiting for the model.
    private var heard: AsyncStream<Sample>.Continuation?
    private var startup: Task<Void, Error>?
    /// Hands queued and live audio to the analyzer in its own format.
    private var pump: Task<Void, Never>?
    private var results: Task<String, Error>?
    private var finishing = false
    private var cancelled = false
    private let events: SpeechEvents

    nonisolated static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    init(events: SpeechEvents) {
        self.events = events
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
        var (audio, natural) = try await openMicrophone()
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else { throw Failure.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            // First use: this can take minutes, so don't record through it.
            await closeMicrophone()
            try checkCancelled()
            guard !finishing else { return }
            events.listening(false)
            try await request.downloadAndInstall()
            try checkCancelled()
            guard !finishing else { return }
            (audio, natural) = try await openMicrophone()
        }
        try checkCancelled()

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: natural)
        else { throw Failure.noAudioFormat }
        var converter: AVAudioConverter?
        if natural != format {
            guard let made = AVAudioConverter(from: natural, to: format) else { throw Failure.noAudioFormat }
            converter = made
        }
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
        pump = Self.pump(audio, converter: converter, format: format, into: continuation, onAudio: events.audio)
    }

    /// Starts recording into a queue.
    private func openMicrophone() async throws -> (AsyncStream<Sample>, AVAudioFormat) {
        let (audio, queue) = AsyncStream.makeStream(of: Sample.self)
        let (sound, heardSound) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let onLevel = events.level
        let onLost = events.interrupted
        let microphone = Microphone { buffer in
            onLevel(Self.level(of: buffer))
            if Self.hasSound(buffer) { heardSound.yield() }
            queue.yield(Sample(buffer: buffer))
        } onLost: {
            Task { @MainActor in onLost() }
        }
        self.microphone = microphone
        heard = queue
        let natural = try await microphone.start()
        try checkCancelled()
        // An open microphone isn't a live one: a Bluetooth headset sends pure silence for a
        // second or more while it switches over, and words spoken then are lost.
        Task { [weak self] in
            await Deadline.run(seconds: Self.silenceLimit) { for await _ in sound { return } }
            guard let self, self.microphone === microphone else { return }
            self.events.listening(true)
        }
        return (audio, natural)
    }

    private func closeMicrophone() async {
        let (microphone, heard) = (microphone, heard)
        self.microphone = nil
        self.heard = nil
        await microphone?.stop()
        heard?.finish()
    }

    /// Stops listening and returns the finalized text, first letting the model load and catch
    /// up with what was said. Callers bound the wait with a deadline and keep what was on
    /// screen as a fallback.
    func finish() async -> String {
        finishing = true
        await closeMicrophone()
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
        await closeMicrophone()
        pump?.cancel()
        input?.finish()
        results?.cancel()
        await analyzer?.cancelAndFinishNow()
    }

    /// Converts `audio` in order until it ends, then ends `input`. The microphone's format can
    /// change on the way, when the engine restarts.
    nonisolated private static func pump(
        _ audio: AsyncStream<Sample>, converter: sending AVAudioConverter?, format: AVAudioFormat,
        into input: AsyncStream<AnalyzerInput>.Continuation, onAudio: (@Sendable (AVAudioPCMBuffer) -> Void)?
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            var converter = converter
            for await sample in audio {
                let natural = sample.buffer.format
                if natural == format {
                    converter = nil
                } else if converter?.inputFormat != natural {
                    guard let made = AVAudioConverter(from: natural, to: format) else { continue }
                    converter = made
                }
                if let converted = convert(sample.buffer, with: converter, to: format) {
                    onAudio?(converted)
                    input.yield(AnalyzerInput(buffer: converted))
                }
            }
            input.finish()
        }
    }

    /// False while every sample is exactly zero, which a live microphone never is for long.
    nonisolated static func hasSound(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let samples = buffer.floatChannelData?[0] else { return true }
        return (0..<Int(buffer.frameLength)).contains { samples[$0] != 0 }
    }

    /// RMS of the first channel on a 50 dB scale: silence is 0, a raised voice near 1.
    nonisolated static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<count { sum += samples[i] * samples[i] }
        let rms = (sum / Float(count)).squareRoot()
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels + 50) / 50))
    }

    nonisolated static func convert(
        _ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter?, to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && output.frameLength > 0 ? output : nil
    }
}
