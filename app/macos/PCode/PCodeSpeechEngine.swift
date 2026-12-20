import AVFoundation
import Foundation
import Speech

/// Live on-device transcription: the microphone through `AVAudioEngine` into a
/// `SpeechAnalyzer` running `SpeechTranscriber`. Nothing leaves the Mac and no audio is kept.
///
/// `onText` gets the finalized text so far plus the volatile tail the recogniser may still
/// revise; `onLevel` gets the input level (0...1) for each audio buffer, off the main thread;
/// `onInterrupted` fires when the audio route changes (a headset plugged in) and the engine
/// stopped. State lives on the main actor so `start`, `finish` and `cancel` never race; only
/// the tap closure, which captures no state, runs on the audio thread.
@available(macOS 26.0, *)
@MainActor
final class PCodeSpeechEngine {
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
    private var results: Task<String, Error>?
    private var tapInstalled = false
    private var cancelled = false
    private var routeObserver: NSObjectProtocol?
    private let onText: @MainActor (_ finalized: String, _ volatile: String) -> Void
    private let onLevel: @Sendable (Float) -> Void
    private let onInterrupted: @MainActor () -> Void

    nonisolated static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    init(
        onText: @escaping @MainActor (String, String) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void,
        onInterrupted: @escaping @MainActor () -> Void
    ) {
        self.onText = onText
        self.onLevel = onLevel
        self.onInterrupted = onInterrupted
    }

    private func checkCancelled() throws {
        if cancelled || Task.isCancelled { throw CancellationError() }
    }

    /// Installs the language model on first use, then starts listening.
    func start() async throws {
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else { throw Failure.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        try checkCancelled()

        let node = audioEngine.inputNode
        let natural = node.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, natural.channelCount > 0 else { throw Failure.noMicrophone }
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
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        let onText = self.onText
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

        node.installTap(
            onBus: 0, bufferSize: 1024, format: natural,
            block: Self.tap(onLevel: onLevel, converter: converter, format: format, input: continuation))
        tapInstalled = true
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                self.onInterrupted()
            }
        }
        audioEngine.prepare()
        try audioEngine.start()
    }

    /// Stops listening and returns the finalized text. Callers bound the wait with a
    /// deadline and keep what was on screen as a fallback.
    func finish() async -> String {
        stopAudio()
        input?.finish()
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
    }

    /// The tap block, made outside the main actor: it runs on the audio thread.
    nonisolated private static func tap(
        onLevel: @escaping @Sendable (Float) -> Void, converter: AVAudioConverter?, format: AVAudioFormat,
        input: AsyncStream<AnalyzerInput>.Continuation
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            onLevel(level(of: buffer))
            if let converted = convert(buffer, with: converter, to: format) {
                input.yield(AnalyzerInput(buffer: converted))
            }
        }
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
