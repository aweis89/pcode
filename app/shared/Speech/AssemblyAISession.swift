import Foundation

/// One dictation with AssemblyAI's Dictation API: audio goes up over a WebSocket while the
/// user talks, draft text comes back meanwhile and the finished text at the end.
/// https://www.assemblyai.com/docs/dictation/live-preview
///
/// The audio is also kept until the result arrives. If the connection drops, `finish` uploads
/// the whole recording instead, so a network blip doesn't lose what was said.
actor AssemblyAISession {
    struct Settings: Equatable, Sendable {
        var key: String
        /// Names to spell correctly, most important first (`keyterms`).
        var terms: [String] = []
        /// Take the text without fillers, repeats and false starts, not the exact words.
        var cleanup = true
        /// Ask for draft text while the user talks. AssemblyAI charges extra for it.
        var preview = true
    }

    enum Failure: LocalizedError, Equatable {
        case badKey
        case unreachable
        /// What AssemblyAI said was wrong.
        case refused(String)

        var errorDescription: String? {
            switch self {
            case .badKey: "AssemblyAI didn't accept the API key. Check it in Settings › Speech."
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
    private static let maxBytes = (20 * 60 - 10) * sampleRate * 2
    private static let openLimit: TimeInterval = 10
    /// How long to wait for the result before uploading the recording instead.
    private static let resultLimit: TimeInterval = 15

    private static let urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Without draft text, the server says nothing until the user stops talking.
        configuration.timeoutIntervalForRequest = 30 * 60
        return URLSession(configuration: configuration)
    }()

    private let settings: Settings
    private let server: URL
    private let onText: @MainActor @Sendable (_ finalized: String, _ volatile: String) -> Void
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var ending: Ending?
    private var turns: [Int: Turn] = [:]
    private var recording = Data()
    /// How much of `recording` has gone out.
    private var sent = 0

    init(
        settings: Settings, server: URL = URL(string: "https://dictation.assemblyai.com")!,
        onText: @escaping @MainActor @Sendable (_ finalized: String, _ volatile: String) -> Void = { _, _ in }
    ) {
        self.settings = settings
        self.server = server
        self.onText = onText
    }

    // MARK: Running

    /// Connects, and returns once AssemblyAI has accepted the key and the settings.
    func open() async throws {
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
        do {
            try (begun ?? .failure(.unreachable)).get()
        } catch {
            cancel()
            throw error
        }
        reader = Task { await read(socket) }
    }

    /// Adds audio, in order. It never fails: what can't be sent is still kept for `finish`.
    func send(_ pcm: Data) async {
        recording.append(pcm)
        while recording.count - sent >= Self.messageBytes {
            await sendMessage(Data(recording[sent..<sent + Self.messageBytes]))
        }
    }

    /// The API takes no more audio.
    var isFull: Bool { recording.count >= Self.maxBytes }

    /// Ends the audio and returns the finished text.
    func finish() async throws -> String {
        if ending == nil, let reader, let socket {
            if sent < recording.count {
                var last = Data(recording[sent...])
                last.append(Data(count: max(0, Self.shortestMessage - last.count)))
                await sendMessage(last)
            }
            try? await socket.send(.string(#"{"type": "session.terminate"}"#))
            _ = await Deadline.run(seconds: Self.resultLimit) { await reader.value }
        }
        socket?.cancel(with: .normalClosure, reason: nil)
        switch ending {
        case .text(let text): return text
        case .failed(let failure): throw failure
        case .lost, nil: return recording.isEmpty ? "" : try await upload()
        }
    }

    func cancel() {
        reader?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        recording = Data()
        sent = 0
    }

    private func sendMessage(_ audio: Data) async {
        sent += audio.count
        guard ending == nil, let socket else { return }
        try? await socket.send(.data(audio))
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
        request.timeoutInterval = 60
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
        // A request it can't take, too much audio, or a session that ran too long.
        case 3006, 3007, 3008: .refused(reason.flatMap { $0.isEmpty ? nil : $0 } ?? "error \(code).")
        default: .unreachable
        }
    }
}
