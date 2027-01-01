import AVFoundation
import CoreAudio

/// The default microphone, for one dictation: start it once, stop it once.
///
/// It reads the device through Core Audio. `AVAudioEngine` takes about 0.8 s to hand over the
/// first sound from a built-in microphone, most of it spent building the input node; this
/// takes about 0.05 s. Opening a device blocks, so it runs on its own queue, not the main one.
@available(macOS 26.0, *)
actor Microphone {
    /// Shared, so one dictation's microphone closes before the next one opens.
    private static let queue = DispatchSerialQueue(label: "pcode.microphone", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { Self.queue.asUnownedSerialExecutor() }

    private struct Recording {
        let device: AudioDeviceID
        let proc: AudioDeviceIOProcID
    }

    private struct Property: Hashable {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
    }

    /// Listeners stay for good and tell whichever microphone is open. Removing one doesn't
    /// work from Swift: each call wraps the closure in a new block, and Core Audio reports
    /// success without finding it. Used only on `queue`, like `current`.
    nonisolated(unsafe) private static var listening = Set<Property>()
    nonisolated(unsafe) private static weak var current: Microphone?

    /// How often audio is delivered, which is also how often the input level moves.
    private static let buffersPerSecond = 40.0

    private let onAudio: @Sendable (AVAudioPCMBuffer) -> Void
    private let onLost: @Sendable () -> Void
    /// Core Audio waits for its block, so it can't share the queue that stops the device.
    private let audioQueue = DispatchQueue(label: "pcode.microphone.audio", qos: .userInteractive)
    private var recording: Recording?
    private var format: AVAudioFormat?
    private var stopped = false

    /// `onAudio` gets mono buffers it may keep, off the main thread. `onLost` means the
    /// microphone went away or another one became the default.
    init(onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onLost: @escaping @Sendable () -> Void) {
        self.onAudio = onAudio
        self.onLost = onLost
    }

    deinit {
        // A device left running keeps the microphone on.
        if let recording { Self.close(recording) }
    }

    /// Returns the format `onAudio` gets. It can change later, with the device's sample rate.
    func start() throws -> AVAudioFormat {
        guard !stopped else { throw CancellationError() }
        guard let device = Self.defaultDevice else { throw SpeechEngine.Failure.noMicrophone }
        Self.current = self
        Self.listen(to: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        Self.listen(to: device, kAudioDevicePropertyDeviceIsAlive)
        Self.listen(to: device, kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput)
        return try open(device)
    }

    /// Everything heard has been handed over once this returns.
    func stop() {
        stopped = true
        closeDevice()
    }

    /// Another device became the default, this one went away, or its sample rate moved (a
    /// headset can settle on another once its microphone is on).
    private func deviceChanged() {
        guard !stopped, let device = recording?.device else { return }
        if Self.defaultDevice == device, let now = try? Self.inputFormat(of: device) {
            if now == format { return }
            closeDevice()
            if (try? open(device)) != nil { return }
        }
        stop()
        onLost()
    }

    private func open(_ device: AudioDeviceID) throws -> AVAudioFormat {
        let format = try Self.inputFormat(of: device)
        // Only a request: a device that can't do this size keeps its own.
        Self.write(device, kAudioDevicePropertyBufferFrameSize, UInt32(format.sampleRate / Self.buffersPerSecond))
        let onAudio = onAudio
        var proc: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(&proc, device, audioQueue) { _, input, _, _, _ in
            if let buffer = Self.mono(input, format: format) { onAudio(buffer) }
        }
        guard created == noErr, let proc else { throw SpeechEngine.Failure.noMicrophone }
        let recording = Recording(device: device, proc: proc)
        guard AudioDeviceStart(device, proc) == noErr else {
            Self.close(recording)
            throw SpeechEngine.Failure.noMicrophone
        }
        self.recording = recording
        self.format = format
        return format
    }

    private func closeDevice() {
        guard let recording else { return }
        Self.close(recording)
        self.recording = nil
        audioQueue.sync {}
    }

    private static func close(_ recording: Recording) {
        AudioDeviceStop(recording.device, recording.proc)
        AudioDeviceDestroyIOProcID(recording.device, recording.proc)
    }

    /// Mono at the device's sample rate. Core Audio hands out 32-bit float samples.
    private static func inputFormat(of device: AudioDeviceID) throws -> AVAudioFormat {
        guard let stream: AudioStreamBasicDescription = read(
            device, kAudioDevicePropertyStreamFormat, AudioStreamBasicDescription(),
            scope: kAudioObjectPropertyScopeInput), stream.mSampleRate > 0
        else { throw SpeechEngine.Failure.noMicrophone }
        guard stream.mFormatID == kAudioFormatLinearPCM, stream.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            stream.mBitsPerChannel == 32,
            let format = AVAudioFormat(standardFormatWithSampleRate: stream.mSampleRate, channels: 1)
        else { throw SpeechEngine.Failure.noAudioFormat }
        return format
    }

    /// A copy of the first channel: Core Audio reuses its buffers, whose channels are interleaved.
    static func mono(_ input: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let source = buffers.first(where: { $0.mData != nil && $0.mNumberChannels > 0 }),
            let samples = source.mData?.assumingMemoryBound(to: Float.self)
        else { return nil }
        let channels = Int(source.mNumberChannels)
        let frames = Int(source.mDataByteSize) / (MemoryLayout<Float>.size * channels)
        guard frames > 0,
            let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
            let target = copy.floatChannelData?[0]
        else { return nil }
        copy.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames { target[frame] = samples[frame * channels] }
        return copy
    }

    // MARK: Core Audio properties

    private static var defaultDevice: AudioDeviceID? {
        let device: AudioDeviceID? = read(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, kAudioObjectUnknown)
        return device == kAudioObjectUnknown ? nil : device
    }

    private static func listen(
        to object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) {
        guard listening.insert(Property(object: object, selector: selector)).inserted else { return }
        var address = address(selector, scope)
        AudioObjectAddPropertyListenerBlock(object, &address, queue) { _, _ in
            guard let current else { return }
            Task { await current.deviceChanged() }
        }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<Value: BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ empty: Value,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> Value? {
        var address = address(selector, scope)
        var value = empty
        var size = UInt32(MemoryLayout<Value>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func write(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: UInt32) {
        var address = address(selector, kAudioObjectPropertyScopeGlobal)
        var value = value
        AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }
}
