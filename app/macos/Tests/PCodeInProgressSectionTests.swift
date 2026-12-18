import Foundation
import Testing
@testable import Ghostty

struct PCodeInProgressSectionTests {
    @Test func eligibilityRequiresResolvedRunningActivityAndCurrentIdentity() {
        func eligible(_ activity: PCodeSessionPane.Activity = .running, id: String = "s",
                      host: String? = nil, composer: String? = nil,
                      hidden: Bool = false, archived: Bool = false) -> Bool {
            PCodeInProgressSnapshot.eligible(sessionID: id, composerID: composer, hostSessionID: host,
                                             activity: activity, hidden: hidden, archived: archived)
        }
        #expect(eligible())
        #expect(eligible(host: "s", composer: "s"))
        #expect(!eligible(.idle))
        #expect(!eligible(.waiting))
        #expect(!eligible(.failed))
        #expect(!eligible(id: ""))
        #expect(!eligible(host: "old"))
        #expect(!eligible(composer: "old"))
        #expect(!eligible(hidden: true))
        #expect(!eligible(archived: true))
    }

    @Test func totalsAndSearchIncludeFilesBeyondTheFirst() throws {
        let snapshot = try #require(PCodeInProgressSnapshot(
            sessionID: "s", title: "Restore drafts", project: "/work/app", projectName: "Editor",
            files: [PCodeFileDiff(path: "main.swift", added: 3, removed: 1, editCount: 2),
                    PCodeFileDiff(path: "Tests/Draft.swift", added: 7, removed: 2, isStreaming: true)]))
        #expect(snapshot.paths.count == 2)
        #expect(snapshot.added == 10)
        #expect(snapshot.removed == 3)
        #expect(snapshot.streaming)
        for term in ["", "  RESTORE ", "editor", "/work", "tests/draft", "Running", "in progress", "preview"] {
            #expect(snapshot.matches(term))
        }
        #expect(!snapshot.matches("ready for review"))
    }

    @Test @MainActor func firstEditAppearsAndStreamingSettlesWithoutReopening() async throws {
        let feed = PCodeInProgressFeed()
        let store = PCodeSessionChangesStore()
        let paneID = UUID()
        feed.observe([.init(paneID: paneID, sessionID: "s", title: PCodeSessionInfo.newSessionLabel,
                            project: "/work/app", projectName: "app", store: store)])
        #expect(feed.snapshots.isEmpty)
        store.apply(.editPreview(callID: "edit-preview:0", path: "main.swift", text: "-old\n+new", kind: "edit"), sessionID: "s")
        try await waitUntil { feed.snapshots[paneID]?.streaming == true }
        #expect(feed.snapshots[paneID]?.title == "Editing main.swift")
        store.apply(.editCompleted(callID: "done", parentCallID: "", path: "main.swift", operation: "edit",
                                   patch: "", added: 4, removed: 2, truncated: false))
        try await waitUntil { feed.snapshots[paneID]?.streaming == false }
        #expect(feed.snapshots[paneID]?.added == 4)
        #expect(feed.snapshots[paneID]?.removed == 2)
        #expect(feed.snapshots[paneID]?.matches("preview") == false)
        store.apply(.conversationReset)
        try await waitUntil { feed.snapshots.isEmpty }
    }

    @Test @MainActor func replacingSourcesDropsOldCardsAndReadsExistingChanges() {
        let feed = PCodeInProgressFeed()
        let store = PCodeSessionChangesStore()
        let paneID = UUID()
        store.apply(.editCompleted(callID: "done", parentCallID: "", path: "file", operation: "edit",
                                   patch: "", added: 0, removed: 0, truncated: false), sessionID: "s")
        feed.observe([.init(paneID: paneID, sessionID: "s", title: "Move file",
                            project: "/work/app", projectName: "app", store: store)])
        #expect(feed.snapshots[paneID]?.paths == ["file"])
        feed.observe([.init(paneID: paneID, sessionID: "next", title: "Another task",
                            project: "/work/app", projectName: "app", store: store)])
        #expect(feed.snapshots.isEmpty)
        store.apply(.sessionState(PCodeHostSessionDelta(busy: true)), sessionID: "next")
        #expect(store.editSessionID == "s")
        store.apply(.history([]), sessionID: "next")
        #expect(store.editSessionID == "next")
        #expect(store.sessionFiles.isEmpty)
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
}
