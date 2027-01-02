import Foundation
import Testing

@testable import PcodeMobile

/// A prompt from Siri, with no screen up.
@MainActor struct PhonePromptsTests {
    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "test-\(UUID().uuidString)"))
    }

    private func gateway(_ defaults: UserDefaults) -> Gateway {
        Gateway(machines: Machines(defaults: defaults), answerSeconds: 1, defaults: defaults, phoneKey: { PhoneKey() })
    }

    private func request(_ type: String, to mac: FakeMac) async throws -> [String: Any] {
        for _ in 0..<250 {
            for text in mac.requests {
                let found = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                if let found, found["type"] as? String == type { return found }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    private let launch = Launch(source: .new(Project(path: "/p/app", name: "app")), text: "Fix the login")

    @Test func aPromptConnectsAndWaitsForTheSession() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = gateway(try defaults())
        defer { gateway.disconnect() }

        async let outcome = gateway.start(launch, on: server, within: 10)
        let sent = try await request("start", to: mac)
        #expect(sent["project"] as? String == "/p/app")
        #expect(sent["text"] as? String == "Fix the login")
        mac.push(["type": "done", "tag": sent["tag"] ?? "", "error": "", "session": "s1"])
        #expect(await outcome == .started)
        #expect(gateway.launches.isEmpty)
    }

    @Test func whatTheMacRefusesIsSaidAndKept() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = gateway(try defaults())
        defer { gateway.disconnect() }

        async let outcome = gateway.start(launch, on: server, within: 10)
        let sent = try await request("start", to: mac)
        mac.push(["type": "done", "tag": sent["tag"] ?? "", "error": "No such project."])
        #expect(await outcome == .failed("No such project."))
        #expect(gateway.launches.map(\.text) == ["Fix the login"])
    }

    @Test func aPromptIsKeptWhenTheMacIsAway() async throws {
        let server = try #require(Server(address: "ws://127.0.0.1:1", access: Access(computer: "nobody")))
        let defaults = try defaults()
        let first = gateway(defaults)
        let outcome = await first.start(launch, on: server, within: 1)
        #expect(outcome == .failed("Not connected to your Mac."))
        #expect(first.launchesHere.map(\.text) == ["Fix the login"])
        first.disconnect()

        // iOS ended the app before anyone opened it.
        let next = gateway(defaults)
        let kept = try #require(next.launches.first)
        #expect(kept.text == "Fix the login" && kept.server == server.id)
        #expect(next.opening(of: kept.id)?.text == "Fix the login")
        next.discard(kept)
        #expect(gateway(defaults).launches.isEmpty)
    }

    @Test func aPromptNeverGoesToAnotherMacPickedMeanwhile() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let away = try #require(Server(address: "ws://127.0.0.1:1", access: Access(computer: "nobody")))
        let other = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = gateway(try defaults())
        defer { gateway.disconnect() }

        async let outcome = gateway.start(launch, on: away, within: 20)
        try await Task.sleep(for: .milliseconds(200))
        gateway.connect(to: other)
        #expect(await outcome == .failed("Pcode switched to another computer."))
        for _ in 0..<250 where gateway.status != .connected { try await Task.sleep(for: .milliseconds(20)) }
        #expect(gateway.status == .connected)
        #expect(!mac.requests.contains { $0.contains("Fix the login") })
        #expect(gateway.launches.map(\.server) == [away.id])
    }

    @Test func projectsAreKnownWithoutAConnection() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let defaults = try defaults()
        let first = gateway(defaults)
        var changes = 0
        first.onProjects = { changes += 1 }
        #expect(first.knownProjects(of: server).isEmpty)
        first.connect(to: server)
        for _ in 0..<250 where first.status != .connected { try await Task.sleep(for: .milliseconds(20)) }
        let (app, docs) = (Project(path: "/p/app", name: "app"), Project(path: "/p/docs", name: "docs"))
        first.receive(.projects([app, docs]))
        // Another order, as one of them was used, is nothing new to Siri.
        first.receive(.projects([docs, app]))
        first.disconnect()
        #expect(changes == 1)
        #expect(gateway(defaults).knownProjects(of: server) == [docs, app])
    }

    @Test func aProjectIsOnlyTheOneOnItsOwnMac() throws {
        let one = try #require(Server(address: "ws://127.0.0.1:1", access: Access(computer: "one")))
        let other = try #require(Server(address: "ws://127.0.0.1:2", access: Access(computer: "other")))
        let entity = AppPromptBackend.entity(Project(path: "/p/a:b", name: "a:b"), on: one)
        #expect(AppPromptBackend.path(of: entity.id, on: one) == "/p/a:b")
        #expect(AppPromptBackend.path(of: entity.id, on: other) == nil)
    }

    @Test func aMessageGoesToTheOpenSessionAndLeavesItsDraft() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.initialSessions = [[
            "id": "s1", "title": "Retry tests", "project": "app", "model": "", "state": "idle", "unseen": false,
            "updated": 1,
        ]]
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = gateway(try defaults())
        defer { gateway.disconnect() }
        gateway.show("s1")
        gateway.drafts["s1"] = "half a thought"

        async let outcome = gateway.send("Also the flaky one", to: "s1", on: server, within: 10)
        let sent = try await request("send", to: mac)
        #expect(sent["session"] as? String == "s1" && sent["text"] as? String == "Also the flaky one")
        mac.push(["type": "done", "tag": sent["tag"] ?? "", "error": ""])
        #expect(await outcome == .sent)
        #expect(gateway.drafts["s1"] == "half a thought")
        #expect(gateway.title(of: "s1") == "Retry tests")
    }

    @Test func aMessageThatCannotGoIsNotLeftToGoLater() async throws {
        let server = try #require(Server(address: "ws://127.0.0.1:1", access: Access(computer: "nobody")))
        let gateway = gateway(try defaults())
        defer { gateway.disconnect() }
        gateway.show("s1")
        #expect(await gateway.send("Hello", to: "s1", on: server, within: 1) == .unreachable)
        #expect(gateway.outgoing(to: "s1").isEmpty)
    }

    @Test func aMessageNobodyConfirmedIsNotCalledUnsent() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.initialSessions = [[
            "id": "s1", "title": "Retry tests", "project": "app", "model": "", "state": "idle", "unseen": false,
            "updated": 1,
        ]]
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let gateway = gateway(try defaults())
        defer { gateway.disconnect() }
        gateway.connect(to: server)
        for _ in 0..<500 where !gateway.isListCurrent { try await Task.sleep(for: .milliseconds(20)) }
        gateway.show("s1")
        #expect(await gateway.send("Go on", to: "s1", on: server, within: 2) == .sending)
    }

    @Test func whatIsKeptForAMacGoesWithIt() async throws {
        let server = try #require(Server(address: "ws://127.0.0.1:1", access: Access(computer: "nobody")))
        let defaults = try defaults()
        let first = gateway(defaults)
        _ = await first.start(launch, on: server, within: 1)
        first.disconnect()
        first.forgetKept(for: server.id)
        #expect(first.launches.isEmpty && first.outbox.values.joined().isEmpty)
        #expect(gateway(defaults).launches.isEmpty)
    }
}
