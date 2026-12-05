import Foundation
import Testing

@testable import Ghostty

struct PCodeNotificationsTests {
    @Test func attentionRoundTripAndClear() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-attn-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "sess-abc123"
        let dir = root.appendingPathComponent(sid, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload: [String: Any] = [
            "id": "n1",
            "session_id": sid,
            "kind": "question",
            "message": "CI is red on master",
            "question": "Merge anyway or hold?",
            "options": ["Merge anyway", "Hold"],
            "workspace": "/tmp/demo",
            "title": "Fix bug",
            "created_at": "2026-12-04T22:00:00Z",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try data.write(to: dir.appendingPathComponent(PCodeSessionAttention.attentionFilename))

        let loaded = PCodeSessionAttention.load(sessionID: sid, root: root)
        #expect(loaded?.id == "n1")
        #expect(loaded?.kind == "question")
        #expect(loaded?.label == "Question")
        #expect(loaded?.options == ["Merge anyway", "Hold"])
        #expect(loaded?.summaryLine == "CI is red on master — Merge anyway or hold?")

        let batch = PCodeSessionAttention.loadBatch(sessionIDs: [sid, "missing"], root: root)
        #expect(batch.count == 1)
        #expect(batch[sid] == loaded)

        #expect(PCodeSessionAttention.clear(sessionID: sid, root: root))
        #expect(PCodeSessionAttention.load(sessionID: sid, root: root) == nil)
    }

    @Test func infoKindIsNotPersistedAsActionableAttention() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-attn-info-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "sess-info"
        let dir = root.appendingPathComponent(sid, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload = #"{"id":"n2","session_id":"sess-info","kind":"info","message":"Deployed"}"#
        try Data(payload.utf8).write(to: dir.appendingPathComponent(PCodeSessionAttention.attentionFilename))

        #expect(PCodeSessionAttention.load(sessionID: sid, root: root) == nil)
    }

    @Test func pathTraversalSessionIDRejected() {
        let root = FileManager.default.temporaryDirectory
        #expect(PCodeSessionAttention.attentionURL(sessionID: "../escape", root: root) == nil)
        #expect(PCodeSessionAttention.attentionURL(sessionID: "a/b", root: root) == nil)
    }

    @Test func sidebarStatusAndBoardIncludeAttention() {
        let resolved = PCodeSidebarStatus.resolve(hasAttention: true)
        #expect(resolved.activity == .waiting)

        let attn = PCodeSessionAttention(
            id: "a1",
            sessionID: "sess-1",
            kind: "question",
            message: "Need choice",
            question: "A or B?",
            options: ["A", "B"]
        )
        let snap = PCodeBoardSessionSnapshot(
            sessionID: "sess-1",
            paneID: nil,
            title: "My session",
            activity: .idle,
            failureReason: nil,
            isUnread: false,
            isOpenPane: false,
            isHosted: false,
            worktreeName: nil,
            planCompleted: 0,
            planTotal: 0,
            planHeadline: nil,
            updatedDate: Date(),
            attention: attn
        )
        let columns = PCodeTaskBoard.buildColumns(tasks: [], sessions: [snap])
        let inbox = columns[.needsYou] ?? []
        #expect(inbox.count == 1)
        #expect(inbox[0].needsYouReason == .attention(kind: "question", message: "Need choice — A or B?"))
    }

    @Test @MainActor func watcherDeliversForegroundToastAndSuppressesWhenViewing() {
        let watcher = PCodeNotificationWatcher(directory: FileManager.default.temporaryDirectory)
        var opened: PCodeSessionAttention?
        watcher.onEvent = { opened = $0 }
        watcher.isViewingSession = { $0 == "viewed-sess" }

        let other = PCodeSessionAttention(
            id: "t1",
            sessionID: "other-sess",
            kind: "question",
            message: "Pick a color",
            options: ["Red", "Blue"]
        )
        watcher.deliver(other, isAppActive: true)
        #expect(opened == other)
        #expect(watcher.activeToasts.count == 1)
        #expect(watcher.activeToasts[0].options == ["Red", "Blue"])

        let viewed = PCodeSessionAttention(
            id: "t2",
            sessionID: "viewed-sess",
            kind: "blocked",
            message: "Missing key"
        )
        watcher.deliver(viewed, isAppActive: true)
        #expect(opened == viewed)
        #expect(watcher.activeToasts.count == 1) // suppressed because user is already viewing it

        watcher.dismissToast(id: "t1")
        #expect(watcher.activeToasts.isEmpty)
    }

    @Test func summarizeInboxPromptIncludesScopeAndGuidelines() {
        let scoped = PCodeConductor.summarizeInboxPrompt(projectName: "pcode")
        #expect(scoped.contains("for pcode"))
        #expect(scoped.contains("list_workspace_sessions"))
        #expect(scoped.contains("attention"))

        let global = PCodeConductor.summarizeInboxPrompt(projectName: nil)
        #expect(global.contains("across my projects"))
    }
}
