import Foundation
import Testing
@testable import Pcode

@MainActor
struct InProgressViewTests {
    private func edit(_ store: SessionChangesStore, _ id: String, path: String) {
        store.apply(.editCompleted(
            callID: id, parentCallID: "", path: path, operation: "edit",
            patch: "@@ -1 +1 @@\n-old\n+\(id)", added: 1, removed: 1, truncated: false
        ))
    }

    @Test func mixedDeferredAndParsedHistoryIsIsolatedFromInspectorAndWorktree() throws {
        let store = SessionChangesStore(sessionDirectory: "/tmp/demo-project")
        edit(store, "first", path: "a.swift")
        store.setDefersHunkParsing(true)
        edit(store, "second", path: "a.swift")
        let snapshot = InProgressDiffSnapshot(store: store)
        let file = try #require(snapshot.preparedFiles().first)
        #expect(file.absolutePath == nil)
        #expect(file.editCount == 2)
        #expect(file.hunks.count == 2)
        #expect(Set(file.hunks.map(\.id)).count == 2)
        #expect(file.hunks.flatMap(\.lines).map(\.text) == ["old", "first", "old", "second"])
        #expect(store.defersHunkParsing)
        #expect(store.sessionFiles.first?.hunks.count == 1)
        store.setDefersHunkParsing(false)
        #expect(!snapshot.differs(from: store.sessionFiles))
    }

    @Test func refreshKeepsPathAcrossReorderingAndFallsBackForRemovedPreview() {
        let store = SessionChangesStore()
        edit(store, "first", path: "a.swift")
        let initial = InProgressDiffSnapshot(store: store)
        store.apply(.editPreview(callID: "preview", path: "b.swift", text: "-old\n+new", kind: "edit"))
        #expect(initial.differs(from: store.sessionFiles))
        #expect(initial.preparedFiles().map(\.path) == ["a.swift"])
        let refreshed = InProgressDiffSnapshot(store: store)
        #expect(refreshed.index(preserving: "a.swift") == 1)
        store.apply(.editPreview(callID: "preview", path: "", text: "", kind: "edit"))
        #expect(refreshed.differs(from: store.sessionFiles))
        #expect(InProgressDiffSnapshot(store: store).index(preserving: "b.swift") == 0)
    }

    @Test func previewChangesWithoutNewCallOrStatsDoNotReplaceSnapshot() throws {
        let store = SessionChangesStore()
        let now = Date()
        store.apply(.editPreview(callID: "p", path: "a", text: "-old\n+one", kind: "edit"), now: now)
        let snapshot = InProgressDiffSnapshot(store: store)
        store.apply(.editPreview(callID: "p", path: "a", text: "-old\n+two", kind: "edit"), now: now)
        #expect(snapshot.differs(from: store.sessionFiles))
        let file = try #require(snapshot.preparedFiles().first)
        #expect(file.isStreaming)
        #expect(file.rawPatch == "-old\n+one")
        #expect(!file.hunks.isEmpty)
        edit(store, "final", path: "a")
        #expect(snapshot.differs(from: store.sessionFiles))
        #expect(InProgressDiffSnapshot(store: store).preparedFiles().first?.isStreaming == false)
    }

    @Test func noSourceAndEmptyHistoryHaveNoSelectableFiles() {
        let empty = InProgressDiffSnapshot(store: nil)
        #expect(empty.preparedFiles().isEmpty)
        let store = SessionChangesStore()
        #expect(!empty.differs(from: store.sessionFiles))
        edit(store, "first", path: "a.swift")
        #expect(empty.differs(from: store.sessionFiles))
    }
}
