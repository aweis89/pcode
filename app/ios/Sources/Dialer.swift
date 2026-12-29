import Foundation

/// Opens a connection to a computer over whichever of its addresses works: the direct one if
/// it does, and a relay without a long wait if not.
@MainActor
final class Dialer {
    struct Connection {
        let socket: URLSessionWebSocketTask
        let channel: SecureChannel
        let address: URL
    }

    /// Nothing answered, at any address. `isSilent` when one said nothing at all.
    struct Unreachable: Error {
        let error: Error
        let isSilent: Bool
    }

    private enum Outcome {
        case opened(Connection)
        case failed(Error, isSilent: Bool)
        /// The address before had its head start.
        case waited
    }

    /// How long an address has before the next one is tried as well.
    static let headStart = 1.5

    private let server: Server
    private let key: PhoneKey
    private let name: String
    /// How long one address may take.
    private let limit: Double
    private let headStart: Double
    private let relayFirst: Bool
    private var sockets: [URLSessionWebSocketTask] = []

    init(to server: Server, as key: PhoneKey, name: String, limit: Double, headStart: Double, relayFirst: Bool = false) {
        (self.server, self.key, self.name) = (server, key, name)
        (self.limit, self.headStart, self.relayFirst) = (limit, headStart, relayFirst)
    }

    /// End every try, and with it `open`.
    func cancel() {
        for socket in sockets { socket.cancel(with: .goingAway, reason: nil) }
        sockets = []
    }

    /// The first that opens. Throws `SecureChannel.Refusal` when the computer won't have this
    /// phone, or something else is at every address, else `Unreachable`: at one of several
    /// addresses a stranger says nothing about the computer.
    func open() async throws -> Connection {
        let addresses = relayFirst ? server.addresses.reversed() : server.addresses
        var left = addresses[...]
        var strangers = 0
        var opened: Connection?
        var refusal: SecureChannel.Refusal?
        var failure = Unreachable(error: URLError(.cannotConnectToHost), isSilent: false)
        await withTaskGroup(of: Outcome.self) { group in
            var running = 0, wantsNext = true
            while wantsNext || running > 0 {
                if wantsNext, let address = left.popFirst() {
                    running += 1
                    let socket = URLSession.shared.webSocketTask(with: address)
                    // A long conversation arrives as one message; the default limit is 1 MB.
                    socket.maximumMessageSize = 64 * 1024 * 1024
                    sockets.append(socket)
                    group.addTask { await self.dial(address, over: socket) }
                    if !left.isEmpty {
                        group.addTask {
                            try? await Task.sleep(for: .seconds(self.headStart))
                            return .waited
                        }
                    }
                }
                wantsNext = false
                guard running > 0, let outcome = await group.next(), !Task.isCancelled else { break }
                switch outcome {
                case .opened(let connection):
                    opened = connection
                    running = 0
                case .failed(let error, let isSilent):
                    running -= 1
                    if let refused = error as? SecureChannel.Refusal {
                        strangers += 1
                        if refused == .refused || strangers == addresses.count { refusal = refused }
                        if refused == .refused { running = 0 }
                    }
                    // What the last one says counts: it had the best chance.
                    failure = Unreachable(error: error, isSilent: isSilent)
                    wantsNext = refusal == nil
                case .waited:
                    wantsNext = true
                }
            }
            group.cancelAll()
            for socket in sockets where socket !== opened?.socket { socket.cancel(with: .goingAway, reason: nil) }
        }
        if let opened {
            guard !Task.isCancelled else {
                opened.socket.cancel(with: .goingAway, reason: nil)
                throw CancellationError()
            }
            return opened
        }
        throw refusal ?? failure
    }

    private func dial(_ address: URL, over socket: URLSessionWebSocketTask) async -> Outcome {
        var isSilent = false
        // A computer that is asleep doesn't refuse, and the system would wait a minute.
        let giveUp = Task {
            try await Task.sleep(for: .seconds(limit))
            isSilent = true
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { giveUp.cancel() }
        socket.resume()
        do {
            let channel = try await SecureChannel.open(over: socket, as: key, to: server.access, name: name)
            return .opened(Connection(socket: socket, channel: channel, address: address))
        } catch {
            if (socket.response as? HTTPURLResponse)?.statusCode == 401 {
                return .failed(SecureChannel.Refusal.stranger, isSilent: false)
            }
            return .failed(error, isSilent: isSilent)
        }
    }
}
