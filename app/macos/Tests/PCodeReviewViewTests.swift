import Foundation
import Testing
@testable import Ghostty

struct PCodeReviewViewTests {
    private let patch = """
    diff --git a/counter.swift b/counter.swift
    --- a/counter.swift
    +++ b/counter.swift
    @@ -1 +1 @@
    -let count = 1
    +let count = 2
    diff --git a/notes.md b/notes.md
    new file mode 100644
    --- /dev/null
    +++ b/notes.md
    @@ -0,0 +1 @@
    +Changed the count
    """

    private func item(head: String = "abc", base: String = "def", accept: Bool = false,
                      canMerge: Bool = true) -> PCodeReviewItem {
        let work = PCodeWorkSnapshot(sessionID: "test", status: .review, reason: "Ready",
                                     source: .local, head: head, baseOID: base,
                                     canMerge: canMerge && !accept, canAccept: accept)
        return PCodeReviewItem(project: "Demo", title: "Update counter", snapshot: work, checkedAt: Date())
    }

    private func comparison(_ text: String, since: String = "", truncated: Bool = false) -> PCodeReviewPatch {
        PCodeReviewPatch(PCodeReviewDetail(patch: text, truncated: truncated, since: since))
    }

    @Test func mergeRequiresCurrentCompleteWholePatch() {
        let target = item()
        var review = PCodeReviewSelection(item: target)
        #expect(!review.canFinish(current: target))
        for unusable in [comparison(""), comparison("unavailable"), comparison(patch, truncated: true),
                         comparison(patch, since: "old")] {
            review.full = unusable
            #expect(!review.canFinish(current: target))
        }
        let full = comparison(patch)
        #expect(full.files.map(\.path) == ["counter.swift", "notes.md"])
        #expect(full.files.first?.removed == 1)
        #expect(full.files.last?.added == 1)
        review.full = full
        #expect(review.canFinish(current: item()))
        #expect(!review.canFinish(current: nil))
        #expect(!review.canFinish(current: item(head: "new")))
        #expect(!review.canFinish(current: item(base: "new")))
        #expect(!review.canFinish(current: item(canMerge: false)))
        for blocked in [item(head: ""), item(canMerge: false)] {
            let selection = PCodeReviewSelection(item: blocked, full: full)
            #expect(!selection.canFinish(current: blocked))
        }
    }

    @Test func followOnlyNonActionableDeliveryChangesForTheSamePatch() throws {
        func target(_ status: PCodeWorkSnapshot.Status, id: String? = "delivery", project: String = "Demo",
                    merge: Bool = false, accept: Bool = false) -> PCodeReviewItem {
            let work = PCodeWorkSnapshot(sessionID: "test", status: status, reason: "Updated", source: .local,
                                         head: "abc", deliveryID: id, canMerge: merge, canAccept: accept)
            return PCodeReviewItem(project: project, title: "Update", snapshot: work, checkedAt: Date())
        }
        let start = PCodeReviewSelection(item: target(.review, merge: true), full: comparison(patch))
        let blocked = try #require(start.followingDelivery(target(.blocked)))
        let unverified = try #require(blocked.followingDelivery(target(.unverified)))
        #expect(!unverified.canFinish(current: unverified.item))
        let waiting = try #require(unverified.followingDelivery(target(.waiting)))
        let done = try #require(waiting.followingDelivery(target(.done)))
        #expect(done.full?.files.count == 2)
        #expect(!done.canFinish(current: done.item))
        for other in [target(.done, id: nil), target(.blocked, id: "other"), target(.done, project: "Elsewhere"),
                      target(.review, merge: true), target(.review, accept: true), target(.waiting, merge: true)] {
            #expect(blocked.followingDelivery(other) == nil)
        }
    }

    @Test func immutableReviewDoesNotShowDuplicateHeadersOrLiveCheckoutControls() throws {
        let file = try #require(comparison(patch).files.first)
        let snap = PCodeDiffLayoutSnapshot.build(
            diffs: [file], layout: .unified, collapsedFiles: [file.id], expandedGaps: [:],
            focusedFilePath: nil, updatedUnseenFiles: [], copiedPath: nil,
            lineRowHeight: 18, charAdvance: 7, bottomPadding: 16, showsFileHeaders: false
        )
        #expect(snap.fileHeaderIndices.isEmpty)
        #expect(snap.stickyHeaderState(for: 0) == nil)
        #expect(snap.rows.count >= 3)
        let mixed = comparison(patch + "\ndiff --git a/blob b/blob\nBinary files a/blob and b/blob differ")
        #expect(!mixed.complete)
    }

    @Test func deliveredWorkNeedsACompleteCurrentPatchForAcknowledgement() {
        let delivered = item(accept: true)
        var review = PCodeReviewSelection(item: delivered)
        #expect(!review.canFinish(current: delivered))
        review.full = comparison(patch)
        #expect(review.canFinish(current: delivered))
        #expect(!review.canFinish(current: item(head: "different", accept: true)))
    }

    @Test func revisionPickerRequiresNonemptyHonoredDelta() {
        #expect(comparison(patch, since: "old").isDelta(from: "old"))
        #expect(!comparison(patch).isDelta(from: "old"))
        #expect(!comparison(patch, since: "other").isDelta(from: "old"))
        #expect(!comparison("", since: "old").isDelta(from: "old"))
        #expect(!comparison(patch, since: "old", truncated: true).isDelta(from: "old"))
    }

    @Test func checkpointSurvivesReopeningAndNeverLeaksToAnotherSession() throws {
        let suite = "PCodeReviewViewTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = PCodeReviewCheckpoint(sessionID: "one", defaults: defaults)
        #expect(first.previousHead(before: "abc") == nil)
        first.record("abc")
        let reopened = PCodeReviewCheckpoint(sessionID: "one", defaults: defaults)
        #expect(reopened.previousHead(before: "abc") == nil)
        #expect(reopened.previousHead(before: "") == nil)
        #expect(reopened.previousHead(before: "def") == "abc")
        let second = PCodeReviewCheckpoint(sessionID: "two", defaults: defaults)
        #expect(second.previousHead(before: "def") == nil)
    }
}
