import AVFoundation

/// The phone's microphone with background noise filtered out, for one dictation: start it
/// once, stop it once. Opening the audio session and the voice processor blocks, so it runs on
/// its own queue, not the main one.
actor Microphone {
    /// Shared, so one dictation's audio session closes before the next one opens.
    private static let queue = DispatchSerialQueue(label: "pcode.microphone", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { Self.queue.asUnownedSerialExecutor() }

    private let onAudio: @Sendable (AVAudioPCMBuffer) -> Void
    private let onLost: @Sendable () -> Void
    private lazy var engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    private var sessionActive = false
    private var tapInstalled = false
    private var stopped = false
    /// The input node's formats and the microphone in use when the tap was installed.
    private var tapFormats = [AVAudioFormat]()
    private var inputID: String?
    private var restarts = 0
    private var restarting = false

    /// `onAudio` gets buffers it may keep, off the main thread. `onLost` means the microphone
    /// changed or stopped for good.
    init(onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onLost: @escaping @Sendable () -> Void) {
        self.onAudio = onAudio
        self.onLost = onLost
    }

    /// Returns the format `onAudio` gets. It can change later, when the engine restarts.
    func start() throws -> AVAudioFormat {
        guard !stopped else { throw CancellationError() }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        sessionActive = true
        inputID = session.currentRoute.inputs.first?.uid
        enableVoiceProcessing()
        observeConfiguration()
        do {
            return try startEngine()
        } catch {
            guard engine.inputNode.isVoiceProcessingEnabled else { throw error }
            replaceEngine()
            return try startEngine()
        }
    }

    func stop() {
        stopped = true
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        // Nothing to stop before `start`, and asking would build the engine.
        guard sessionActive else { return }
        removeTap()
        engine.stop()
        sessionActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Taps the microphone, and returns the format the tap keeps.
    private func startEngine() throws -> AVAudioFormat {
        let node = engine.inputNode
        let natural = node.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, natural.channelCount > 0 else { throw SpeechEngine.Failure.noMicrophone }
        var kept = natural
        if node.isVoiceProcessingEnabled {
            // The voice is in the first channel; any others are the processor's own.
            let speaker = engine.outputNode.outputFormat(forBus: 0)
            guard speaker.sampleRate > 0, speaker.channelCount > 0,
                let mono = AVAudioFormat(standardFormatWithSampleRate: natural.sampleRate, channels: 1)
            else { throw SpeechEngine.Failure.noAudioFormat }
            kept = mono
            // Voice processing runs input and output as a pair, so the output needs a source,
            // even a silent one.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        }
        tapFormats = [node.inputFormat(forBus: 0), natural]
        node.installTap(onBus: 0, bufferSize: 1024, format: natural, block: Self.tap(keeping: kept, onAudio))
        tapInstalled = true
        engine.prepare()
        try engine.start()
        return kept
    }

    private func removeTap() {
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    /// The tap block, made outside the actor: it runs on the audio thread.
    private static func tap(
        keeping format: AVAudioFormat, _ onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            // The engine may reuse its buffer once this returns.
            if let kept = copy(buffer, as: format) { onAudio(kept) }
        }
    }

    /// `format` may have fewer channels than the buffer, which keeps the first ones. Otherwise
    /// the two must match.
    static func copy(_ buffer: AVAudioPCMBuffer, as format: AVAudioFormat) -> AVAudioPCMBuffer? {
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

    private func observeConfiguration() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // The engine waits for this to return, so it can't be replaced from in here.
            Task { await self?.recover() }
        }
    }

    /// Suppresses background noise. It changes the input format, so it comes before anything
    /// reads that. Dictation still works without it.
    private func enableVoiceProcessing() {
        guard !engine.inputNode.isVoiceProcessingEnabled else { return }
        try? engine.inputNode.setVoiceProcessingEnabled(true)
    }

    /// A new engine without voice processing. An engine can hold on to formats that no longer
    /// match the hardware, and tapping with one of those crashes.
    private func replaceEngine() {
        removeTap()
        engine.stop()
        engine = AVAudioEngine()
        observeConfiguration()
    }

    /// Voice processing can settle on another format just after the engine starts, which stops
    /// the engine or leaves the tap silent. Starts it again, in the end without voice
    /// processing. A different microphone ends dictation instead.
    private func recover() async {
        guard !restarting else { return }
        restarting = true
        defer { restarting = false }
        while true {
            try? await Task.sleep(for: .milliseconds(100))
            guard !stopped else { return }
            guard AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid == inputID, restarts < 4
            else { break }
            let node = engine.inputNode
            let formats = [node.inputFormat(forBus: 0), node.outputFormat(forBus: 0)]
            if tapInstalled, engine.isRunning, formats == tapFormats { return }
            restarts += 1
            if restarts < 3, formats[0].sampleRate == formats[1].sampleRate {
                removeTap()
                engine.stop()
            } else {
                replaceEngine()
                if restarts < 4 { enableVoiceProcessing() }
            }
            if (try? startEngine()) != nil { return }
        }
        onLost()
    }
}
