import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Pcode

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

    @Test func coversHandlesCanonicalUnicodeEqualCountBranchesAndAllEventCases() {
        let nfc = "caf\u{00E9}" // café (composed)
        let nfd = "cafe\u{0301}" // cafe + combining acute (decomposed)
        #expect(nfc.utf8.count != nfd.utf8.count)
        #expect(PCodeHostEvent.fastStringEqual(nfc, nfd))
        #expect(!PCodeHostEvent.fastStringEqual(nfc, "cafe"))

        // Canonical Unicode equivalence across normal event fields and nested structs.
        var ctxNFC = PCodeSessionContext()
        ctxNFC.instructionFiles = ["/\(nfc)/AGENTS.md"]
        ctxNFC.skills = [nfc]
        ctxNFC.mcpServers = [PCodeSessionContext.MCPServer(name: nfc, isEnabled: true)]
        ctxNFC.sandbox = "on"
        ctxNFC.branch = nfc
        ctxNFC.isWorktree = true

        var ctxNFD = PCodeSessionContext()
        ctxNFD.instructionFiles = ["/\(nfd)/AGENTS.md"]
        ctxNFD.skills = [nfd]
        ctxNFD.mcpServers = [PCodeSessionContext.MCPServer(name: nfd, isEnabled: true)]
        ctxNFD.sandbox = "on"
        ctxNFD.branch = nfd
        ctxNFD.isWorktree = true

        let planNFC = [PCodePlanItem(
            id: "1", content: nfc, status: "pending", activeForm: nfc,
            size: nfc, parentID: nfc, dependsOn: [nfc])]
        let planNFD = [PCodePlanItem(
            id: "1", content: nfd, status: "pending", activeForm: nfd,
            size: nfd, parentID: nfd, dependsOn: [nfd])]

        let deltaNFC = PCodeHostSessionDelta(
            busy: true, promptState: nfc, turnOutcome: nfc,
            queuedPrompts: [nfc], queuedModes: ["queue"])
        let deltaNFD = PCodeHostSessionDelta(
            busy: true, promptState: nfd, turnOutcome: nfd,
            queuedPrompts: [nfd], queuedModes: ["queue"])

        let teamNFC = PCodeModelTeamInfo(name: nfc, lead: "p:\(nfc)", worker: "p:\(nfc)")
        let teamNFD = PCodeModelTeamInfo(name: nfd, lead: "p:\(nfd)", worker: "p:\(nfd)")

        let canonicalPairs: [(PCodeHostEvent, PCodeHostEvent)] = [
            (.turnStarted(prompt: nfc, isSide: false, runID: "r1", continuation: .checkpoint, source: nfc),
             .turnStarted(prompt: nfd, isSide: false, runID: "r1", continuation: .checkpoint, source: nfd)),
            (.textDelta(nfc), .textDelta(nfd)),
            (.message(markdown: nfc), .message(markdown: nfd)),
            (.thinkingDelta(nfc), .thinkingDelta(nfd)),
            (.thinking(text: nfc, elapsedSeconds: 0.5), .thinking(text: nfd, elapsedSeconds: 0.5)),
            (.toolStarted(
                callID: "c1", parentCallID: "", name: "shell", detail: nfc, command: nfc,
                purpose: nfc, arguments: nfc, agent: nfc, task: nfc, activity: nfc,
                isBackgroundJob: false, toolKind: "shell", mcpServer: nfc, mcpTool: nfc),
             .toolStarted(
                callID: "c1", parentCallID: "", name: "shell", detail: nfd, command: nfd,
                purpose: nfd, arguments: nfd, agent: nfd, task: nfd, activity: nfd,
                isBackgroundJob: false, toolKind: "shell", mcpServer: nfd, mcpTool: nfd)),
            (.toolSummary(
                callID: "c1", parentCallID: "", name: "shell", detail: nfc, command: nfc,
                failed: false, elapsedSeconds: 1.0, error: nfc, result: nfc,
                isBackgroundJob: false, exitCode: 0, isJobFinished: false, toolKind: "shell",
                mcpServer: nfc, mcpTool: nfc, outcome: nfc, purpose: nfc),
             .toolSummary(
                callID: "c1", parentCallID: "", name: "shell", detail: nfd, command: nfd,
                failed: false, elapsedSeconds: 1.0, error: nfd, result: nfd,
                isBackgroundJob: false, exitCode: 0, isJobFinished: false, toolKind: "shell",
                mcpServer: nfd, mcpTool: nfd, outcome: nfd, purpose: nfd)),
            (.commandOutput(callID: "c1", command: nfc, output: nfc),
             .commandOutput(callID: "c1", command: nfd, output: nfd)),
            (.editPreview(callID: "c1", path: nfc, text: nfc, kind: "edit", successor: nfc),
             .editPreview(callID: "c1", path: nfd, text: nfd, kind: "edit", successor: nfd)),
            (.editCompleted(
                callID: "c1", parentCallID: "", path: nfc, operation: "edit", patch: nfc,
                added: 1, removed: 0, truncated: false),
             .editCompleted(
                callID: "c1", parentCallID: "", path: nfd, operation: "edit", patch: nfd,
                added: 1, removed: 0, truncated: false)),
            (.workerStatus(
                callID: "c1", workerID: "w1", question: nfc, answered: false, status: nfc,
                fallback: nfc, tokens: 10, review: nfc, workspace: nfc, model: nfc,
                lead: nfc, reason: nfc),
             .workerStatus(
                callID: "c1", workerID: "w1", question: nfd, answered: false, status: nfd,
                fallback: nfd, tokens: 10, review: nfd, workspace: nfd, model: nfd,
                lead: nfd, reason: nfd)),
            (.childText(callID: "c1", text: nfc, thinking: true, start: false),
             .childText(callID: "c1", text: nfd, thinking: true, start: false)),
            (.childPlan(callID: "c1", items: planNFC), .childPlan(callID: "c1", items: planNFD)),
            (.turnEnded(status: .failed, error: nfc), .turnEnded(status: .failed, error: nfd)),
            (.user(text: nfc, source: nfc), .user(text: nfd, source: nfd)),
            (.shellResult(command: nfc, output: nfc, failed: false, elapsedSeconds: 0.2),
             .shellResult(command: nfd, output: nfd, failed: false, elapsedSeconds: 0.2)),
            (.dropOutput(callID: nfc), .dropOutput(callID: nfd)),
            (.note(nfc), .note(nfd)),
            (.warning(nfc), .warning(nfd)),
            (.error(nfc), .error(nfd)),
            (.conversationReset, .conversationReset),
            (.history([.message(markdown: nfc)]), .history([.message(markdown: nfd)])),
            (.sessionState(deltaNFC), .sessionState(deltaNFD)),
            (.sessionChanged(nfc), .sessionChanged(nfd)),
            (.thinkingMode(nfc), .thinkingMode(nfd)),
            (.sessionMetadata(model: nfc, effort: nfc, context: nfc, rateLimitFallbackFrom: nfc, team: teamNFC),
             .sessionMetadata(model: nfd, effort: nfd, context: nfd, rateLimitFallbackFrom: nfd, team: teamNFD)),
            (.sessionContext(ctxNFC), .sessionContext(ctxNFD)),
        ]
        for (lhs, rhs) in canonicalPairs {
            #expect(lhs.covers(rhs), "expected \(lhs) to cover \(rhs)")
            #expect(rhs.covers(lhs), "expected \(rhs) to cover \(lhs)")
        }

        // Mismatched cases and differing scalar/nested fields must return false.
        #expect(!PCodeHostEvent.note(nfc).covers(.warning(nfc)))
        #expect(!PCodeHostEvent.turnEnded(status: .complete, error: nil).covers(.turnEnded(status: .failed, error: nil)))
        #expect(!PCodeHostEvent.sessionContext(ctxNFC).covers(.sessionContext(PCodeSessionContext())))

        // Equal-count `/tree` branch switch: same length, different branch content.
        let branchA: [PCodeHostEvent] = [
            .turnStarted(prompt: "Branch A", isSide: false, runID: "rA"),
            .message(markdown: "Answer A"),
            .turnEnded(status: .complete),
        ]
        let branchB: [PCodeHostEvent] = [
            .turnStarted(prompt: "Branch B", isSide: false, runID: "rB"),
            .message(markdown: "Answer B"),
            .turnEnded(status: .complete),
        ]
        #expect(branchA.count == branchB.count)
        #expect(!PCodeHostEvent.history(branchA, covers: branchB))

        // Asymmetric `.toolStarted.arguments`: empty/truncated covered by full, never reversed.
        let fullTool: PCodeHostEvent = .toolStarted(
            callID: "t1", parentCallID: "", name: "mcp_s_t", detail: "", command: "", purpose: "",
            arguments: String(repeating: "z", count: 8192) + "-extra", toolKind: "mcp")
        let strippedTool: PCodeHostEvent = .toolStarted(
            callID: "t1", parentCallID: "", name: "mcp_s_t", detail: "", command: "", purpose: "",
            arguments: "", toolKind: "mcp")
        let truncatedTool: PCodeHostEvent = .toolStarted(
            callID: "t1", parentCallID: "", name: "mcp_s_t", detail: "", command: "", purpose: "",
            arguments: String(repeating: "z", count: 8192) + PCodeHostEvent.observerArgumentTruncationNote,
            toolKind: "mcp")
        let differentTool: PCodeHostEvent = .toolStarted(
            callID: "t1", parentCallID: "", name: "mcp_s_t", detail: "", command: "", purpose: "",
            arguments: "other", toolKind: "mcp")
        #expect(fullTool.covers(strippedTool))
        #expect(!strippedTool.covers(fullTool))
        #expect(fullTool.covers(truncatedTool))
        #expect(!truncatedTool.covers(fullTool))
        #expect(!fullTool.covers(differentTool))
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
        let deadline = Date().addingTimeInterval(20)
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

    /// A session mid-turn on a host that stays up, with its journal's one settled turn.
    private static func busyHost(_ root: URL, _ sid: String) throws -> (server: MockWelcomeHostSocket, path: String) {
        try writeJournal(root, sid, prompts: ["one"])
        let ready: [String: Any] = [
            "type": "ready", "version": 1, "id": "deadbeef", "session_id": sid, "state": "working",
            "history": [
                ["kind": "turn_started", "prompt": "one", "run_id": "run-0"],
                ["kind": "Message", "markdown": "answer 0", "run_id": "run-0"],
                ["kind": "turn_completed", "run_id": "run-0"],
            ],
            "calls": [["turn_started", ["Live"], [String: Any]()], messageCall("first live note")],
        ]
        let path = "/tmp/pcode-warm-\(UUID().uuidString.prefix(8)).sock"
        return (try MockWelcomeHostSocket(path: path, welcomeLine: try jsonLine(ready)), path)
    }

    private static func messageCall(_ text: String) -> [Any] {
        ["turn_event", [["$event": ["kind": "Message", "fields": ["markdown": text]]]], [String: Any]()]
    }

    private static func jsonLine(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
    }

    /// A running session's rows can't be matched to its journal again, so its transcript stays
    /// connected off screen: coming back shows the same rows plus whatever arrived meanwhile,
    /// with no reload and no second connection.
    @Test @MainActor func aRunningTranscriptStaysConnectedOffScreenAndResumesInPlace() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "warm-\(UUID().uuidString.prefix(8))"
        let host = try Self.busyHost(root, sid)
        defer { host.server.close() }
        let scroll = PCodeTranscriptScrollView(typography: PCodeTypography.shared, theme: Self.theme)
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let doc = scroll.transcriptDocumentView
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60, resolveSocketPath: { _, _ in host.path }, resolveShowThinking: { _, _ in false },
            sessionRoot: root)
        defer { controller.detach() }
        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { controller.connectionState == .connected && controller.sessionState.busy }
        let before = doc.rawItems.map(\.id)

        #expect(controller.park())
        #expect(controller.isWarm && !controller.isParked)
        #expect(doc.isParkedUnmounted)
        #expect(!controller.canResume(sessionID: "other", hostID: "deadbeef"))
        #expect(!controller.canResume(sessionID: sid, hostID: "feedface"))

        // The journal moving on and new events don't make it stale.
        try Self.writeJournal(root, sid, prompts: ["one", "Live"])
        host.server.send(try Self.jsonLine([
            "type": "notify", "method": "turn_event",
            "args": [["$event": ["kind": "Message", "fields": ["markdown": "while away"]]]],
            "kwargs": [String: Any](),
        ]))
        try await Self.waitUntil { doc.rawItems.count > before.count }
        #expect(Array(doc.rawItems.map(\.id).prefix(before.count)) == before)
        #expect(doc.isParkedUnmounted, "nothing mounts until it is back in a window")
        #expect(controller.canResume(sessionID: sid, hostID: "deadbeef"))

        let away = doc.rawItems.map(\.id)
        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        #expect(!controller.isWarm)
        #expect(doc.rawItems.map(\.id) == away)
        #expect(controller.connectionState == .connected)
        #expect(host.server.connectionCount == 1)

        // A host that stops while nobody is looking is let go, not relaunched.
        #expect(controller.park())
        var relaunches = 0
        controller.onRequestRelaunch = { _, _ in relaunches += 1; return .keepWaiting }
        host.server.closeClients()
        try await Self.waitUntil { !controller.isWarm }
        #expect(controller.isAttached(to: nil))
        #expect(relaunches == 0)
    }

    /// Warm transcripts each keep a connection, so only a few are kept, and not for long.
    @Test @MainActor func warmTranscriptsAreFewAndExpire() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PCodeParkedTranscripts()
        var servers: [MockWelcomeHostSocket] = []
        var sessions: [PCodeComposerSession] = []
        var kept: [(PCodeSessionPane, PCodeLiveTranscriptController)] = []
        defer {
            kept.forEach { $0.1.detach() }
            sessions.forEach { $0.stop() }
            servers.forEach { $0.close() }
        }
        for _ in 0...PCodeParkedTranscripts.warmCapacity {
            let sid = "warm-\(UUID().uuidString.prefix(8))"
            let host = try Self.busyHost(root, sid)
            servers.append(host.server)
            let dir = FileManager.default.temporaryDirectory.path
            let session = PCodeComposerSession(
                directory: dir, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
            sessions.append(session)
            let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: nil)
            let scroll = PCodeTranscriptScrollView(typography: PCodeTypography.shared, theme: Self.theme)
            let controller = PCodeLiveTranscriptController(
                retryInterval: 60, resolveSocketPath: { _, _ in host.path }, resolveShowThinking: { _, _ in false },
                sessionRoot: root)
            controller.attach(sessionID: sid, hostID: "deadbeef", documentView: scroll.transcriptDocumentView)
            try await Self.waitUntil { controller.connectionState == .connected }
            #expect(cache.park(.init(
                pane: pane, controller: controller, scrollView: scroll,
                theme: nil, typography: nil, typographyID: nil)))
            kept.append((pane, controller))
        }
        #expect(cache.entries.count == PCodeParkedTranscripts.warmCapacity)
        #expect(kept[0].1.isAttached(to: nil), "the oldest made room")
        #expect(kept.dropFirst().allSatisfy { $0.1.isWarm })

        cache.releaseExpiredWarm(now: Date())
        #expect(cache.entries.count == PCodeParkedTranscripts.warmCapacity)
        cache.releaseExpiredWarm(now: Date().addingTimeInterval(PCodeParkedTranscripts.warmLifetime + 1))
        #expect(cache.entries.isEmpty)
        #expect(kept.allSatisfy { !$0.1.isWarm })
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

    /// Memory pressure lets parked transcripts go: all but the newest few on a warning, every
    /// one when critical, each controller detached as when it falls out past capacity.
    @Test @MainActor func memoryPressureLetsParkedTranscriptsGo() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PCodeParkedTranscripts()
        var sessions: [PCodeComposerSession] = []
        defer { sessions.forEach { $0.stop() } }
        var parked: [Parkable] = []
        for _ in 0..<PCodeParkedTranscripts.capacity {
            let next = try await Self.parkable(root, sessions: &sessions)
            #expect(cache.park(next.entry))
            parked.append(next)
        }
        defer { parked.forEach { $0.controller.detach() } }
        let keep = PCodeParkedTranscripts.capacity / 4
        cache.trim(for: .warning)
        #expect(cache.entries.count == keep)
        #expect(parked.prefix(parked.count - keep).allSatisfy { $0.controller.isAttached(to: nil) })
        #expect(parked.suffix(keep).allSatisfy { $0.controller.isParked })
        cache.trim(for: .critical)
        #expect(cache.entries.isEmpty)
        #expect(parked.allSatisfy { !$0.controller.isParked })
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

    /// Parking drops the parked view's row views and the parsed text of rows not on screen, and
    /// a width change it saw off screen waits until it joins a window again.
    @Test @MainActor func parkingReleasesCachesAndWidthSettlesOnlyInAWindow() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PCodeParkedTranscripts()
        var sessions: [PCodeComposerSession] = []
        defer { sessions.forEach { $0.stop() } }
        let p = try await Self.parkable(
            root, prompts: (0..<40).map { "question \($0)" }, sessions: &sessions)
        defer { p.controller.detach() }
        let doc = p.scroll.transcriptDocumentView
        p.scroll.layoutSubtreeIfNeeded()
        doc.measureOffscreenRows(budget: 10)
        let cachedCost = doc.attributedCache.cost
        #expect(cachedCost > 0)
        let shownIDs = Set(doc.items.map(\.id).filter { doc.mountedRow(forItemID: $0) != nil })
        #expect(!shownIDs.isEmpty && shownIDs.count < doc.items.count)

        #expect(cache.park(p.entry))
        #expect(doc.attributedCache.cost < cachedCost)
        #expect(doc.mountedRowCount == 0)
        #expect(doc.items.allSatisfy { shownIDs.contains($0.id) || doc.attributedCache.value(for: $0.id) == nil })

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
        #expect(doc.mountedRowCount > 0, "rows mount again in a window")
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
        // The worker is still listed after the turn, so its unsent reply stays too.
        controller.receiveHostEvent(.turnEnded(status: .complete))
        #expect(overview.input(for: "review").draft == "Not yet")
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

    @Test func decodeWelcomeChecksExpectedHistoryAndPreparesEqualCountBranchChanges() {
        let branchA: [PCodeHostEvent] = [
            .turnStarted(prompt: "Branch A", isSide: false, runID: "rA"),
            .message(markdown: "Answer A"),
            .turnEnded(status: .complete),
        ]
        let branchARecords: [[String: Any]] = [
            ["kind": "turn_started", "prompt": "Branch A", "run_id": "rA"],
            ["kind": "Message", "markdown": "Answer A", "run_id": "rA"],
            ["kind": "turn_completed", "run_id": "rA"],
        ]
        let branchBRecords: [[String: Any]] = [
            ["kind": "turn_started", "prompt": "Branch B", "run_id": "rB"],
            ["kind": "Message", "markdown": "Answer B", "run_id": "rB"],
            ["kind": "turn_completed", "run_id": "rB"],
        ]

        // Matching expectedHistory skips `prepareHistory` and records the checked token.
        let matching = PCodeHostSocketClient.decodeWelcome(
            ["type": "ready", "version": 1, "id": "deadbeef", "history": branchARecords],
            expectedHistory: .init(token: 7, events: branchA))
        #expect(matching.checkedExpectedHistoryToken == 7)
        #expect(matching.matchesExpectedHistory)
        #expect(matching.preparedHistory == nil)

        // Equal-count `/tree` switch: same event count, different content -> must prepare off-thread!
        let switched = PCodeHostSocketClient.decodeWelcome(
            ["type": "ready", "version": 1, "id": "deadbeef", "history": branchBRecords],
            expectedHistory: .init(token: 7, events: branchA))
        #expect(switched.checkedExpectedHistoryToken == 7)
        #expect(!switched.matchesExpectedHistory)
        #expect(switched.preparedHistory != nil)

        // Without expectedHistory, non-empty welcome prepares off-thread and leaves token nil.
        let cold = PCodeHostSocketClient.decodeWelcome(
            ["type": "ready", "version": 1, "id": "deadbeef", "history": branchARecords])
        #expect(cold.checkedExpectedHistoryToken == nil)
        #expect(!cold.matchesExpectedHistory)
        #expect(cold.preparedHistory != nil)

        // Spurious `history_unchanged: true` when `known_history` was never sent must NOT
        // fall back to `expectedHistory.token` or report a match.
        let spuriousUnchanged = PCodeHostSocketClient.decodeWelcome(
            [
                "type": "ready",
                "version": 1,
                "id": "deadbeef",
                "history_unchanged": true,
                "history": [],
            ],
            expectedHistory: .init(token: 7, events: branchA),
            sentKnownHistoryToken: nil)
        #expect(spuriousUnchanged.historyUnchanged)
        #expect(spuriousUnchanged.checkedExpectedHistoryToken == nil)
        #expect(!spuriousUnchanged.matchesExpectedHistory)
        #expect(spuriousUnchanged.preparedHistory == nil)

        // When `known_history` was actually sent, `checkedExpectedHistoryToken` records that token.
        let verifiedUnchanged = PCodeHostSocketClient.decodeWelcome(
            [
                "type": "ready",
                "version": 1,
                "id": "deadbeef",
                "history_unchanged": true,
                "history": [],
            ],
            expectedHistory: .init(token: 9, events: branchA),
            sentKnownHistoryToken: 7)
        #expect(verifiedUnchanged.historyUnchanged)
        #expect(verifiedUnchanged.checkedExpectedHistoryToken == 7)
        #expect(verifiedUnchanged.matchesExpectedHistory)
    }

    @Test @MainActor func clearForConversationResetInvalidatesShownHistoryTokenAndStamp() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "reset-tok-\(UUID().uuidString.prefix(8))"
        try Self.writeJournal(root, sid, prompts: ["first"])

        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        let controller = Self.controller(root)
        defer { controller.detach() }

        let initialToken = controller.shownHistoryToken
        controller.attach(sessionID: sid, documentView: doc)
        try await Self.waitUntil { !doc.items.isEmpty && controller.shownHistoryStamp != nil }
        let afterPreloadToken = controller.shownHistoryToken
        #expect(afterPreloadToken > initialToken)
        #expect(controller.shownHistoryStamp?.sessionID == sid)
        #expect(controller.shownHistoryStamp?.activeNode == "run-0")

        controller.clearForConversationReset()
        #expect(controller.shownHistoryToken > afterPreloadToken)
        #expect(controller.shownHistoryStamp == nil)
        #expect(doc.items.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func updateExpectedHistoryCoversColdOpenRaceBeforeWelcomeDecodes() async throws {
        let historyRecords: [[String: Any]] = [
            ["kind": "turn_started", "prompt": "Race", "run_id": "r1"],
            ["kind": "Message", "markdown": "Done", "run_id": "r1"],
            ["kind": "turn_completed", "run_id": "r1"],
        ]
        let expectedEvents = historyRecords.compactMap(PCodeHostEventDecoder.decodeJournalRecord)
        let readyObj: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": "race-sess",
            "state": "idle",
            "history": historyRecords,
            "calls": [],
        ]
        let readyLine = String(decoding: try JSONSerialization.data(withJSONObject: readyObj), as: UTF8.self) + "\n"

        let releaseWelcome = DispatchSemaphore(value: 0)
        let sockPath = "/tmp/pcode-race-\(UUID().uuidString.prefix(8)).sock"
        let server = try MockScriptedHostSocket(path: sockPath) { _, _ in
            _ = releaseWelcome.wait(timeout: .now() + 20)
            return readyLine
        }
        defer {
            releaseWelcome.signal()
            server.close()
        }

        let client = PCodeHostSocketClient()
        defer { client.close() }
        var receivedWelcome: PCodeHostSocketClient.Welcome?
        client.connect(
            socketPath: sockPath,
            expectedHistory: nil,
            knownHistory: nil,
            onReady: { welcome in receivedWelcome = welcome },
            onEvent: { _ in },
            onError: { _ in },
            onClosed: {})

        try await Self.waitUntil { server.capturedHellos().count >= 1 }
        #expect(server.capturedHellos().count == 1)
        // Simulate `preloadJournal`'s `loadAsync` finishing while the host is still building welcome.
        client.updateExpectedHistory(.init(token: 42, events: expectedEvents))
        releaseWelcome.signal()

        try await Self.waitUntil { receivedWelcome != nil }
        let welcome = try #require(receivedWelcome)
        #expect(welcome.checkedExpectedHistoryToken == 42)
        #expect(welcome.matchesExpectedHistory)
        #expect(welcome.preparedHistory == nil)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func historyUnchangedKeepsParkedRowsAndReconnectsWithoutKnownHistoryWhenStale() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "unchanged-\(UUID().uuidString.prefix(8))"
        try Self.writeJournal(root, sid, prompts: ["alpha"])
        let journalPath = root.appendingPathComponent(sid).appendingPathComponent("transcript.jsonl").path
        let cached = PCodeJournalCache.shared.loadSync(sessionID: sid, path: journalPath)
        let stamp = try #require(cached.stamp)
        let expectedKnown = PCodeHostSocketClient.KnownHistory(
            sessionID: sid, stamp: stamp, activeNode: cached.activeNode)
        #expect(expectedKnown.activeNode == "run-0")

        let fullHistoryRecords: [[String: Any]] = [
            ["kind": "turn_started", "prompt": "alpha", "run_id": "run-0"],
            ["kind": "Message", "markdown": "answer 0", "run_id": "run-0"],
            ["kind": "turn_completed", "run_id": "run-0"],
        ]
        let unchangedReady: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": sid,
            "state": "idle",
            "paced_scrollback": "rows",
            "show_thinking": "off",
            "history_unchanged": true,
            "history_stamp": expectedKnown.jsonObject,
            "history": [],
            "calls": [["state", [["busy": false]], [String: Any]()]],
        ]
        let fullReady: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": sid,
            "state": "idle",
            "paced_scrollback": "rows",
            "show_thinking": "off",
            "history_stamp": expectedKnown.jsonObject,
            "history": fullHistoryRecords,
            "calls": [["state", [["busy": false]], [String: Any]()]],
        ]
        let unchangedLine = String(decoding: try JSONSerialization.data(withJSONObject: unchangedReady), as: UTF8.self) + "\n"
        let fullLine = String(decoding: try JSONSerialization.data(withJSONObject: fullReady), as: UTF8.self) + "\n"

        // Gate connection #3 (the stale mid-connect resume) so we can call
        // `clearForConversationReset()` before `history_unchanged: true` arrives.
        let releaseThirdWelcome = DispatchSemaphore(value: 0)

        let sockPath = "/tmp/pcode-unch-\(UUID().uuidString.prefix(8)).sock"
        let server = try MockScriptedHostSocket(path: sockPath) { index, hello in
            if index == 2 {
                _ = releaseThirdWelcome.wait(timeout: .now() + 20)
                return unchangedLine
            }
            if hello["known_history"] != nil {
                return unchangedLine
            }
            return fullLine
        }
        defer {
            releaseThirdWelcome.signal()
            server.close()
        }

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

        // 1. Initial attach (cached disk preload -> sends `known_history`, host replies `history_unchanged: true`).
        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { controller.connectionState == .connected && !doc.items.isEmpty }
        #expect(historyEventsReceived == 1)

        // 2. Park and resume: marker survives `history_unchanged: true` without redraw or history replay.
        let marker = PCodeTranscriptItem(id: "unchanged-marker", payload: .note(text: "kept", tone: .info), spacingAfter: 0)
        doc.setItems(doc.items + [marker], pinToBottom: true)
        #expect(controller.park())
        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { controller.connectionState == .connected }
        #expect(doc.items.contains { $0.id == "unchanged-marker" })
        #expect(historyEventsReceived == 1)

        let hellosAfterResume = server.capturedHellos()
        let firstHelloKnown = PCodeHostSocketClient.KnownHistory.decode(hellosAfterResume.first?["known_history"])
        let secondHelloKnown = PCodeHostSocketClient.KnownHistory.decode(hellosAfterResume.dropFirst().first?["known_history"])
        #expect(firstHelloKnown == expectedKnown)
        #expect(secondHelloKnown == expectedKnown)

        // 3. Park and resume again, but clear `shownHistory` mid-connect before `history_unchanged: true`
        //    arrives -> controller must immediately reconnect once without `known_history` and draw rows.
        #expect(controller.park())
        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { server.capturedHellos().count >= 3 }
        #expect(server.capturedHellos().count == 3)
        controller.clearForConversationReset()
        #expect(doc.items.isEmpty)
        releaseThirdWelcome.signal()

        try await Self.waitUntil { controller.connectionState == .connected && !doc.items.isEmpty }
        #expect(doc.items.contains { $0.turnID == "run-0" }, "pane must recover full history rather than staying blank")
        let allHellos = server.capturedHellos()
        #expect(allHellos.count == 4)
        #expect(allHellos[2]["known_history"] != nil)
        #expect(allHellos[3]["known_history"] == nil, "retry reconnect must omit known_history")
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func spuriousHistoryUnchangedOnRetryDoesNotLoopAndClearsStamp() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "spurious-\(UUID().uuidString.prefix(8))"
        try Self.writeJournal(root, sid, prompts: ["alpha"])
        let journalPath = root.appendingPathComponent(sid).appendingPathComponent("transcript.jsonl").path
        let cached = PCodeJournalCache.shared.loadSync(sessionID: sid, path: journalPath)
        let stamp = try #require(cached.stamp)
        let expectedKnown = PCodeHostSocketClient.KnownHistory(
            sessionID: sid, stamp: stamp, activeNode: cached.activeNode)

        let unchangedReady: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": sid,
            "state": "idle",
            "paced_scrollback": "rows",
            "show_thinking": "off",
            "history_unchanged": true,
            "history_stamp": expectedKnown.jsonObject,
            "history": [],
            "calls": [["state", [["busy": false]], [String: Any]()]],
        ]
        let unchangedLine = String(decoding: try JSONSerialization.data(withJSONObject: unchangedReady), as: UTF8.self) + "\n"

        let releaseFirstWelcome = DispatchSemaphore(value: 0)
        let sockPath = "/tmp/pcode-spur-\(UUID().uuidString.prefix(8)).sock"
        let server = try MockScriptedHostSocket(path: sockPath) { index, _ in
            if index == 0 {
                _ = releaseFirstWelcome.wait(timeout: .now() + 20)
            }
            // Both the initial connect AND the retry spuriously reply `history_unchanged: true`.
            return unchangedLine
        }
        defer {
            releaseFirstWelcome.signal()
            server.close()
        }

        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60,
            resolveSocketPath: { _, _ in sockPath },
            resolveShowThinking: { _, _ in false },
            sessionRoot: root)
        defer { controller.detach() }

        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { server.capturedHellos().count >= 1 }
        controller.clearForConversationReset()
        releaseFirstWelcome.signal()

        try await Self.waitUntil {
            controller.connectionState == .connected && server.capturedHellos().count >= 2
        }
        // Give any accidental retry loop a chance to fire, then confirm we stopped at 2 hellos.
        try await Task.sleep(for: .milliseconds(100))
        let hellos = server.capturedHellos()
        #expect(hellos.count == 2, "spurious history_unchanged on retry must not loop")
        #expect(hellos[0]["known_history"] != nil)
        #expect(hellos[1]["known_history"] == nil)
        #expect(controller.shownHistoryStamp == nil, "must not pair empty [] with welcome.historyStamp")
        #expect(!controller.park(), "pane with cleared shownHistory must not park blank")
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func normalWelcomeResetsRetryGuardForLaterSameGenerationReconnect() async throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "reset-retry-\(UUID().uuidString.prefix(8))"
        try Self.writeJournal(root, sid, prompts: ["alpha"])
        let journalPath = root.appendingPathComponent(sid).appendingPathComponent("transcript.jsonl").path
        let cached = PCodeJournalCache.shared.loadSync(sessionID: sid, path: journalPath)
        let stamp = try #require(cached.stamp)
        let expectedKnown = PCodeHostSocketClient.KnownHistory(
            sessionID: sid, stamp: stamp, activeNode: cached.activeNode)

        let fullHistoryRecords: [[String: Any]] = [
            ["kind": "turn_started", "prompt": "alpha", "run_id": "run-0"],
            ["kind": "Message", "markdown": "answer 0", "run_id": "run-0"],
            ["kind": "turn_completed", "run_id": "run-0"],
        ]
        let unchangedReady: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": sid,
            "state": "idle",
            "paced_scrollback": "rows",
            "show_thinking": "off",
            "history_unchanged": true,
            "history_stamp": expectedKnown.jsonObject,
            "history": [],
            "calls": [["state", [["busy": false]], [String: Any]()]],
        ]
        let fullReady: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": sid,
            "state": "idle",
            "paced_scrollback": "rows",
            "show_thinking": "off",
            "history_stamp": expectedKnown.jsonObject,
            "history": fullHistoryRecords,
            "calls": [["state", [["busy": false]], [String: Any]()]],
        ]
        let unchangedLine = String(decoding: try JSONSerialization.data(withJSONObject: unchangedReady), as: UTF8.self) + "\n"
        let fullLine = String(decoding: try JSONSerialization.data(withJSONObject: fullReady), as: UTF8.self) + "\n"

        let releaseFirstWelcome = DispatchSemaphore(value: 0)
        let releaseThirdWelcome = DispatchSemaphore(value: 0)
        let sockPath = "/tmp/pcode-rretry-\(UUID().uuidString.prefix(8)).sock"
        let server = try MockScriptedHostSocket(path: sockPath) { index, hello in
            if index == 0 {
                _ = releaseFirstWelcome.wait(timeout: .now() + 20)
                return unchangedLine
            }
            if index == 2 {
                _ = releaseThirdWelcome.wait(timeout: .now() + 20)
                return unchangedLine
            }
            return hello["known_history"] != nil ? unchangedLine : fullLine
        }
        defer {
            releaseFirstWelcome.signal()
            releaseThirdWelcome.signal()
            server.close()
        }

        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: Self.theme)
        let controller = PCodeLiveTranscriptController(
            retryInterval: 0.05,
            resolveSocketPath: { _, _ in sockPath },
            resolveShowThinking: { _, _ in false },
            sessionRoot: root)
        defer { controller.detach() }

        // 1. First connect in generation G gets stale `history_unchanged: true` -> retries once ->
        //    normal welcome succeeds and resets `retriedWithoutKnownHistoryGeneration`.
        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        try await Self.waitUntil { server.capturedHellos().count >= 1 }
        controller.clearForConversationReset()
        releaseFirstWelcome.signal()

        try await Self.waitUntil {
            controller.connectionState == .connected
                && server.capturedHellos().count == 2
                && !doc.items.isEmpty
                && controller.shownHistoryStamp == expectedKnown
        }

        // 2. Host disconnects; reconnect timer reconnects in the SAME `attachGeneration` with `known_history`.
        //    Another mid-connect reset must still be able to recover once without staying blank.
        server.closeClients()
        try await Self.waitUntil { server.capturedHellos().count >= 3 }
        controller.clearForConversationReset()
        #expect(doc.items.isEmpty)
        releaseThirdWelcome.signal()

        try await Self.waitUntil {
            controller.connectionState == .connected
                && server.capturedHellos().count == 4
                && !doc.items.isEmpty
        }
        let allHellos = server.capturedHellos()
        #expect(allHellos.count == 4)
        #expect(allHellos[0]["known_history"] != nil)
        #expect(allHellos[1]["known_history"] == nil)
        #expect(allHellos[2]["known_history"] != nil)
        #expect(allHellos[3]["known_history"] == nil)
        #expect(doc.items.contains { $0.turnID == "run-0" })
        #expect(controller.shownHistoryStamp == expectedKnown)
    }

    @Test func readSettledInitialJournalStampAndActiveNodeAcrossJournalFeatures() throws {
        let root = try Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let journalURL = root.appendingPathComponent("transcript.jsonl")

        // 1. 0-byte file: valid stamp with size 0 and empty activeNode.
        try Data().write(to: journalURL)
        let empty = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: journalURL.path)
        #expect(empty.stamp != nil)
        #expect(empty.stamp?.size == 0)
        #expect(empty.activeNode == "")
        #expect(empty.events.isEmpty)

        func writeRecords(_ records: [[String: Any]], trailingFragment: String? = nil) throws {
            let lines = try records.map {
                String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
            }
            var content = lines.joined(separator: "\n") + "\n"
            if let trailingFragment { content += trailingFragment }
            try Data(content.utf8).write(to: journalURL)
        }

        // 2. Main turn + `/btw` side_record: side turn must not change activeNode or leak into main branch.
        let mainAndSide: [[String: Any]] = [
            ["version": 1, "kind": "turn_started", "prompt": "main", "run_id": "r1"],
            ["version": 1, "kind": "Message", "markdown": "answer 1", "run_id": "r1"],
            ["version": 1, "kind": "turn_completed", "run_id": "r1"],
            ["version": 1, "kind": "turn_started", "prompt": "aside?", "run_id": "s1",
             "parent_id": "r1", "side": ["thread": "t1"]],
            ["version": 1, "kind": "Message", "markdown": "aside answer", "run_id": "s1"],
            ["version": 1, "kind": "turn_completed", "run_id": "s1"],
        ]
        try writeRecords(mainAndSide)
        let withSide = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: journalURL.path)
        #expect(withSide.stamp != nil)
        #expect(withSide.activeNode == "r1")
        #expect(withSide.events.count == 3)

        // 3. `compaction_checkpoint` advances activeNode to the checkpoint's node_id.
        let withCompaction = mainAndSide + [[
            "version": 1,
            "kind": "compaction_checkpoint",
            "node_id": "cmp-1",
            "parent_id": "r1",
            "before": 1000,
            "after": 200,
            "plan": [],
            "messages": [],
        ]]
        try writeRecords(withCompaction)
        let compacted = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: journalURL.path)
        #expect(compacted.stamp != nil)
        #expect(compacted.activeNode == "cmp-1")

        // 4. `tree_selected` to a specific node updates activeNode.
        let selectedR1 = withCompaction + [[
            "version": 1,
            "kind": "tree_selected",
            "node_id": "r1",
        ]]
        try writeRecords(selectedR1)
        let afterTreeSelect = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: journalURL.path)
        #expect(afterTreeSelect.stamp != nil)
        #expect(afterTreeSelect.activeNode == "r1")

        // 5. `tree_selected` with `null` clears activeNode to `""` and selects no turns.
        let selectedNull = selectedR1 + [[
            "version": 1,
            "kind": "tree_selected",
            "node_id": NSNull(),
        ]]
        try writeRecords(selectedNull)
        let afterNullSelect = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: journalURL.path)
        #expect(afterNullSelect.stamp != nil)
        #expect(afterNullSelect.activeNode == "")
        #expect(afterNullSelect.events.isEmpty)

        // 6. Torn trailing line (no newline): stamp must be nil even though complete prefix parses.
        try writeRecords(mainAndSide, trailingFragment: #"{"version":1,"kind":"turn_started","prompt":"half"#)
        let torn = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: journalURL.path)
        #expect(torn.stamp == nil)
        #expect(torn.activeNode == "r1")
        #expect(torn.events.count == 3)
    }
}

