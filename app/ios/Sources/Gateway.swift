import Foundation
import Observation

/// The connection to `pcode mobile` on the Mac, and what it has sent so far.
@MainActor @Observable
final class Gateway {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    /// `VERSION` in `src/pcode/mobile.py`.
    static let version = 2

    private(set) var status = Status.disconnected
    private(set) var sessions: [Session] = []
    private(set) var transcript: Transcript?
    /// Unsent text by session, kept while other screens show and after a session ends.
    var drafts: [String: String] = [:]

    private var connection: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    /// Requests the Mac has not answered yet, by tag.
    private var waiting: [String: CheckedContinuation<String?, Never>] = [:]

    /// Connect, and keep reconnecting until `disconnect`.
    func connect(to server: Server) {
        disconnect()
        connection = Task { [weak self] in
            while !Task.isCancelled {
                let retry = await self?.run(server) ?? false
                guard retry else { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        status = .disconnected
        dropWaiting()
    }

    /// Disconnect, and drop what this Mac sent: the next server may be another one.
    func forget() {
        disconnect()
        sessions = []
        transcript = nil
        drafts = [:]
    }

    func open(_ session: String) {
        if transcript?.session != session { transcript = Transcript(session: session) }
        send(["type": "open", "session": session])
    }

    func close(_ session: String) {
        // A session opened since must not be closed by the screen going away.
        guard transcript?.session == session else { return }
        transcript = nil
        send(["type": "close"])
    }

    /// Send `text` to `session`. Nil once the session has it, else why not.
    func send(_ text: String, to session: String) async -> String? {
        await request(["type": "send", "session": session, "text": text])
    }

    /// Stop what `session` is doing. Nil once it was told to, else why not.
    func stop(_ session: String) async -> String? {
        await request(["type": "stop", "session": session])
    }

    private func request(_ message: [String: String]) async -> String? {
        guard status == .connected else { return "Not connected to your Mac." }
        let tag = UUID().uuidString
        return await withCheckedContinuation { continuation in
            waiting[tag] = continuation
            send(message.merging(["tag": tag]) { $1 })
        }
    }

    private func dropWaiting() {
        let dropped = waiting.values
        waiting = [:]
        for continuation in dropped {
            continuation.resume(
                returning: "The connection dropped. Check whether it arrived before trying again.")
        }
    }

    /// One connection, start to end. False when trying again would end the same way.
    private func run(_ server: Server) async -> Bool {
        // While retrying, keep saying what went wrong.
        if case .failed = status {} else { status = .connecting }
        var request = URLRequest(url: server.url)
        request.setValue("Bearer \(server.token)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        // A long conversation arrives as one message; the default limit is 1 MB.
        socket.maximumMessageSize = 64 * 1024 * 1024
        self.socket = socket
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        do {
            while true {
                let message = try await socket.receive()
                guard !Task.isCancelled else { return false }
                guard case .string(let text) = message else { continue }
                let decoded = try JSONDecoder().decode(ServerMessage.self, from: Data(text.utf8))
                guard receive(decoded) else { return false }
            }
        } catch {
            guard !Task.isCancelled else { return false }
            let refused = (socket.response as? HTTPURLResponse)?.statusCode == 401
            status = .failed(refused ? "The Mac refused this token." : error.localizedDescription)
            dropWaiting()
            return !refused
        }
    }

    private func receive(_ message: ServerMessage) -> Bool {
        switch message {
        case .hello(let version):
            guard version == Self.version else {
                status = .failed("This app and the Mac's pcode are too far apart. Update both.")
                return false
            }
            status = .connected
            // Back after a drop: the Mac no longer knows what was open.
            if let session = transcript?.session { open(session) }
        case .sessions(let sessions):
            self.sessions = sessions
        case .done(let tag, let error):
            waiting.removeValue(forKey: tag)?.resume(returning: error.isEmpty ? nil : error)
        default:
            transcript?.apply(message)
        }
        return true
    }

    private func send(_ message: [String: String]) {
        guard status == .connected, let socket,
              let data = try? JSONEncoder().encode(message) else { return }
        // A failed send also ends `receive`, which reports it and reconnects.
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }
}
