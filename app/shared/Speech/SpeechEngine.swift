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
    /// The microphone opened, or closed again while the language model downloads.
    let listening: @MainActor (Bool) -> Void
    let text: @MainActor (_ finalized: String, _ volatile: String) -> Void
    let level: @Sendable (Float) -> Void
    /// The audio as the recogniser gets it, off the main thread. Nil unless it is being kept.
    let audio: (@Sendable (AVAudioPCMBuffer) -> Void)?
    /// The audio route changed and the microphone stopped.
    let interrupted: @MainActor () -> Void
}

/// Live on-device transcription: the microphone through `AVAudioEngine` into a
/// `SpeechAnalyzer` running `SpeechTranscriber`. Nothing leaves the device, and no audio is
/// kept unless the user turned on the dictation log (`DictationLog`).
///
/// The microphone opens first and what it hears is queued until the model has loaded, so the
/// opening words aren't lost. `events` gets the finalized text so far plus the volatile tail
/// the recogniser may still revise, and the input level (0...1) for each audio buffer. State
/// lives on the main actor so `start`, `finish` and `cancel` never race; only the tap
/// closure, which captures no state, runs on the audio thread.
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

    // A private copy handed off once, never mutated again after the tap yields it.
    private struct Sample: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private var audioEngine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    /// Audio straight from the microphone, waiting for the model.
    private var heard: AsyncStream<Sample>.Continuation?
    private var startup: Task<Void, Error>?
    /// Hands queued and live audio to the analyzer in its own format.
    private var pump: Task<Void, Never>?
    private var results: Task<String, Error>?
    #if os(iOS)
    private var sessionActive = false
    #endif
    private var tapInstalled = false
    private var finishing = false
    private var cancelled = false
    private var routeObserver: NSObjectProtocol?
    #if os(iOS)
    /// The input node's formats and the microphone in use when the tap was installed.
    private var tapFormats = [AVAudioFormat]()
    private var microphone: String?
    private var restarts = 0
    private var restarting = false
    #endif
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
        var (audio, natural) = try openMicrophone()
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else { throw Failure.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            // First use: this can take minutes, so don't record through it.
            stopAudio()
            try checkCancelled()
            guard !finishing else { return }
            events.listening(false)
            try await request.downloadAndInstall()
            try checkCancelled()
            guard !finishing else { return }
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
    private func openMicrophone() throws -> (AsyncStream<Sample>, AVAudioFormat) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        sessionActive = true
        microphone = session.currentRoute.inputs.first?.uid
        restarts = 0
        enableVoiceProcessing()
        #endif
        let (audio, continuation) = AsyncStream.makeStream(of: Sample.self)
        heard = continuation
        observeConfiguration()
        let natural: AVAudioFormat
        do {
            natural = try startEngine(into: continuation)
        } catch {
            #if os(iOS)
            guard audioEngine.inputNode.isVoiceProcessingEnabled else { throw error }
            replaceEngine()
            natural = try startEngine(into: continuation)
            #else
            throw error
            #endif
        }
        events.listening(true)
        return (audio, natural)
    }

    /// Taps the microphone into `queue`, and returns the format the queue gets.
    private func startEngine(into queue: AsyncStream<Sample>.Continuation) throws -> AVAudioFormat {
        let node = audioEngine.inputNode
        let natural = node.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, natural.channelCount > 0 else { throw Failure.noMicrophone }
        var kept = natural
        #if os(iOS)
        if node.isVoiceProcessingEnabled {
            // The voice is in the first channel; any others are the processor's own.
            let speaker = audioEngine.outputNode.outputFormat(forBus: 0)
            guard speaker.sampleRate > 0, speaker.channelCount > 0,
                let mono = AVAudioFormat(standardFormatWithSampleRate: natural.sampleRate, channels: 1)
            else { throw Failure.noAudioFormat }
            kept = mono
            // Voice processing runs input and output as a pair, so the output needs a source,
            // even a silent one.
            audioEngine.connect(audioEngine.mainMixerNode, to: audioEngine.outputNode, format: nil)
        }
        tapFormats = [node.inputFormat(forBus: 0), natural]
        #endif
        node.installTap(
            onBus: 0, bufferSize: 1024, format: natural,
            block: Self.tap(onLevel: events.level, keeping: kept, into: queue))
        tapInstalled = true
        audioEngine.prepare()
        try audioEngine.start()
        return kept
    }

    private func observeConfiguration() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                #if os(iOS)
                // The engine waits for this to return, so it can't be replaced from in here.
                Task { await self.recover() }
                #else
                self.events.interrupted()
                #endif
            }
        }
    }

    #if os(iOS)
    /// Suppresses background noise, and lets the user pick Voice Isolation. It changes the
    /// input format, so it comes before anything reads that. Dictation still works without it.
    private func enableVoiceProcessing() {
        guard !audioEngine.inputNode.isVoiceProcessingEnabled else { return }
        try? audioEngine.inputNode.setVoiceProcessingEnabled(true)
    }

    /// A new engine without voice processing. An engine can hold on to formats that no longer
    /// match the hardware, and tapping with one of those crashes.
    private func replaceEngine() {
        removeTap()
        audioEngine.stop()
        audioEngine = AVAudioEngine()
        observeConfiguration()
    }

    /// Voice processing can settle on another format just after the engine starts, which stops
    /// the engine or leaves the tap silent. Starts it again, in the end without voice
    /// processing. A different microphone interrupts dictation instead.
    private func recover() async {
        guard !restarting else { return }
        restarting = true
        defer { restarting = false }
        while true {
            try? await Task.sleep(for: .milliseconds(100))
            guard !cancelled, let heard else { return }
            guard AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid == microphone, restarts < 4
            else { break }
            let node = audioEngine.inputNode
            let formats = [node.inputFormat(forBus: 0), node.outputFormat(forBus: 0)]
            if tapInstalled, audioEngine.isRunning, formats == tapFormats { return }
            restarts += 1
            if restarts < 3, formats[0].sampleRate == formats[1].sampleRate {
                removeTap()
                audioEngine.stop()
            } else {
                replaceEngine()
                if restarts < 4 { enableVoiceProcessing() }
            }
            if (try? startEngine(into: heard)) != nil { return }
        }
        events.interrupted()
    }
    #endif

    /// Stops listening and returns the finalized text, first letting the model load and catch
    /// up with what was said. Callers bound the wait with a deadline and keep what was on
    /// screen as a fallback.
    func finish() async -> String {
        finishing = true
        stopAudio()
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
        stopAudio()
        pump?.cancel()
        input?.finish()
        results?.cancel()
        await analyzer?.cancelAndFinishNow()
    }

    private func removeTap() {
        guard tapInstalled else { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    private func stopAudio() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        removeTap()
        audioEngine.stop()
        #if os(iOS)
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
        heard?.finish()
        heard = nil
    }

    /// The tap block, made outside the main actor: it runs on the audio thread.
    nonisolated private static func tap(
        onLevel: @escaping @Sendable (Float) -> Void, keeping format: AVAudioFormat,
        into queue: AsyncStream<Sample>.Continuation
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            onLevel(level(of: buffer))
            // The engine may reuse its buffer once this returns.
            if let kept = copy(buffer, as: format) { queue.yield(Sample(buffer: kept)) }
        }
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

    /// `format` may have fewer channels than the buffer, which keeps the first ones. Otherwise
    /// the two must match.
    nonisolated static func copy(_ buffer: AVAudioPCMBuffer, as format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength) else { return nil }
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
