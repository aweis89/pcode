import AVFoundation
import Foundation
import Speech

/// Live on-device transcription: the microphone through `AVAudioEngine` into a
/// `SpeechAnalyzer` running `SpeechTranscriber`. Nothing leaves the Mac, and no audio is
/// kept unless the user turned on the dictation log (`PCodeDictationLog`).
///
/// The microphone opens first and what it hears is queued until the model has loaded, so the
/// opening words aren't lost. `events` gets the finalized text so far plus the volatile tail
/// the recogniser may still revise, and the input level (0...1) for each audio buffer. State
/// lives on the main actor so `start`, `finish` and `cancel` never race; only the tap
/// closure, which captures no state, runs on the audio thread.
@available(macOS 26.0, *)
@MainActor
final class PCodeSpeechEngine: PCodeSpeechTranscribing {
    enum Failure: LocalizedError {
        case unsupportedLocale
        case noMicrophone
        case noAudioFormat

        var errorDescription: String? {
            switch self {
            case .unsupportedLocale: "Dictation doesn't support this Mac's language yet."
            case .noMicrophone: "No microphone is available."
            case .noAudioFormat: "The microphone's audio format isn't supported."
            }
        }
    }

    private let audioEngine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    /// Audio straight from the microphone, waiting for the model.
    private var heard: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var startup: Task<Void, Error>?
    /// Hands queued and live audio to the analyzer in its own format.
    private var pump: Task<Void, Never>?
    private var results: Task<String, Error>?
    private var tapInstalled = false
    private var cancelled = false
    private var routeObserver: NSObjectProtocol?
    private let events: PCodeSpeechEvents

    nonisolated static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    init(events: PCodeSpeechEvents) {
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
        var (audio, natural) = try openMicrophone()
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else { throw Failure.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            // First use: this can take minutes, so don't record through it.
            stopAudio()
            events.listening(false)
            try await request.downloadAndInstall()
            try checkCancelled()
            (audio, natural) = try openMicrophone()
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
    private func openMicrophone() throws -> (AsyncStream<AVAudioPCMBuffer>, AVAudioFormat) {
        let node = audioEngine.inputNode
        let natural = node.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, natural.channelCount > 0 else { throw Failure.noMicrophone }
        let (audio, continuation) = AsyncStream.makeStream(of: AVAudioPCMBuffer.self)
        heard = continuation
        node.installTap(
            onBus: 0, bufferSize: 1024, format: natural,
            block: Self.tap(onLevel: events.level, into: continuation))
        tapInstalled = true
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                self.events.interrupted()
            }
        }
        audioEngine.prepare()
        try audioEngine.start()
        events.listening(true)
        return (audio, natural)
    }

    /// Stops listening and returns the finalized text, first letting the model load and catch
    /// up with what was said. Callers bound the wait with a deadline and keep what was on
    /// screen as a fallback.
    func finish() async -> String {
        stopAudio()
        guard let startup, (try? await startup.value) != nil else { return "" }
        await pump?.value
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            results?.cancel()
        }
        return (try? await results?.value) ?? ""
    }

    /// Stops listening and drops whatever was heard. Safe to call at any point, including
    /// while `start` is still running: `start` stops at its next check.
    func cancel() async {
        cancelled = true
        stopAudio()
        pump?.cancel()
        input?.finish()
        results?.cancel()
        await analyzer?.cancelAndFinishNow()
    }

    private func stopAudio() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        audioEngine.stop()
        heard?.finish()
        heard = nil
    }

    /// The tap block, made outside the main actor: it runs on the audio thread.
    nonisolated private static func tap(
        onLevel: @escaping @Sendable (Float) -> Void, into queue: AsyncStream<AVAudioPCMBuffer>.Continuation
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            onLevel(level(of: buffer))
            // The engine may reuse its buffer once this returns.
            if let kept = copy(buffer) { queue.yield(kept) }
        }
    }

    /// Converts `audio` in order until it ends, then ends `input`.
    nonisolated private static func pump(
        _ audio: AsyncStream<AVAudioPCMBuffer>, converter: AVAudioConverter?, format: AVAudioFormat,
        into input: AsyncStream<AnalyzerInput>.Continuation, onAudio: (@Sendable (AVAudioPCMBuffer) -> Void)?
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            for await buffer in audio {
                if let converted = convert(buffer, with: converter, to: format) {
                    onAudio?(converted)
                    input.yield(AnalyzerInput(buffer: converted))
                }
            }
            input.finish()
        }
    }

    nonisolated static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let from = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (source, target) in zip(from, to) {
            guard let bytes = source.mData, let room = target.mData else { return nil }
            memcpy(room, bytes, Int(min(source.mDataByteSize, target.mDataByteSize)))
        }
        return copy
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
