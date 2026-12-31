import Foundation
import Network

/// A JSON WebSocket to Chrome's debugging port or the session host's relay, both on loopback.
///
/// Network.framework rather than URLSession: App Transport Security doesn't apply to it, and
/// `noDelay` keeps a mouse move from waiting on the one before it.
final class LiveBrowserSocket: @unchecked Sendable {
    typealias Message = [String: Any]

    /// Everything below runs here, `onMessage` and replies included.
    let queue: DispatchQueue
    private let connection: NWConnection
    private var nextID = 0
    private var waiting: [Int: (Message?) -> Void] = [:]
    private var closed = false
    private let onMessage: (Message) -> Void
    private let onClose: () -> Void

    init(url: URL, label: String, onMessage: @escaping (Message) -> Void, onClose: @escaping () -> Void) {
        queue = DispatchQueue(label: "pcode.live-browser.\(label)", qos: .userInteractive)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let socket = NWProtocolWebSocket.Options()
        socket.maximumMessageSize = 0  // Frames run to megabytes.
        socket.autoReplyPing = true  // Or the relay takes this end for dead after 20 s.
        parameters.defaultProtocolStack.applicationProtocols.insert(socket, at: 0)
        connection = NWConnection(to: .url(url), using: parameters)
        self.onMessage = onMessage
        self.onClose = onClose
    }

    func open() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .waiting: self?.finish()  // Loopback: a refusal won't fix itself.
            case .cancelled: self?.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func close() { connection.cancel() }

    /// Sends a debugging command, to one of the page's frames if it names a `session`. `reply` gets its result, or nil when it failed.
    func call(_ method: String, _ params: Message = [:], session: String? = nil, reply: ((Message?) -> Void)? = nil) {
        queue.async { [self] in
            nextID += 1
            if let reply {
                if closed { return reply(nil) }
                waiting[nextID] = reply
            }
            var command: Message = ["id": nextID, "method": method, "params": params]
            command["sessionId"] = session
            write(command)
        }
    }

    /// Sends a message that isn't a debugging command.
    func send(_ message: Message) {
        queue.async { [self] in write(message) }
    }

    private func write(_ message: Message) {
        guard !closed, let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        let context = NWConnection.ContentContext(
            identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, !closed else { return }
            let closing = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata)?.opcode == .close
            guard error == nil, !closing else {
                finish()
                return
            }
            if let data, let message = (try? JSONSerialization.jsonObject(with: data)) as? Message {
                if message["method"] == nil, let id = message["id"] as? Int, let reply = waiting.removeValue(forKey: id) {
                    reply(message["result"] as? Message)
                } else {
                    onMessage(message)
                }
            }
            receive()
        }
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        let unanswered = waiting.values
        waiting = [:]
        unanswered.forEach { $0(nil) }
        connection.cancel()
        onClose()
    }
}
