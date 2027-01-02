import AVFoundation
import Foundation

/// The `Microphone` as an engine uses it: audio queues from the moment it opens, so the
/// opening words aren't lost while the engine gets ready. Reports the level and when it is
/// really listening through `events`.
@available(macOS 26.0, *)
@MainActor
final class SpeechInput {
    // A private copy handed off once, never mutated again after the microphone yields it.
    struct Sample: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    typealias Audio = AsyncStream<Sample>

    /// How long an open microphone may stay silent before it counts as listening anyway: a
    /// muted one never makes a sound.
    private static let silenceLimit: TimeInterval = 3

    private let events: SpeechEvents
    private var microphone: Microphone?
    private var queue: Audio.Continuation?

    init(events: SpeechEvents) {
        self.events = events
    }

    /// Starts recording into a queue. The format can change later, with the device's.
    func open() async throws -> (audio: Audio, format: AVAudioFormat) {
        let (audio, queue) = Audio.makeStream()
        let (sound, heardSound) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let onLevel = events.level
        let onLost = events.interrupted
        let microphone = Microphone { buffer in
            onLevel(Self.level(of: buffer))
            if Self.hasSound(buffer) { heardSound.yield() }
            queue.yield(Sample(buffer: buffer))
        } onLost: {
            Task { @MainActor in onLost(.microphoneChanged) }
        }
        self.microphone = microphone
        self.queue = queue
        let format = try await microphone.start()
        // An open microphone isn't a live one: a Bluetooth headset sends pure silence for a
        // second or more while it switches over, and words spoken then are lost.
        Task { [weak self] in
            await Deadline.run(seconds: Self.silenceLimit) { for await _ in sound { return } }
            guard let self, self.microphone === microphone else { return }
            self.events.listening(true)
        }
        return (audio, format)
    }

    /// Everything heard is in the queue, and the queue has ended, once this returns.
    func close() async {
        let (microphone, queue) = (microphone, queue)
        self.microphone = nil
        self.queue = nil
        await microphone?.stop()
        queue?.finish()
    }

    /// Hands `audio` to `use` in `format`, in order, until it ends. It starts out in `natural`,
    /// the microphone's format, which can change on the way, when its device does.
    nonisolated static func pump(
        _ audio: Audio, from natural: AVAudioFormat, to format: AVAudioFormat,
        onAudio: (@Sendable (AVAudioPCMBuffer) -> Void)?,
        use: @escaping @Sendable (Sample) async -> Void
    ) throws -> Task<Void, Never> {
        guard natural == format || AVAudioConverter(from: natural, to: format) != nil else {
            throw SpeechEngine.Failure.noAudioFormat
        }
        return Task.detached(priority: .userInitiated) {
            var converter: AVAudioConverter?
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
                    await use(Sample(buffer: converted))
                }
            }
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

    nonisolated private static func convert(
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
