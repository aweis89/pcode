import Foundation
import SwiftUI
import Testing

@testable import PcodeMobile

/// As the list shows it: the same screen while the session gets its own name.
private struct LaunchedScreen: View {
    let id: String
    @Environment(Gateway.self) private var gateway
    var body: some View { TranscriptView(session: gateway.name(of: id)).id(id) }
}

@MainActor struct LaunchTests {
    private func gateway() throws -> Gateway {
        let suite = "test-\(UUID().uuidString)"
        let gateway = Gateway(defaults: try #require(UserDefaults(suiteName: suite)))
        gateway.receive(.hello(version: Gateway.version, fork: true))
        return gateway
    }

    private func row(_ id: String, _ kind: String, _ text: String, turn: String? = nil) -> Row {
        var row = Row(id: id, kind: kind, text: text)
        row.turn = turn
        return row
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

    private func connected(to mac: FakeMac) async throws -> Gateway {
        mac.saysItPings = true
        let server = try #require(Server(address: try await mac.start(), access: Access(computer: mac.publicKey)))
        let suite = "test-\(UUID().uuidString)"
        let gateway = Gateway(defaults: try #require(UserDefaults(suiteName: suite)), phoneKey: { PhoneKey() })
        gateway.connect(to: server)
        try await until { gateway.status == .connected }
        return gateway
    }

    private func until(_ isDone: () -> Bool) async throws {
        for _ in 0..<250 where !isDone() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(isDone())
    }

    private let launch = Launch(source: .new(Project(path: "/p", name: "p")), text: "Fix the login")

    /// What left the app on "Loading conversation" for good: SwiftUI said that the screen had gone
    /// while it was still there, and the conversation was closed under it.
    @Test func aScreenSaidToBeGoneStillGetsTheConversation() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        mac.rows = [["id": "r0", "kind": "prompt", "text": "Fix the login"]]
        let gateway = try await connected(to: mac)
        defer { gateway.disconnect() }
        gateway.launch(launch)
        gateway.show(launch.id)

        let suite = "launch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = UIHostingController(rootView: NavigationStack { LaunchedScreen(id: launch.id) }
            .environment(gateway)
            .environment(ServerStore(defaults: defaults, keychain: Keychain(service: suite))))
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(50))
        window.rootViewController = UIViewController()
        try await Task.sleep(for: .milliseconds(100))
        window.rootViewController = host

        let asked = try await request("start", to: mac)
        mac.push(["type": "done", "tag": try #require(asked["tag"]), "error": "", "session": "host"])
        #expect(try await request("open", to: mac)["session"] as? String == "host")
        try await until { gateway.trail.lines.contains { $0.contains(" shown host") } }
        #expect(gateway.transcript?.rows.map(\.text) == ["Fix the login"])
        gateway.show(nil)
        #expect(gateway.transcript == nil)
    }

    @Test func aConversationReadBeforeShowsAtOnceUnlessItWentOn() throws {
        let gateway = try gateway()
        func list(_ mark: String, state: String = "idle") -> ServerMessage {
            .sessions([Session(
                id: "s", title: "S", project: "p", model: "", state: state, unseen: false, updated: 1,
                host: nil, group: "read", mark: mark)])
        }
        gateway.receive(list("1"))
        gateway.show("s")
        #expect(gateway.transcript?.isLoaded == false)
        gateway.receive(.transcript(session: "s", rows: [row("1", "answer", "A")], truncated: false))
        gateway.receive(.status(session: "s", working: false, queued: ["Gone by then"]))
        gateway.show(nil)

        gateway.receive(list("1", state: "working"))
        gateway.show("s")
        #expect(gateway.transcript?.rows.map(\.text) == ["A"] && !gateway.isTranscriptCurrent)
        #expect(gateway.transcript?.isWorking == true && gateway.transcript?.queued == [])
        // The Mac has the last word.
        gateway.receive(.transcript(session: "s", rows: [row("1", "answer", "B")], truncated: false))
        #expect(gateway.transcript?.rows.map(\.text) == ["B"] && gateway.isTranscriptCurrent)
        gateway.show(nil)

        gateway.receive(list("2"))
        gateway.show("s")
        #expect(gateway.transcript?.isLoaded == false)
        // Nothing of one computer is shown for another.
        gateway.forget()
        gateway.receive(list("1"))
        gateway.show("s")
        #expect(gateway.transcript?.isLoaded == false)
    }

    /// Left before the Mac had shown its message, and opened again from the list.
    @Test func aStartedSessionOpensOnItsMessage() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let gateway = try await connected(to: mac)
        defer { gateway.disconnect() }
        gateway.launch(launch)
        gateway.show(launch.id)
        gateway.show(nil)
        let asked = try await request("start", to: mac)
        mac.push(["type": "done", "tag": try #require(asked["tag"]), "error": "", "session": "host"])
        try await until { gateway.launches.isEmpty }
        gateway.show("host")
        #expect(gateway.transcript?.session == "host" && gateway.transcript?.isLoaded == true)
        #expect(gateway.opening(of: "host")?.text == "Fix the login")
        #expect(try await request("open", to: mac)["session"] as? String == "host")
    }

    @Test func theConversationOfANewSessionIsThereAtOnceAndBecomesItsOwn() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let gateway = try await connected(to: mac)
        defer { gateway.disconnect() }
        gateway.launch(launch)
        gateway.open(launch.id)
        #expect(gateway.transcript?.isLoaded == true && gateway.transcript?.isWorking == true)
        #expect(gateway.opening(of: launch.id)?.text == "Fix the login")
        #expect(gateway.launchesHere.map(\.id) == [launch.id])

        // It is under way, so it isn't started again beside itself.
        gateway.launch(Launch(source: launch.source, text: "Again"), replacing: launch.id)
        #expect(gateway.launches.map(\.id) == [launch.id])

        // One written meanwhile waits for the session.
        gateway.drafts[launch.id] = "And the logout"
        gateway.sendDraft(to: launch.id)
        gateway.drafts[launch.id] = "Half a"
        let asked = try await request("start", to: mac)
        #expect(asked["text"] as? String == "Fix the login" && asked["project"] as? String == "/p")
        #expect(!mac.requests.contains { $0.contains(#""type":"send""#) || $0.contains(#""type":"open""#) })

        mac.push(["type": "done", "tag": try #require(asked["tag"]), "error": "", "session": "host"])
        try await until { gateway.launches.isEmpty }
        #expect(gateway.name(of: launch.id) == "host" && gateway.drafts["host"] == "Half a")
        #expect(try await request("open", to: mac)["session"] as? String == "host")
        let sent = try await request("send", to: mac)
        #expect(sent["session"] as? String == "host" && sent["text"] as? String == "And the logout")
        try await until { gateway.transcript?.preview == nil }
        #expect(gateway.transcript?.session == "host")

        // The Mac's copy waiting for the session doesn't take its place; the prompt does.
        gateway.receive(.status(session: "host", working: true, queued: ["Fix the login"]))
        #expect(gateway.opening(of: "host") != nil)
        gateway.receive(.rows(session: "host", rows: [row("r0", "prompt", "Fix the login")]))
        #expect(gateway.opening(of: "host") == nil)
        // By a screen that still knows it as it began.
        gateway.close(launch.id)
        #expect(gateway.transcript == nil)
    }

    /// The message box names it at once, not seconds later.
    @Test func aNewSessionShowsTheModelOfItsSheetUntilTheMacSays() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let gateway = try await connected(to: mac)
        defer { gateway.disconnect() }
        let usual = Launch(
            source: launch.source, text: "Fix the login",
            options: StartOptions(model: "claude:opus", effort: "high", context: nil))
        gateway.launch(usual)
        gateway.open(usual.id)
        #expect(gateway.transcript?.choice == ModelChoice(model: "claude:opus", effort: "high"))
        let asked = try await request("start", to: mac)
        // Still the project's own to decide.
        #expect(asked["model"] as? String == "" && asked["effort"] as? String == "")

        mac.push(["type": "done", "tag": try #require(asked["tag"]), "error": "", "session": "host"])
        try await until { gateway.transcript?.session == "host" && gateway.transcript?.preview == nil }
        #expect(gateway.transcript?.choice == ModelChoice(model: "claude:opus", effort: "high"))
        gateway.receive(.model(session: "host", choice: ModelChoice(model: "auto")))
        #expect(gateway.transcript?.choice == ModelChoice(model: "auto"))

        // Opened again while its first message is still this device's own.
        gateway.receive(.transcript(session: "host", rows: [], truncated: false))
        gateway.show(nil)
        #expect(gateway.opening(of: "host") != nil)
        gateway.show("host")
        #expect(gateway.transcript?.choice == ModelChoice(model: "auto"))
    }

    @Test func aLaunchNamesOnlyAModelItKnows() {
        var launch = launch
        #expect(Transcript(of: launch).choice == nil)
        launch.choice = ModelChoice(model: "claude:haiku")
        #expect(Transcript(of: launch).choice == launch.choice)
        launch.choice = ModelChoice(effort: "low")
        launch.options = StartOptions(model: "claude:opus", effort: "high", context: nil)
        #expect(Transcript(of: launch).choice == ModelChoice(model: "claude:opus", effort: "low"))

        func fork(isExact: Bool, to model: String) -> ModelChoice? {
            let target = ForkTarget(
                session: "s", title: "S", turn: nil, excerpt: nil, choice: ModelChoice(model: "claude:opus"),
                isWorking: false, hasUncommittedChanges: false, isChoiceExact: isExact)
            return Transcript(of: Launch(source: .fork(target, rows: []), choice: ModelChoice(model: model))).choice
        }
        #expect(fork(isExact: true, to: "claude:opus") == ModelChoice(model: "claude:opus"))
        // It may be on Auto, which the list doesn't say.
        #expect(fork(isExact: false, to: "claude:opus") == nil)
        #expect(fork(isExact: false, to: "claude:haiku") == ModelChoice(model: "claude:haiku"))
    }

    @Test func aFailedFirstMessageIsNotTakenForAnOlderPrompt() {
        var transcript = Transcript(session: "s")
        transcript.apply(.transcript(session: "s", rows: [row("1", "prompt", "continue")], truncated: false))
        var item = Outgoing(text: "continue", files: [], server: nil, opens: true)
        (item.message, item.shownBefore) = ("continue", 0)
        #expect(item.isShown(in: transcript))
        item.state = .failed("No such model.")
        #expect(!item.isShown(in: transcript))
    }

    @Test func oneThatFailsKeepsItsMessageToTryAgainOrChange() async throws {
        let mac = try FakeMac()
        defer { mac.stop() }
        let gateway = try await connected(to: mac)
        defer { gateway.disconnect() }
        gateway.launch(launch)
        gateway.open(launch.id)
        let asked = try await request("start", to: mac)
        mac.push(["type": "done", "tag": try #require(asked["tag"]), "error": "No such model.", "session": ""])
        try await until { gateway.launches.first?.problem != nil }
        #expect(gateway.opening(of: launch.id)?.state == .failed("No such model."))
        #expect(gateway.transcript?.isWorking == false)

        gateway.relaunch(launch.id)
        #expect(gateway.launches.first?.problem == nil && gateway.transcript?.isWorking == true)
        try await until { mac.requests.count { $0.contains(#""type":"start""#) } == 2 }
        let again = try #require(mac.requests.last { $0.contains(#""type":"start""#) })
        let tag = try #require((JSONSerialization.jsonObject(with: Data(again.utf8)) as? [String: Any])?["tag"])
        mac.push(["type": "done", "tag": tag, "error": "No such model.", "session": ""])
        try await until { gateway.launches.first?.problem != nil }

        gateway.drafts[launch.id] = "For later"
        let changed = Launch(source: launch.source, text: "Fix the login page")
        gateway.launch(changed, replacing: launch.id)
        #expect(gateway.launches.map(\.id) == [changed.id])
        #expect(gateway.outgoing(to: changed.id).map(\.text) == ["Fix the login page"])
        #expect(gateway.drafts[changed.id] == "For later")
    }

    @Test func aForksNoteIsNoWorkWhileItsMessageWaits() {
        let rows = [row("1", "prompt", "a"), row("2", "answer", "A"), row("3", "note", "Forked from S")]
        let items = TranscriptItem.items(rows, isWorking: true, isWaiting: true)
        #expect(!items.contains { if case .work(let work) = $0 { work.isRunning } else { false } })
    }

    @Test func aForkStartsWithWhatItGoesOnFrom() {
        let rows = [
            row("1", "prompt", "a", turn: "t1"), row("2", "answer", "A", turn: "t1"),
            row("3", "prompt", "b", turn: "t2"), row("4", "tool", "x"),
        ]
        func ids(turn: String?, isWorking: Bool, hasMessage: Bool) -> [String] {
            let target = ForkTarget(
                session: "s", title: "S", turn: turn, excerpt: nil, choice: ModelChoice(), isWorking: isWorking,
                hasUncommittedChanges: false)
            return Launch.rows(of: target, in: rows, hasMessage: hasMessage).map(\.id)
        }
        #expect(ids(turn: "t1", isWorking: true, hasMessage: true) == ["1", "2"])
        #expect(ids(turn: "gone", isWorking: false, hasMessage: true) == [])
        #expect(ids(turn: nil, isWorking: true, hasMessage: true) == ["1", "2", "3", "4"])
        // Its prompt comes back as a draft.
        #expect(ids(turn: nil, isWorking: true, hasMessage: false) == ["1", "2"])
    }
}
