import AppKit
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

/// A native pane's transcript parked off screen when another session is shown, and reused
/// when it comes back (`PCodeLiveTranscriptController.park()`, `PCodeParkedTranscripts`).
struct PCodeParkedTranscriptTests {
    private static let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)

    /// A sessions dir with `sessionID`'s journal holding `prompts` settled turns.
    private static func writeJournal(_ root: URL, _ sessionID: String, prompts: [String]) throws {
        let dir = root.appendingPathComponent(sessionID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        for (index, prompt) in prompts.enumerated() {
            let run = "run-\(index)"
            lines.append(#"{"version": 1, "kind": "turn_started", "prompt": "\#(prompt)", "run_id": "\#(run)"}"#)
            lines.append(#"{"version": 1, "kind": "Message", "markdown": "answer \#(index)", "run_id": "\#(run)"}"#)
            lines.append(#"{"version": 1, "kind": "turn_completed", "run_id": "\#(run)"}"#)
        }
        try (lines.joined(separator: "\n") + "\n")
            .write(to: dir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
    }

    private static func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-parked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// Suspends between checks so main-queue work (the disk preload's callback) runs.
    @MainActor private static func waitUntil(_ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor private static func controller(_ root: URL) -> PCodeLiveTranscriptController {
        PCodeLiveTranscriptController(retryInterval: 60, resolveSocketPath: { _, _ in nil }, sessionRoot: root)
    }

    @Test @MainActor func parkedTranscriptResumesWithItsRowsAndRedrawsWhenTheJournalMovedOn() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "parked-\(UUID().uuidString.prefix(8))"
        try Self.writeJournal(root, sid, prompts: ["one"])
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        let controller = Self.controller(root)
        defer { controller.detach() }

        controller.attach(sessionID: sid, documentView: doc)
        try await Self.waitUntil { !doc.items.isEmpty }
        let drawn = doc.items.map(\.id)
        #expect(!drawn.isEmpty)

        #expect(controller.park())
        #expect(controller.isParked)
        #expect(controller.isAttached(to: doc))
        #expect(doc.items.map(\.id) == drawn, "parking keeps the rows")

        // Shown again with the journal unchanged: rows kept, only the host is reached again.
        doc.setItems(doc.items + [PCodeTranscriptItem(
            id: "marker", payload: .note(text: "kept", tone: .info), spacingAfter: 0)], pinToBottom: true)
        controller.attach(sessionID: sid, documentView: doc)
        #expect(!controller.isParked)
        #expect(doc.items.map(\.id) == drawn + ["marker"], "resuming must not redraw")
        #expect(controller.connectionState == .starting)

        // The journal moved on while parked: shown again, it draws the new journal from disk.
        #expect(controller.park())
        try Self.writeJournal(root, sid, prompts: ["one", "two"])
        controller.attach(sessionID: sid, documentView: doc)
        #expect(!controller.isParked)
        try await Self.waitUntil { doc.items.count > drawn.count }
        #expect(!doc.items.contains { $0.id == "marker" })
        #expect(doc.items.count > drawn.count)
    }

    @Test @MainActor func onlyASettledSavedHistoryParks() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        let controller = Self.controller(root)
        defer { controller.detach() }
        // Nothing drawn from a journal (none on disk): there is nothing worth keeping.
        controller.attach(sessionID: "parked-missing", documentView: doc)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!controller.park())
        #expect(!controller.isParked)
        // Never attached at all.
        #expect(!Self.controller(root).park())
    }

    @Test func eventsThatDrawNothingKeepTheShownHistory() {
        #expect(!PCodeLiveTranscriptController.drawsRows(.sessionState(PCodeHostSessionDelta(busy: true))))
        #expect(!PCodeLiveTranscriptController.drawsRows(
            .sessionMetadata(model: "m", effort: "", context: "")))
        #expect(PCodeLiveTranscriptController.drawsRows(.message(markdown: "hi")))
        #expect(PCodeLiveTranscriptController.drawsRows(.conversationReset))
    }

    /// A native pane and its controller drawing a one-turn journal into a sized scroll view.
    private struct Parkable {
        let pane: PCodeSessionPane
        let controller: PCodeLiveTranscriptController
        let scroll: PCodeTranscriptScrollView
        let sessionID: String
        var entry: PCodeParkedTranscripts.Entry {
            .init(pane: pane, controller: controller, scrollView: scroll, theme: nil, typography: nil, typographyID: nil)
        }
    }

    @MainActor private static func parkable(
        _ root: URL, prompts: [String] = ["hello"], sessions: inout [PCodeComposerSession]
    ) async throws -> Parkable {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        sessions.append(session)
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: nil)
        let sid = "parked-\(UUID().uuidString.prefix(8))"
        try writeJournal(root, sid, prompts: prompts)
        let scroll = PCodeTranscriptScrollView(typography: PCodeTypography.shared, theme: theme)
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let controller = controller(root)
        controller.attach(sessionID: sid, documentView: scroll.transcriptDocumentView)
        try await waitUntil { !scroll.transcriptDocumentView.items.isEmpty }
        return Parkable(pane: pane, controller: controller, scroll: scroll, sessionID: sid)
    }

    @Test @MainActor func cacheHandsBackOnlyTranscriptsStillDrawnByTheirPaneAndKeepsAFew() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PCodeParkedTranscripts()
        var sessions: [PCodeComposerSession] = []
        defer { sessions.forEach { $0.stop() } }

        // Parked and taken back: the same view, ready to resume.
        let first = try await Self.parkable(root, sessions: &sessions)
        let (pane, controller, sid) = (first.pane, first.controller, first.sessionID)
        #expect(cache.park(first.entry))
        #expect(controller.isParked)
        #expect(cache.take(for: pane, sessionID: sid, hostID: nil)?.scrollView === first.scroll)
        #expect(cache.take(for: pane, sessionID: sid, hostID: nil) == nil, "taken once")

        // Attached elsewhere meanwhile (a live Peek): not handed back, and left attached there.
        #expect(cache.park(first.entry))
        let elsewhere = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        controller.attach(sessionID: "parked-other", documentView: elsewhere)
        #expect(cache.take(for: pane, sessionID: sid, hostID: nil) == nil)
        #expect(controller.isAttached(to: elsewhere))
        controller.detach()

        // Past capacity the oldest is let go, its controller detached.
        var parked: [Parkable] = []
        for _ in 0...PCodeParkedTranscripts.capacity {
            let next = try await Self.parkable(root, sessions: &sessions)
            #expect(cache.park(next.entry))
            parked.append(next)
        }
        #expect(cache.entries.count == PCodeParkedTranscripts.capacity)
        #expect(!parked[0].controller.isParked)
        #expect(parked[0].controller.isAttached(to: nil), "detached")
        #expect(cache.take(for: parked[0].pane, sessionID: parked[0].sessionID, hostID: nil) == nil)
        #expect(parked.last!.controller.isParked)
        // A closed pane's transcript goes too.
        cache.remove(parked.last!.pane)
        #expect(!parked.last!.controller.isParked)
        parked.forEach { $0.controller.detach() }
    }

    /// A parked view is handed back only for the session and host it shows, with its journal
    /// unchanged; otherwise it is let go and the pane starts a fresh view (never old rows).
    @Test @MainActor func cacheGivesAFreshViewWhenTheParkedOneShowsSomethingElse() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PCodeParkedTranscripts()
        var sessions: [PCodeComposerSession] = []
        defer { sessions.forEach { $0.stop() } }
        let p = try await Self.parkable(root, sessions: &sessions)
        defer { p.controller.detach() }
        let doc = p.scroll.transcriptDocumentView

        func parkAgain() async throws {
            if !p.controller.isAttached(to: doc) {
                p.controller.attach(sessionID: p.sessionID, documentView: doc)
                try await Self.waitUntil { !doc.items.isEmpty }
            }
            #expect(cache.park(p.entry))
        }

        // Another session (`/resume` aimed at the hidden pane).
        try await parkAgain()
        #expect(!p.controller.canResume(sessionID: "parked-elsewhere", hostID: nil))
        #expect(cache.take(for: p.pane, sessionID: "parked-elsewhere", hostID: nil) == nil)
        #expect(!p.controller.isParked)
        #expect(p.controller.isAttached(to: nil), "let go")
        #expect(cache.entries.isEmpty)

        // The host restarted under a new id.
        try await parkAgain()
        #expect(cache.take(for: p.pane, sessionID: p.sessionID, hostID: "abcd1234") == nil)
        #expect(p.controller.isAttached(to: nil))

        // The journal moved on while parked.
        try await parkAgain()
        try Self.writeJournal(root, p.sessionID, prompts: ["hello", "again"])
        #expect(cache.take(for: p.pane, sessionID: p.sessionID, hostID: nil) == nil)
        #expect(p.controller.isAttached(to: nil))

        // The same session, host and journal: handed back.
        try await parkAgain()
        #expect(p.controller.canResume(sessionID: p.sessionID, hostID: nil))
        #expect(cache.take(for: p.pane, sessionID: p.sessionID, hostID: nil)?.scrollView === p.scroll)
    }

    /// Parking drops the parked view's parsed-text caches, and a width change it saw off screen
    /// waits until it joins a window again.
    @Test @MainActor func parkingReleasesCachesAndWidthSettlesOnlyInAWindow() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PCodeParkedTranscripts()
        var sessions: [PCodeComposerSession] = []
        defer { sessions.forEach { $0.stop() } }
        let p = try await Self.parkable(
            root, prompts: (0..<12).map { "question \($0)" }, sessions: &sessions)
        defer { p.controller.detach() }
        let doc = p.scroll.transcriptDocumentView
        p.scroll.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        #expect(doc.attributedCacheCost > 0)

        #expect(cache.park(p.entry))
        #expect(doc.attributedCacheCost == 0)

        p.scroll.frame.size.width = 560
        p.scroll.layoutSubtreeIfNeeded()
        #expect(doc.isWidthSettling)
        try await Task.sleep(for: .milliseconds(Int(PCodeTranscriptDocumentView.widthSettleDelay * 1000) + 150))
        #expect(doc.isWidthSettling, "no window: nothing to mount yet")

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 480),
            styleMask: [.borderless], backing: .buffered, defer: true)
        defer { window.close() }
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(p.scroll)
        try await Self.waitUntil { !doc.isWidthSettling }
        #expect(!doc.isWidthSettling)
        p.scroll.removeFromSuperview()
    }
}