/// Minimal Unix socket server that reads each connection's newline-delimited hello JSON and
/// delegates response generation to `handler(connectionIndex, helloObject)`.
private final class MockScriptedHostSocket: @unchecked Sendable {
    private let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var clients: [Int32] = []
    private var receivedHellos: [[String: Any]] = []
    private var closed = false

    func capturedHellos() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return receivedHellos
    }

    init(path: String, handler: @escaping @Sendable (Int, [String: Any]) -> String) throws {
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
        guard bound == 0, listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        let listener = fd
        let thread = Thread { [self] in
            var connectionIndex = 0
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
                let index = connectionIndex
                connectionIndex += 1
                var noSigPipe: Int32 = 1
                _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var lineData = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while !lineData.contains(0x0A) {
                    let n = read(client, &buf, buf.count)
                    if n <= 0 { break }
                    lineData.append(contentsOf: buf[0..<n])
                }
                let helloObj: [String: Any]
                if let nl = lineData.firstIndex(of: 0x0A),
                   let parsed = try? JSONSerialization.jsonObject(with: lineData[..<nl]) as? [String: Any] {
                    helloObj = parsed
                } else {
                    helloObj = [:]
                }
                lock.lock()
                receivedHellos.append(helloObj)
                lock.unlock()
                let response = handler(index, helloObj)
                let payload = Array(response.utf8)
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
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func closeClients() {
        lock.lock()
        let openClients = clients
        clients.removeAll()
        lock.unlock()
        for c in openClients {
            Darwin.shutdown(c, SHUT_RDWR)
            Darwin.close(c)
        }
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

/// Minimal Unix socket server that sends one `welcome` line per connection and keeps the socket
/// open until closed, so live attach/park/resume flows stay `.connected`.
private final class MockWelcomeHostSocket: @unchecked Sendable {
    private let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var clients: [Int32] = []
    private var closed = false

    /// Connections open now.
    var connectionCount: Int { lock.withLock { clients.count } }

    /// Send a later line to every open connection.
    func send(_ line: String) {
        let bytes = Array(line.utf8)
        for client in lock.withLock({ clients }) { _ = Darwin.write(client, bytes, bytes.count) }
    }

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

    func closeClients() {
        lock.lock()
        let openClients = clients
        clients.removeAll()
        lock.unlock()
        for c in openClients {
            Darwin.shutdown(c, SHUT_RDWR)
            Darwin.close(c)
        }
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
