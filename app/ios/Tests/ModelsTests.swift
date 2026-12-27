import Foundation
import Testing

@testable import PcodeMobile

struct ModelsTests {
    private func decode(_ json: String) throws -> ServerMessage {
        try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
    }

    @Test func aMessageFromANewerServerIsIgnoredNotAnError() throws {
        #expect(try decode(#"{"type": "confetti", "amount": 3}"#) == .unknown)
        // Fields this app doesn't know are dropped too.
        #expect(try decode(#"{"type": "hello", "version": 2, "extra": []}"#) == .hello(version: 2))
    }

    @Test func rowsReplaceByIDAndOthersAppend() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try decode("""
            {"type": "transcript", "session": "s", "truncated": false,
             "rows": [{"id": "r0", "kind": "prompt", "text": "hi"},
                      {"id": "r1", "kind": "answer", "text": "Hel", "state": "running"}]}
            """))
        transcript.apply(try decode("""
            {"type": "rows", "session": "s",
             "rows": [{"id": "r1", "kind": "answer", "text": "Hello", "state": "done"},
                      {"id": "r2", "kind": "tool", "text": "ls", "title": "shell"}]}
            """))
        #expect(transcript.rows.map(\.text) == ["hi", "Hello", "ls"])
        #expect(transcript.isLoaded)
    }

    @Test func anotherSessionsRowsAreNotMixedIn() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(.rows(session: "other", rows: [Row(id: "r0", kind: "note", text: "x")]))
        transcript.apply(.ended(session: "other", message: "gone"))
        #expect(transcript == Transcript(session: "s"))
    }

    @Test func aSessionThatEndedIsNoLongerWorking() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try decode(
            #"{"type": "status", "session": "s", "working": true, "queued": ["next"]}"#))
        #expect(transcript.isWorking && transcript.queued == ["next"])
        transcript.apply(.ended(session: "s", message: "gone"))
        #expect(!transcript.isWorking && transcript.queued.isEmpty)
    }

    @Test func markdownSplitsIntoBlocks() {
        let markdown = "# Title\nOne\ntwo\n\n```swift\nlet a = 1\n\n# not a heading\n```\nAfter"
        #expect(MarkdownBlock.parse(markdown) == [
            .heading("Title"), .text("One\ntwo"),
            .code("let a = 1\n\n# not a heading"), .text("After"),
        ])
        #expect(MarkdownBlock.parse("```\nstill typing") == [.code("still typing")])
    }

    @Test func aServerNeedsAWebSocketAddressAndAToken() {
        #expect(Server(address: " ws://127.0.0.1:8790 ", token: "t\n")?.token == "t")
        #expect(Server(address: "http://127.0.0.1", token: "t") == nil)
        #expect(Server(address: "ws://127.0.0.1", token: " ") == nil)
        #expect(Server(name: " ", address: "ws://a.example.ts.net:8790", token: "t")?.name
            == "a.example.ts.net")
    }

    @Test func aSessionSaysWhatItRunsOn() throws {
        var transcript = Transcript(session: "s")
        transcript.apply(try decode("""
            {"type": "model", "session": "s", "model": "claude:claude-opus-5-6",
             "choice": "team:pair", "effort": "high"}
            """))
        #expect(transcript.choice == ModelChoice(model: "team:pair", effort: "high"))
        #expect(try decode("""
            {"type": "models", "efforts": ["low", "default"],
             "models": [{"id": "auto", "detail": "Now x", "effort": true}]}
            """) == .models([Model(id: "auto", detail: "Now x", effort: true)],
                            efforts: ["low", "default"]))
    }

    @Test func aSessionIsKnownByItsIDAndItsHosts() throws {
        guard case .sessions(let sessions) = try decode("""
            {"type": "sessions", "sessions": [
             {"id": "s1", "host": "aaaa1111", "title": "t", "project": "p", "model": "m",
              "state": "idle", "group": "read", "mark": "2:complete", "unseen": false, "updated": 1},
             {"id": "s2", "title": "t", "project": "p", "model": "m",
              "state": "idle", "unseen": true, "updated": 1}]}
            """) else { throw CancellationError() }
        #expect(sessions[0].isNamed("s1") && sessions[0].isNamed("aaaa1111"))
        #expect(!sessions[0].isNamed("s2"))
        // An older pcode says neither.
        #expect(sessions[1].group == nil && sessions[1].mark == nil)
    }

    @Test func modelNamesAreShortened() {
        #expect(ModelName.short("claude:claude-opus-5-6") == "opus-5-6")
        #expect(ModelName.short("grok:claude-haiku-5-5") == "haiku-5-5")
        #expect(ModelName.short("team:pair") == "pair")
        #expect(ModelName.provider("openai-codex:gpt-6-luna") == "openai-codex")
        #expect(ModelName.provider("auto") == "")
    }

    @Test func aScannedCodeIsAComputer() throws {
        let link = "pcode://connect?name=Aaron%27s+Mac&url=ws%3A%2F%2Fa.example.ts.net%3A8790&token=a-_b"
        let url = try #require(URL(string: link))
        let server = try #require(Server(link: url))
        #expect(server.name == "Aaron's Mac" && server.token == "a-_b")
        #expect(server.url.absoluteString == "ws://a.example.ts.net:8790")
        for bad in ["pcode://other?url=ws%3A%2F%2Fa&token=t", "pcode://connect?url=http%3A%2F%2Fa&token=t"] {
            let url = try #require(URL(string: bad))
            #expect(Server(link: url) == nil)
        }
    }

    @Test func aStartedSessionsAnswerHasItsID() throws {
        #expect(try decode(#"{"type": "done", "tag": "t", "error": "", "session": "s"}"#)
            == .done(tag: "t", error: "", session: "s"))
        #expect(try decode(#"{"type": "done", "tag": "t", "error": "no"}"#)
            == .done(tag: "t", error: "no", session: nil))
        #expect(try decode(#"{"type": "projects", "projects": [{"path": "/a/b", "name": "b"}]}"#)
            == .projects([Project(path: "/a/b", name: "b")]))
    }

    @MainActor @Test func computersAreRememberedAndSwitchedBetween() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func open() -> ServerStore { ServerStore(defaults: defaults, keychainService: suite) }

        let store = open()
        let home = try #require(Server(name: "Home", address: "ws://home", token: "h"))
        let work = try #require(Server(name: "Work", address: "ws://work", token: "w"))
        #expect(store.selected == nil)
        #expect(store.add(home) && store.add(work))
        #expect(store.selected == work)
        store.select(home.id)
        #expect(open().servers == [home, work] && open().selected == home)

        // The same address again is the same computer, with a new token.
        let renewed = try #require(Server(name: "Home", address: "ws://home", token: "new"))
        #expect(store.add(renewed))
        #expect(open().servers == [renewed, work] && open().selected == renewed)

        store.remove(renewed)
        #expect(open().servers == [work] && open().selected == work)
        store.remove(work)
        #expect(open().selected == nil)
    }
}
