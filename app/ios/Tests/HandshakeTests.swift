import CryptoKit
import Foundation
import Network
import Testing
@testable import PcodeMobile

/// A Mac's side of `pcode mobile`, over a real socket, up to its first message.
private final class FakeMac: @unchecked Sendable {
    let key = Curve25519.Signing.PrivateKey()
    /// What signs in the Mac's name: `key`, or an impostor's.
    var signer: Curve25519.Signing.PrivateKey
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeMac")
    private let lock = NSLock()
    private var kept: [[String: String]] = []

    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }
    /// The answers phones gave.
    var answers: [[String: String]] { lock.withLock { kept } }

    init() throws {
        signer = key
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters, on: .any)
    }

    func start() async throws -> String {
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
        for _ in 0..<200 where (listener.port?.rawValue ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        return "ws://127.0.0.1:\(try #require(listener.port).rawValue)"
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        let nonce = PhoneKey.nonce()
        send(["type": "challenge", "nonce": nonce], over: connection)
        connection.receiveMessage { [self] data, _, _, _ in
            guard let data, let answer = try? JSONDecoder().decode([String: String].self, from: data) else { return }
            lock.withLock { kept.append(answer) }
            let parts = ["pcode mobile mac 1", publicKey, answer["key"] ?? "", nonce, answer["nonce"] ?? ""]
            let signature = try? signer.signature(for: Data(parts.joined(separator: "\n").utf8))
            send(["type": "welcome", "signature": signature?.base64EncodedString() ?? ""], over: connection)
            send(["type": "hello", "version": Gateway.version], over: connection)
        }
    }

    private func send(_ message: [String: Any], over connection: NWConnection) {
        let context = NWConnection.ContentContext(
            identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(
            content: try? JSONSerialization.data(withJSONObject: message), contentContext: context,
            completion: .idempotent)
    }
}

@MainActor
struct HandshakeTests {
    private func until(_ isDone: () -> Bool) async throws {
        for _ in 0..<500 where !isDone() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func aPhoneProvesItselfWithTheCodeOnceAndThenWithItsKey() async throws {
        let mac = try FakeMac(), key = PhoneKey()
        defer { mac.stop() }
        let address = try await mac.start()
        var server = try #require(Server(address: address, access: .key(computer: mac.publicKey, code: "c")))
        let gateway = Gateway(phoneKey: { key })
        gateway.onAccess = { server = $0; return true }
        gateway.connect(to: server)
        try await until { gateway.status == .connected }
        #expect(gateway.status == .connected)
        #expect(server.access == .key(computer: mac.publicKey, code: nil))
        gateway.connect(to: server)
        try await until { mac.answers.count == 2 && gateway.status == .connected }
        #expect(gateway.status == .connected)
        #expect(mac.answers.map { $0["code"] != nil } == [true, false])
        #expect(mac.answers.allSatisfy { $0["key"] == key.publicKey })
        gateway.disconnect()
    }

    @Test func anImpostorIsNotBelieved() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.signer = .init()
        let access = Access.key(computer: mac.publicKey, code: nil)
        let server = try #require(Server(address: try await mac.start(), access: access))
        let gateway = Gateway(phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { gateway.status == .failed(.refused) }
        #expect(gateway.status == .failed(.refused))
        gateway.disconnect()
    }
}
