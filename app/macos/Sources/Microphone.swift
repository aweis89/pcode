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

    private struct Listener {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let block: AudioObjectPropertyListenerBlock
    }

    /// How often audio is delivered, which is also how often the input level moves.
    private static let buffersPerSecond = 40.0

    private let onAudio: @Sendable (AVAudioPCMBuffer) -> Void
    private let onLost: @Sendable () -> Void
    /// Core Audio waits for its block, so it can't share the queue that stops the device.
    private let audioQueue = DispatchQueue(label: "pcode.microphone.audio", qos: .userInteractive)
    private var recording: Recording?
    private var format: AVAudioFormat?
    private var listeners = [Listener]()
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
        for listener in listeners { Self.remove(listener) }
    }

    /// Returns the format `onAudio` gets. It can change later, with the device's sample rate.
    func start() throws -> AVAudioFormat {
        guard !stopped else { throw CancellationError() }
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let device: AudioDeviceID = Self.read(system, kAudioHardwarePropertyDefaultInputDevice, 0),
            device != kAudioObjectUnknown
        else { throw SpeechEngine.Failure.noMicrophone }
        let format = try open(device)
        listen(to: system, kAudioHardwarePropertyDefaultInputDevice) { await $0.lost() }
        listen(to: device, kAudioDevicePropertyDeviceIsAlive) { await $0.lost() }
        listen(to: device, kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput) {
            await $0.reopen(device)
        }
        return format
    }

    /// Everything heard has been handed over once this returns.
    func stop() {
        stopped = true
        for listener in listeners { Self.remove(listener) }
        listeners = []
        closeDevice()
    }

    private func lost() {
        guard !stopped else { return }
        stop()
        onLost()
    }

    /// A headset can settle on another sample rate once its microphone is on.
    private func reopen(_ device: AudioDeviceID) {
        guard !stopped, let now = try? Self.inputFormat(of: device), now != format else { return }
        closeDevice()
        if (try? open(device)) == nil { lost() }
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

    private func listen(
        to object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ changed: @escaping @Sendable (Microphone) async -> Void
    ) {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { await changed(self) }
        }
        var address = Self.address(selector, scope)
        guard AudioObjectAddPropertyListenerBlock(object, &address, Self.queue, block) == noErr else { return }
        listeners.append(Listener(object: object, selector: selector, scope: scope, block: block))
    }

    private static func remove(_ listener: Listener) {
        var address = address(listener.selector, listener.scope)
        AudioObjectRemovePropertyListenerBlock(listener.object, &address, queue, listener.block)
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<Value>(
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
