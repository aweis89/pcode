import AppKit
import Testing
@testable import Pcode

@Suite @MainActor struct SecretPromptTests {
    private func prompt(_ extra: [String: Any] = [:]) -> SecretPrompt {
        let request: [String: Any] = ["name": "STRIPE_KEY", "reason": "Call the API",
                                      "uses": "shell commands", "can_save": true, "token": "t1"]
        return SecretPrompt(request: request.merging(extra) { $1 }, pane: "repo")
    }

    @Test func sharesATypedValueOnlyOnceThereIsOne() {
        let prompt = prompt()
        #expect(prompt.alert.buttons[0].isEnabled == false)
        prompt.take("  sk-value-123\n")
        #expect(prompt.alert.buttons[0].isEnabled)
        let reply = prompt.reply(for: .alertFirstButtonReturn)
        #expect(reply["status"] as? String == "shared")
        #expect(reply["value"] as? String == "sk-value-123")
        #expect(reply["save"] as? Bool == false)
    }

    @Test func keepsEveryLineOfAPastedKeyWithoutShowingIt() {
        let prompt = prompt()
        prompt.take("-----BEGIN KEY-----\nabc\n-----END KEY-----\n")
        #expect(prompt.value == "-----BEGIN KEY-----\nabc\n-----END KEY-----")
        #expect(prompt.status.stringValue == "Pasted 3 lines.")
        #expect(prompt.field.stringValue.isEmpty)
    }

    @Test func cancellingSendsNoValue() {
        let prompt = prompt()
        prompt.take("sk-value-123")
        let reply = prompt.reply(for: .alertSecondButtonReturn)
        #expect(reply["status"] as? String == "declined")
        #expect(reply["value"] == nil)
    }

    @Test func offersTheSavedValueOnlyWhenThereIsOne() {
        #expect(prompt().alert.buttons.count == 2)
        let saved = prompt(["has_saved": true])
        #expect(saved.alert.buttons.count == 3)
        #expect(saved.reply(for: .alertThirdButtonReturn)["status"] as? String == "saved")
    }

    @Test func aPaneWithNoWindowAnswersUnavailable() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", history: PromptHistory(drafts: nil))
        defer { session.stop() }
        var status: String?
        HostRequests.shareSecret(["name": "KEY"], session: session) { status = $0["status"] as? String }
        #expect(status == "unavailable")
    }

    private func session() -> ComposerSession {
        ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", history: PromptHistory(drafts: nil))
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        return window
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func typingAndPressingShareAnswersTheHost() async throws {
        let session = session(), window = window(), prompt = prompt()
        defer { session.stop(); window.close() }
        var reply: [String: Any]?
        HostRequests.present(prompt, on: window, session: session) { reply = $0 }
        try await until { prompt.field.window != nil && window.attachedSheet != nil }
        prompt.alert.window.makeFirstResponder(prompt.field)
        let editor = try #require(prompt.field.currentEditor() as? NSTextView)
        editor.insertText("typed-value-1", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(prompt.alert.buttons[0].isEnabled)
        prompt.alert.buttons[0].performClick(nil)
        try await until { reply != nil }
        #expect(reply?["value"] as? String == "typed-value-1")
        #expect(session.secretAlert == nil && session.secretToken == nil)
    }

    @Test(arguments: [false, true]) func dismissingClosesOnlyTheMatchingPrompt(queued: Bool) async throws {
        let session = session(), window = window(), prompt = prompt()
        defer { session.stop(); window.close() }
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        if queued { window.beginSheet(other) { _ in } }
        var replies: [String] = []
        HostRequests.present(prompt, on: window, session: session) {
            replies.append($0["status"] as? String ?? "")
        }
        try await Task.sleep(for: .milliseconds(100))
        HostRequests.dismissSecret(token: "older", session: session)
        #expect(replies.isEmpty)
        HostRequests.dismissSecret(token: "t1", session: session)
        if queued { window.endSheet(other) }
        try await until { !replies.isEmpty }
        #expect(replies == ["declined"])
    }
}
