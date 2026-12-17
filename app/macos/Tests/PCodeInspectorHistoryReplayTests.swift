import AppKit
import Combine
import Foundation
import SwiftUI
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

    @Test func historyCoversStrippedAndTruncatedObserverArguments() {
        let longArgs = String(repeating: "a", count: 8192) + "tail-beyond-8k"
        let truncatedArgs = String(repeating: "a", count: 8192) + PCodeHostEvent.observerArgumentTruncationNote
        let diskHistory: [PCodeHostEvent] = [
            .toolStarted(
                callID: "c1", parentCallID: "", name: "mcp_srv_tool", detail: "",
                command: "", purpose: "", arguments: longArgs, toolKind: "mcp"),
            .toolStarted(
                callID: "c2", parentCallID: "", name: "edit_file", detail: "a.swift",
                command: "", purpose: "", arguments: "{\"path\":\"a.swift\"}"),
        ]
        let welcomeCappedAndStripped: [PCodeHostEvent] = [
            .toolStarted(
                callID: "c1", parentCallID: "", name: "mcp_srv_tool", detail: "",
                command: "", purpose: "", arguments: truncatedArgs, toolKind: "mcp"),
            .toolStarted(
                callID: "c2", parentCallID: "", name: "edit_file", detail: "a.swift",
                command: "", purpose: "", arguments: ""),
        ]

        // Richer disk history covers capped/stripped observer welcome.
        #expect(PCodeHostEvent.history(diskHistory, covers: welcomeCappedAndStripped))
        #expect(!PCodeLiveTranscriptController.welcomeNeedsRedraw(
            shown: diskHistory, welcome: welcomeCappedAndStripped,
            showThinking: true, shownThinking: true))

        // Asymmetric: stripped welcome must NOT cover richer disk history (hydration still applies).
        #expect(!PCodeHostEvent.history(welcomeCappedAndStripped, covers: diskHistory))

        // Different arguments that are not an observer truncation do NOT match.
        let differentArgs: [PCodeHostEvent] = [
            .toolStarted(
                callID: "c1", parentCallID: "", name: "mcp_srv_tool", detail: "",
                command: "", purpose: "", arguments: "different", toolKind: "mcp"),
            welcomeCappedAndStripped[1],
        ]
        #expect(!PCodeHostEvent.history(diskHistory, covers: differentArgs))

        // Watermark skips redundant observer welcome after disk preload, but applies disk hydration
        // if a stripped welcome arrived first.
        var mark = PCodeInspectorHistoryWatermark()
        let firstDisk = mark.shouldApply(.history(diskHistory), sessionID: "s1")
        let secondWelcome = mark.shouldApply(.history(welcomeCappedAndStripped), sessionID: "s1")
        #expect(firstDisk)
        #expect(!secondWelcome)

        var hydrateMark = PCodeInspectorHistoryWatermark()
        let firstWelcome = hydrateMark.shouldApply(.history(welcomeCappedAndStripped), sessionID: "s1")
        let secondDisk = hydrateMark.shouldApply(.history(diskHistory), sessionID: "s1")
        #expect(firstWelcome)
        #expect(secondDisk)

        // CRLF boundary (Python slicing right after `\r` before `\n`, where Swift would fuse `\r\n`
        // into a single Character) and multi-byte UTF-8 truncation must both still be recognized.
        let crlfDiskArgs = String(repeating: "x", count: 8191) + "\r\ntail"
        let crlfCappedArgs = String(repeating: "x", count: 8191) + "\r" + PCodeHostEvent.observerArgumentTruncationNote
        let utf8DiskArgs = String(repeating: "é", count: 8192) + "🚀tail"
        let utf8CappedArgs = String(repeating: "é", count: 8192) + PCodeHostEvent.observerArgumentTruncationNote
        let unicodeDisk: [PCodeHostEvent] = [
            .toolStarted(callID: "u1", parentCallID: "", name: "mcp_srv_a", detail: "", command: "", purpose: "", arguments: crlfDiskArgs, toolKind: "mcp"),
            .toolStarted(callID: "u2", parentCallID: "", name: "mcp_srv_b", detail: "", command: "", purpose: "", arguments: utf8DiskArgs, toolKind: "mcp"),
        ]
        let unicodeWelcome: [PCodeHostEvent] = [
            .toolStarted(callID: "u1", parentCallID: "", name: "mcp_srv_a", detail: "", command: "", purpose: "", arguments: crlfCappedArgs, toolKind: "mcp"),
            .toolStarted(callID: "u2", parentCallID: "", name: "mcp_srv_b", detail: "", command: "", purpose: "", arguments: utf8CappedArgs, toolKind: "mcp"),
        ]
        #expect(PCodeHostEvent.history(unicodeDisk, covers: unicodeWelcome))
        #expect(!PCodeHostEvent.history(unicodeWelcome, covers: unicodeDisk))
    }

    @Test @MainActor func closedInspectorDefersNonChangeStoresAndFlushesOnOpenOrBackgroundJob() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "s-defer")
        pane.inspectorState.close()
        #expect(!pane.inspectorState.isOpen)

        let history: [PCodeHostEvent] = [
            .turnStarted(prompt: "check files", isSide: false, runID: "r1"),
            Self.edit("e1", path: "a.swift"),
            .toolStarted(
                callID: "ag1", parentCallID: "", name: "delegate_task", detail: "audit",
                command: "", purpose: "audit", arguments: "{\"task\":\"audit\"}"),
            .toolStarted(
                callID: "cmd1", parentCallID: "", name: "shell", detail: "echo hi",
                command: "echo hi", purpose: ""),
            .toolSummary(
                callID: "cmd1", parentCallID: "", name: "shell", detail: "echo hi",
                command: "echo hi", failed: false, elapsedSeconds: 0.1, error: "",
                result: "hi", isBackgroundJob: false),
            .turnEnded(status: .complete),
        ]

        pane.applyInspectorEvent(.history(history))
        // Titlebar diff chip data is immediately available while Activity/Files replay is deferred.
        #expect(pane.changesStore.sessionFiles.map(\.path) == ["a.swift"])
        #expect(pane.hasDeferredInspectorEvents)
        #expect(pane.agentsStore.agents.isEmpty)
        #expect(pane.commandsStore.commands.isEmpty)

        // Streaming text deltas and non-bg live events stay deferred while Inspector is closed.
        pane.applyInspectorEvent(.textDelta("streaming..."))
        pane.applyInspectorEvent(.toolStarted(
            callID: "cmd2", parentCallID: "", name: "shell", detail: "pwd",
            command: "pwd", purpose: ""))
        #expect(pane.hasDeferredInspectorEvents)
        #expect(pane.commandsStore.commands.isEmpty)

        // Opening the Inspector flushes history + buffered live events synchronously.
        pane.inspectorState.reveal()
        #expect(!pane.hasDeferredInspectorEvents)
        #expect(pane.agentsStore.agents.map(\.id) == ["ag1"])
        #expect(Set(pane.commandsStore.commands.map(\.id)) == ["cmd1", "cmd2"])

        // Closing again and receiving another history defers again, and a live failed background
        // job flushes immediately so the composer footer pill still appears.
        pane.inspectorState.close()
        let history2 = history + [Self.edit("e2", path: "b.swift")]
        pane.applyInspectorEvent(.history(history2))
        #expect(pane.hasDeferredInspectorEvents)
        pane.applyInspectorEvent(.toolSummary(
            callID: "bg1", parentCallID: "", name: "shell", detail: "make test",
            command: "make test", failed: true, elapsedSeconds: 1.0, error: "exit 1",
            result: nil, isBackgroundJob: true, exitCode: 1, isJobFinished: true))
        #expect(!pane.hasDeferredInspectorEvents)
        #expect(pane.commandsStore.postTurnFailedJobIDs.contains("bg1"))

        // A new `.history` while Inspector is closed clears any stale `postTurnFailedJobIDs`
        // badge even though the replay itself stays deferred.
        let history3 = history2 + [Self.edit("e3", path: "c.swift")]
        pane.applyInspectorEvent(.history(history3))
        #expect(pane.hasDeferredInspectorEvents)
        #expect(pane.commandsStore.postTurnFailedJobIDs.isEmpty)

        // A synchronous `shell` call that detaches into a background job via a `[jN · running · ...]`
        // marker flushes immediately so clicking the composer's jobs pill can focus it.
        pane.applyInspectorEvent(.toolStarted(
            callID: "sh-bg", parentCallID: "", name: "shell", detail: "sleep 60",
            command: "sleep 60", purpose: ""))
        #expect(pane.hasDeferredInspectorEvents)
        pane.applyInspectorEvent(.toolSummary(
            callID: "sh-bg", parentCallID: "", name: "shell", detail: "sleep 60",
            command: "sleep 60", failed: false, elapsedSeconds: 0.2, error: "",
            result: "started\n[j1 · running · 0.2s]", isBackgroundJob: false))
        #expect(!pane.hasDeferredInspectorEvents)
        #expect(pane.commandsStore.commands.contains { $0.id == "sh-bg" && $0.isRunning && $0.isBackgroundJob })

        // Conversation reset clears deferred state cleanly.
        pane.inspectorState.close()
        pane.applyInspectorEvent(.history(history))
        #expect(pane.hasDeferredInspectorEvents)
        pane.applyInspectorEvent(.conversationReset)
        #expect(!pane.hasDeferredInspectorEvents)
        #expect(pane.agentsStore.agents.isEmpty)
        #expect(pane.commandsStore.commands.isEmpty)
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

    @Test @MainActor func bootReplayKeepsPreloadedRowsUntilHistoryChanges() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "boot-\(UUID().uuidString.prefix(8))"
        try Self.writeJournal(root, sid, prompts: ["one"])
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        let controller = Self.controller(root)
        defer { controller.detach() }
        controller.attach(sessionID: sid, documentView: doc)
        try await Self.waitUntil { !doc.items.isEmpty }
        let initial = doc.items.map(\.id)
        try #require(!initial.isEmpty)
        let history: [PCodeHostEvent] = [
            .turnStarted(prompt: "one", isSide: false, runID: "run-0"),
            .message(markdown: "answer 0"), .turnEnded(status: .complete),
        ]
        controller.receiveHostEvent(.history(history))
        #expect(doc.items.map(\.id) == initial)

        let replacement: [PCodeHostEvent] = [
            .turnStarted(prompt: "two", isSide: false, runID: "run-1"),
            .message(markdown: "new answer"), .turnEnded(status: .complete),
        ]
        controller.receiveHostEvent(.history(replacement))
        let changed = doc.items.map(\.id)
        #expect(changed != initial)
        #expect(doc.items.first?.turnID == "run-1")
        controller.receiveHostEvent(.history(replacement))
        #expect(doc.items.map(\.id) == changed)
        controller.receiveHostEvent(.turnStarted(prompt: "live", isSide: false, runID: "run-2"))
        #expect(doc.items.last?.turnID == "run-2")
        controller.receiveHostEvent(.history(replacement))
        #expect(doc.items.count == changed.count)
        #expect(doc.items.first?.turnID == "run-1")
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

    @Test(.timeLimit(.minutes(1))) @MainActor
    func busyRemountKeepsWorkerDraftAcrossDiskWelcomeAndEditHydration() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "busy-\(UUID().uuidString.prefix(8))"
        let dir = root.appendingPathComponent(sid)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settled = [
            ["kind": "turn_started", "prompt": "Write", "run_id": "first"],
            ["kind": "ToolStarted", "call_id": "edit", "name": "write_file"],
            ["kind": "ToolSummary", "call_id": "edit", "name": "write_file"],
            ["kind": "turn_completed", "run_id": "first"],
        ]
        // An older host omits edit arguments. Disk has them, but also the open turn,
        // which the observer sends separately in calls (without a run ID).
        let worker = ["call_id": "review", "name": "delegate_task", "purpose": "checking"]
        var disk = settled
        disk[1]["arguments"] = #"{"path":"New.swift","content":"Hello"}"#
        disk.append(["kind": "turn_started", "prompt": "Review", "run_id": "second"])
        disk.append(worker.merging(["kind": "ToolStarted"]) { _, new in new })
        let journal = dir.appendingPathComponent("transcript.jsonl")
        let lines = try disk.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(to: journal, atomically: true, encoding: .utf8)
        _ = PCodeJournalCache.shared.loadSync(sessionID: sid, path: journal.path)
        func event(_ kind: String, _ fields: [String: String]) -> [Any] {
            ["turn_event", [["$event": ["kind": kind, "fields": fields]]], [String: Any]()]
        }
        let calls: [[Any]] = [
            ["turn_started", ["Review"], [String: Any]()],
            event("ToolStarted", worker),
            event("ChildText", ["call_id": "review", "text": "In progress"]),
            event("WorkerStatus", ["call_id": "review", "worker_id": "w1", "status": "waiting", "question": "Ready?"]),
        ]
        let ready: [String: Any] = ["type": "ready", "version": 1, "id": "deadbeef", "session_id": sid,
                                    "state": "working", "history": settled, "calls": calls]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: ready), as: UTF8.self) + "\n"
        let path = "/tmp/pcode-busy-\(UUID().uuidString.prefix(8)).sock"
        let server = try MockWelcomeHostSocket(path: path, welcomeLine: line)
        defer { server.close() }

        let session = PCodeComposerSession(directory: dir.path, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir.path, sessionID: sid)
        pane.inspectorState.close()
        pane.applyInspectorEvent(.history(settled.compactMap(PCodeHostEventDecoder.decodeJournalRecord)))
        pane.applyInspectorEvent(.turnStarted(prompt: "Review", isSide: false, runID: ""))
        pane.applyInspectorEvent(.toolStarted(callID: "review", parentCallID: "", name: "delegate_task",
                                             detail: "", command: "", purpose: "checking"))
        let overview = pane.agentsStore.overview
        overview.open(callID: "review")
        overview.toggleExpanded()
        let input = overview.input(for: "review")
        input.draft = "Not yet"
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60, resolveSocketPath: { _, _ in path }, resolveShowThinking: { _, _ in false }, sessionRoot: root)
        defer { controller.detach() }
        let host = NSHostingView(rootView: PCodeLiveTranscriptRepresentable(
            sessionID: sid, hostID: "deadbeef", theme: Self.theme, typography: .shared,
            controller: controller, nativePane: pane))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.layoutIfNeeded()
        // The representable enqueues attach on the main queue. Under load it may not
        // even start within a polling deadline. Await the edit published by hydration.
        var edits = pane.changesStore.$sessionFiles.filter { !$0.isEmpty }.values.makeAsyncIterator()
        let hydrated = await edits.next()
        #expect(controller.connectionState == .connected)
        #expect(hydrated?.map(\.path) == ["New.swift"])
        #expect(overview.mode == .expanded)
        #expect(overview.focusedID == "review")
        #expect(overview.input(for: "review") === input)
        #expect(overview.input(for: "review").draft == "Not yet")
        #expect(pane.agentsStore.agent(for: "review")?.pendingQuestion == "Ready?")
        #expect(pane.agentsStore.streamEvents(for: "review") == [.textDelta("In progress")])
        controller.receiveHostEvent(.turnEnded(status: .complete))
        #expect(overview.input(for: "review").draft.isEmpty)
    }

    /// A live host welcome always includes a non-drawing `state` catch-up call and may cap or
    /// strip `ToolStarted.arguments`. Neither may trigger a duplicate history load or prevent
    /// `park()` from keeping the transcript for warm switching.
    @Test @MainActor func liveWelcomeWithStateCatchUpAndCappedArgsStaysParkableWithoutRedraw() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "parked-live-\(UUID().uuidString.prefix(8))"
        let dir = root.appendingPathComponent(sid)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let longArgs = String(repeating: "x", count: 8192) + "extra-on-disk"
        let cappedArgs = String(repeating: "x", count: 8192) + PCodeHostEvent.observerArgumentTruncationNote
        let journalLines = [
            #"{"version": 1, "kind": "turn_started", "prompt": "check tool", "run_id": "run-0"}"#,
            #"{"version": 1, "kind": "ToolStarted", "call_id": "c1", "name": "mcp_srv_fetch", "tool_kind": "mcp", "arguments": "\#(longArgs)", "run_id": "run-0"}"#,
            #"{"version": 1, "kind": "ToolSummary", "call_id": "c1", "name": "mcp_srv_fetch", "failed": false, "run_id": "run-0"}"#,
            #"{"version": 1, "kind": "Message", "markdown": "done", "run_id": "run-0"}"#,
            #"{"version": 1, "kind": "turn_completed", "run_id": "run-0"}"#,
        ]
        let journalPath = dir.appendingPathComponent("transcript.jsonl").path
        try (journalLines.joined(separator: "\n") + "\n")
            .write(toFile: journalPath, atomically: true, encoding: .utf8)
        // Pre-warm the journal cache so disk preload deterministically runs before the socket welcome.
        _ = PCodeJournalCache.shared.loadSync(sessionID: sid, path: journalPath)

        let welcomeHistory: [[String: Any]] = [
            ["kind": "turn_started", "prompt": "check tool", "run_id": "run-0"],
            ["kind": "ToolStarted", "call_id": "c1", "name": "mcp_srv_fetch", "tool_kind": "mcp", "arguments": cappedArgs, "run_id": "run-0"],
            ["kind": "ToolSummary", "call_id": "c1", "name": "mcp_srv_fetch", "failed": false, "run_id": "run-0"],
            ["kind": "Message", "markdown": "done", "run_id": "run-0"],
            ["kind": "turn_completed", "run_id": "run-0"],
        ]
        let welcomeObj: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": sid,
            "state": "idle",
            "paced_scrollback": "rows",
            "show_thinking": "off",
            "history": welcomeHistory,
            "calls": [["state", [["busy": false]], [String: Any]()]],
        ]
        let welcomeData = try JSONSerialization.data(withJSONObject: welcomeObj)
        let welcomeLine = String(decoding: welcomeData, as: UTF8.self) + "\n"

        let sockPath = "/tmp/pcode-park-live-\(UUID().uuidString.prefix(8)).sock"
        let server = try MockWelcomeHostSocket(path: sockPath, welcomeLine: welcomeLine)
        defer { server.close() }

        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60,
            resolveSocketPath: { _, _ in sockPath },
            resolveShowThinking: { _, _ in false },
            sessionRoot: root)
        defer { controller.detach() }

        var historyEventsReceived = 0
        controller.onHostEvent = { event in
            if case .history = event { historyEventsReceived += 1 }
        }

        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { controller.connectionState == .connected && !doc.items.isEmpty }
        // Only the disk preload (or single history) ran; welcome with capped args did not redraw.
        #expect(historyEventsReceived == 1)

        // Marker proves welcome did not wipe and redraw on resume either.
        let marker = PCodeTranscriptItem(id: "park-marker", payload: .note(text: "kept", tone: .info), spacingAfter: 0)
        doc.setItems(doc.items + [marker], pinToBottom: true)

        #expect(controller.park(), "non-drawing state catch-up call must not block parking")
        #expect(controller.isParked)

        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { controller.connectionState == .connected }
        #expect(doc.items.contains { $0.id == "park-marker" }, "resuming parked transcript must not redraw")
        #expect(historyEventsReceived == 1, "resuming parked transcript must not replay history")
    }
}

/// Minimal Unix socket server that sends one `welcome` line per connection and keeps the socket
/// open until closed, so live attach/park/resume flows stay `.connected`.
private final class MockWelcomeHostSocket: @unchecked Sendable {
    private let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var clients: [Int32] = []
    private var closed = false

    init(path: String, welcomeLine: String) throws {
        self.path = path
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
            raw[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        let listener = fd
        let payload = Array(welcomeLine.utf8)
        Thread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { break }
                lock.lock()
                let isClosed = closed
                if !isClosed { clients.append(client) }
                lock.unlock()
                if isClosed {
                    Darwin.close(client)
                    break
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var buf = [UInt8](repeating: 0, count: 4096)
                _ = read(client, &buf, buf.count)
                payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let written = Darwin.write(client, base.advanced(by: offset), raw.count - offset)
                        if written > 0 {
                            offset += written
                        } else if written < 0 && errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                }
            }
        }.start()
    }

    func close() {
        lock.lock()
        closed = true
        let openClients = clients
        clients.removeAll()
        lock.unlock()
        for c in openClients { Darwin.close(c) }
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        unlink(path)
    }
}
