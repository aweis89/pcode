import Foundation
import Observation
import UIKit

/// The connection to `pcode mobile` on the Mac, and what it has sent so far.
@MainActor @Observable
final class Gateway {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(Problem)
    }

    enum Problem: Equatable {
        /// It was connected until just now.
        case lost
        case unreachable(String)
        case refused
        case incompatible
    }

    /// How a request went: `error` is nil once the Mac did it.
    struct Reply {
        var error: String?
        var session: String?
        var file: String?
        var patch: String?
        var cut = false
        var piece: ServerMessage.Piece?
        var media: MediaFile?
        /// The connection went before the answer came.
        var wasDropped = false
    }

    /// `VERSION` in `src/pcode/mobile.py`.
    static let version = 2

    /// How often to make sure the computer is still there, and how long it may take to
    /// answer: longer while a conversation is coming in, which the answer waits behind.
    private static let pingSeconds = 10.0
    private static let answerSeconds = 15.0
    private static let loadingSeconds = 60.0
    /// The most to wait between tries.
    private static let retrySeconds = 15.0
    /// A file goes in pieces this large, so pings get through between them, also over cellular.
    private static let pieceBytes = 192 * 1024

    let machines: Machines
    /// The files the open session's answers show.
    let media: MediaStore
    private(set) var status = Status.disconnected
    /// Whether this connection has sent its session list, and the open conversation.
    private(set) var isListCurrent = false
    private(set) var isTranscriptCurrent = false
    private(set) var sessions: [Session] = []
    /// Where a session can start. Empty for a pcode too old to start one from here.
    private(set) var projects: [Project] = []
    /// What sessions can run on, and at which efforts.
    private(set) var models: [Model] = []
    private(set) var efforts: [String] = []
    private(set) var transcript: Transcript?
    /// Unsent text by session, kept while other screens show and after a session ends.
    var drafts: [String: String] = [:]
    /// What is attached to them.
    var attachments: [String: [Attachment]] = [:]
    /// Messages sent and not yet in the conversation, by session. Kept here, as its screen can
    /// go meanwhile.
    private(set) var outbox: [String: [Outgoing]] = [:]
    /// The most bytes one attached file can have. Nil when this Mac takes none.
    private(set) var uploadLimit: Int?
    /// Messages on their way, and whether to disconnect once none are: the app is out of sight.
    private var deliveries = 0
    private var isAway = false
    private var extraTime = UIBackgroundTaskIdentifier.invalid
    /// Why the last message or stop failed, by session.
    var problems: [String: String] = [:]

    /// The turn last seen on this phone (`Session.mark`), by session.
    private var seen = UserDefaults.standard.dictionary(forKey: "seenTurns") as? [String: String] ?? [:]

    private var connection: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var server: Server?
    /// The socket was closed here, as nothing came back.
    private var wentSilent = false
    /// Requests the Mac has not answered yet, by tag.
    private var waiting: [String: CheckedContinuation<Reply, Never>] = [:]

    private let phoneKey: () -> PhoneKey?
    /// Saves what lets this phone in on a computer when that changes. False when it could not.
    var onAccess: (Server) -> Bool = { _ in true }

    init(
        machines: Machines = Machines(), media: MediaStore = MediaStore(),
        phoneKey: @escaping () -> PhoneKey? = { PhoneKey.load() }
    ) {
        self.machines = machines
        self.media = media
        media.fetch = { [weak self] file, offset in
            await self?.piece(of: file, from: offset) ?? .refused(MediaStore.stopped)
        }
        self.phoneKey = phoneKey
    }

    /// Connect, and keep reconnecting until `disconnect`.
    func connect(to server: Server) {
        disconnect()
        self.server = server
        media.machine = server.id.uuidString
        connection = Task { [weak self] in
            var wait = 2.0
            while !Task.isCancelled {
                guard await self?.run() ?? false else { return }
                if self?.status == .failed(.lost) { wait = 2 }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 2, Self.retrySeconds)
            }
        }
    }

    /// Try again now, and not when the wait is over.
    func retry() {
        // Not while suspended, nor over a try that has only begun.
        guard let server, case .failed = status else { return }
        let before = status
        connect(to: server)
        // Until it worked, keep saying what went wrong.
        status = before
    }

    /// Ask a computer whether it is there: over the connection to the one in use, which is
    /// made anew if nothing comes back.
    func ping(_ server: Server) async {
        guard server.id == self.server?.id else { return await machines.check(server) }
        if status == .connected {
            await machines.asking(server.id) { await pingSocket() }
        } else {
            retry()
            await machines.check(server)
        }
    }

    func state(of server: Server) -> MachineState {
        guard server.id == self.server?.id else { return machines.state(of: server.id) }
        switch status {
        case .connected: return isListCurrent ? .connected : .updating
        case .connecting, .disconnected: return .connecting
        case .failed(.lost): return .reconnecting
        case .failed(.unreachable(let reason)): return .unreachable(reason)
        case .failed(.refused): return .refused
        case .failed(.incompatible): return .incompatible
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        status = .disconnected
        dropped()
    }

    /// The app went out of sight, where iOS drops the connection. Not before a message is
    /// there: a phone is pocketed right after Send, and files take a while.
    func leave() {
        guard deliveries > 0 else { return disconnect() }
        isAway = true
        extraTime = UIApplication.shared.beginBackgroundTask { [weak self] in
            // Out of time. It is called on the main thread.
            MainActor.assumeIsolated { self?.disconnectIfAway() }
        }
    }

    func comeBack() {
        isAway = false
        endExtraTime()
    }

    private func delivered() {
        deliveries -= 1
        if deliveries == 0 { disconnectIfAway() }
    }

    private func disconnectIfAway() {
        if isAway { disconnect() }
        isAway = false
        endExtraTime()
    }

    private func endExtraTime() {
        guard extraTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(extraTime)
        extraTime = .invalid
    }

    /// Disconnect, and drop what this Mac sent: the next server may be another one.
    /// Drafts stay, so what was typed is there on switching back.
    func forget() {
        disconnect()
        sessions = []
        projects = []
        models = []
        uploadLimit = nil
        transcript = nil
        media.leave()
    }

    func open(_ session: String) {
        if transcript?.session != session {
            media.leave()
            transcript = Transcript(session: session)
        }
        isTranscriptCurrent = false
        markRead(session)
        send(["type": "open", "session": session])
    }

    /// Which group `session` is in, given what was read here.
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
        media.leave()
        send(["type": "close"])
    }

    /// Send `session` its draft and what is attached to it. Returns at once: the message is
    /// in `outbox` until the conversation has it.
    func sendDraft(to session: String) {
        let key = key(session)
        outbox[key, default: []].append(Outgoing(
            text: drafts[key] ?? "", files: attachments[key] ?? [], server: server?.id))
        drafts[key] = ""
        attachments[key] = []
        problems[key] = nil
        deliver(to: key)
    }

    /// What is on its way to `session` and not in its conversation yet.
    func outgoing(to session: String) -> [Outgoing] {
        let transcript = key(transcript?.session ?? "") == key(session) ? transcript : nil
        return (outbox[key(session)] ?? []).filter { !$0.isShown(in: transcript) }
    }

    /// Why nothing goes out to `session`: a message that comes after another makes no sense
    /// without it.
    func hold(on session: String) -> String? {
        if status != .connected { return "Sends when connected" }
        let isStuck = outbox[key(session)]?.contains { if case .failed = $0.state { true } else { false } }
        return isStuck == true ? "Waits for the one above" : nil
    }

    /// Forget messages the conversation has by now: one can arrive though its answer was lost.
    private func settle() {
        guard let transcript else { return }
        let key = key(transcript.session)
        guard let items = outbox[key], items.contains(where: { $0.isShown(in: transcript) }) else { return }
        outbox[key] = items.filter { $0.state == .sending || !$0.isShown(in: transcript) }
        deliver(to: key)
    }

    func resend(_ item: Outgoing, to session: String) {
        update(item.id) { $0.state = .waiting }
        deliver(to: key(session))
    }

    /// Take a message that isn't on its way back into the draft, before anything typed since.
    func edit(_ item: Outgoing, to session: String) {
        let key = key(session)
        let isLeft = outbox[key]?.contains { $0.id == item.id && $0.state != .sending && $0.state != .sent }
        guard isLeft == true else { return }
        outbox[key]?.removeAll { $0.id == item.id }
        drafts[key] = [item.text, drafts[key] ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments[key] = item.files + (attachments[key] ?? [])
        // It may have held up others.
        deliver(to: key)
    }

    /// Wherever it is: a session that just started can be known by another name by now.
    private func update(_ id: UUID, _ change: (inout Outgoing) -> Void) {
        for (key, items) in outbox {
            guard let index = items.firstIndex(where: { $0.id == id }) else { continue }
            change(&outbox[key]![index])
        }
    }

    /// Send what waits for `session`, one after another so it arrives in the order it was
    /// written. Without a connection it waits for the next one.
    private func deliver(to session: String) {
        func next() -> Outgoing? {
            guard status == .connected, let first = outbox[key(session)]?.first(where: { $0.state != .sent }),
                  first.state == .waiting, first.server == server?.id else { return nil }
            return first
        }
        guard let first = next() else { return }
        // Now, not once the task runs: another call must find it under way.
        update(first.id) { $0.state = .sending }
        deliveries += 1
        Task {
            var item: Outgoing? = first
            while let current = item {
                await deliver(current, to: session)
                item = next()
            }
            delivered()
        }
    }

    private func deliver(_ item: Outgoing, to session: String) async {
        update(item.id) { $0.state = .sending }
        let (message, problem) = await upload(item.files, with: item.text)
        guard status == .connected else {
            // The message itself has not gone out, so it can go again.
            return update(item.id) { $0.state = .waiting }
        }
        guard let message else {
            return update(item.id) { $0.state = .failed(problem ?? "") }
        }
        var shown: Int?
        if let transcript, transcript.isLoaded, key(transcript.session) == key(session) {
            shown = transcript.count(of: message)
        }
        update(item.id) { item in
            item.message = message
            item.shownBefore = shown
        }
        if let error = await request(["type": "send", "session": key(session), "text": message]).error {
            update(item.id) { $0.state = .failed(error) }
            return settle()
        }
        update(item.id) { $0.state = .sent }
        settle()
        Task {
            // The conversation shows it within moments, if it is open.
            try? await Task.sleep(for: .seconds(3))
            for key in outbox.keys { outbox[key]?.removeAll { $0.id == item.id } }
        }
    }

    /// The diff of one of `session`'s changed files.
    func diff(of file: String, in session: String) async -> Reply {
        await request(["type": "diff", "session": session, "file": file])
    }

    /// The next piece of a file an answer shows. While there is no connection it waits for
    /// one: the Mac only answers for the session it was told is open.
    private func piece(of file: MediaFile, from offset: Int) async -> MediaStore.Piece {
        while !Task.isCancelled, let session = transcript?.session {
            // Nobody tries again after these.
            if status == .failed(.refused) || status == .failed(.incompatible) { return .refused(MediaStore.stopped) }
            if status == .connected, isTranscriptCurrent {
                let reply = await request([
                    "type": "file", "session": session, "path": file.path, "offset": offset, "stamp": file.stamp ?? "",
                ])
                if let piece = reply.piece { return .data(piece.data, total: piece.total) }
                if !reply.wasDropped { return .refused(reply.error ?? "Your Mac did not send this file.", now: reply.media) }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return .refused(MediaStore.stopped)
    }

    /// Give the Mac `files`: `text` with their names there, or why it doesn't have them.
    private func upload(_ files: [Attachment], with text: String) async -> (String?, problem: String?) {
        guard !files.isEmpty else { return (text, nil) }
        guard uploadLimit != nil else { return (nil, "Update pcode on this computer to send attachments.") }
        var names: [String] = []
        for file in files {
            let id = UUID().uuidString
            var start = 0
            while start < file.data.count {
                let end = min(start + Self.pieceBytes, file.data.count)
                var piece = ["type": "upload", "file": id, "data": file.data[start..<end].base64EncodedString()]
                if end == file.data.count { piece["name"] = file.name }
                let reply = await request(piece)
                if let error = reply.error {
                    // Nothing was sent yet, so there is nothing to check for on the Mac.
                    return (nil, status == .connected
                        ? error : "The connection dropped before this was sent. Try again.")
                }
                if let name = reply.file, !name.isEmpty { names.append(name) }
                start = end
            }
        }
        return (SentMessage.compose(text, files: names), nil)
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
    func start(
        _ text: String, attaching files: [Attachment], in project: String, on choice: ModelChoice
    ) async -> Reply {
        deliveries += 1
        defer { delivered() }
        let (message, problem) = await upload(files, with: text)
        guard let message else { return Reply(error: problem) }
        return await request([
            "type": "start", "project": project, "text": message,
            "model": choice.model, "effort": choice.effort,
        ])
    }

    private func request(_ message: [String: Any]) async -> Reply {
        guard status == .connected else { return Reply(error: "Not connected to your Mac.", wasDropped: true) }
        let tag = UUID().uuidString
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting[tag] = continuation
                send(message.merging(["tag": tag]) { $1 })
            }
        } onCancel: {
            // Whoever asked no longer waits, even if the Mac never answers.
            Task { @MainActor [weak self] in
                self?.waiting.removeValue(forKey: tag)?.resume(returning: Reply(error: "This was stopped.", wasDropped: true))
            }
        }
    }

    private func dropped() {
        isListCurrent = false
        isTranscriptCurrent = false
        let dropped = waiting.values
        waiting = [:]
        for continuation in dropped {
            continuation.resume(returning: Reply(
                error: "The connection dropped. Check whether it arrived before trying again.", wasDropped: true))
        }
    }

    /// One connection, start to end. False when trying again would end the same way.
    private func run() async -> Bool {
        guard let server else { return false }
        // While retrying, keep saying what went wrong.
        if case .failed = status {} else { status = .connecting }
        var request = URLRequest(url: server.url)
        var handshake: Handshake?
        switch server.access {
        case .token(let token): request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .key(let computer, let code):
            guard let key = phoneKey() else {
                status = .failed(.unreachable("This phone's key can't be read. Unlock it and try again."))
                return true
            }
            handshake = Handshake(key: key, computer: computer, code: code)
        }
        let socket = URLSession.shared.webSocketTask(with: request)
        // A long conversation arrives as one message; the default limit is 1 MB.
        socket.maximumMessageSize = 64 * 1024 * 1024
        self.socket = socket
        wentSilent = false
        socket.resume()
        let watch = Task { [weak self] in
            // A computer that is asleep doesn't refuse, and the system would wait a minute.
            try? await Task.sleep(for: .seconds(Self.answerSeconds))
            while !Task.isCancelled, let self, self.socket === socket {
                guard status == .connected else { return giveUp(on: socket) }
                await pingSocket()
                try? await Task.sleep(for: .seconds(Self.pingSeconds))
            }
        }
        defer {
            watch.cancel()
            socket.cancel(with: .goingAway, reason: nil)
        }
        do {
            while true {
                let message = try await socket.receive()
                guard !Task.isCancelled else { return false }
                guard case .string(let text) = message else { continue }
                let decoded = try JSONDecoder().decode(ServerMessage.self, from: Data(text.utf8))
                // Nothing it says counts before it proved which computer it is.
                if handshake != nil {
                    switch handshake?.step(decoded) {
                    case .answer(let answer): Self.send(answer, over: socket)
                    case .proven:
                        handshake = nil
                        if case .key(let computer, _?) = server.access {
                            change(.key(computer: computer, code: nil), of: server)
                        }
                    case .failed, nil:
                        status = .failed(.refused)
                        dropped()
                        return false
                    }
                    continue
                }
                guard receive(decoded) else { return false }
            }
        } catch {
            guard !Task.isCancelled else { return false }
            let refused = (socket.response as? HTTPURLResponse)?.statusCode == 401
            if refused {
                status = .failed(.refused)
            } else if status == .connected {
                status = .failed(.lost)
            } else {
                status = .failed(.unreachable(wentSilent ? NoAnswer.silent : NoAnswer.reason(for: error)))
            }
            dropped()
            return !refused
        }
    }

    private func change(_ access: Access, of server: Server) {
        guard var changed = self.server, changed.id == server.id else { return }
        changed.access = access
        // Not used unless it is saved: the next launch would come with the one before.
        if onAccess(changed) { self.server = changed }
    }

    /// Hand in this phone's own key, in place of the token all phones shared. If the answer
    /// is lost, the token still works and the next connection does it again.
    private func enroll(with computer: String) async {
        guard let server, case .token = server.access, PhoneKey.publicKey(computer) != nil,
              let key = phoneKey() else { return }
        let reply = await request(["type": "enroll", "key": key.publicKey, "name": UIDevice.current.name])
        if reply.error == nil { change(.key(computer: computer, code: nil), of: server) }
    }

    private func giveUp(on socket: URLSessionWebSocketTask) {
        guard self.socket === socket else { return }
        wentSilent = true
        // `receive` ends with it, which reports it and reconnects.
        socket.cancel(with: .goingAway, reason: nil)
    }

    /// An open socket proves nothing: it stays open when the computer goes to sleep.
    private func pingSocket() async {
        guard let socket, let server else { return }
        let start = ContinuousClock.now
        let isLoading = !isListCurrent || (transcript != nil && !isTranscriptCurrent)
        let deadline = isLoading ? Self.loadingSeconds : Self.answerSeconds
        let answered = await withCheckedContinuation { continuation in
            let once = Once(continuation)
            socket.sendPing { once.resume($0 == nil) }
            Task {
                try? await Task.sleep(for: .seconds(deadline))
                once.resume(false)
            }
        }
        guard self.socket === socket else { return }
        if answered {
            machines.heard(from: server.id, after: Machines.milliseconds(since: start))
        } else {
            giveUp(on: socket)
        }
    }

    private func receive(_ message: ServerMessage) -> Bool {
        switch message {
        case .hello(let version, let uploadLimit, let key):
            guard version == Self.version else {
                status = .failed(.incompatible)
                return false
            }
            status = .connected
            self.uploadLimit = uploadLimit
            if let key { Task { await enroll(with: key) } }
            for session in outbox.keys { deliver(to: session) }
            if let server { machines.heard(from: server.id) }
            // Back after a drop: the Mac no longer knows what was open.
            if let session = transcript?.session { open(session) }
        case .sessions(let sessions):
            self.sessions = sessions
            isListCurrent = true
            // One opened as it started went by its host, and now has an ID of its own.
            for session in sessions {
                guard let host = session.host, host != session.id else { continue }
                if let draft = drafts.removeValue(forKey: host) { drafts[session.id] = draft }
                if let items = outbox.removeValue(forKey: host) { outbox[session.id, default: []] += items }
                if let files = attachments.removeValue(forKey: host) { attachments[session.id] = files }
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
        case .done(let tag, let error, let session, let file, let diff, let piece, let media):
            waiting.removeValue(forKey: tag)?.resume(returning: Reply(
                error: error.isEmpty ? nil : error,
                session: session?.isEmpty == false ? session : nil, file: file,
                patch: diff?.patch, cut: diff?.cut ?? false, piece: piece, media: media))
        default:
            if case .transcript(let session, _, _) = message, session == transcript?.session {
                isTranscriptCurrent = true
            } else if case .ended(let session, _) = message, session == transcript?.session {
                isTranscriptCurrent = true
            }
            transcript?.apply(message)
            settle()
        }
        return true
    }

    private func send(_ message: [String: Any]) {
        guard status == .connected, let socket else { return }
        Self.send(message, over: socket)
    }

    private static func send(_ message: [String: Any], over socket: URLSessionWebSocketTask) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        // A failed send also ends `receive`, which reports it and reconnects.
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }
}

/// Resumes a continuation the first time only: a ping's answer and its deadline race, and
/// closing the socket can report a ping twice.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func resume(_ value: Bool) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}

/// One connection's proof of who is at each end, up to where the computer is believed.
private struct Handshake {
    enum Step {
        case answer([String: String])
        case proven
        case failed
    }

    let key: PhoneKey
    let computer: String
    let code: String?
    private var expected: Data?

    init(key: PhoneKey, computer: String, code: String?) {
        (self.key, self.computer, self.code) = (key, computer, code)
    }

    @MainActor mutating func step(_ message: ServerMessage) -> Step {
        switch message {
        case .challenge(let nonce) where expected == nil:
            guard let answer = key.answer(
                to: nonce, of: computer, code: code, name: UIDevice.current.name) else { return .failed }
            expected = answer.expected
            return .answer(answer.message)
        case .welcome(let signature):
            guard let expected, PhoneKey.isSigned(expected, signature, by: computer) else { return .failed }
            return .proven
        default:
            return .failed
        }
    }
}
