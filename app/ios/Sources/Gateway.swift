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

    /// How a request went: `error` is nil once the Mac did it.
    struct Reply {
        var error: String?
        var session: String?
    }

    /// `VERSION` in `src/pcode/mobile.py`.
    static let version = 2

    private(set) var status = Status.disconnected
    private(set) var sessions: [Session] = []
    /// Where a session can start. Empty for a pcode too old to start one from here.
    private(set) var projects: [Project] = []
    /// What sessions can run on, and at which efforts.
    private(set) var models: [Model] = []
    private(set) var efforts: [String] = []
    private(set) var transcript: Transcript?
    /// Unsent text by session, kept while other screens show and after a session ends.
    var drafts: [String: String] = [:]
    /// Why the last message or stop failed, by session.
    var problems: [String: String] = [:]

    /// The turn last seen on this phone (`Session.mark`), by session.
    private var seen = UserDefaults.standard.dictionary(forKey: "seenTurns") as? [String: String] ?? [:]

    private var connection: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    /// Requests the Mac has not answered yet, by tag.
    private var waiting: [String: CheckedContinuation<Reply, Never>] = [:]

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
    /// Drafts stay, so what was typed is there on switching back.
    func forget() {
        disconnect()
        sessions = []
        projects = []
        models = []
        transcript = nil
    }

    func open(_ session: String) {
        if transcript?.session != session { transcript = Transcript(session: session) }
        markRead(session)
        send(["type": "open", "session": session])
    }

    /// Which section `session` is in, given what was read here.
    func group(of session: Session) -> SessionGroup {
        let isSeen = session.mark != nil && seen[session.id] == session.mark
        switch session.group {
        case "needs": return session.state == "failed" && isSeen ? .read : .needs
        case "running": return .running
        case "unread": return isSeen ? .read : .unread
        case "read": return .read
        default:
            if session.state == "waiting" { return .needs }
            if session.state == "working" || session.state == "starting" { return .running }
            return session.unseen ? .unread : .read
        }
    }

    /// What `drafts` and `problems` know the session named `name` by.
    func key(_ name: String) -> String { sessions.first { $0.isNamed(name) }?.id ?? name }

    private func markRead(_ name: String) {
        guard let session = sessions.first(where: { $0.isNamed(name) }), let mark = session.mark,
              seen[session.id] != mark else { return }
        seen[session.id] = mark
        if seen.count > 1000 { seen = seen.filter { id, _ in sessions.contains { $0.id == id } } }
        UserDefaults.standard.set(seen, forKey: "seenTurns")
    }

    func close(_ session: String) {
        // A session opened since must not be closed by the screen going away.
        guard transcript?.session == session else { return }
        transcript = nil
        send(["type": "close"])
    }

    /// Send `text` to `session`. Nil once the session has it, else why not.
    func send(_ text: String, to session: String) async -> String? {
        await request(["type": "send", "session": session, "text": text]).error
    }

    /// Stop what `session` is doing. Nil once it was told to, else why not.
    func stop(_ session: String) async -> String? {
        await request(["type": "stop", "session": session]).error
    }

    /// Change what `session` runs on, from its next request. Empty parts stay as they
    /// are. Nil once done, else why not.
    func tune(_ session: String, to choice: ModelChoice) async -> String? {
        await request([
            "type": "tune", "session": session, "model": choice.model, "effort": choice.effort,
        ]).error
    }

    /// Start a session in `project` with its first message.
    func start(_ text: String, in project: String, on choice: ModelChoice) async -> Reply {
        await request([
            "type": "start", "project": project, "text": text,
            "model": choice.model, "effort": choice.effort,
        ])
    }

    private func request(_ message: [String: String]) async -> Reply {
        guard status == .connected else { return Reply(error: "Not connected to your Mac.") }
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
            continuation.resume(returning: Reply(
                error: "The connection dropped. Check whether it arrived before trying again."))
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
            // One opened as it started went by its host, and now has an ID of its own.
            for session in sessions {
                guard let host = session.host, host != session.id else { continue }
                if let draft = drafts.removeValue(forKey: host) { drafts[session.id] = draft }
                if let problem = problems.removeValue(forKey: host) { problems[session.id] = problem }
            }
            // Read as it arrives, while it is on screen.
            if let open = transcript?.session { markRead(open) }
        case .projects(let projects):
            self.projects = projects
        case .models(let models, let efforts):
            // Weakest first, after the model's own.
            self.efforts = efforts.filter { $0 == "default" } + efforts.filter { $0 != "default" }
            self.models = models
        case .done(let tag, let error, let session):
            waiting.removeValue(forKey: tag)?.resume(returning: Reply(
                error: error.isEmpty ? nil : error,
                session: session?.isEmpty == false ? session : nil))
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
