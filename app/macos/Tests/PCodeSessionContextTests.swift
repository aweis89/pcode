import Foundation
import Testing
@testable import Ghostty

struct PCodeSessionContextTests {
    private static var fullPayload: [String: Any] {
        [
            "instruction_files": ["/Users/me/AGENTS.md", "/Users/me/project/AGENTS.md"],
            "skills": ["review", "ui-loop"],
            "mcp_servers": [
                ["name": "docs", "enabled": true],
                ["name": "tracker", "enabled": false],
            ] as [[String: Any]],
            "sandbox": "on",
            "branch": "feature/start-pane",
            "worktree": true,
        ]
    }

    @Test func sessionContextNotifyDecodesEveryField() {
        let event = PCodeHostEventDecoder.decodeRPCCall(
            method: "session_context", args: [Self.fullPayload], kwargs: [:])
        guard case .sessionContext(let context) = event else {
            Issue.record("expected a session context, got \(String(describing: event))")
            return
        }
        #expect(context.instructionFiles == ["/Users/me/AGENTS.md", "/Users/me/project/AGENTS.md"])
        #expect(context.skills == ["review", "ui-loop"])
        #expect(context.mcpServers == [
            .init(name: "docs", isEnabled: true),
            .init(name: "tracker", isEnabled: false),
        ])
        #expect(context.sandbox == "on")
        #expect(context.branch == "feature/start-pane")
        #expect(context.isWorktree)
        #expect(!context.isEmpty)
    }

    @Test func sessionContextNotifyKeepsDefaultsForMissingFields() {
        // Mistyped values are dropped, not fatal.
        let skills: [Any] = ["review", 7, ""]
        let payload: [String: Any] = ["branch": "main", "skills": skills, "sandbox": 1]
        let event = PCodeHostEventDecoder.decodeRPCCall(
            method: "session_context", args: [payload], kwargs: [:])
        var expected = PCodeSessionContext()
        expected.branch = "main"
        expected.skills = ["review"]
        #expect(event == .sessionContext(expected))

        // An empty payload is still a context; no payload at all is not a message.
        let empty: [String: Any] = [:]
        #expect(
            PCodeHostEventDecoder.decodeRPCCall(method: "session_context", args: [empty], kwargs: [:])
                == .sessionContext(PCodeSessionContext()))
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "session_context", args: [], kwargs: [:]) == nil)
    }

    @Test func sessionContextKeepsAServerThatIsOffOrFailed() {
        let servers: [[String: Any]] = [
            ["name": "down", "enabled": false],
            ["name": "assumed-on"],
            ["enabled": true],
        ]
        let context = PCodeSessionContext(payload: ["mcp_servers": servers])
        // Off or failed servers stay listed; one with no name cannot be shown.
        #expect(context.mcpServers == [
            .init(name: "down", isEnabled: false),
            .init(name: "assumed-on", isEnabled: true),
        ])
        #expect(context.mcpServers.first?.isEnabled == false)
    }

    @Test func welcomeCarriesTheSessionContext() {
        let welcome = PCodeHostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "session_context": Self.fullPayload,
            "history": [], "calls": [],
        ])
        #expect(welcome.sessionContext == PCodeSessionContext(payload: Self.fullPayload))
        #expect(welcome.sessionContext.branch == "feature/start-pane")

        // A host from before `session_context` says nothing.
        let legacy = PCodeHostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "history": [], "calls": [],
        ])
        #expect(legacy.sessionContext.isEmpty)
    }

    @Test func sessionContextIsNotTranscriptContent() {
        #expect(!PCodeLiveTranscriptController.drawsRows(.sessionContext(PCodeSessionContext())))
    }
}
