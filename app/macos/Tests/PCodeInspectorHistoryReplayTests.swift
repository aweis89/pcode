import Foundation
import Testing
@testable import Ghostty

struct PCodeInspectorHistoryReplayTests {
    private static func edit(_ callID: String, path: String) -> PCodeHostEvent {
        .editCompleted(
            callID: callID,
            parentCallID: "",
            path: path,
            operation: "edit",
            patch: "@@ -1,1 +1,1 @@\n-let a = 1\n+let a = 2",
            added: 1,
            removed: 1,
            truncated: false)
    }

    @Test func watermarkSkipsOnlyAnIdenticalHistoryForTheSameSession() {
        var mark = PCodeInspectorHistoryWatermark()
        let apply: (PCodeHostEvent, String?) -> Bool = { mark.shouldApply($0, sessionID: $1) }
        let history: [PCodeHostEvent] = [Self.edit("c1", path: "a.swift")]
        #expect(apply(.history(history), "s1"))
        #expect(!apply(.history(history), "s1"))
        // An equal copy in other storage (the host's welcome after the disk preload).
        #expect(!apply(.history(history.map { $0 }), "s1"))
        // Another session's identical-looking history still replays.
        #expect(apply(.history(history), "s2"))
        // A longer history replays in full.
        #expect(apply(.history(history + [Self.edit("c2", path: "b.swift")]), "s2"))
    }

    @Test func watermarkForgetsTheHistoryOnceAnythingElseIsApplied() {
        var mark = PCodeInspectorHistoryWatermark()
        let apply: (PCodeHostEvent, String?) -> Bool = { mark.shouldApply($0, sessionID: $1) }
        let history: [PCodeHostEvent] = [Self.edit("c1", path: "a.swift")]
        #expect(apply(.history(history), "s1"))
        // Busy changes don't touch what history rebuilt.
        #expect(apply(.sessionState(PCodeHostSessionDelta(busy: true)), "s1"))
        #expect(!apply(.history(history), "s1"))
        // A live event always applies, and the next history must replay over it.
        #expect(apply(Self.edit("c2", path: "b.swift"), "s1"))
        #expect(apply(.history(history), "s1"))
        #expect(apply(.conversationReset, "s1"))
        #expect(apply(.history(history), "s1"))
        mark.invalidate()
        #expect(apply(.history(history), "s1"))
    }

    /// Through a real pane: emptying a store behind the pane's back shows whether a history
    /// replay reached it.
    @Test @MainActor func paneIngestsARepeatedHistoryOnceAndStillAppliesLiveEvents() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: nil)
        let history: [PCodeHostEvent] = [Self.edit("c1", path: "a.swift")]

        pane.applyInspectorEvent(.history(history))
        #expect(pane.changesStore.sessionFiles.map(\.path) == ["a.swift"])

        pane.changesStore.apply(.conversationReset)
        pane.applyInspectorEvent(.history(history))
        #expect(pane.changesStore.sessionFiles.isEmpty, "the same history was ingested again")

        // A longer history replays in full.
        let longer = history + [Self.edit("c2", path: "b.swift")]
        pane.applyInspectorEvent(.history(longer))
        #expect(Set(pane.changesStore.sessionFiles.map(\.path)) == ["a.swift", "b.swift"])

        // Live events after a skip still reach the stores, once.
        pane.applyInspectorEvent(.history(longer))
        pane.applyInspectorEvent(Self.edit("c3", path: "c.swift"))
        #expect(Set(pane.changesStore.sessionFiles.map(\.path)) == ["a.swift", "b.swift", "c.swift"])
        #expect(pane.changesStore.sessionFiles.first { $0.path == "c.swift" }?.editCount == 1)

        // After a live event the same history is no longer what the stores hold: replay it.
        pane.changesStore.apply(.conversationReset)
        pane.applyInspectorEvent(.history(longer))
        #expect(Set(pane.changesStore.sessionFiles.map(\.path)) == ["a.swift", "b.swift"])
    }
}
