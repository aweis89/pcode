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
    }
}
