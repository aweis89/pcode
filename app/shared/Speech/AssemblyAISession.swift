import Foundation

/// One dictation with AssemblyAI's Dictation API: audio goes up over a WebSocket while the
/// user talks, draft text comes back meanwhile and the finished text at the end.
/// https://www.assemblyai.com/docs/dictation/live-preview
///
/// Recording never waits for the network: audio is kept until the result arrives, and a
/// separate task sends it. If the connection drops or stalls, `finish` uploads the whole
/// recording instead, so a network blip doesn't lose what was said.
actor AssemblyAISession {
    struct Settings: Equatable, Sendable {
        var key: String
        /// Names to spell correctly, most important first (`keyterms`).
        var terms: [String] = []
        /// Take the text without fillers, repeats and false starts, not the exact words.
        var cleanup = true
        /// Ask for draft text while the user talks. AssemblyAI charges extra for it.
        var preview = true
        /// Of audio. Recording stops there.
        var maxMinutes = SpeechLimit.standard
    }

    enum Failure: LocalizedError, Equatable {
        case badKey
        case unreachable
        /// What AssemblyAI said was wrong.
        case refused(String)

        var errorDescription: String? {
            switch self {
            #if os(macOS)
            case .badKey: "AssemblyAI didn't accept the API key. Check it in Settings › Speech."
            #else
            case .badKey: "AssemblyAI didn't accept the API key. Check it under More › Dictation."
            #endif
            case .unreachable: "Couldn't reach AssemblyAI. Check your internet connection."
            case .refused(let reason): "AssemblyAI refused the dictation: \(reason)"
            }
        }
    }

    private enum Ending {
        case text(String)
        case failed(Failure)
        /// The connection went away, or the server asked to try again. The recording may still work.
        case lost

        init(_ failure: Failure) { self = failure == .unreachable ? .lost : .failed(failure) }
    }

    private struct Turn {
        var text: String
        var ended: Bool
    }

    /// Signed 16-bit mono PCM, sent in the 100 ms messages the API asks for.
    static let sampleRate = 16_000
    private static let messageBytes = sampleRate / 10 * 2
    /// The shortest message the API takes, 50 ms.
    private static let shortestMessage = messageBytes / 2
    /// A session takes 20 minutes of audio. Stop a little before.
    private static let maxSeconds = 20 * 60 - 10
    private static let openLimit: TimeInterval = 10
    /// How long to wait for the result of `seconds` of audio before uploading it instead.
    private static func resultLimit(seconds: TimeInterval) -> TimeInterval { 15 + seconds / 20 }
    /// How long `finish` may take with `seconds` of audio, a slow upload included.
    static func finishLimit(seconds: TimeInterval) -> TimeInterval { 30 + seconds / 4 }

    private static let urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Without draft text, the server says nothing until the user stops talking.
        configuration.timeoutIntervalForRequest = 30 * 60
        return URLSession(configuration: configuration)
    }()

    private let settings: Settings
    private let maxBytes: Int
    private let server: URL
    private let onText: @MainActor @Sendable (_ finalized: String, _ volatile: String) -> Void
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var ending: Ending?
    private var turns: [Int: Turn] = [:]
    private var recording = Data()
    /// How much of `recording` has gone out.
    private var sent = 0
    /// Wakes the sender when there is more to send; ends with the audio.
    private let more: AsyncStream<Void>
    private let hasMore: AsyncStream<Void>.Continuation
    private var sender: Task<Void, Never>?
    private var uploading: Task<String, Error>?
    private var cancelled = false

    init(
        settings: Settings, server: URL = URL(string: "https://dictation.assemblyai.com")!,
        onText: @escaping @MainActor @Sendable (_ finalized: String, _ volatile: String) -> Void = { _, _ in }
    ) {
        self.settings = settings
        maxBytes = min(settings.maxMinutes * 60, Self.maxSeconds) * Self.sampleRate * 2
        self.server = server
        self.onText = onText
        (more, hasMore) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: Running

    /// Connects, and returns once AssemblyAI has accepted the key and the settings. Audio may
    /// be added before that, and after `unreachable` `finish` still tries the upload.
    func open() async throws {
        try checkCancelled()
        var address = URLComponents(
            url: server.appendingPathComponent("v1/transcribe/preview"), resolvingAgainstBaseURL: false)!
        address.scheme = server.scheme == "http" ? "ws" : "wss"
        var request = URLRequest(url: address.url!)
        request.setValue(settings.key, forHTTPHeaderField: "Authorization")
        let socket = Self.urlSession.webSocketTask(with: request)
        socket.maximumMessageSize = 16 << 20  // a long result lists every word
        self.socket = socket
        socket.resume()

        var config = config
        if settings.preview { config["preview"] = [String: String]() }
        let opening = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        let begun: Result<Void, Failure>? = await Deadline.run(seconds: Self.openLimit) {
            do {
                try await socket.send(.string(opening))
                while true {
                    let event = try await Self.event(from: socket)
                    if event.type == "session.begin" { return .success(()) }
                    if let failure = event.failure { return .failure(failure) }
                }
            } catch {
                return .failure(Self.failure(closing: socket))
            }
        }
        try checkCancelled()
        if case .failure(let failure) = begun ?? .failure(.unreachable) {
            socket.cancel(with: .goingAway, reason: nil)
            ending = Ending(failure)
            throw failure
        }
        reader = Task { await read(socket) }
        sender = Task { await send(to: socket) }
    }

    /// Adds audio, in order. True when that was the last there is room for.
    func append(_ pcm: Data) -> Bool {
        guard !cancelled, recording.count < maxBytes else { return false }
        recording.append(pcm)
        hasMore.yield()
        return recording.count >= maxBytes
    }

    /// Ends the audio and returns the finished text. Asked again after a failure, it uploads the
    /// recording again.
    func finish() async throws -> String {
        try checkCancelled()
        hasMore.finish()
        if ending == nil, let reader {
            let seconds = Double(recording.count) / Double(Self.sampleRate * 2)
            _ = await Deadline.run(seconds: Self.resultLimit(seconds: seconds)) { await reader.value }
            try checkCancelled()
        }
        let ending = ending
        sender?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        switch ending {
        case .text(let text): return text
        case .failed(let failure): throw failure
        case .lost, nil:
            guard !recording.isEmpty else { return "" }
            uploading?.cancel()
            let uploading = Task { try await upload() }
            self.uploading = uploading
            return try await uploading.value
        }
    }

    /// Nothing more leaves the device after this.
    func cancel() {
        cancelled = true
        hasMore.finish()
        reader?.cancel()
        sender?.cancel()
        uploading?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        recording = Data()
        sent = 0
    }

    private func checkCancelled() throws {
        if cancelled { throw CancellationError() }
    }

    /// Sends what is recorded as it comes, then says that was all.
    private func send(to socket: URLSessionWebSocketTask) async {
        for await _ in more { await sendMessages(to: socket) }
        // The signal for the last audio may have gone with an earlier one.
        await sendMessages(to: socket)
        guard ending == nil, !cancelled else { return }
        if sent < recording.count {
            var last = Data(recording[sent...])
            sent = recording.count
            last.append(Data(count: max(0, Self.shortestMessage - last.count)))
            try? await socket.send(.data(last))
        }
        try? await socket.send(.string(#"{"type": "session.terminate"}"#))
    }

    private func sendMessages(to socket: URLSessionWebSocketTask) async {
        while ending == nil, !cancelled, recording.count - sent >= Self.messageBytes {
            let message = Data(recording[sent..<sent + Self.messageBytes])
            sent += message.count
            try? await socket.send(.data(message))
        }
    }

    private func read(_ socket: URLSessionWebSocketTask) async {
        while ending == nil {
            guard let event = try? await Self.event(from: socket) else {
                // `cancel` lands here too, and then nobody asks.
                ending = Ending(Self.failure(closing: socket))
                return
            }
            if let order = event.turn_order, let text = event.transcript {
                turns[order] = Turn(text: text, ended: event.end_of_turn ?? false)
                let (finalized, volatile) = preview
                await onText(finalized, volatile)
            } else if event.type == "session.result" {
                ending = .text(event.text(cleanup: settings.cleanup))
            } else if let failure = event.failure {
                ending = Ending(failure)
            }
        }
    }

    /// The turns so far: those that won't change again, then the rest.
    private var preview: (finalized: String, volatile: String) {
        let ordered = turns.sorted { $0.key < $1.key }.map(\.value).filter { !$0.text.isEmpty }
        let settled = ordered.prefix(while: \.ended)
        let finalized = settled.map(\.text).joined(separator: " ")
        let volatile = ordered.dropFirst(settled.count).map(\.text).joined(separator: " ")
        return (finalized, finalized.isEmpty || volatile.isEmpty ? volatile : " " + volatile)
    }

    // MARK: The recording, when the connection was lost

    private func upload() async throws -> String {
        try checkCancelled()
        var config = config
        config["channels"] = 1
        let boundary = "pcode-\(UUID().uuidString)"
        var body = Data()
        func part(_ header: String, type: String, _ content: Data) {
            body.append(Data(
                "--\(boundary)\r\nContent-Disposition: form-data; \(header)\r\nContent-Type: \(type)\r\n\r\n".utf8))
            body.append(content)
            body.append(Data("\r\n".utf8))
        }
        part(#"name="config""#, type: "application/json", try JSONSerialization.data(withJSONObject: config))
        part(#"name="audio"; filename="audio.pcm""#, type: "audio/pcm", recording)
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: server.appendingPathComponent("v1/transcribe"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300  // the caller gives up sooner (`finishLimit`)
        request.setValue(settings.key, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        guard let (data, response) = try? await Self.urlSession.upload(for: request, from: body) else {
            throw Failure.unreachable
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200:
            guard let result = try? JSONDecoder().decode(Event.self, from: data) else {
                throw Failure.refused("its answer couldn't be read.")
            }
            return result.text(cleanup: settings.cleanup)
        case 401, 403: throw Failure.badKey
        case let status: throw Failure.refused("error \(status).")
        }
    }

    // MARK: Messages

    private var config: [String: Any] {
        var config: [String: Any] = ["sample_rate": Self.sampleRate]
        let terms = Self.keyterms(settings.terms)
        if !terms.isEmpty { config["keyterms_prompt"] = terms }
        return config
    }

    /// As many of `terms` as the API takes, from the front: 100, and 8,000 characters in all.
    static func keyterms(_ terms: [String]) -> [String] {
        var kept: [String] = []
        var room = 8_000
        for term in terms.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !term.isEmpty {
            room -= term.unicodeScalars.count
            guard kept.count < 100, room >= 0 else { break }
            kept.append(term)
        }
        return kept
    }

    /// Every message the server sends, and the upload's answer: each uses some of the fields.
    private struct Event: Decodable {
        var type: String?
        var turn_order: Int?
        var end_of_turn: Bool?
        var transcript: String?
        var text: String?
        var llm_response: String?
        var error_code: Int?
        var error: String?
        var fatal: Bool?

        /// Nil for anything that leaves the session running.
        var failure: Failure? {
            guard type == "session.error", fatal != false else { return nil }
            return AssemblyAISession.failure(code: error_code ?? 0, reason: error)
        }

        /// The cleaned-up text is missing when only that step failed.
        func text(cleanup: Bool) -> String { (cleanup ? llm_response : nil) ?? text ?? "" }
    }

    private static func event(from socket: URLSessionWebSocketTask) async throws -> Event {
        while true {
            guard case .string(let message) = try await socket.receive() else { continue }
            return try JSONDecoder().decode(Event.self, from: Data(message.utf8))
        }
    }

    private static func failure(closing socket: URLSessionWebSocketTask) -> Failure {
        let status = (socket.response as? HTTPURLResponse)?.statusCode
        if status == 401 || status == 403 { return .badKey }
        return failure(
            code: socket.closeCode.rawValue, reason: socket.closeReason.map { String(decoding: $0, as: UTF8.self) })
    }

    private static func failure(code: Int, reason: String?) -> Failure {
        switch code {
        case 1008: .badKey
        // A request it can't take, or too much audio. (3008, no audio for a while, is a stalled
        // connection or a Mac that slept: the recording is still good.)
        case 3006, 3007: .refused(reason.flatMap { $0.isEmpty ? nil : $0 } ?? "error \(code).")
        default: .unreachable
        }
    }
}
