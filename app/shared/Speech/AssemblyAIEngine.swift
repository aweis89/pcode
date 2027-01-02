import AVFoundation
import Foundation

/// Dictation through AssemblyAI: the microphone into an `AssemblyAISession`. The audio leaves
/// the device, so this runs only for a user who chose it and gave a key.
@available(macOS 26.0, *)
@MainActor
final class AssemblyAIEngine: SpeechTranscribing {
    /// The text usually takes well under a second. This leaves room to upload the recording
    /// after a lost connection.
    let finishDeadline: TimeInterval = 45
    let writesFinishedText = true

    private let events: SpeechEvents
    private let input: SpeechInput
    private let session: AssemblyAISession
    private var startup: Task<Void, Error>?
    private var pump: Task<Void, Never>?
    private var finishing = false
    private var cancelled = false

    init(events: SpeechEvents, settings: AssemblyAISession.Settings) {
        self.events = events
        input = SpeechInput(events: events)
        session = AssemblyAISession(settings: settings, onText: events.text)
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
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(AssemblyAISession.sampleRate), channels: 1,
            interleaved: true)
        else { throw SpeechEngine.Failure.noAudioFormat }
        let audio = try await input.open().audio
        try checkCancelled()
        try await session.open()
        try checkCancelled()
        let session = session
        let onFull = events.interrupted
        pump = SpeechInput.pump(audio, as: format, onAudio: events.audio) { sample in
            guard let samples = sample.buffer.int16ChannelData?[0], await !session.isFull else { return }
            await session.send(Data(bytes: samples, count: Int(sample.buffer.frameLength) * 2))
            if await session.isFull { await onFull(.tooLong) }
        }
    }

    func finish() async throws -> String {
        finishing = true
        await input.close()
        try await startup?.value
        await pump?.value
        return try await session.finish()
    }

    func cancel() async {
        cancelled = true
        await input.close()
        pump?.cancel()
        await session.cancel()
    }
}
