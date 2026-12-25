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
}
