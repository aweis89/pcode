import CryptoKit
import Foundation
import Network
import Testing

#if os(macOS)
@testable import Pcode
#else
@testable import PcodeMobile
#endif

/// A dictation against a local server that speaks the same protocol as AssemblyAI.
struct AssemblyAISessionTests {
    private static let result =
        #"{"type": "session.result", "text": "um fix the test", "llm_response": "Fix the test.", "words": []}"#

    private func session(
        _ server: FakeServer, terms: [String] = [], cleanup: Bool = true, preview: Bool = true,
        onText: @escaping @MainActor @Sendable (String, String) -> Void = { _, _ in }
    ) -> AssemblyAISession {
        AssemblyAISession(
            settings: .init(key: "secret", terms: terms, cleanup: cleanup, preview: preview), server: server.url,
            onText: onText)
    }

    private func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<1_000 where !isDone() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(isDone())
    }

    @Test func streamsAudioAndReturnsTheFinishedText() async throws {
        let server = try await FakeServer { message in
            message.contains("sample_rate") ? [.text(#"{"type": "session.begin"}"#)]
                : message.contains("session.terminate") ? [.text(Self.result)] : []
        }
        let session = session(server, terms: ["chezmoi", " ", "tmux"])
        try await session.open()
        let audio = Data((0..<8_000).map { UInt8($0 % 251) })
        _ = await session.append(audio)
        #expect(try await session.finish() == "Fix the test.")

        #expect(server.headers.contains("Authorization: secret"))
        #expect(server.headers.hasPrefix("GET /v1/transcribe/preview "))
        let config = try #require(
            try JSONSerialization.jsonObject(with: Data(server.texts[0].utf8)) as? [String: Any])
        #expect(Set(config.keys) == ["sample_rate", "keyterms_prompt", "preview"])
        #expect(config["sample_rate"] as? Int == 16_000)
        #expect(config["keyterms_prompt"] as? [String] == ["chezmoi", "tmux"])
        // 100 ms messages, and the last one is never under 50 ms.
        #expect(server.audio.map(\.count) == [3_200, 3_200, 1_600])
        #expect(server.audio.reduce(Data(), +) == audio)
        #expect(server.uploads.isEmpty)
    }

    @Test func aShortTailIsPaddedWithSilence() async throws {
        let server = try await FakeServer { message in
            message.contains("sample_rate") ? [.text(#"{"type": "session.begin"}"#)] : [.text(Self.result)]
        }
        let session = session(server)
        try await session.open()
        _ = await session.append(Data(repeating: 1, count: 100))
        _ = try await session.finish()
        #expect(server.audio == [Data(repeating: 1, count: 100) + Data(count: 1_500)])
    }

    @Test func exactWordsWithoutCleanupOrPreview() async throws {
        let server = try await FakeServer { message in
            message.contains("sample_rate") ? [.text(#"{"type": "session.begin"}"#)] : [.text(Self.result)]
        }
        let session = session(server, cleanup: false, preview: false)
        try await session.open()
        #expect(try await session.finish() == "um fix the test")
        #expect(!server.texts[0].contains("preview"))
    }

    /// The server rewrites a turn until it ends, and a later one can start before that.
    @Test @MainActor func draftTextReplacesEachTurn() async throws {
        @Sendable nonisolated func turn(_ order: Int, _ text: String, ended: Bool) -> FakeServer.Reply {
            .text(#"{"type": "session.turn", "turn_order": \#(order), "end_of_turn": \#(ended), "transcript": "\#(text)"}"#)
        }
        let server = try await FakeServer { message in
            guard message.contains("sample_rate") else { return [.text(Self.result)] }
            return [
                .text(#"{"type": "session.begin"}"#), turn(0, "Fix", ended: false), turn(0, "Fix the", ended: true),
                .text(#"{"type": "session.warning", "warning_code": 4103}"#), turn(1, "test", ended: false),
            ]
        }
        var shown: [[String]] = []
        let session = session(server) { shown.append([$0, $1]) }
        try await session.open()
        _ = try await session.finish()
        #expect(shown == [["", "Fix"], ["Fix the", ""], ["Fix the", " test"]])
    }

    @Test func aBadKeyIsReportedOnOpen() async throws {
        let server = try await FakeServer { _ in
            [.text(#"{"type": "session.error", "error_code": 1008, "error": "no", "fatal": true}"#), .close(1008)]
        }
        await #expect(throws: AssemblyAISession.Failure.badKey) { try await session(server).open() }
        let closing = try await FakeServer { _ in [.close(1008)] }
        await #expect(throws: AssemblyAISession.Failure.badKey) { try await session(closing).open() }
    }

    @Test func aRefusedRequestSaysWhyAndIsNotRetried() async throws {
        let server = try await FakeServer { message in
            message.contains("sample_rate")
                ? [.text(#"{"type": "session.begin"}"#)]
                : [.text(#"{"type": "session.error", "error_code": 3006, "error": "bad audio", "fatal": true}"#), .close(3006)]
        }
        let session = session(server)
        try await session.open()
        _ = await session.append(Data(count: 3_200))
        await #expect(throws: AssemblyAISession.Failure.refused("bad audio")) { try await session.finish() }
        #expect(server.uploads.isEmpty)
    }

    /// Everything said, before and after the connection went, is in the upload.
    @Test(arguments: [FakeServer.Reply.drop, .close(1011), .close(1013), .close(3008)])
    func aLostConnectionUploadsTheRecording(how: FakeServer.Reply) async throws {
        let server = try await FakeServer(onAudio: [how]) { message in
            message.contains("sample_rate") ? [.text(#"{"type": "session.begin"}"#)] : []
        }
        let session = session(server, terms: ["tmux"])
        try await session.open()
        _ = await session.append(Data(repeating: 7, count: 3_200))
        try await wait { server.audio.count == 1 }
        _ = await session.append(Data(repeating: 9, count: 5_000))
        #expect(try await session.finish() == "From the upload.")
        let upload = try #require(server.uploads.first)
        #expect(server.uploads.count == 1)
        #expect(upload.range(of: Data(repeating: 7, count: 3_200) + Data(repeating: 9, count: 5_000)) != nil)
        #expect(upload.range(of: Data(#""channels":1"#.utf8)) != nil)
        #expect(upload.range(of: Data("tmux".utf8)) != nil)
        // As when the app was suspended during the first.
        #expect(try await session.finish() == "From the upload.")
        #expect(server.uploads.count == 2)
    }

    @Test func nobodyListeningIsUnreachable() async throws {
        let session = AssemblyAISession(settings: .init(key: "k"), server: URL(string: "http://localhost:9")!)
        await #expect(throws: AssemblyAISession.Failure.unreachable) { try await session.open() }
    }

    /// What was said while connecting is uploaded when the server turned the connection away.
    @Test func aConnectionThatNeverOpensStillUploads() async throws {
        let server = try await FakeServer { _ in [.close(1013)] }
        let session = session(server)
        _ = await session.append(Data(repeating: 7, count: 4_000))
        await #expect(throws: AssemblyAISession.Failure.unreachable) { try await session.open() }
        #expect(try await session.finish() == "From the upload.")
        #expect(server.uploads.first?.range(of: Data(repeating: 7, count: 4_000)) != nil)
    }

    @Test func nothingLeavesAfterCancel() async throws {
        let server = try await FakeServer(onAudio: [.drop]) { message in
            message.contains("sample_rate") ? [.text(#"{"type": "session.begin"}"#)] : []
        }
        let session = session(server)
        try await session.open()
        _ = await session.append(Data(count: 3_200))
        try await wait { server.audio.count == 1 }
        await session.cancel()
        _ = await session.append(Data(count: 3_200))  // still on its way from the microphone
        await #expect(throws: CancellationError.self) { try await session.finish() }
        #expect(server.uploads.isEmpty)
        #expect(server.audio.count == 1)
    }

    /// Esc while the finished text, or the upload, is on its way.
    @Test(arguments: [true, false])
    func cancelEndsAFinishInProgress(uploading: Bool) async throws {
        let server = try await FakeServer(onAudio: uploading ? [.drop] : [], answersUploads: false) { message in
            message.contains("sample_rate") ? [.text(#"{"type": "session.begin"}"#)] : []
        }
        let session = session(server)
        try await session.open()
        _ = await session.append(Data(count: 3_200))
        let finish = Task { try await session.finish() }
        try await wait { uploading ? server.uploads.count == 1 : server.texts.count == 2 }
        await session.cancel()
        await #expect(throws: (any Error).self) { try await finish.value }
        #expect(server.uploads.count == (uploading ? 1 : 0))
    }

    @Test func recordingStopsAtTheLimit() async {
        let minute = Data(count: 60 * 16_000 * 2)
        let session = AssemblyAISession(settings: .init(key: "k", maxMinutes: 2))
        #expect(await !session.append(minute))
        #expect(await session.append(minute))
        #expect(await !session.append(minute))  // said once
        // The API takes a little less than its 20 minutes.
        let longest = AssemblyAISession(settings: .init(key: "k", maxMinutes: 20))
        for _ in 0..<19 { #expect(await !longest.append(minute)) }
        #expect(await longest.append(minute))
    }

    @Test func settingsComeFromTheUser() throws {
        let suite = "test-\(UUID().uuidString)", keys = Keychain(service: suite)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { keys.delete("assemblyAI"); defaults.removePersistentDomain(forName: suite) }
        #expect(AssemblyAISession.Settings.saved(terms: [], in: defaults, keys: keys) == nil)
        try #require(keys.write("secret", for: "assemblyAI"))
        #expect(AssemblyAISession.Settings.saved(terms: ["tmux"], in: defaults, keys: keys)
            == .init(key: "secret", terms: ["tmux"], cleanup: true, preview: true, maxMinutes: 5))
        defaults.set(false, forKey: SpeechSettingKey.livePreview)
        defaults.set(10, forKey: SpeechSettingKey.maxMinutes)
        #expect(AssemblyAISession.Settings.saved(terms: [], in: defaults, keys: keys)
            == .init(key: "secret", preview: false, maxMinutes: 10))
        defaults.set(-3, forKey: SpeechSettingKey.maxMinutes)
        #expect(SpeechLimit.saved(in: defaults) == 5)
    }

    @Test func sendsOnlyAsManyTermsAsTheAPITakes() {
        let many = (0..<150).map { "term\($0)" }
        #expect(AssemblyAISession.keyterms(many) == Array(many.prefix(100)))
        let long = String(repeating: "a", count: 5_000)
        #expect(AssemblyAISession.keyterms([long, long, "b"]) == [long])
    }
}

/// Just enough of a server: WebSocket upgrades and frames, and uploads to the HTTP route.
final class FakeServer: @unchecked Sendable {
    enum Reply: Sendable {
        case text(String)
        case close(UInt16)
        /// The network went away.
        case drop
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-assemblyai")
    private let onText: @Sendable (String) -> [Reply]
    private let onAudio: [Reply]
    private let answersUploads: Bool
    private var log = Log()

    private struct Log {
        var headers = ""
        var texts: [String] = []
        var audio: [Data] = []
        var uploads: [Data] = []
    }

    var url: URL { URL(string: "http://localhost:\(listener.port!.rawValue)")! }
    /// Of the WebSocket request.
    var headers: String { queue.sync { log.headers } }
    var texts: [String] { queue.sync { log.texts } }
    var audio: [Data] { queue.sync { log.audio } }
    var uploads: [Data] { queue.sync { log.uploads } }

    init(
        onAudio: [Reply] = [], answersUploads: Bool = true, onText: @escaping @Sendable (String) -> [Reply]
    ) async throws {
        self.answersUploads = answersUploads
        self.onAudio = onAudio
        self.onText = onText
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.readRequest(connection, Data())
        }
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { [listener] state in
                guard state == .ready else { return }
                listener.stateUpdateHandler = nil
                ready.resume()
            }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }

    private func receive(_ connection: NWConnection, then use: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, _ in
            if let data { use(data) }
        }
    }

    private func readRequest(_ connection: NWConnection, _ buffer: Data) {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return receive(connection) { self.readRequest(connection, buffer + $0) }
        }
        let headers = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        func value(_ name: String) -> String? {
            headers.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix(name + ":") }
                .map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
        }
        let rest = Data(buffer[end.upperBound...])
        if let key = value("sec-websocket-key") {
            log.headers = headers
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            write(connection, Data(
                ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                    + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n").utf8))
            readFrames(connection, rest)
        } else {
            readUpload(connection, rest, length: value("content-length").flatMap { Int($0) } ?? 0)
        }
    }

    private func readUpload(_ connection: NWConnection, _ body: Data, length: Int) {
        guard body.count >= length else {
            return receive(connection) { self.readUpload(connection, body + $0, length: length) }
        }
        log.uploads.append(body)
        guard answersUploads else { return }
        let answer = #"{"text": "from the upload", "llm_response": "From the upload."}"#
        write(connection, Data("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: \(answer.utf8.count)\r\n\r\n\(answer)".utf8))
    }

    private func readFrames(_ connection: NWConnection, _ buffer: Data) {
        var bytes = [UInt8](buffer)
        while let (opcode, payload, size) = Self.frame(bytes) {
            bytes.removeFirst(size)
            switch opcode {
            case 1:
                let text = String(decoding: payload, as: UTF8.self)
                log.texts.append(text)
                answer(connection, onText(text))
            case 2:
                log.audio.append(Data(payload))
                answer(connection, onAudio)
            default: break
            }
        }
        let rest = Data(bytes)
        receive(connection) { self.readFrames(connection, rest + $0) }
    }

    /// The first whole frame in `bytes`. Everything a client sends is masked.
    private static func frame(_ bytes: [UInt8]) -> (opcode: UInt8, payload: [UInt8], size: Int)? {
        guard bytes.count >= 2 else { return nil }
        var length = Int(bytes[1] & 0x7f), at = 2
        if length >= 126 {
            let count = length == 126 ? 2 : 8
            guard bytes.count >= at + count else { return nil }
            length = bytes[at..<at + count].reduce(0) { $0 << 8 | Int($1) }
            at += count
        }
        guard bytes.count >= at + 4 + length else { return nil }
        let mask = Array(bytes[at..<at + 4])
        let payload = bytes[(at + 4)..<(at + 4 + length)].enumerated().map { $1 ^ mask[$0 % 4] }
        return (bytes[0] & 0x0f, payload, at + 4 + length)
    }

    private func answer(_ connection: NWConnection, _ replies: [Reply]) {
        for reply in replies {
            switch reply {
            case .text(let text): write(connection, Self.frame(0x81, Data(text.utf8)))
            case .close(let code): write(connection, Self.frame(0x88, Data([UInt8(code >> 8), UInt8(code & 0xff)])))
            case .drop: connection.forceCancel()
            }
        }
    }

    private static func frame(_ first: UInt8, _ payload: Data) -> Data {
        let size = payload.count < 126
            ? [UInt8(payload.count)] : [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]
        return Data([first] + size) + payload
    }

    private func write(_ connection: NWConnection, _ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }
}
