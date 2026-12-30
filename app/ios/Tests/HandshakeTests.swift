import CryptoKit
import Foundation
import Network
import Testing
@testable import PcodeMobile

/// A Mac's side of `pcode mobile`, over a real socket, up to its first message.
final class FakeMac: @unchecked Sendable {
    let key: Curve25519.Signing.PrivateKey
    /// It takes connections and says nothing, as one that is asleep.
    var isMute = false
    /// Where it says it is.
    var addresses: [String] = []
    /// What signs in the Mac's name: `key`, or an impostor's.
    var signer: Curve25519.Signing.PrivateKey
    /// A pcode from before this was encrypted.
    var isOld = false
    /// Someone in between changes the first message after the handshake.
    var spoils = false
    /// It says that it answers pings, and whether it does. Its socket always answers its own,
    /// as a relay would for a Mac that is asleep.
    var saysItPings = false
    var saysReadSync = false
    var saysPinSync = false
    var saysReports = false
    var initialSessions: [[String: Any]] = []
    /// The conversation of whichever session is opened.
    var rows: [[String: Any]] = []
    var isWorking = false
    /// Sends the phone a message, once it is in.
    private(set) var push: ([String: Any]) -> Void = { _ in }
    var isAsleep = false
    /// What phones sent once they were in.
    private var asked: [String] = []
    var requests: [String] { lock.withLock { asked } }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeMac")
    private let lock = NSLock()
    private var kept: [[String: String]] = []

    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }
    /// The answers phones gave.
    var answers: [[String: String]] { lock.withLock { kept } }

    init(key: Curve25519.Signing.PrivateKey = .init()) throws {
        self.key = key
        signer = key
        let parameters = NWParameters.tcp
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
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
        if isMute { return }
        if isOld { return send(Data(#"{"type": "challenge", "nonce": "AAAA"}"#.utf8), over: connection, as: .text) }
        connection.receiveMessage { [self] data, _, _, _ in
            guard let data else { return }
            var shake = NoiseHandshake()
            shake.mixHash(data)
            _ = try? shake.open(Data())
            let own = Curve25519.KeyAgreement.PrivateKey(), publicPart = own.publicKey.rawRepresentation
            shake.mixHash(publicPart)
            guard (try? shake.mixKey(own, data)) != nil, let empty = try? shake.seal(Data()) else { return }
            send(publicPart + empty, over: connection)
            var (hearing, saying) = shake.split()
            func say(_ message: [String: Any]) {
                guard let text = try? JSONSerialization.data(withJSONObject: message),
                      let sealed = try? saying.seal(text) else { return }
                send(sealed, over: connection)
            }
            let signed = PhoneKey.statement("mac", in: shake.hash, publicKey)
            say(["type": "mac", "signature": (try? signer.signature(for: signed).base64EncodedString()) ?? ""])
            connection.receiveMessage { [self] data, _, _, _ in
                guard let data, let text = try? hearing.open(data),
                      let answer = try? JSONDecoder().decode([String: String].self, from: text) else { return }
                lock.withLock { kept.append(answer) }
                let hello: [String: Any] = [
                    "type": "hello", "version": Gateway.version, "pings": saysItPings,
                    "read_sync": saysReadSync, "pin_sync": saysPinSync,
                    "reports": saysReports, "addresses": addresses,
                ]
                var initial: [[String: Any]] = [["type": "welcome"], hello]
                if !initialSessions.isEmpty {
                    initial.append(["type": "sessions", "sessions": initialSessions])
                }
                for message in initial {
                    guard let text = try? JSONSerialization.data(withJSONObject: message),
                          var sealed = try? saying.seal(text) else { return }
                    if spoils, message["version"] != nil { sealed[0] ^= 1 }
                    send(sealed, over: connection)
                }
                push = { [self] message in
                    let text = try? JSONSerialization.data(withJSONObject: message)
                    queue.async {
                        if let text, let sealed = try? saying.seal(text) { self.send(sealed, over: connection) }
                    }
                }
                func listen() {
                    connection.receiveMessage { [self] data, _, _, _ in
                        guard let data, let text = try? hearing.open(data) else { return }
                        lock.withLock { self.asked.append(String(decoding: text, as: UTF8.self)) }
                        guard let object = try? JSONSerialization.jsonObject(with: text) as? [String: Any],
                              let type = object["type"] as? String else { return listen() }
                        let tag = object["tag"] as? String ?? ""
                        var replies: [[String: Any]] = []
                        if type == "ping" && !isAsleep || type == "upload" || type == "report" {
                            replies.append(["type": "done", "tag": tag, "error": ""])
                        } else if type == "open", let id = object["session"] as? String {
                            replies.append(["type": "transcript", "session": id, "rows": rows, "truncated": false])
                            replies.append(["type": "status", "session": id, "working": isWorking, "queued": []])
                        } else if type == "read", let id = object["session"] as? String {
                            let unread = object["unread"] as? Bool ?? false
                            let updated = lock.withLock { () -> [[String: Any]] in
                                initialSessions = initialSessions.map { row in
                                    guard row["id"] as? String == id else { return row }
                                    var next = row
                                    next["group"] = unread ? "unread" : "read"
                                    next["unseen"] = unread
                                    return next
                                }
                                return initialSessions
                            }
                            replies.append(["type": "sessions", "sessions": updated])
                            replies.append(["type": "done", "tag": tag, "error": ""])
                        } else if type == "pin", let id = object["session"] as? String {
                            let pinned = object["pinned"] as? Bool ?? false
                            let updated = lock.withLock { () -> [[String: Any]] in
                                initialSessions = initialSessions.map { row in
                                    guard row["id"] as? String == id else { return row }
                                    var next = row
                                    next["pinned"] = pinned
                                    return next
                                }
                                return initialSessions
                            }
                            replies.append(["type": "sessions", "sessions": updated])
                            replies.append(["type": "done", "tag": tag, "error": ""])
                        }
                        for reply in replies {
                            if let payload = try? JSONSerialization.data(withJSONObject: reply),
                               let sealed = try? saying.seal(payload) {
                                send(sealed, over: connection)
                            }
                        }
                        listen()
                    }
                }
                listen()
            }
        }
    }

    private func send(
        _ data: Data, over connection: NWConnection, as opcode: NWProtocolWebSocket.Opcode = .binary
    ) {
        let context = NWConnection.ContentContext(
            identifier: "message", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        connection.send(content: data, contentContext: context, completion: .idempotent)
    }
}

@MainActor
struct HandshakeTests {
    private func until(_ isDone: () -> Bool) async throws {
        // Long enough for a busy machine.
        for _ in 0..<1500 where !isDone() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func aCrashReportWaitsForAMacThatWantsItAndGoesOnce() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let reports = Reports(folder: folder), key = PhoneKey()
        reports.keep(Data(#"{"crash": 1}"#.utf8), kind: "crash")
        for (takes, expected) in [(false, 0), (true, 1), (true, 0)] {
            let mac = try FakeMac()
            defer { mac.stop() }
            mac.saysReports = takes
            mac.initialSessions = [["id": "s1", "title": "T", "project": "p", "model": "m",
                                    "state": "idle", "unseen": false, "updated": 100.0]]
            let address = try await mac.start()
            let server = try #require(Server(address: address, access: Access(computer: mac.publicKey, code: "c")))
            let gateway = Gateway(reports: reports, phoneKey: { key })
            defer { gateway.disconnect() }
            gateway.connect(to: server)
            try await until { gateway.status == .connected && (!takes || reports.pending().isEmpty) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(mac.requests.filter { $0.contains(#""report""#) }.count == expected)
            #expect(reports.pending().count == (takes ? 0 : 1))
        }
        #expect(reports.trail.lines.contains { $0.hasSuffix("connection up") })
    }

    @Test func aPhoneProvesItselfWithTheCodeOnceAndThenWithItsKey() async throws {
        let mac = try FakeMac(), key = PhoneKey()
        defer { mac.stop() }
        let address = try await mac.start()
        var server = try #require(Server(address: address, access: Access(computer: mac.publicKey, code: "c")))
        let gateway = Gateway(phoneKey: { key })
        gateway.onAccess = { server = $0; return true }
        gateway.connect(to: server)
        try await until { gateway.status == .connected }
        #expect(gateway.status == .connected)
        #expect(server.access == Access(computer: mac.publicKey))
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
        let access = Access(computer: mac.publicKey)
        let server = try #require(Server(address: try await mac.start(), access: access))
        let gateway = Gateway(phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { gateway.status == .failed(.refused) }
        #expect(gateway.status == .failed(.refused))
        gateway.disconnect()
    }

    @Test func whatWasChangedOnTheWayIsNotTaken() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.spoils = true
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = Gateway(phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { if case .failed(.unreachable) = gateway.status { true } else { false } }
        guard case .failed(.unreachable) = gateway.status else { return #expect(Bool(false), "\(gateway.status)") }
        gateway.disconnect()
    }

    @Test func aMacThatDoesNotEncryptNeedsAnUpdateAndLearnsNothing() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.isOld = true
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = Gateway(phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { gateway.status == .failed(.incompatible) }
        #expect(gateway.status == .failed(.incompatible) && mac.answers.isEmpty)
        gateway.disconnect()
    }

    private func connected(to mac: FakeMac) async throws -> (Gateway, Server) {
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let defaults = try #require(UserDefaults(suiteName: "test-\(UUID().uuidString)"))
        let gateway = Gateway(machines: Machines(defaults: defaults), answerSeconds: 1, phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { gateway.status == .connected }
        #expect(gateway.status == .connected)
        return (gateway, server)
    }

    @Test(arguments: [true, false]) func aMacThatIsThereAnswersAPing(saysItPings: Bool) async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.saysItPings = saysItPings
        let (gateway, server) = try await connected(to: mac)
        await gateway.ping(server)
        #expect(gateway.status == .connected && gateway.machines.latency[server.id] != nil)
        gateway.disconnect()
    }

    @Test func itSaysThatItAddsTextByItself() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let (gateway, _) = try await connected(to: mac)
        gateway.open("s")
        try await until { !mac.requests.isEmpty }
        #expect(mac.requests.first?.contains(#""appends":true"#) == true)
        gateway.disconnect()
    }

    @Test func readSyncUsesServerStateAndSendsMarkReadAndMarkUnread() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.saysReadSync = true
        // Keep the fake's encrypted message loop alive across the one-second watchdog ping.
        mac.saysItPings = true
        mac.initialSessions = [[
            "id": "s1", "title": "Synced", "project": "pcode", "model": "m",
            "state": "idle", "unseen": true, "updated": 100.0, "group": "unread", "mark": "2:complete",
        ]]
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Pre-populate legacy local seenTurns for the same mark: read_sync must trust the Mac instead.
        defaults.set(["s1": "2:complete"], forKey: "seenTurns")
        let gateway = Gateway(machines: Machines(defaults: defaults), answerSeconds: 1, defaults: defaults, phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { gateway.isListCurrent }
        #expect(gateway.syncsRead)
        let first = try #require(gateway.sessions.first)
        #expect(gateway.group(of: first) == .unread)

        // Mark Read optimistically updates immediately and sends read(unread: false) to the Mac.
        gateway.markRead(first)
        #expect(gateway.group(of: first) == .read)
        try await until { gateway.sessions.first?.group == "read" }
        #expect(mac.requests.contains {
            $0.contains(#""type":"read""#) && $0.contains(#""unread":false"#) && $0.contains(#""mark":"2:complete""#)
        })

        // Mark Unread sends read(unread: true) and moves it back to Unread on the same turn mark.
        let readSession = try #require(gateway.sessions.first)
        gateway.markUnread(readSession)
        #expect(gateway.group(of: readSession) == .unread)
        try await until { gateway.sessions.first?.group == "unread" }
        #expect(mac.requests.contains { $0.contains(#""type":"read""#) && $0.contains(#""unread":true"#) })

        // Keeping the session open marks it read once; a later Mac Mark as Unread on the same mark
        // must not be undone while the transcript stays open.
        gateway.open("s1")
        try await until { gateway.sessions.first?.group == "read" }
        try #require(gateway.sessions.first?.group == "read")
        let readCountAfterOpen = mac.requests.filter { $0.contains(#""type":"read""#) }.count
        #expect(readCountAfterOpen == 3)
        // Simulate Mac marking s1 unread again on the same mark ("2:complete") via another client.
        gateway.markUnread(try #require(gateway.sessions.first))
        try await until { gateway.sessions.first?.group == "unread" }
        try await Task.sleep(for: .seconds(Gateway.readDwell * 1.5))
        // Exactly one request (our markUnread); the open transcript did not fire a read(unread: false) back.
        #expect(mac.requests.filter { $0.contains(#""type":"read""#) }.count == readCountAfterOpen + 1)
        #expect(gateway.sessions.first?.group == "unread")
        gateway.disconnect()
    }

    @Test func pinSyncSendsPinAndUnpinAndPreservesUnreadState() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.saysReadSync = true
        mac.saysPinSync = true
        mac.initialSessions = [[
            "id": "s1", "title": "Pin me", "project": "pcode", "model": "m",
            "state": "idle", "unseen": true, "pinned": false, "updated": 100.0,
            "group": "unread", "mark": "2:complete",
        ]]
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = Gateway(machines: Machines(defaults: defaults), answerSeconds: 15, defaults: defaults, phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { gateway.isListCurrent }
        #expect(gateway.syncsPins)
        let first = try #require(gateway.sessions.first)
        #expect(gateway.group(of: first) == .unread && !gateway.isPinned(first))

        // Pinning moves an unread session to Pinned while preserving unread state.
        gateway.setPinned(true, for: first)
        #expect(gateway.group(of: first) == .pinned && gateway.isUnread(first))
        try await until { gateway.sessions.first?.pinned == true }
        #expect(mac.requests.contains { $0.contains(#""type":"pin""#) && $0.contains(#""pinned":true"#) })

        // Marking read while pinned keeps it in Pinned and clears unread.
        let pinnedUnread = try #require(gateway.sessions.first)
        gateway.markRead(pinnedUnread)
        #expect(gateway.group(of: pinnedUnread) == .pinned && !gateway.isUnread(pinnedUnread))
        try await until { gateway.sessions.first?.group == "read" }

        // Unpinning moves the read session back to Read.
        let pinnedRead = try #require(gateway.sessions.first)
        gateway.setPinned(false, for: pinnedRead)
        #expect(gateway.group(of: pinnedRead) == .read && !gateway.isPinned(pinnedRead))
        try await until { gateway.sessions.first?.pinned == false }
        #expect(mac.requests.contains { $0.contains(#""type":"pin""#) && $0.contains(#""pinned":false"#) })
        gateway.disconnect()
    }

    @Test func aMacIsNotThereBecauseARelayAnswersForIt() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        (mac.saysItPings, mac.isAsleep) = (true, true)
        let (gateway, server) = try await connected(to: mac)
        await gateway.ping(server)
        #expect(gateway.machines.latency[server.id] == nil)
        try await until { gateway.status != .connected }
        #expect(gateway.status == .failed(.lost))
        gateway.disconnect()
    }

    /// One computer, directly and through what looks like a relay. Nil for a way that is shut.
    private func ways(direct: FakeMac?, relay: FakeMac) async throws -> Server {
        let direct = try await direct?.start() ?? "ws://127.0.0.1:9"
        let through = try await relay.start() + "/phone/key"
        return try #require(Server(
            address: through, others: [direct], access: Access(computer: relay.publicKey, code: "c")))
    }

    private func gateway(answerSeconds: Double = 5, headStart: Double = Dialer.headStart) throws -> Gateway {
        let defaults = try #require(UserDefaults(suiteName: "test-\(UUID().uuidString)"))
        return Gateway(machines: Machines(defaults: defaults), answerSeconds: answerSeconds, headStart: headStart, phoneKey: { PhoneKey() })
    }

    @Test func theDirectWayIsTakenWhileItWorks() async throws {
        let relay = try FakeMac(), direct = try FakeMac(key: relay.key)
        defer { relay.stop(); direct.stop() }
        let server = try await ways(direct: direct, relay: relay)
        #expect(server.addresses.map(Server.isRelay) == [false, true])
        let gateway = try gateway(answerSeconds: 30, headStart: 60)
        gateway.connect(to: server)
        try await until { gateway.status == .connected }
        #expect(gateway.status == .connected && !gateway.isRelayed && relay.answers.isEmpty)
        gateway.disconnect()
    }

    @Test func aRelayIsTakenWithoutALongWaitWhenTheDirectWayIsShutOrSilent() async throws {
        for isShut in [true, false] {
            let relay = try FakeMac(), silent = try FakeMac(key: relay.key)
            defer { relay.stop(); silent.stop() }
            silent.isMute = true
            let server = try await ways(direct: isShut ? nil : silent, relay: relay)
            // Shut, the direct way uses up none of its head start.
            let gateway = try gateway(answerSeconds: 60, headStart: isShut ? 3600 : 1.5)
            gateway.connect(to: server)
            try await until { gateway.status == .connected }
            #expect(gateway.status == .connected && gateway.isRelayed)
            #expect(relay.answers.first?["code"] != nil)
            gateway.disconnect()
            #expect(!gateway.isRelayed)
        }
    }

    @Test func aComputerNowhereToBeFoundIsNotBlamedOnTailscaleWhenItHasARelay() async throws {
        let server = try #require(Server(
            address: "ws://127.0.0.1:9", others: ["ws://127.0.0.1:9/phone/key"], access: Access(computer: "k")))
        let gateway = try gateway()
        gateway.connect(to: server)
        try await until { gateway.status == .failed(.unreachable(NoAnswer.absent)) }
        #expect(gateway.status == .failed(.unreachable(NoAnswer.absent)))
        gateway.disconnect()
    }

    @Test func itLearnsWhereTheComputerIs() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.addresses = ["ws://mac.example.ts.net:8790", "wss://relay.example.com/phone/key", "nonsense"]
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = try gateway()
        var kept: Server?
        gateway.onAccess = { kept = $0; return true }
        gateway.connect(to: server)
        try await until { kept != nil }
        #expect(kept?.addresses.map(\.absoluteString) == [server.url.absoluteString] + mac.addresses.dropLast())
        #expect(kept?.id == server.id && gateway.status == .connected)
        gateway.disconnect()
    }

    @Test func aStrangerAtOneOfItsAddressesIsNotTheEndOfIt() async throws {
        // At the direct address is another computer, and the relay is away for a moment.
        let stranger = try FakeMac(), relay = try FakeMac()
        defer { stranger.stop(); relay.stop() }
        let direct = try await stranger.start()
        let server = try #require(Server(
            address: direct, others: ["ws://127.0.0.1:9/phone/key"], access: Access(computer: relay.publicKey)))
        let gateway = try gateway()
        gateway.connect(to: server)
        try await until { gateway.status == .failed(.unreachable(NoAnswer.absent)) }
        #expect(gateway.status == .failed(.unreachable(NoAnswer.absent)) && stranger.answers.isEmpty)
        // With the relay back, it gets through.
        let whole = try #require(Server(
            address: direct, others: [try await relay.start() + "/phone/key"], access: server.access))
        gateway.connect(to: whole)
        try await until { gateway.status == .connected }
        #expect(gateway.status == .connected && gateway.isRelayed)
        gateway.disconnect()
    }

    @Test func aDirectWayThatGoesSilentIsLeftForTheRelay() async throws {
        let relay = try FakeMac(), direct = try FakeMac(key: relay.key)
        defer { relay.stop(); direct.stop() }
        (direct.saysItPings, direct.isAsleep, relay.saysItPings) = (true, true, true)
        let gateway = try gateway(answerSeconds: 3, headStart: 60)
        gateway.connect(to: try await ways(direct: direct, relay: relay))
        try await until { gateway.status == .connected }
        #expect(!gateway.isRelayed)
        try await until { gateway.isRelayed && gateway.status == .connected }
        #expect(gateway.isRelayed && gateway.status == .connected && direct.answers.count == 1)
        gateway.disconnect()
    }
}
