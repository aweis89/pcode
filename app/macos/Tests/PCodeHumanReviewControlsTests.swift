import Foundation
import Testing
@testable import Ghostty

struct PCodeHumanReviewControlsTests {
    private let policy = PCodeCompletionPolicy(botLogin: "release-bot", humanLogin: "Reviewer")
    private let patch = """
    diff --git a/example b/example
    --- a/example
    +++ b/example
    @@ -1 +1 @@
    -old
    +new
    """

    private func selection(_ edit: (inout PCodeWorkSnapshot) -> Void = { _ in }) -> PCodeReviewSelection {
        let base = String(repeating: "b", count: 40)
        var work = PCodeWorkSnapshot(sessionID: "s", status: .blocked, reason: "Approval required",
                                     source: .pullRequest, branch: "topic", base: "main",
                                     head: String(repeating: "a", count: 40), baseOID: base,
                                     revision: "verified", url: "https://github.com/example/demo/pull/12", number: 12,
                                     reviews: "REVIEW_REQUIRED", viewer: "Release-Bot", prAuthor: "release-bot",
                                     prState: "OPEN", prDraft: false, remoteBaseOID: base)
        edit(&work)
        let item = PCodeReviewItem(project: "Demo", title: "Test", snapshot: work, checkedAt: Date())
        let detail = PCodeReviewDetail(patch: patch, truncated: false, since: "")
        return PCodeReviewSelection(item: item, full: PCodeReviewPatch(detail))
    }

    @Test func approvalCanBeBlockedFromMerge() throws {
        let review = selection()
        #expect(!review.canFinish(current: review.item))
        let target = try #require(review.humanTarget(current: review.item, policy: policy, showingDelta: false))
        #expect(target.repository == "example/demo")
        #expect(target.number == 12)
        #expect(target.headSHA == review.item.snapshot.head)
        #expect(target.baseSHA == review.item.snapshot.baseOID)
        #expect(target.bot == "release-bot")
        #expect(target.human == "Reviewer")
    }

    @Test func bothPublicLoginsMustBeExplicitAndDistinct() throws {
        let review = selection()
        let old = try JSONDecoder().decode(PCodeCompletionPolicy.self, from: JSONEncoder().encode(PCodeCompletionPolicy()))
        #expect(old.botLogin == nil && old.humanLogin == nil)
        for invalid in [old, PCodeCompletionPolicy(botLogin: "release-bot"),
                        PCodeCompletionPolicy(humanLogin: "Reviewer"),
                        PCodeCompletionPolicy(botLogin: "release-bot", humanLogin: "RELEASE-BOT"),
                        PCodeCompletionPolicy(botLogin: "another", humanLogin: "Reviewer"),
                        PCodeCompletionPolicy(botLogin: "release-bot", humanLogin: "bad login")] {
            #expect(review.humanTarget(current: review.item, policy: invalid, showingDelta: false) == nil)
        }
    }

    @Test func rejectsIncorrectOrUnverifiedMetadata() {
        let changes: [(inout PCodeWorkSnapshot) -> Void] = [
            { $0.status = .unverified }, { $0.status = .done }, { $0.source = .local },
            { $0.prDraft = nil }, { $0.prDraft = true }, { $0.prState = "CLOSED" },
            { $0.prAuthor = "Reviewer" }, { $0.viewer = "other" }, { $0.prAuthor = nil },
            { $0.remoteBaseOID = nil }, { $0.remoteBaseOID = $0.head }, { $0.head = "short" },
            { $0.revision = "" }, { $0.branch = "" }, { $0.base = "" }, { $0.base = $0.branch },
            { $0.number = 11 }, { $0.url += "?other" }, { $0.url = "https://example.org/demo/repo/pull/12" }
        ]
        for change in changes {
            let review = selection(change)
            #expect(review.humanTarget(current: review.item, policy: policy, showingDelta: false) == nil)
        }
    }

    @Test func requiresCurrentAndCompleteFullDiffOnScreen() {
        var review = selection()
        let changed = selection { $0.revision = "changed" }
        #expect(review.humanTarget(current: changed.item, policy: policy, showingDelta: false) == nil)
        #expect(review.humanTarget(current: review.item, policy: policy, showingDelta: true) == nil)
        for detail in [PCodeReviewDetail(patch: patch, truncated: true, since: ""),
                       PCodeReviewDetail(patch: patch, truncated: false, since: "older"),
                       PCodeReviewDetail(patch: "", truncated: false, since: "")] {
            review.full = PCodeReviewPatch(detail)
            #expect(review.humanTarget(current: review.item, policy: policy, showingDelta: false) == nil)
        }
    }
}
