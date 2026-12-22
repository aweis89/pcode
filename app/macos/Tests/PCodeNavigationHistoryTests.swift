import AppKit
import Testing
@testable import Pcode

struct PCodeNavigationHistoryTests {
    private func location(_ title: String, board: String? = nil) -> PCodeNavigationLocation {
        .init(paneID: UUID(), sessionID: title, board: board, boardSearch: "filter",
              conductor: nil, inspector: nil, position: .bottom, title: title, responder: nil)
    }

    @Test func boardToLinkedSessionRoundTripAndNewBranch() {
        var history = PCodeNavigationHistory()
        let original = location("original")
        let board = location("tasks", board: "/tmp/project")
        let linked = location("linked")
        history.leave(original)
        history.leave(board)
        history.move(.back, from: linked) { destination in
            #expect(destination.board == "/tmp/project")
            #expect(destination.boardSearch == "filter")
            return true
        }
        #expect(history.next(.back) { _ in true }?.title == "original")
        #expect(history.next(.forward) { _ in true }?.title == "linked")
        history.move(.forward, from: board) { $0.sessionID == "linked" }
        #expect(history.next(.back) { _ in true }?.title == "tasks")
        history.move(.back, from: linked) { _ in true }
        history.leave(board)
        #expect(history.next(.forward) { _ in true } == nil)
    }

    @Test func automaticFallbackConsumesOnlyTheSessionStop() throws {
        var history = PCodeNavigationHistory()
        let target = location("here")
        history.leave(target)
        history.leave(target)
        history.didFallBack(to: try #require(target.paneID))
        #expect(history.next(.back) { _ in true }?.title == "here")
        history.move(.back, from: target) { _ in true }
        #expect(history.next(.back) { _ in true } == nil)
    }

    @Test func storeIgnoresAFallbackWhileReplayingAndTracksTheNewestNavigation() throws {
        let store = PCodeNavigationStore()
        let first = location("first")
        store.leave(first)
        store.leave(location("second"))
        let started = store.supersede()
        store.move(.back, from: location("here")) { destination in
            #expect(store.replaying)
            #expect(store.history.next(.back) { _ in true }?.title == "second", "published only once restored")
            store.didFallBack(to: first.paneID!)
            return destination.title == "second"
        }
        #expect(!store.replaying && store.generation == started)
        #expect(store.history.next(.back) { _ in true }?.title == "first")
        #expect(store.history.next(.forward) { _ in true }?.title == "here")
        store.didFallBack(to: try #require(first.paneID))
        #expect(store.history.next(.back) { _ in true } == nil)
        store.leave(first)
        #expect(store.generation != started)
    }

    @Test func staleEntriesAreSkippedWithoutInventingForwardHistory() {
        var history = PCodeNavigationHistory()
        history.leave(location("live"))
        history.leave(location("stale"))
        #expect(history.next(.back) { $0.title != "stale" }?.title == "live")
        var attempts: [String] = []
        history.move(.back, from: location("here")) { destination in
            attempts.append(destination.title)
            return destination.title != "stale"
        }
        #expect(attempts == ["stale", "live"])
        #expect(history.next(.back) { _ in true } == nil)
        history.move(.forward, from: location("live")) { _ in false }
        #expect(history.next(.back) { _ in true } == nil)
        #expect(history.next(.forward) { _ in true } == nil)
    }

    @Test @MainActor func coldTranscriptRetainsOffsetUntilMountAndHistory() async {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: nil)
        let anchor = PCodeTranscriptPosition.turn("target", offset: 137.5)
        pane.restoreNavigationPosition(anchor)
        var ready = false
        var attempts: [PCodeTranscriptPosition] = []
        pane.onRestoreNavigationPosition = { position in
            attempts.append(position)
            return ready
        }
        pane.retryPendingPosition()
        #expect(attempts == [anchor])
        ready = true
        pane.applyInspectorEvent(.history([]))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(attempts == [anchor, anchor])
        pane.retryPendingPosition()
        #expect(attempts.count == 2)

        pane.onRestoreNavigationPosition = nil
        pane.restoreNavigationPosition(anchor)
        pane.restoreNavigationPosition(.bottom)
        pane.onRestoreNavigationPosition = { attempts.append($0); return true }
        pane.retryPendingPosition()
        #expect(attempts == [anchor, anchor, .bottom])
    }

    @Test @MainActor func closeConsumesWorkspacePreviewOnlyOnce() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let source = try #require(window.contentView)
        PCodeWorkspacePreview.show(NSAttributedString(string: "sample"), background: .white, from: source)
        #expect(PCodeWorkspacePreview.dismissActive(in: window))
        #expect(!PCodeWorkspacePreview.dismissActive(in: window))
    }

    @Test @MainActor func sameDiffFileIsOnlyVisibleInTheMatchingScope() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: nil)
        let edit = PCodeInspectorFilesStore.Destination.diff("sample", scope: .singleEdit(callID: "a"))
        pane.inspectorState.openChanges(filePath: "sample", scope: .session)
        #expect(!edit.isVisible(in: pane))
        pane.inspectorState.openChanges(filePath: "sample", scope: .singleEdit(callID: "a"))
        #expect(edit.isVisible(in: pane))
        pane.inspectorState.openChanges(filePath: "sample", scope: .singleEdit(callID: "b"))
        #expect(!edit.isVisible(in: pane))
    }

    @Test @MainActor func fileRestorePreservesDirtyBufferAndDoesNotRecordAutomaticOpens() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("sample.txt")
        try "one\ntwo\nthree".write(to: file, atomically: true, encoding: .utf8)
        let session = PCodeComposerSession(directory: dir.path, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir.path, sessionID: nil)
        var gestures = 0
        pane.filesStore.willNavigate = { _ in gestures += 1 }
        pane.openFileInInspector(path: file.path, line: 2, endLine: 3)
        #expect(gestures == 1)
        let snapshot = PCodeNavigationLocation.Inspector(pane)
        let path = try #require(pane.filesStore.activeFilePath)
        pane.filesStore.updateText("unsaved", for: path)
        pane.filesStore.openFile(path: file.path, line: 1)
        pane.inspectorState.isOpen = false
        snapshot.restore(in: pane)
        #expect(gestures == 1)
        #expect(pane.inspectorState.isOpen)
        #expect(pane.filesStore.activeBuffer?.text == "unsaved")
        #expect(pane.filesStore.activeBuffer?.highlightedLineRange == 2...3)
    }
}
