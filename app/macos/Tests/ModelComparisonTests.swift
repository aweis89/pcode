import Foundation
import Testing
@testable import Pcode

struct ModelComparisonTests {
    @Test func aSendGoesToTheSessionsOwnModelThenTheOthersOnce() {
        let models = ModelComparison.models(
            lead: "claude:opus",
            added: ["claude:opus", "antigravity:gemini", "grok:grok", "openai:a", "google:b", "openai:c"])
        #expect(models == ["claude:opus", "openai:a", "google:b"])
        #expect(!ModelComparison.canCompare("team:pair") && !ModelComparison.canCompare("auto"))
    }

    @Test func eachModelReadsOnlyTheOtherAnswers() {
        let prompts = ModelComparison.discussionPrompts(for: ["first", "second", "third"])
        #expect(prompts.count == 3)
        #expect(!prompts[1].contains("second"))
        #expect(prompts[1].contains("<answer id=\"A\">\nfirst\n</answer>"))
        #expect(prompts[1].contains("<answer id=\"B\">\nthird\n</answer>"))
        #expect(ModelComparison.discussionPrompts(for: ["x", "y"])[0].contains("another model answered"))
    }

    @Test func aDiscussionWaitsForEveryAnswer() {
        func blocked(_ members: Int, _ working: Int, _ answered: Int) -> Bool {
            ModelComparison.discussionBlocker(members: members, working: working, answered: answered) != nil
        }
        #expect(blocked(1, 0, 1) && blocked(2, 1, 2) && blocked(3, 0, 2))
        #expect(!blocked(2, 0, 2))
    }

    @Test func comparedSessionsStartReadOnlyInTheSharedCheckout() {
        let args = ComposerSession.spawnArguments(
            resume: nil, trust: nil, worktreeChoice: .new, comparison: ("id", "claude:opus"))
        #expect(args == [
            "--host", "--spawn-only", "--comparison", "id", "--no-worktree", "--model", "claude:opus",
        ])
        // The saved session already knows its comparison, and a fork leaves it.
        #expect(!ComposerSession.spawnArguments(resume: "s", trust: nil, comparison: ("id", "m"))
            .contains("--comparison"))
    }

    /// Added models outlive a change of the draft's own model, which must still be sendable.
    @Test @MainActor func onlyAComparableDraftGoesToSeveralModels() {
        for (model, compares) in [
            ("claude:opus", true), ("openai:a", false), ("grok:x", false), ("auto", false),
        ] {
            let session = ComposerSession(
                directory: FileManager.default.temporaryDirectory.path,
                resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef",
                seed: SessionSeed(model: model))
            session.comparedModels = ["openai:a"]
            #expect(session.isComparing == compares, "\(model)")
        }
    }

    @Test func savedSessionsKeepTheirComparison() throws {
        let json = """
            {"id": "s", "workspace": "/tmp", "updated": "2026-01-01T00:00:00Z", "turns": 1, "comparison": "c"}
            """
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        #expect(info.comparison == "c")
    }
}
