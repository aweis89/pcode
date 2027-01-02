import AVFoundation
import Foundation

/// Dictation through AssemblyAI: the microphone into an `AssemblyAISession`. The audio leaves
/// the device, so this runs only for a user who chose it and gave a key.
@available(macOS 26.0, *)
@MainActor
final class AssemblyAIEngine: SpeechTranscribing {
    /// The text usually takes well under a second. This leaves room to upload the recording
    /// after a lost connection.
    var finishDeadline: TimeInterval {
        AssemblyAISession.finishLimit(seconds: startedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }
    let writesFinishedText = true

    private let events: SpeechEvents
    private let input: SpeechInput
    private let session: AssemblyAISession
    private var startup: Task<Void, Error>?
    private var pump: Task<Void, Never>?
    private var startedAt: Date?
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
        startedAt = Date()
        let (audio, natural) = try await input.open()
        try checkCancelled()
        let session = session
        let onFull = events.interrupted
        // From the start, so what is said while connecting is in the recording.
        pump = try SpeechInput.pump(audio, from: natural, to: format, onAudio: events.audio) { sample in
            guard let samples = sample.buffer.int16ChannelData?[0] else { return }
            let isFull = await session.append(Data(bytes: samples, count: Int(sample.buffer.frameLength) * 2))
            if isFull { await onFull(.tooLong) }
        }
        do {
            try await session.open()
        } catch AssemblyAISession.Failure.unreachable {
            try checkCancelled()
            // Stop the user from talking to nobody. `finish` uploads what there is, if it can.
            if !finishing { events.interrupted(.unreachable) }
        }
        try checkCancelled()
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
