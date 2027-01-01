import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct InspectorTabsTests {
    // MARK: - InspectorAgentsStore

    @Test @MainActor
    func workerConversationFollowsResumesLiveAndOnReplay() throws {
        let store = InspectorAgentsStore()
        let question = HostEvent.toolStarted(
            callID: "first:q", parentCallID: "first", name: "ask_parent", detail: "", command: "", purpose: "",
            arguments: #"{"question":"Which file?"}"#)
        let answer = HostEvent.toolStarted(
            callID: "answer", parentCallID: "", name: "manage_worker", detail: "", command: "", purpose: "",
            arguments: #"{"action":"answer","worker_id":"w1","text":"README"}"#)
        let events: [HostEvent] = [
            .toolStarted(callID: "first", parentCallID: "", name: "delegate_task", detail: "", command: "",
                         purpose: "Audit", arguments: #"{"task":"Audit docs"}"#),
            .toolStarted(callID: "other", parentCallID: "", name: "delegate_task", detail: "w2 · Review", command: "",
                         purpose: "Review"),
            .workerStatus(callID: "first", workerID: "w1", question: "Which file?", answered: nil, status: "waiting"),
            question, question,
            .toolStarted(callID: "rejected", parentCallID: "", name: "delegate_task", detail: "", command: "", purpose: "",
                         arguments: #"{"continue_worker":"w1","task":"Too soon"}"#),
            .toolSummary(callID: "rejected", parentCallID: "", name: "delegate_task", detail: "", command: "",
                         failed: true, elapsedSeconds: 0, error: "", result: "Worker w1 is still running", isBackgroundJob: false),
            answer, answer,
            .workerStatus(callID: "first", workerID: "w1", question: nil, answered: true, status: "running"),
            .toolSummary(callID: "first:q", parentCallID: "first", name: "ask_parent", detail: "", command: "",
                         failed: false, elapsedSeconds: 1, error: "", result: "The parent answered: README", isBackgroundJob: false),
            .toolSummary(callID: "first", parentCallID: "", name: "delegate_task", detail: "", command: "",
                         failed: false, elapsedSeconds: 2, error: "", result: "One typo", isBackgroundJob: false),
            .toolStarted(callID: "second", parentCallID: "", name: "delegate_task", detail: "", command: "", purpose: "",
                         arguments: #"{"continue_worker":"1","task":"Fix it"}"#),
            .toolStarted(callID: "message", parentCallID: "", name: "manage_worker", detail: "", command: "", purpose: "",
                         arguments: #"{"worker_id":"1","action":"message","text":"Keep formatting"}"#),
            .toolSummary(callID: "second", parentCallID: "", name: "delegate_task", detail: "", command: "",
                         failed: false, elapsedSeconds: 3, error: "", result: "Fixed", isBackgroundJob: false),
        ]
        for event in events { store.apply(event) }
        let first = try #require(store.agent(for: "first"))
        let second = try #require(store.agent(for: "second"))
        #expect(store.conversationAgents(for: second).map(\.id) == ["first", "second"])
        #expect(store.currentConversationAgent(first.id)?.id == second.id)
        let messages = store.conversation(for: first)
        #expect(messages.map(\.text) == ["Audit docs", "Which file?", "README", "One typo", "Fix it", "Keep formatting", "Fixed"])
        #expect(messages.map(\.author) == ["Parent", "Worker", "Parent", "Worker", "Parent", "Parent", "Worker"])
        #expect(messages.map(\.agentID) == ["first", "first", "first", "first", "second", "second", "second"])
        #expect(messages.filter(\.isReport).map(\.text) == ["One typo", "Fixed"])
        #expect(messages.map(\.id) == ["brief:first", "tool:first:q", "tool:answer", "report:first",
                                       "brief:second", "tool:message", "report:second"])
        #expect(Set(messages.map(\.id)).count == messages.count)
        store.apply(.history(events))
        #expect(store.conversation(for: second) == messages)
        #expect(store.agentForExchange("tool:first:q")?.id == first.id)
        #expect(store.agentForExchange("tool:message")?.id == second.id)
        store.reset()
        #expect(store.conversation(for: first).isEmpty)
    }

    @Test @MainActor
    func workerConversationPublishesSteeringAndHandlesLateWorkerIdentity() throws {
        let store = InspectorAgentsStore()
        store.apply(.toolStarted(callID: "a", parentCallID: "", name: "delegate_task", detail: "", command: "",
                                 purpose: "Check docs"))
        let agent = try #require(store.agent(for: "a"))
        store.apply(.toolStarted(callID: "m", parentCallID: "", name: "manage_worker", detail: "", command: "", purpose: "",
                                 arguments: #"{"worker_id":"w3","action":"message","text":"Check links"}"#))
        store.apply(.workerStatus(callID: "a", workerID: "w3", question: "All links?", answered: nil, status: "waiting"))
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        store.recordUserMessage(agentID: "a", text: "Yes")
        observation.cancel()
        #expect(changes == 1)
        let messages = store.conversation(for: agent)
        #expect(messages.map(\.text) == ["Check docs", "Check links", "All links?", "Yes"])
        #expect(messages.last?.author == "You")
    }

    @Test @MainActor
    func delegateTaskLifecycleAndOrdering() {
        let store = InspectorAgentsStore()
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 1_010)
        let t3 = Date(timeIntervalSince1970: 1_020)
        let t4 = Date(timeIntervalSince1970: 1_030)

        #expect(store.agents.isEmpty)
        #expect(store.activeCount == 0)

        // Start first sub-agent
        store.apply(
            .toolStarted(
                callID: "agent-1",
                parentCallID: "",
                name: "delegate_task",
                detail: "w1 · Audit auth flow",
                command: "",
                purpose: "Audit auth flow"
            ),
            now: t1
        )

        #expect(store.agents.count == 1)
        #expect(store.activeCount == 1)
        #expect(store.agents[0].id == "agent-1")
        #expect(store.agents[0].workerID == "w1")
        #expect(store.agents[0].role == "Audit auth flow")
        #expect(store.agents[0].status == .running)
        #expect(store.agents[0].startedAt == t1)

        // Start second sub-agent via invoke_subagent
        store.apply(
            .toolStarted(
                callID: "agent-2",
                parentCallID: "",
                name: "invoke_subagent",
                detail: "Inspect test flakes",
                command: "",
                purpose: ""
            ),
            now: t2
        )

        #expect(store.activeCount == 2)
        // Oldest → newest chronological order (latest active agent at bottom)
        #expect(store.agents.map(\.id) == ["agent-1", "agent-2"])

        // Finish agent-2 with a Markdown report; active agent-1 stays at the bottom after completed agent-2
        store.apply(
            .toolSummary(
                callID: "agent-2",
                parentCallID: "",
                name: "invoke_subagent",
                detail: "Inspect test flakes",
                command: "",
                failed: false,
                elapsedSeconds: 4.5,
                error: "",
                result: "## Findings\n- Fixed race in `AuthTests`",
                isBackgroundJob: false
            ),
            now: t3
        )

        #expect(store.activeCount == 1)
        #expect(store.agents.map(\.id) == ["agent-2", "agent-1"])
        let completed = store.agent(for: "agent-2")
        #expect(completed?.status == .completed)
        #expect(completed?.elapsedSeconds == 4.5)
        #expect(completed?.reportMarkdown == "## Findings\n- Fixed race in `AuthTests`")

        // Fail agent-1; both settled, most recently updated (agent-1 at t4) appears at bottom
        store.apply(
            .toolSummary(
                callID: "agent-1",
                parentCallID: "",
                name: "delegate_task",
                detail: "w1 · Audit auth flow",
                command: "",
                failed: true,
                elapsedSeconds: 12.0,
                error: "Timed out waiting for sub-agent",
                result: nil,
                isBackgroundJob: false
            ),
            now: t4
        )

        #expect(store.activeCount == 0)
        #expect(store.agents.map(\.id) == ["agent-2", "agent-1"])
        let failed = store.agent(for: "agent-1")
        #expect(failed?.status == .failed)
        #expect(failed?.error == "Timed out waiting for sub-agent")
    }

    @Test @MainActor
    func nestedChildToolAttachmentAndOrphanBuffering() {
        let store = InspectorAgentsStore()
        let t1 = Date(timeIntervalSince1970: 2_000)
        let t2 = Date(timeIntervalSince1970: 2_005)
        let t3 = Date(timeIntervalSince1970: 2_010)

        // Child tool arrives BEFORE parent agent starts (orphan buffering)
        store.apply(
            .toolStarted(
                callID: "agent-1:child-1",
                parentCallID: "agent-1",
                name: "read_file",
                detail: "Sources/Auth.swift",
                command: "",
                purpose: ""
            ),
            now: t1
        )
        #expect(store.agents.isEmpty)

        // Parent agent starts and flushes buffered orphan
        store.apply(
            .toolStarted(
                callID: "agent-1",
                parentCallID: "",
                name: "delegate_task",
                detail: "Review auth module",
                command: "",
                purpose: "Review auth module"
            ),
            now: t1
        )

        #expect(store.agents.count == 1)
        #expect(store.agents[0].nestedCalls.count == 1)
        #expect(store.agents[0].nestedCalls[0].name == "read_file")
        #expect(store.agents[0].nestedCalls[0].isRunning == true)

        // Child settles via toolSummary
        store.apply(
            .toolSummary(
                callID: "agent-1:child-1",
                parentCallID: "agent-1",
                name: "read_file",
                detail: "Sources/Auth.swift",
                command: "",
                failed: false,
                elapsedSeconds: 0.2,
                error: "",
                result: "file contents",
                isBackgroundJob: false
            ),
            now: t2
        )

        // Second child starts, streams output, and settles with non-zero exit code
        store.apply(
            .toolStarted(
                callID: "agent-1:child-2",
                parentCallID: "agent-1",
                name: "shell",
                detail: "rg token src/",
                command: "rg token src/",
                purpose: ""
            ),
            now: t2
        )
        store.apply(
            .commandOutput(callID: "agent-1:child-2", command: "rg token src/", output: "scanning…"),
            now: t2
        )
        #expect(store.agents[0].nestedCalls.count == 2)
        // Output reaches the record and the agent's stream, not a republished list (only
        // the detail's transcript draws it).
        #expect(store.agent(for: "agent-1")?.nestedCalls[1].output == "scanning…")
        #expect(store.streamEvents(for: "agent-1").contains(
            .commandOutput(callID: "agent-1:child-2", command: "rg token src/", output: "scanning…")))

        store.apply(
            .toolSummary(
                callID: "agent-1:child-2",
                parentCallID: "agent-1",
                name: "shell",
                detail: "rg token src/",
                command: "rg token src/",
                failed: false,
                elapsedSeconds: 0.4,
                error: "",
                result: "",
                isBackgroundJob: false,
                exitCode: 1
            ),
            now: t3
        )

        let nested = store.agents[0].nestedCalls
        #expect(nested.count == 2)
        #expect(nested[0].isRunning == false)
        #expect(nested[0].detail == "Sources/Auth.swift")
        #expect(nested[1].isRunning == false)
        #expect(nested[1].exitedNonZero == true)
        #expect(nested[1].exitCode == 1)
    }

    @Test @MainActor
    func agentsHistoryReplayAndReset() {
        let store = InspectorAgentsStore()
        let t1 = Date(timeIntervalSince1970: 3_000)

        // Seed stale live state that history should replace
        store.apply(
            .toolStarted(
                callID: "stale-agent",
                parentCallID: "",
                name: "delegate_task",
                detail: "Old task",
                command: "",
                purpose: "Old task"
            ),
            now: t1
        )
        #expect(store.agents.count == 1)

        // History replay: child ToolSummary arrives before parent delegate_task ToolSummary,
        // plus an unclosed ToolStarted that history replay should settle cleanly.
        let historyEvents: [HostEvent] = [
            .toolSummary(
                callID: "hist-agent:c1",
                parentCallID: "hist-agent",
                name: "search_files",
                detail: "AuthManager",
                command: "",
                failed: false,
                elapsedSeconds: 0.3,
                error: "",
                result: "3 matches",
                isBackgroundJob: false
            ),
            .toolSummary(
                callID: "hist-agent",
                parentCallID: "",
                name: "delegate_task",
                detail: "Locate AuthManager callers",
                command: "",
                failed: false,
                elapsedSeconds: 3.2,
                error: "",
                result: "Found 3 callers.",
                isBackgroundJob: false
            ),
            .toolStarted(
                callID: "unclosed-agent",
                parentCallID: "",
                name: "delegate_task",
                detail: "Interrupted worker",
                command: "",
                purpose: "Interrupted worker"
            ),
        ]

        store.apply(.history(historyEvents), now: t1)

        #expect(store.agent(for: "stale-agent") == nil)
        #expect(store.agents.count == 2)
        #expect(store.activeCount == 0)

        let replayed = store.agent(for: "hist-agent")
        #expect(replayed?.status == .completed)
        #expect(replayed?.nestedCalls.count == 1)
        #expect(replayed?.nestedCalls[0].name == "search_files")
        #expect(replayed?.reportMarkdown == "Found 3 callers.")

        let unclosed = store.agent(for: "unclosed-agent")
        // Nothing recorded how it ended, so it must not read as "Done".
        #expect(unclosed?.status == .incomplete)
        #expect(InspectorActivityView.statusLabel(for: .incomplete) == "Did not complete")

        // An idle host then ends the turn it was in; that is no success either.
        store.apply(.turnEnded(status: .interrupted, error: nil), now: t1)
        #expect(store.agent(for: "unclosed-agent")?.status == .incomplete)
        #expect(store.agent(for: "hist-agent")?.status == .completed)

        // Reset clears all state
        store.apply(.conversationReset, now: t1)
        #expect(store.agents.isEmpty)
        #expect(store.activeCount == 0)
    }

    @Test(arguments: [nil, ContinuationKind.retry]) @MainActor
    func aLaterTurnDoesNotFinishAnAgentItsHostDiedOn(continuation: ContinuationKind?) {
        func delegate(_ id: String) -> HostEvent {
            .toolStarted(callID: id, parentCallID: "", name: "delegate_task", detail: "Review",
                         command: "", purpose: "Review")
        }
        let store = InspectorAgentsStore()
        store.apply(.history([
            .turnStarted(prompt: "First", isSide: false, runID: "a"), delegate("lost"),
            .turnStarted(prompt: "Second", isSide: false, runID: "b", continuation: continuation),
            delegate("background"), .turnEnded(status: .complete),
        ]))
        #expect(store.agent(for: "lost")?.status == .incomplete)
        // A turn that did end settles its own, as background workers outlive it.
        #expect(store.agent(for: "background")?.status == .completed)
    }

    @Test @MainActor
    func agentActionPromptsUseComposerInsertion() {
        let withWorkerID = InspectorAgentItem(
            id: "call-1",
            workerID: "w3",
            role: "Code Reviewer",
            status: .running
        )
        #expect(
            InspectorActivityView.stopActionPrompt(for: withWorkerID)
                == ComposerInsertion.workerStopPrompt(id: "w3", role: "Code Reviewer")
        )
        #expect(InspectorActivityView.stopActionPrompt(for: withWorkerID) == "Stop worker w3 (Code Reviewer).")
        #expect(
            InspectorActivityView.messageActionPrompt(for: withWorkerID)
                == "Message worker w3 (Code Reviewer): "
        )
        #expect(
            InspectorActivityView.messageActionPrompt(for: withWorkerID, body: "check edge cases")
                == ComposerInsertion.workerMessagePrompt(
                    id: "w3",
                    role: "Code Reviewer",
                    message: "check edge cases"
                )
        )
        #expect(
            InspectorActivityView.answerActionPrompt(for: withWorkerID, body: "use SQLite")
                == ComposerInsertion.workerAnswerPrompt(
                    id: "w3",
                    role: "Code Reviewer",
                    answer: "use SQLite"
                )
        )

        let roleOnly = InspectorAgentItem(
            id: "call-2",
            workerID: nil,
            role: "Database Debugger",
            status: .waiting,
            pendingQuestion: "Proceed with migration?"
        )
        #expect(
            InspectorActivityView.stopActionPrompt(for: roleOnly)
                == "Stop worker (Database Debugger)."
        )
        #expect(
            InspectorActivityView.answerActionPrompt(for: roleOnly)
                == "Answer worker (Database Debugger): "
        )

        let idOnly = InspectorAgentItem(
            id: "call-3",
            workerID: "w4",
            role: "",
            status: .running
        )
        #expect(InspectorActivityView.stopActionPrompt(for: idOnly) == "Stop worker w4.")
        #expect(InspectorActivityView.messageActionPrompt(for: idOnly, body: "status?") == "Message worker w4: status?")

        let unnamed = InspectorAgentItem(
            id: "call-4",
            workerID: nil,
            role: "",
            status: .running
        )
        #expect(InspectorActivityView.stopActionPrompt(for: unnamed) == "Stop the worker.")
    }

    @Test @MainActor
    func workerStatusEventUpdatesWorkerIDAndPendingQuestion() {
        let store = InspectorAgentsStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        store.apply(
            .toolStarted(
                callID: "call-w",
                parentCallID: "",
                name: "delegate_task",
                detail: "Code Reviewer",
                command: "",
                purpose: "Reviewing diff"
            ),
            now: t0
        )

        store.apply(
            .workerStatus(
                callID: "call-w",
                workerID: "w7",
                question: "Keep backwards compatibility?",
                answered: nil,
                status: "waiting"
            ),
            now: t0.addingTimeInterval(2)
        )

        var agent = store.agent(for: "call-w")
        #expect(agent?.workerID == "w7")
        #expect(agent?.status == .waiting)
        #expect(agent?.pendingQuestion == "Keep backwards compatibility?")

        store.apply(
            .workerStatus(
                callID: "call-w",
                workerID: "w7",
                question: nil,
                answered: true,
                status: "running"
            ),
            now: t0.addingTimeInterval(4)
        )

        agent = store.agent(for: "call-w")
        #expect(agent?.status == .running)
        #expect(agent?.pendingQuestion == nil)

        // Timed-out / cancelled question (`answered: false`) also clears `.waiting`
        store.apply(
            .workerStatus(
                callID: "call-w",
                workerID: "w7",
                question: "Timed out question?",
                answered: nil,
                status: "waiting"
            ),
            now: t0.addingTimeInterval(5)
        )
        #expect(store.agent(for: "call-w")?.status == .waiting)

        store.apply(
            .workerStatus(
                callID: "call-w",
                workerID: "w7",
                question: nil,
                answered: false,
                status: nil
            ),
            now: t0.addingTimeInterval(6)
        )
        agent = store.agent(for: "call-w")
        #expect(agent?.status == .running)
        #expect(agent?.pendingQuestion == nil)
    }

    @Test
    func reportResolverStripsHeadersLoadsSpilledFileAndSlicesLines() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-spill-test-\(UUID().uuidString)", isDirectory: true)
        let runDir = tempRoot.appendingPathComponent("run-123", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fullLines = (1...80).map { "Line \($0)" }.joined(separator: "\n")
        let spillFile = runDir.appendingPathComponent("call_abc.0", isDirectory: false)
        let isolatedFrontmatter = """
        ---
        worker_id: w9
        workspace_mode: isolated
        status: completed
        task_id: abc123
        dirty: false
        ---

        """
        try (isolatedFrontmatter + fullLines).write(to: spillFile, atomically: true, encoding: .utf8)

        let rawSpilled = """
        [Tool output too large (17,007 chars); stored to handle 'run-123/call_abc.0'. Read it with read_tool_result(handle='run-123/call_abc.0', offset=0, limit=200, from_end=False, pattern=None).]
        ---
        worker_id: w9
        workspace_mode: isolated
        status: completed
        ---

        Preview only
        """

        let parsed = try #require(AgentReportResolver.parseSpill(rawSpilled))
        #expect(parsed.handle == "run-123/call_abc.0")
        #expect(parsed.previewBody == "Preview only")

        let loaded = try #require(
            AgentReportResolver.loadSpilledReport(handle: parsed.handle, baseDirectory: tempRoot)
        )
        #expect(loaded == fullLines)
        #expect(!loaded.contains("worker_id: w9"))

        // Reject path traversal and symlinks
        #expect(AgentReportResolver.loadSpilledReport(handle: "../etc/passwd", baseDirectory: tempRoot) == nil)
        let symlinkPath = runDir.appendingPathComponent("link.0", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: spillFile)
        #expect(AgentReportResolver.loadSpilledReport(handle: "run-123/link.0", baseDirectory: tempRoot) == nil)

        // Frontmatter stripping (shared + isolated), legacy [worker wN], and raw passthrough
        let sharedReport = "---\nworker_id: w1.2.3\nworkspace_mode: shared\n---\n\nHello"
        #expect(AgentReportResolver.stripWorkerHeader(sharedReport) == "Hello")
        #expect(InspectorAgentsStore.extractWorkerID(from: sharedReport) == "w1.2.3")
        #expect(AgentReportResolver.stripWorkerHeader("[worker w1.2.3]\nHello") == "Hello")
        let legacyJSON = #"{"worker_id": "w1", "summary": "Hello"}"#
        #expect(AgentReportResolver.stripWorkerHeader(legacyJSON) == legacyJSON)
        let horizontalRule = "---\nNot key value\n---\nBody"
        #expect(AgentReportResolver.stripWorkerHeader(horizontalRule) == horizontalRule)
        let urlBetweenRules = "---\nhttps://example.com\n---\nBody"
        #expect(AgentReportResolver.stripWorkerHeader(urlBetweenRules) == urlBetweenRules)
        let nonWorkerFrontmatter = "---\ntitle: Skill\n---\n\nBody"
        #expect(AgentReportResolver.stripWorkerHeader(nonWorkerFrontmatter) == nonWorkerFrontmatter)
        let crlfReport = "\r\n---\r\nworker_id: w1\r\nworkspace_mode: shared\r\n---\r\n\r\nHello"
        #expect(AgentReportResolver.stripWorkerHeader(crlfReport) == "Hello")
        #expect(AgentReportResolver.stripWorkerHeader("---\nworker_id: w1\n---") == "")
        let truncatedPreview = "---\nworker_id: w1\n...[500 chars omitted]..."
        #expect(AgentReportResolver.stripWorkerHeader(truncatedPreview) == truncatedPreview)

        // Progressive line slicing
        let firstSlice = AgentReportResolver.sliceLines(loaded, lineLimit: 40)
        #expect(firstSlice.isTruncated)
        #expect(firstSlice.shownLines == 40)
        #expect(firstSlice.totalLines == 80)
        #expect(firstSlice.remainingLines == 40)

        let fullSlice = AgentReportResolver.sliceLines(loaded, lineLimit: 0)
        #expect(!fullSlice.isTruncated)
        #expect(fullSlice.shownLines == 80)
    }

    @Test @MainActor
    func nestedSubAgentsFormHierarchyWithoutDuplicatingParentToolCalls() {
        let store = InspectorAgentsStore()
        let t0 = Date(timeIntervalSince1970: 2_000)
        store.apply(.turnStarted(prompt: "Coordinate", isSide: false, runID: "first"), now: t0)
        store.apply(
            .toolStarted(
                callID: "root-1",
                parentCallID: "",
                name: "delegate_task",
                detail: "w1 · Coordinator",
                command: "",
                purpose: "Coordinate refactor"
            ),
            now: t0
        )
        store.apply(.turnStarted(prompt: "Delegate", isSide: false, runID: "second"), now: t0)
        store.apply(
            .toolStarted(
                callID: "child-1",
                parentCallID: "root-1",
                name: "delegate_task",
                detail: "w1.1 · Leaf worker",
                command: "",
                purpose: "Run leaf check"
            ),
            now: t0.addingTimeInterval(1)
        )
        store.apply(
            .toolStarted(
                callID: "leaf-tool",
                parentCallID: "child-1",
                name: "read_file",
                detail: "README.md",
                command: "",
                purpose: ""
            ),
            now: t0.addingTimeInterval(2)
        )

        #expect(store.rootAgents.map(\.id) == ["root-1"])
        #expect(AgentOutline(agents: store.agents).rows(under: "root-1").map(\.agentID)
            == ["root-1", "child-1"])
        #expect(store.ancestorIDs(of: "child-1") == ["root-1"])
        #expect(store.agent(for: "child-1")?.turnIndex == 2)
        #expect(store.outlineTurnIndex(for: "child-1") == 1)
        // Nested sub-agent is rendered as a child agent card, not duplicated as a plain tool row.
        #expect(store.agent(for: "root-1")?.nestedCalls.isEmpty == true)
        #expect(store.agent(for: "child-1")?.nestedCalls.count == 1)
    }

    @Test @MainActor
    func restatedToolStartedHeartbeatsDoNotBumpSequenceOrOverwriteWaitingOrError() throws {
        let sequencer = ActivitySequencer()
        let store = InspectorAgentsStore(sequencer: sequencer)
        let t0 = Date(timeIntervalSince1970: 10_000)
        let t1 = Date(timeIntervalSince1970: 10_010)
        let t2 = Date(timeIntervalSince1970: 10_020)
        let t3 = Date(timeIntervalSince1970: 10_030)
        let t4 = Date(timeIntervalSince1970: 10_040)

        store.apply(
            .toolStarted(
                callID: "a1",
                parentCallID: "",
                name: "delegate_task",
                detail: "worker · Audit auth",
                command: "",
                purpose: "Audit auth",
                activity: "thinking"
            ),
            now: t0
        )
        let initial = try #require(store.agent(for: "a1"))
        #expect(initial.activityPhase == "thinking")

        // Advance the shared sequencer with a second agent so any bump on `a1` is observable.
        store.apply(
            .toolStarted(
                callID: "a2",
                parentCallID: "",
                name: "delegate_task",
                detail: "worker · Run lint",
                command: "",
                purpose: "Run lint"
            ),
            now: t1
        )

        // Restated heartbeat updates activityPhase in place without bumping sequence/createdSequence/lastActivityAt.
        store.apply(
            .toolStarted(
                callID: "a1",
                parentCallID: "",
                name: "delegate_task",
                detail: "worker · Audit auth",
                command: "",
                purpose: "Audit auth",
                activity: "running tests"
            ),
            now: t2
        )
        let afterHeartbeat = try #require(store.agent(for: "a1"))
        #expect(afterHeartbeat.activityPhase == "running tests")
        #expect(afterHeartbeat.createdSequence == initial.createdSequence)
        #expect(afterHeartbeat.sequence == initial.sequence)
        #expect(afterHeartbeat.lastActivityAt == initial.lastActivityAt)

        // Put `a1` into .waiting; a subsequent restated heartbeat must not clobber .waiting or pendingQuestion.
        store.apply(
            .workerStatus(
                callID: "a1",
                workerID: "w1",
                question: "Keep fallback path?",
                answered: nil,
                status: "waiting"
            ),
            now: t3
        )
        let waiting = try #require(store.agent(for: "a1"))
        #expect(waiting.status == .waiting)
        #expect(waiting.pendingQuestion == "Keep fallback path?")

        store.apply(
            .toolStarted(
                callID: "a1",
                parentCallID: "",
                name: "delegate_task",
                detail: "worker · Audit auth",
                command: "",
                purpose: "Audit auth",
                activity: "waiting on parent"
            ),
            now: t4
        )
        let stillWaiting = try #require(store.agent(for: "a1"))
        #expect(stillWaiting.status == .waiting)
        #expect(stillWaiting.pendingQuestion == "Keep fallback path?")
        #expect(stillWaiting.activityPhase == "waiting on parent")
        #expect(stillWaiting.createdSequence == initial.createdSequence)
        #expect(stillWaiting.sequence == waiting.sequence)
        #expect(stillWaiting.lastActivityAt == waiting.lastActivityAt)

        // Fail `a2` with an error; a late restated heartbeat must not overwrite `error` or `.failed`.
        store.apply(
            .toolSummary(
                callID: "a2",
                parentCallID: "",
                name: "delegate_task",
                detail: "Run lint",
                command: "",
                failed: true,
                elapsedSeconds: 3.0,
                error: "Worker crashed",
                result: nil,
                isBackgroundJob: false
            ),
            now: t3
        )
        let failed = try #require(store.agent(for: "a2"))
        #expect(failed.status == .failed)
        #expect(failed.error == "Worker crashed")

        store.apply(
            .toolStarted(
                callID: "a2",
                parentCallID: "",
                name: "delegate_task",
                detail: "worker · Run lint",
                command: "",
                purpose: "Run lint",
                activity: "late heartbeat"
            ),
            now: t4
        )
        let stillFailed = try #require(store.agent(for: "a2"))
        #expect(stillFailed.status == .failed)
        #expect(stillFailed.error == "Worker crashed")
        #expect(stillFailed.createdSequence == failed.createdSequence)
        #expect(stillFailed.sequence == failed.sequence)
        #expect(stillFailed.lastActivityAt == failed.lastActivityAt)
    }

    @Test @MainActor
    func delegateTaskJSONArgumentsParsingAndAgentTitles() throws {
        let parsed = InspectorAgentsStore.parseDelegateArguments(
            #"{"model":"anthropic:claude-sonnet-4-6","workspace_mode":"isolated","plan_step":"3","task":"Verify migrations"}"#
        )
        #expect(parsed.model == "anthropic:claude-sonnet-4-6")
        #expect(parsed.workspaceMode == "isolated")
        #expect(parsed.planStep == "3")
        #expect(parsed.taskPrompt == "Verify migrations")

        let promptFallback = InspectorAgentsStore.parseDelegateArguments(
            #"{"prompt":"Audit API routes","plan_step":2}"#
        )
        #expect(promptFallback.taskPrompt == "Audit API routes")
        #expect(promptFallback.planStep == "2")
        #expect(promptFallback.model == nil)

        let invalid = InspectorAgentsStore.parseDelegateArguments("not json")
        #expect(invalid == InspectorAgentsStore.DelegateArguments(
            model: nil, workspaceMode: nil, planStep: nil, taskPrompt: nil
        ))

        let store = InspectorAgentsStore()
        let t0 = Date(timeIntervalSince1970: 11_000)
        store.apply(
            .toolStarted(
                callID: "d-args",
                parentCallID: "",
                name: "delegate_task",
                detail: "reviewer · Audit auth",
                command: "",
                purpose: "",
                arguments: #"{"model":"claude:opus","workspace_mode":"isolated","plan_step":"p4","task":"Audit auth thoroughly"}"#,
                agent: "reviewer",
                task: "Audit auth",
                activity: "reading files"
            ),
            now: t0
        )
        let agent = try #require(store.agent(for: "d-args"))
        #expect(agent.agentType == "reviewer")
        #expect(agent.role == "Audit auth")
        #expect(agent.taskPrompt == "Audit auth thoroughly")
        #expect(agent.model == "claude:opus")
        #expect(agent.workspaceMode == "isolated")
        #expect(agent.planStep == "p4")
        #expect(agent.activityPhase == "reading files")
        #expect(InspectorActivityView.cleanAgentTitle(for: agent) == "Audit auth")
        #expect(InspectorActivityView.agentSubtitle(for: agent) == "claude:opus · reviewer · isolated · reading files")

        for spec in ["google:gemini-4-neon", "google-cloud:gemini-4-neon", "gemini-4-neon"] {
            let worker = InspectorAgentItem(id: "d-model", role: "Audit", model: " \(spec) ")
            #expect(InspectorActivityView.agentSubtitle(for: worker) == spec)
        }

        // Subtitle never repeats the title verbatim (e.g. when role equals agentType).
        let sameTitle = InspectorAgentItem(id: "d-same", role: "reviewer", agentType: "reviewer", status: .running)
        #expect(InspectorActivityView.cleanAgentTitle(for: sameTitle) == "reviewer")
        #expect(InspectorActivityView.agentSubtitle(for: sameTitle) == nil)
    }

    @Test @MainActor
    func reportResolverParsesFrontmatterMetadataAndLoadsSpilledReportWithMetadata() throws {
        let raw = """
        ---
        worker_id: "w12"
        workspace_mode: isolated
        branch: pcode/w12-fix
        model: 'anthropic:claude-sonnet-4-6'
        ---

        ## Summary
        All green.
        """
        let meta = try #require(AgentReportResolver.parseFrontmatterMetadata(raw))
        #expect(meta == AgentReportResolver.FrontmatterMetadata(
            workerID: "w12",
            workspaceMode: "isolated",
            branch: "pcode/w12-fix",
            model: "anthropic:claude-sonnet-4-6"
        ))

        let withSpillHeader = """
        [Tool output too large (9,000 chars); stored to handle 'run-9/call_9.0'.]
        ---
        worker_id: w12
        branch: feature/x
        ---

        Preview
        """
        let spillMeta = try #require(AgentReportResolver.parseFrontmatterMetadata(withSpillHeader))
        #expect(spillMeta.workerID == "w12")
        #expect(spillMeta.branch == "feature/x")
        #expect(spillMeta.workspaceMode == nil)
        #expect(spillMeta.model == nil)

        #expect(AgentReportResolver.parseFrontmatterMetadata("---\ntitle: Skill\n---\nBody") == nil)
        #expect(AgentReportResolver.parseFrontmatterMetadata("plain markdown") == nil)

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-spill-meta-\(UUID().uuidString)", isDirectory: true)
        let runDir = tempRoot.appendingPathComponent("run-9", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let spillFile = runDir.appendingPathComponent("call_9.0", isDirectory: false)
        try raw.write(to: spillFile, atomically: true, encoding: .utf8)

        let loaded = try #require(
            AgentReportResolver.loadSpilledReportWithMetadata(handle: "run-9/call_9.0", baseDirectory: tempRoot)
        )
        #expect(loaded.body == "## Summary\nAll green.")
        #expect(loaded.metadata == meta)

        // Backfilling spilled metadata fills missing fields without overwriting existing ones.
        let store = InspectorAgentsStore()
        store.apply(
            .toolStarted(
                callID: "a-spill",
                parentCallID: "",
                name: "delegate_task",
                detail: "Analyze perf",
                command: "",
                purpose: "Analyze perf",
                arguments: #"{"model":"google:gemini-4-neon"}"#
            ),
            now: Date(timeIntervalSince1970: 12_000)
        )
        store.applySpilledMetadata(callID: "a-spill", metadata: meta)
        let backfilled = try #require(store.agent(for: "a-spill"))
        #expect(backfilled.workerID == "w12")
        #expect(backfilled.workspaceMode == "isolated")
        #expect(backfilled.branch == "pcode/w12-fix")
        #expect(backfilled.model == "google:gemini-4-neon")
    }

    @Test @MainActor
    func childTextChildPlanAndWorkerStatusMetadataLiveUpdates() throws {
        let store = InspectorAgentsStore()
        let t0 = Date(timeIntervalSince1970: 13_000)

        store.apply(
            .toolStarted(
                callID: "a-live",
                parentCallID: "",
                name: "delegate_task",
                detail: "Implement feature",
                command: "",
                purpose: "Implement feature"
            ),
            now: t0
        )

        store.apply(.childText(callID: "a-live", text: "Checking files", thinking: true, start: true), now: t0)
        store.apply(.childText(callID: "a-live", text: " in src/", thinking: true, start: false), now: t0)
        store.apply(.childText(callID: "a-live", text: "Next hypothesis", thinking: true, start: true), now: t0)

        store.apply(.childText(callID: "a-live", text: "First finding", thinking: false, start: true), now: t0)
        store.apply(.childText(callID: "a-live", text: ".", thinking: false, start: false), now: t0)
        store.apply(.childText(callID: "a-live", text: "Second finding", thinking: false, start: true), now: t0)

        let planItems = [
            PlanItem(id: "1", content: "Read code", status: "completed", activeForm: "", size: nil),
            PlanItem(id: "2", content: "Write tests", status: "in_progress", activeForm: "Writing tests", size: nil),
        ]
        store.apply(.childPlan(callID: "a-live", items: planItems), now: t0)

        store.apply(
            .workerStatus(
                callID: "a-live",
                workerID: "w5",
                question: "Use strict mode?",
                answered: nil,
                status: "waiting",
                fallback: "Default to strict",
                tokens: 8_400,
                review: "clean diff",
                workspace: "isolated"
            ),
            now: t0.addingTimeInterval(2)
        )

        // Unknown callIDs are ignored cleanly.
        store.apply(.childText(callID: "unknown", text: "ignored", thinking: false, start: true), now: t0)
        store.apply(.childPlan(callID: "unknown", items: planItems), now: t0)

        let updated = try #require(store.agent(for: "a-live"))
        #expect(updated.hasLiveOutput)
        // Streamed text becomes the agent's own transcript stream: each new block closes
        // the one before it, and consecutive deltas merge.
        #expect(store.streamEvents(for: "a-live") == [
            .thinkingDelta("Checking files in src/"),
            .thinking(text: "Checking files in src/", elapsedSeconds: nil),
            .thinkingDelta("Next hypothesis"),
            .thinking(text: "Next hypothesis", elapsedSeconds: nil),
            .textDelta("First finding."),
            .message(markdown: ""),
            .textDelta("Second finding"),
        ])
        #expect(updated.livePlan == planItems)
        #expect(updated.workerID == "w5")
        #expect(updated.status == .waiting)
        #expect(updated.pendingQuestion == "Use strict mode?")
        #expect(updated.fallback == "Default to strict")
        #expect(updated.tokens == 8_400)
        #expect(updated.review == "clean diff")
        #expect(updated.workspaceMode == "isolated")

        #expect(store.streamEvents(for: "unknown").isEmpty)
    }

    @Test @MainActor
    func workerStatusAndFrontmatterPropagateRoutedProviderModelAndParseBadges() throws {
        let store = InspectorAgentsStore()
        let t0 = Date(timeIntervalSince1970: 14_000)

        // Dynamic routing: ToolStarted has no `model` in args; WorkerStatus delivers the routed spec live.
        store.apply(
            .toolStarted(
                callID: "d-routed",
                parentCallID: "",
                name: "delegate_task",
                detail: "Implement routing",
                command: "",
                purpose: "Implement routing",
                arguments: #"{"agent_name":"worker","task":"Implement routing"}"#
            ),
            now: t0
        )
        #expect(store.agent(for: "d-routed")?.model == nil)

        store.apply(
            .workerStatus(
                callID: "d-routed",
                workerID: "w1",
                question: nil,
                answered: nil,
                status: "running",
                workspace: "isolated",
                model: "antigravity:gemini-4-neon"
            ),
            now: t0.addingTimeInterval(1)
        )
        let running = try #require(store.agent(for: "d-routed"))
        #expect(running.model == "antigravity:gemini-4-neon")
        #expect(InspectorActivityView.agentSubtitle(for: running) == "antigravity:gemini-4-neon · isolated")
        #expect(InspectorActivityView.agentSecondarySubtitle(for: running) == "isolated")

        // History replay: bare model in ToolStarted is upgraded by provider-qualified frontmatter on ToolSummary.
        store.apply(
            .toolStarted(
                callID: "d-bare",
                parentCallID: "",
                name: "delegate_task",
                detail: "Audit tests",
                command: "",
                purpose: "Audit tests",
                arguments: #"{"agent_name":"worker","model":"opus","task":"Audit tests"}"#
            ),
            now: t0.addingTimeInterval(2)
        )
        #expect(store.agent(for: "d-bare")?.model == "opus")
        store.apply(
            .toolSummary(
                callID: "d-bare",
                parentCallID: "",
                name: "delegate_task",
                detail: "Audit tests",
                command: "",
                failed: false,
                elapsedSeconds: 4.0,
                error: "",
                result: "---\nworker_id: w2\nworkspace_mode: shared\nmodel: claude@work:claude-opus-5-5\n---\n\nDone",
                isBackgroundJob: false
            ),
            now: t0.addingTimeInterval(6)
        )
        #expect(store.agent(for: "d-bare")?.model == "claude@work:claude-opus-5-5")

        // Badge presentation distinguishes providers serving the same model and preserves @profile.
        let agy = try #require(AgentModelPresentation.parse("antigravity:gemini-4-neon"))
        #expect(agy.providerID == "antigravity")
        #expect(agy.providerLabel == "Antigravity")
        #expect(agy.modelName == "gemini-4-neon")
        #expect(agy.palette == .antigravity)

        let claudeWork = try #require(AgentModelPresentation.parse("claude@work:claude-opus-5-5"))
        #expect(claudeWork.providerID == "claude")
        #expect(claudeWork.profile == "work")
        #expect(claudeWork.providerLabel == "Claude@work")
        #expect(claudeWork.modelName == "claude-opus-5-5")
        #expect(claudeWork.palette == .claude)

        let anthropic = try #require(AgentModelPresentation.parse("anthropic:claude-opus-5-5"))
        #expect(anthropic.providerLabel == "Anthropic")
        #expect(anthropic.palette == .anthropic)

        let codex = try #require(AgentModelPresentation.parse("openai-codex:gpt-5.4"))
        #expect(codex.providerLabel == "Codex")
        #expect(codex.modelName == "gpt-5.4")
        #expect(codex.palette == .openai)

        let google = try #require(AgentModelPresentation.parse("google:gemini-4-neon"))
        let gcp = try #require(AgentModelPresentation.parse("google-cloud:gemini-4-neon"))
        #expect(google.providerLabel == "Google")
        #expect(gcp.providerLabel == "Google Cloud")
        #expect(google.palette != gcp.palette)

        let ollama = try #require(AgentModelPresentation.parse("ollama:llama3:8b"))
        #expect(ollama.providerLabel == "Ollama")
        #expect(ollama.modelName == "llama3:8b")

        // Bare tag without known provider is not mis-split.
        let bareTag = try #require(AgentModelPresentation.parse("llama3:8b"))
        #expect(bareTag.providerLabel == nil)
        #expect(bareTag.modelName == "llama3:8b")
        #expect(bareTag.palette == .neutral)

        let chain = try #require(AgentModelPresentation.parse("chain:work"))
        #expect(chain.providerID == "chain")
        #expect(chain.providerLabel == "Chain")
        #expect(chain.modelName == "work")
        #expect(chain.palette == .chain)

        let wildcard = try #require(AgentModelPresentation.parse("openai-codex@*:gpt-5.4"))
        #expect(wildcard.providerID == "openai-codex")
        #expect(wildcard.profile == "*")
        #expect(wildcard.providerLabel == "Codex@*")

        // Unresolved specs (chain:, @*, bare tags) upgrade from frontmatter & spilled metadata;
        // concrete provider:model specs are not overwritten by backfill.
        for (idx, unresolved) in ["chain:work", "openai-codex@*:gpt-5.4", "llama3:8b"].enumerated() {
            let cid = "d-upgrade-\(idx)"
            store.apply(
                .toolStarted(
                    callID: cid,
                    parentCallID: "",
                    name: "delegate_task",
                    detail: "Upgrade test",
                    command: "",
                    purpose: "Upgrade test",
                    arguments: #"{"agent_name":"worker","model":"\#(unresolved)","task":"Upgrade test"}"#
                ),
                now: t0.addingTimeInterval(Double(10 + idx))
            )
            store.applySpilledMetadata(
                callID: cid,
                metadata: AgentReportResolver.FrontmatterMetadata(
                    workerID: "w\(10 + idx)",
                    workspaceMode: "shared",
                    branch: nil,
                    model: "openai-codex@work:gpt-5.4"
                )
            )
            #expect(store.agent(for: cid)?.model == "openai-codex@work:gpt-5.4")
        }

        // Existing concrete provider:model is preserved on ToolSummary backfill.
        store.apply(
            .toolStarted(
                callID: "d-concrete",
                parentCallID: "",
                name: "delegate_task",
                detail: "Keep concrete",
                command: "",
                purpose: "Keep concrete",
                arguments: #"{"agent_name":"worker","model":"claude:claude-opus-5-5","task":"Keep concrete"}"#
            ),
            now: t0.addingTimeInterval(20)
        )
        store.apply(
            .toolSummary(
                callID: "d-concrete",
                parentCallID: "",
                name: "delegate_task",
                detail: "Keep concrete",
                command: "",
                failed: false,
                elapsedSeconds: 2.0,
                error: "",
                result: "---\nworker_id: w20\nworkspace_mode: shared\nmodel: antigravity:gemini-4-neon\n---\n\nDone",
                isBackgroundJob: false
            ),
            now: t0.addingTimeInterval(22)
        )
        #expect(store.agent(for: "d-concrete")?.model == "claude:claude-opus-5-5")

        #expect(AgentModelPresentation.parse("  ") == nil)
    }

    @Test @MainActor
    func agentStreamFeedInterleavesNestedCallsAndSendsLiveEvents() {
        let store = InspectorAgentsStore()
        let t0 = Date(timeIntervalSince1970: 14_000)
        store.apply(
            .toolStarted(
                callID: "a1", parentCallID: "", name: "delegate_task", detail: "Fix", command: "", purpose: "Fix"),
            now: t0)

        var live: [HostEvent] = []
        var reloads = 0
        let cancellable = store.streamFeed(for: "a1").updates.sink { update in
            switch update {
            case .event(let event): live.append(event)
            case .reload: reloads += 1
            }
        }
        defer { cancellable.cancel() }

        store.apply(.childText(callID: "a1", text: "Looking", thinking: false, start: true), now: t0)
        store.apply(
            .toolStarted(callID: "c1", parentCallID: "a1", name: "shell", detail: "ls", command: "ls", purpose: ""),
            now: t0)
        store.apply(.commandOutput(callID: "c1", command: "ls", output: "a"), now: t0)
        store.apply(.commandOutput(callID: "c1", command: "ls", output: "a\nb"), now: t0)
        store.apply(
            .toolSummary(
                callID: "c1", parentCallID: "a1", name: "shell", detail: "ls", command: "ls", failed: false,
                elapsedSeconds: 1, error: "", result: "a\nb", isBackgroundJob: false),
            now: t0)
        // Another agent's events stay out of this feed.
        store.apply(.childText(callID: "other", text: "nope", thinking: false, start: true), now: t0)
        store.apply(
            .toolSummary(
                callID: "a1", parentCallID: "", name: "delegate_task", detail: "Fix", command: "", failed: false,
                elapsedSeconds: 3, error: "", result: "Done", isBackgroundJob: false),
            now: t0)

        let started = HostEvent.toolStarted(
            callID: "c1", parentCallID: "", name: "shell", detail: "ls", command: "ls", purpose: "")
        let summary = HostEvent.toolSummary(
            callID: "c1", parentCallID: "", name: "shell", detail: "ls", command: "ls", failed: false,
            elapsedSeconds: 1, error: "", result: "a\nb", isBackgroundJob: false)
        #expect(live == [
            .textDelta("Looking"),
            .message(markdown: ""),
            started,
            .commandOutput(callID: "c1", command: "ls", output: "a"),
            .commandOutput(callID: "c1", command: "ls", output: "a\nb"),
            summary,
            .turnEnded(status: .complete),
        ])
        // The stored log keeps only the latest output snapshot.
        #expect(store.streamEvents(for: "a1") == [
            .textDelta("Looking"),
            .message(markdown: ""),
            started,
            .commandOutput(callID: "c1", command: "ls", output: "a\nb"),
            summary,
            .turnEnded(status: .complete),
        ])

        store.reset()
        #expect(reloads == 1)
        #expect(store.streamEvents(for: "a1").isEmpty)
    }

    @Test
    func transcriptFeedSplitsTheStreamingTail() {
        let events: [HostEvent] = [
            .textDelta("a"), .message(markdown: ""), .thinkingDelta("t"), .textDelta("b"),
        ]
        let split = TranscriptEventFeed.splitOpenTail(events)
        #expect(split.settled == [.textDelta("a"), .message(markdown: "")])
        #expect(split.open == [.thinkingDelta("t"), .textDelta("b")])
        #expect(TranscriptEventFeed.splitOpenTail([.textDelta("x")]).settled.isEmpty)

        // An update to a shown row after the deltas doesn't strand them in the settled part.
        let output = HostEvent.commandOutput(callID: "c", command: "ls", output: "a")
        let updated = TranscriptEventFeed.splitOpenTail([.message(markdown: ""), .textDelta("b"), output])
        #expect(updated.settled == [.message(markdown: "")])
        #expect(updated.open == [.textDelta("b"), output])
        // Nothing streaming: it all loads at once.
        let quiet = TranscriptEventFeed.splitOpenTail([.textDelta("a"), .message(markdown: ""), output])
        #expect(quiet.open.isEmpty)
    }

    @Test
    func agentStreamLogKeepsLatestUpdatesSkipsBlankThoughtsAndKnowsWhenToFinish() {
        var log = AgentStreamLog()
        #expect(!log.needsFinish)
        _ = log.text("  \n", thinking: true, start: true)
        #expect(log.isEmpty)
        _ = log.tool(
            .toolStarted(callID: "c1", parentCallID: "", name: "shell", detail: "", command: "", purpose: ""),
            callID: "c1")
        _ = log.update(.commandOutput(callID: "c1", command: "", output: "1"))
        _ = log.text("hi", thinking: false, start: true)
        _ = log.update(.commandOutput(callID: "c1", command: "", output: "1\n2"))
        // The later snapshot replaces the earlier one where it was; the text stays after it.
        #expect(log.events == [
            .toolStarted(callID: "c1", parentCallID: "", name: "shell", detail: "", command: "", purpose: ""),
            .commandOutput(callID: "c1", command: "", output: "1\n2"),
            .textDelta("hi"),
        ])
        #expect(log.needsFinish)
        _ = log.finish(.complete)
        #expect(!log.needsFinish)
    }

    @Test @MainActor
    func backgroundWorkerSettledByTheTurnStillFinishesItsLaterStream() {
        let store = InspectorAgentsStore()
        let t0 = Date(timeIntervalSince1970: 15_000)
        store.apply(
            .toolStarted(callID: "bg", parentCallID: "", name: "delegate_task", detail: "Bg", command: "", purpose: ""),
            now: t0)
        store.apply(.turnEnded(status: .complete), now: t0)
        // It keeps streaming after the main turn settled it.
        store.apply(.childText(callID: "bg", text: "Final paragraph", thinking: false, start: true), now: t0)
        store.apply(
            .toolSummary(
                callID: "bg", parentCallID: "", name: "delegate_task", detail: "Bg", command: "", failed: false,
                elapsedSeconds: 9, error: "", result: "Done", isBackgroundJob: false),
            now: t0)
        let events = store.streamEvents(for: "bg")
        #expect(events.last == .turnEnded(status: .complete))
        #expect(events.filter { $0 == .turnEnded(status: .complete) }.count == 2)
    }

    // MARK: - InspectorCommandsStore

    @Test @MainActor
    func shellLifecycleStreamingOutputAndOrdering() {
        let store = InspectorCommandsStore()
        let t1 = Date(timeIntervalSince1970: 4_000)
        let t2 = Date(timeIntervalSince1970: 4_005)
        let t3 = Date(timeIntervalSince1970: 4_010)
        let t4 = Date(timeIntervalSince1970: 4_015)

        // Non-command tools (e.g. read_file, delegate_task) are ignored
        store.apply(
            .toolStarted(
                callID: "read-1",
                parentCallID: "",
                name: "read_file",
                detail: "README.md",
                command: "",
                purpose: ""
            ),
            now: t1
        )
        #expect(store.commands.isEmpty)

        // Start shell command
        store.apply(
            .toolStarted(
                callID: "cmd-1",
                parentCallID: "",
                name: "shell",
                detail: "swift test",
                command: "swift test",
                purpose: "Running tests"
            ),
            now: t1
        )
        #expect(store.commands.count == 1)
        #expect(store.runningCount == 1)
        #expect(store.commands[0].status == .running)
        #expect(store.commands[0].command == "swift test")

        // Live streaming commandOutput updates output in place
        store.apply(
            .commandOutput(callID: "cmd-1", command: "swift test", output: "Compiling...\nTest Case 1 passed"),
            now: t2
        )
        #expect(store.commands[0].displayTitle == "Running tests")
        #expect(store.commands[0].displaySubtitle == "swift test")
        #expect(store.commands[0].output == "Compiling...\nTest Case 1 passed")
        #expect(store.commands[0].isRunning == true)

        // Start a second command; both running, newest first
        store.apply(
            .toolStarted(
                callID: "cmd-2",
                parentCallID: "",
                name: "run_command",
                detail: "git status",
                command: "git status",
                purpose: "Checking changes"
            ),
            now: t3
        )
        #expect(store.runningCount == 2)
        #expect(store.commands.map(\.id) == ["cmd-2", "cmd-1"])

        // Settle cmd-2; running cmd-1 moves back ahead of settled cmd-2
        store.apply(
            .toolSummary(
                callID: "cmd-2",
                parentCallID: "",
                name: "run_command",
                detail: "git status",
                command: "git status",
                failed: false,
                elapsedSeconds: 0.15,
                error: "",
                result: "On branch master",
                isBackgroundJob: false,
                exitCode: 0
            ),
            now: t4
        )
        #expect(store.runningCount == 1)
        #expect(store.commands.map(\.id) == ["cmd-1", "cmd-2"])
        #expect(store.command(for: "cmd-2")?.status == .succeeded)
        #expect(store.command(for: "cmd-2")?.displayTitle == "Checking changes")
        #expect(store.command(for: "cmd-2")?.displaySubtitle == "git status")
        #expect(store.command(for: "cmd-2")?.output == "On branch master")
    }

    @Test @MainActor
    func commandExitCodeNonZeroVsFailedAndBackgroundJobs() {
        let store = InspectorCommandsStore()
        let t1 = Date(timeIntervalSince1970: 5_000)
        let t2 = Date(timeIntervalSince1970: 5_010)
        let t3 = Date(timeIntervalSince1970: 5_020)

        // Exited non-zero (failed == false, exitCode == 1) -> .exitedNonZero
        store.apply(
            .toolSummary(
                callID: "grep-1",
                parentCallID: "",
                name: "shell",
                detail: "rg nonexistent src/",
                command: "rg nonexistent src/",
                failed: false,
                elapsedSeconds: 0.1,
                error: "",
                result: "",
                isBackgroundJob: false,
                exitCode: 1
            ),
            now: t1
        )
        #expect(store.command(for: "grep-1")?.status == .exitedNonZero)
        #expect(store.command(for: "grep-1")?.exitCode == 1)

        // Failed tool (failed == true, exitCode == 137) -> .failed
        store.apply(
            .toolSummary(
                callID: "kill-1",
                parentCallID: "",
                name: "shell",
                detail: "sleep 999",
                command: "sleep 999",
                failed: true,
                elapsedSeconds: 2.0,
                error: "Killed by signal 9",
                result: nil,
                isBackgroundJob: false,
                exitCode: 137
            ),
            now: t2
        )
        #expect(store.command(for: "kill-1")?.status == .failed)
        #expect(store.command(for: "kill-1")?.exitCode == 137)
        #expect(store.command(for: "kill-1")?.output == "Killed by signal 9")

        // Background job started via start_command stays running across turnEnded until summary arrives
        store.apply(
            .toolStarted(
                callID: "job_42",
                parentCallID: "",
                name: "start_command",
                detail: "npm run dev",
                command: "npm run dev",
                purpose: ""
            ),
            now: t2
        )
        #expect(store.command(for: "job_42")?.isBackgroundJob == true)
        #expect(store.command(for: "job_42")?.isRunning == true)
        #expect(store.runningCount == 1)

        store.apply(.turnEnded(status: .complete), now: t2)
        #expect(store.command(for: "job_42")?.isRunning == true)

        // Background job completes (JobFinished -> toolSummary with isBackgroundJob: true)
        store.apply(
            .toolSummary(
                callID: "job_42",
                parentCallID: "",
                name: "start_command",
                detail: "npm run dev",
                command: "npm run dev",
                failed: false,
                elapsedSeconds: 18.0,
                error: "",
                result: "Server exited cleanly",
                isBackgroundJob: true,
                exitCode: 0
            ),
            now: t3
        )
        #expect(store.runningCount == 0)
        #expect(store.command(for: "job_42")?.status == .succeeded)
        #expect(store.command(for: "job_42")?.isBackgroundJob == true)
        #expect(store.command(for: "job_42")?.output == "Server exited cleanly")
    }

    @Test func runningJobIDReadsTheLastJobMarker() {
        let started = "line 1\n[j14 · running · pid 10250 · 2ms] Started in the background.\nCommand: x"
        #expect(InspectorCommandsStore.runningJobID(in: started) == "j14")
        #expect(InspectorCommandsStore.runningJobID(in: "out\n[j6 · exit 0 · 3m01s]") == nil)
        #expect(InspectorCommandsStore.runningJobID(in: "[j6 · exit 2 · 1s]\n[j7 · running · pid 1 · 1s]") == "j7")
        #expect(InspectorCommandsStore.runningJobID(in: "[j7 · running · pid 1 · 1s]\n[j7 · stopped · 2s]") == nil)
        #expect(InspectorCommandsStore.runningJobID(in: nil) == nil)
    }

    @Test @MainActor
    func backgroundShellCallStaysRunningUntilItsJobFinishes() {
        let store = InspectorCommandsStore()
        let t0 = Date(timeIntervalSince1970: 7_000)
        let command = "for i in $(seq 1 90); do echo line $i; sleep 1; done"
        func summary(callID: String, name: String = "shell", detail: String, result: String,
                     background: Bool, exitCode: Int? = nil) -> HostEvent {
            .toolSummary(callID: callID, parentCallID: "", name: name, detail: detail, command: command,
                         failed: false, elapsedSeconds: 0.01, error: "", result: result,
                         isBackgroundJob: background, exitCode: exitCode)
        }

        store.apply(.toolStarted(callID: "call-bg", parentCallID: "", name: "shell", detail: command,
                                 command: command, purpose: "", arguments: ""), now: t0)
        // The call returns at once with a job handle: the row must keep running.
        store.apply(summary(callID: "call-bg", detail: "\(command) → j14 · still running",
                            result: "[j14 · running · pid 1 · 2ms] Started in the background.",
                            background: true), now: t0)
        #expect(store.command(for: "call-bg")?.status == .running)
        #expect(store.command(for: "call-bg")?.isBackgroundJob == true)
        store.apply(.turnEnded(status: .complete), now: t0)
        #expect(store.command(for: "call-bg")?.status == .running)

        // Watching it streams into the same row instead of adding a "job:j14" row.
        store.apply(.commandOutput(callID: "job:j14", command: command, output: "line 1\nline 2"), now: t0)
        #expect(store.commands.count == 1)
        #expect(store.command(for: "call-bg")?.output == "line 1\nline 2")
        store.apply(.dropOutput(callID: "job:j14"), now: t0)
        #expect(store.command(for: "call-bg")?.status == .running)

        // A wait that timed out reports the same marker but is itself done.
        store.apply(.toolStarted(callID: "call-wait", parentCallID: "", name: "wait_for_job", detail: "j14",
                                 command: "", purpose: "", arguments: ""), now: t0)
        store.apply(summary(callID: "call-wait", name: "wait_for_job", detail: "j14 · still running",
                            result: "[j14 · running · pid 1 · 30s]", background: false), now: t0)
        #expect(store.command(for: "call-wait")?.status == .succeeded)

        // JobFinished (no call id) settles the original row rather than adding one.
        store.apply(summary(callID: "", detail: "\(command) → j14 · exit 0",
                            result: "line 90\n[j14 · exit 0 · 1m30s]", background: true, exitCode: 0), now: t0)
        #expect(store.command(for: "call-bg")?.status == .succeeded)
        #expect(store.command(for: "call-bg")?.output == "line 90\n[j14 · exit 0 · 1m30s]")
        #expect(store.runningCount == 0)
        #expect(store.commands.count == 2) // the shell call and the wait
    }

    @Test @MainActor
    func jobRowsMatchByJobIDAcrossReplaysAndReusedIDs() {
        let store = InspectorCommandsStore()
        let t0 = Date(timeIntervalSince1970: 8_000)
        func started(_ callID: String, _ command: String) -> [HostEvent] {
            [.toolStarted(callID: callID, parentCallID: "", name: "shell", detail: command,
                          command: command, purpose: "", arguments: ""),
             .toolSummary(callID: callID, parentCallID: "", name: "shell", detail: "\(command) → j1 · still running",
                          command: command, failed: false, elapsedSeconds: 0.01, error: "",
                          result: "[j1 · running · pid 1 · 1ms] Started in the background.",
                          isBackgroundJob: true, exitCode: nil)]
        }
        func finished(_ command: String, _ marker: String) -> HostEvent {
            .toolSummary(callID: "", parentCallID: "", name: "shell", detail: "\(command) → \(marker)",
                         command: command, failed: false, elapsedSeconds: 3, error: "",
                         result: "out\n[\(marker) · 3s]", isBackgroundJob: true, exitCode: 0)
        }

        // Reconnecting replays history, which settles every row; the job's later exit
        // still lands on its own row instead of adding a duplicate.
        store.apply(.history(started("call-a", "make serve")), now: t0)
        #expect(store.command(for: "call-a")?.jobID == "j1") // what Kill stops
        store.apply(finished("make serve", "j1 · exit 0"), now: t0)
        #expect(store.commands.count == 1)
        #expect(store.command(for: "call-a")?.output == "out\n[j1 · exit 0 · 3s]")

        // A new host numbers its jobs from j1 again: output goes to the running row only,
        // and an exit whose command text differs still finds it by job id.
        for event in started("call-b", "npm run dev") { store.apply(event, now: t0) }
        store.apply(.commandOutput(callID: "job:j1", command: "npm run dev", output: "listening"), now: t0)
        #expect(store.command(for: "call-b")?.output == "listening")
        #expect(store.command(for: "call-a")?.output == "out\n[j1 · exit 0 · 3s]")
        store.apply(finished("npm run dev (relabelled)", "j1 · stopped"), now: t0)
        #expect(store.command(for: "call-b")?.status == .succeeded)
        #expect(store.commands.count == 2)
        #expect(store.runningCount == 0)
    }

    @Test @MainActor
    func watchedBackgroundJobProtocolDropOutputAndEmptyCallIDMatching() {
        // Host WATCHED_PREFIX ("job:") recognition and registryJobID stripping
        #expect(InspectorCommandsStore.looksLikeBackgroundJob(name: "", callID: "job:j3") == true)
        #expect(InspectorCommandsStore.looksLikeBackgroundJob(name: "shell", callID: "call-1") == false)
        #expect(InspectorCommandsStore.registryJobID(for: "job:j3") == "j3")
        #expect(InspectorCommandsStore.registryJobID(for: "j3") == "j3")
        #expect(InspectorCommandsStore.registryJobID(for: "job_42") == "job_42")

        let store = InspectorCommandsStore()
        let t1 = Date(timeIntervalSince1970: 5_500)
        let t2 = Date(timeIntervalSince1970: 5_510)
        let t3 = Date(timeIntervalSince1970: 5_520)

        // Watched background job streams CommandOutput with callID "job:j3"
        store.apply(
            .commandOutput(callID: "job:j3", command: "npm run dev", output: "Listening on :3000"),
            now: t1
        )
        #expect(store.commands.count == 1)
        #expect(store.runningCount == 1)
        #expect(store.command(for: "job:j3")?.isBackgroundJob == true)
        #expect(store.command(for: "job:j3")?.status == .running)

        // Unwatching emits dropOutput("job:j3") while the job is still running — must NOT settle it
        store.apply(.dropOutput(callID: "job:j3"), now: t1)
        #expect(store.runningCount == 1)
        #expect(store.command(for: "job:j3")?.status == .running)

        // A start_command background job also ignores dropOutput while running
        store.apply(
            .toolStarted(
                callID: "call-bg-1",
                parentCallID: "",
                name: "start_command",
                detail: "pytest -w",
                command: "pytest -w",
                purpose: ""
            ),
            now: t1
        )
        store.apply(.dropOutput(callID: "call-bg-1"), now: t1)
        #expect(store.command(for: "call-bg-1")?.status == .running)
        #expect(store.runningCount == 2)

        // JobFinished arrives as toolSummary with empty callID and isBackgroundJob == true:
        // must match the existing running "job:j3" row instead of creating a synthetic cmd-N row.
        store.apply(
            .toolSummary(
                callID: "",
                parentCallID: "",
                name: "shell",
                detail: "npm run dev → j3 · exited 0",
                command: "npm run dev",
                failed: false,
                elapsedSeconds: 12.5,
                error: "",
                result: "Server exited cleanly\n[j3 · exited 0 · 12.5s]",
                isBackgroundJob: true,
                exitCode: 0
            ),
            now: t2
        )
        #expect(store.commands.count == 2)
        #expect(store.runningCount == 1)
        #expect(store.command(for: "job:j3")?.status == .succeeded)
        #expect(store.command(for: "job:j3")?.isBackgroundJob == true)
        #expect(store.command(for: "job:j3")?.output == "Server exited cleanly\n[j3 · exited 0 · 12.5s]")

        // Two concurrent watched jobs with the same command disambiguate by bare job ID in detail
        store.apply(
            .commandOutput(callID: "job:j1", command: "make watch", output: "watching 1"),
            now: t2
        )
        store.apply(
            .commandOutput(callID: "job:j10", command: "make watch", output: "watching 10"),
            now: t2
        )
        store.apply(
            .toolSummary(
                callID: "",
                parentCallID: "",
                name: "shell",
                detail: "make watch → j10 · exited 0",
                command: "make watch",
                failed: false,
                elapsedSeconds: 4.0,
                error: "",
                result: "done 10",
                isBackgroundJob: true,
                exitCode: 0
            ),
            now: t3
        )
        #expect(store.command(for: "job:j10")?.status == .succeeded)
        #expect(store.command(for: "job:j1")?.status == .running)

        // Empty-callID JobFinished with no matching running job falls back to a synthetic cmd-N row
        store.apply(
            .toolSummary(
                callID: "",
                parentCallID: "",
                name: "shell",
                detail: "sleep 1 → j99 · exited 0",
                command: "sleep 1",
                failed: false,
                elapsedSeconds: 1.0,
                error: "",
                result: "[j99 · exited 0 · 1.0s]",
                isBackgroundJob: true,
                exitCode: 0
            ),
            now: t3
        )
        #expect(store.command(for: "cmd-1")?.status == .succeeded)
        #expect(store.command(for: "cmd-1")?.isBackgroundJob == true)
    }

    @Test @MainActor
    func shellResultDropOutputHistoryAndReset() {
        let store = InspectorCommandsStore()
        let t1 = Date(timeIntervalSince1970: 6_000)
        let t2 = Date(timeIntervalSince1970: 6_005)

        // `!command` shell mode streams commandOutput, emits dropOutput, then shellResult
        store.apply(
            .commandOutput(callID: "shell_mode_7", command: "ls -la", output: "total 8\nREADME.md"),
            now: t1
        )
        #expect(store.runningCount == 1)
        #expect(store.command(for: "shell_mode_7")?.isRunning == true)

        store.apply(.dropOutput(callID: "shell_mode_7"), now: t1)
        #expect(store.runningCount == 0)
        #expect(store.command(for: "shell_mode_7")?.status == .succeeded)

        store.apply(
            .shellResult(command: "ls -la", output: "total 8\nREADME.md\nPackage.swift", failed: true, elapsedSeconds: 0.4),
            now: t2
        )
        #expect(store.commands.count == 1)
        #expect(store.command(for: "shell_mode_7")?.status == .failed)
        #expect(store.command(for: "shell_mode_7")?.output == "total 8\nREADME.md\nPackage.swift")

        // Standalone shellResult without preceding commandOutput creates a new record
        store.apply(
            .shellResult(command: "pwd", output: "/workspace", failed: false, elapsedSeconds: 0.05),
            now: t2
        )
        #expect(store.commands.count == 2)

        // History replaces existing state and settles any unclosed commands
        store.apply(
            .history([
                .toolSummary(
                    callID: "hist-cmd",
                    parentCallID: "",
                    name: "shell",
                    detail: "pytest -q",
                    command: "pytest -q",
                    failed: false,
                    elapsedSeconds: 2.3,
                    error: "",
                    result: "12 passed",
                    isBackgroundJob: false,
                    exitCode: 0
                ),
                .toolStarted(
                    callID: "hist-open",
                    parentCallID: "",
                    name: "shell",
                    detail: "make lint",
                    command: "make lint",
                    purpose: ""
                ),
            ]),
            now: t2
        )
        #expect(store.commands.count == 2)
        #expect(store.runningCount == 0)
        #expect(store.command(for: "hist-cmd")?.output == "12 passed")
        #expect(store.command(for: "hist-open")?.status == .succeeded)

        // Reset clears all commands
        store.apply(.conversationReset, now: t2)
        #expect(store.commands.isEmpty)
        #expect(store.runningCount == 0)
    }

    @Test
    func commandPromptReferenceFormattingAndTruncation() {
        let item = InspectorCommandItem(
            id: "c1",
            command: "pytest -q tests/test_auth.py",
            output: "line1\nline2\nline3\nline4\nline5",
            status: .exitedNonZero,
            exitCode: 1
        )
        let full = InspectorActivityView.promptReference(for: item, maxLines: 10)
        #expect(full.contains("Command `pytest -q tests/test_auth.py` (exit 1):"))
        #expect(full.contains("line1\nline2\nline3\nline4\nline5"))
        #expect(!full.contains("truncated"))

        let truncated = InspectorActivityView.promptReference(for: item, maxLines: 2)
        #expect(truncated.contains("… (truncated)"))
        #expect(truncated.contains("line4\nline5"))
        #expect(!truncated.contains("line1"))
    }

    @Test func commandOutputHeightFitsShortOutputAndCapsLongOutput() {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let height = { InspectorActivityView.commandOutputHeight(for: $0, font: font) }
        let maxHeight = InspectorActivityView.commandOutputMaxHeight

        let three = height("a\nb\nc")
        #expect(three < maxHeight)
        #expect(height(InspectorActivityView.trimmingTrailingNewlines("a\nb\nc\n\n")) == three)
        #expect(InspectorActivityView.trimmingTrailingNewlines("\n\n") == "")
        #expect(height("a") < three)
        #expect(height("a") == height(""))

        let long = (1...500).map(String.init).joined(separator: "\n")
        #expect(height(long) == maxHeight)
    }

    @Test @MainActor
    func commandsStoreInfersExitCodeFromOutputAndRecordsParentCallID() {
        #expect(PeekToolCall.inferredExitCode(fromOutput: "AssertionError\nCommand exited with code 1.") == 1)
        #expect(PeekToolCall.inferredExitCode(fromOutput: "Command exited with code -9") == -9)
        #expect(PeekToolCall.inferredExitCode(fromOutput: "stdout\n[j1 · exit 2 · 1s]") == 2)
        #expect(PeekToolCall.inferredExitCode(fromOutput: "[j1 · exit 1 · 1s]\n[j2 · exit 3 · 2s]") == 3)
        #expect(PeekToolCall.inferredExitCode(fromOutput: "Command exited with code 0.\n[j4 · exit 2 · 4s]") == 0)
        #expect(PeekToolCall.inferredExitCode(fromOutput: "all good") == nil)
        #expect(PeekToolCall.inferredExitCode(fromOutput: "") == nil)
        #expect(PeekToolCall.inferredExitCode(fromOutput: nil) == nil)

        let store = InspectorCommandsStore()
        let t0 = Date(timeIntervalSince1970: 14_000)

        // Inferred from "Command exited with code 1." when exitCode is nil -> .exitedNonZero
        store.apply(
            .toolSummary(
                callID: "cmd-exit-1",
                parentCallID: "",
                name: "shell",
                detail: "pytest",
                command: "pytest",
                failed: false,
                elapsedSeconds: 0.8,
                error: "",
                result: "1 failed\nCommand exited with code 1.",
                isBackgroundJob: false,
                exitCode: nil
            ),
            now: t0
        )
        #expect(store.command(for: "cmd-exit-1")?.exitCode == 1)
        #expect(store.command(for: "cmd-exit-1")?.status == .exitedNonZero)
        #expect(store.command(for: "cmd-exit-1")?.parentCallID == "")

        // Inferred from "[j1 · exit 2 · 1s]" when exitCode is nil -> .exitedNonZero
        store.apply(
            .toolSummary(
                callID: "cmd-job-exit-2",
                parentCallID: "",
                name: "shell",
                detail: "make check",
                command: "make check",
                failed: false,
                elapsedSeconds: 1.0,
                error: "",
                result: "lint failed\n[j1 · exit 2 · 1s]",
                isBackgroundJob: false,
                exitCode: nil
            ),
            now: t0.addingTimeInterval(1)
        )
        #expect(store.command(for: "cmd-job-exit-2")?.exitCode == 2)
        #expect(store.command(for: "cmd-job-exit-2")?.status == .exitedNonZero)

        // Worker command records parentCallID and is omitted from mainSessionCommands / .all / default .commands
        store.apply(
            .toolStarted(
                callID: "worker-cmd-1",
                parentCallID: "agent-parent",
                name: "shell",
                detail: "rg foo src/",
                command: "rg foo src/",
                purpose: ""
            ),
            now: t0.addingTimeInterval(2)
        )
        store.apply(
            .toolSummary(
                callID: "worker-cmd-1",
                parentCallID: "agent-parent",
                name: "shell",
                detail: "rg foo src/",
                command: "rg foo src/",
                failed: false,
                elapsedSeconds: 0.2,
                error: "",
                result: "src/app.py:1:foo",
                isBackgroundJob: false,
                exitCode: 0
            ),
            now: t0.addingTimeInterval(3)
        )
        // Running worker command to also verify activeCount excludes worker commands.
        store.apply(
            .toolStarted(
                callID: "worker-cmd-running",
                parentCallID: "agent-parent",
                name: "shell",
                detail: "swift test",
                command: "swift test",
                purpose: ""
            ),
            now: t0.addingTimeInterval(4)
        )

        #expect(store.command(for: "worker-cmd-1")?.parentCallID == "agent-parent")
        #expect(store.mainSessionCommands.map(\.id) == ["cmd-job-exit-2", "cmd-exit-1"])
        #expect(store.workerCommandsCount == 2)

        // .all omits worker commands even if includeWorkerCommands is true.
        let allEntries = ActivityEntry.merged(
            agents: [],
            commands: store.commands,
            filter: .all,
            includeWorkerCommands: true
        )
        #expect(allEntries.map(\.itemID) == ["cmd-job-exit-2", "cmd-exit-1"])

        // .commands omits worker commands by default and includes them when includeWorkerCommands == true.
        let defaultCommands = ActivityEntry.merged(
            agents: [],
            commands: store.commands,
            filter: .commands
        )
        #expect(defaultCommands.map(\.itemID) == ["cmd-job-exit-2", "cmd-exit-1"])

        let withWorkerCommands = ActivityEntry.merged(
            agents: [],
            commands: store.commands,
            filter: .commands,
            includeWorkerCommands: true
        )
        #expect(withWorkerCommands.map(\.itemID) == ["worker-cmd-running", "worker-cmd-1", "cmd-job-exit-2", "cmd-exit-1"])
        #expect(ActivityEntry.activeCount(agents: [], commands: store.commands) == 0)
    }

    // MARK: - Activity: agents and commands as one list

    @Test func activityMergePutsRunningFirstThenNewest() {
        func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
        let agents = [
            InspectorAgentItem(id: "a-done", role: "Review", status: .completed, lastActivityAt: date(50), sequence: 5),
            InspectorAgentItem(id: "a-waiting", role: "Ask", status: .waiting, lastActivityAt: date(10), sequence: 1),
        ]
        let commands = [
            InspectorCommandItem(id: "c-old", command: "ls", status: .succeeded, lastActivityAt: date(20), sequence: 2),
            InspectorCommandItem(id: "c-running", command: "make", status: .running, lastActivityAt: date(30), sequence: 3),
            InspectorCommandItem(id: "c-failed", command: "false", status: .failed, lastActivityAt: date(60), sequence: 6),
        ]

        let all = ActivityEntry.merged(agents: agents, commands: commands)
        // Still going (running, or waiting on an answer) first in stable start order (`createdSequence` ascending);
        // then everything finished, newest first when ungrouped by turn.
        #expect(all.map(\.id) == [
            "agent:a-waiting", "command:c-running", "command:c-failed", "agent:a-done", "command:c-old",
        ])
        #expect(all.map(\.isActive) == [true, true, false, false, false])

        #expect(ActivityEntry.merged(agents: agents, commands: commands, filter: .agents).map(\.id)
            == ["agent:a-waiting", "agent:a-done"])
        #expect(ActivityEntry.merged(agents: agents, commands: commands, filter: .commands).map(\.id)
            == ["command:c-running", "command:c-failed", "command:c-old"])
        #expect(ActivityEntry.merged(agents: [], commands: []).isEmpty)
        #expect(ActivityEntry.activeCount(agents: agents, commands: commands) == 2)
        #expect(ActivityEntry.activeCount(agents: [], commands: []) == 0)
    }

    @Test func activityMergeBreaksTimeTiesBySequenceThenID() {
        let now = Date(timeIntervalSince1970: 100)
        // A replayed history stamps everything with one instant: the shared sequence orders it.
        let merged = ActivityEntry.merged(
            agents: [
                InspectorAgentItem(id: "a", role: "A", status: .completed, lastActivityAt: now, sequence: 2),
            ],
            commands: [
                InspectorCommandItem(id: "x", command: "x", status: .succeeded, lastActivityAt: now, sequence: 1),
                InspectorCommandItem(id: "y", command: "y", status: .succeeded, lastActivityAt: now, sequence: 3),
                InspectorCommandItem(id: "z", command: "z", status: .succeeded, lastActivityAt: now, sequence: 3),
            ])
        #expect(merged.map(\.id) == ["command:y", "command:z", "agent:a", "command:x"])
        // An agent and a command can share a tool call id without colliding in the list.
        #expect(ActivityEntry.id(agent: "t1") != ActivityEntry.id(command: "t1"))
    }

    @Test @MainActor
    func storesSharingASequencerInterleaveAtTheSameInstant() {
        let sequencer = ActivitySequencer()
        let agents = InspectorAgentsStore(sequencer: sequencer)
        let commands = InspectorCommandsStore(sequencer: sequencer)
        let now = Date(timeIntervalSince1970: 1_000)

        func startCommand(_ id: String) {
            commands.apply(
                .toolStarted(callID: id, parentCallID: "", name: "shell", detail: id, command: id, purpose: ""),
                now: now)
        }
        func startAgent(_ id: String) {
            agents.apply(
                .toolStarted(
                    callID: id, parentCallID: "", name: "delegate_task", detail: "w1 · \(id)", command: "",
                    purpose: id),
                now: now)
        }
        startCommand("cmd-1")
        startAgent("agent-1")
        startCommand("cmd-2")

        #expect(agents.agents.first?.lastActivityAt == now)
        #expect(commands.commands.allSatisfy { $0.lastActivityAt == now })
        let merged = ActivityEntry.merged(agents: agents.rootAgents, commands: commands.commands)
        // All running, all at one instant: stable start order (`createdSequence` ascending) across both stores.
        #expect(merged.map(\.id) == ["command:cmd-1", "agent:agent-1", "command:cmd-2"])
        #expect(ActivityEntry.activeCount(agents: agents.agents, commands: commands.commands) == 3)
    }

    @Test @MainActor
    func activityMergeKeepsActiveItemsInStableCreatedSequenceAcrossOutputUpdates() {
        let sequencer = ActivitySequencer()
        let agents = InspectorAgentsStore(sequencer: sequencer)
        let commands = InspectorCommandsStore(sequencer: sequencer)
        let t0 = Date(timeIntervalSince1970: 15_000)

        commands.apply(
            .toolStarted(callID: "cmd-1", parentCallID: "", name: "shell", detail: "make build", command: "make build", purpose: ""),
            now: t0
        )
        agents.apply(
            .toolStarted(callID: "agent-1", parentCallID: "", name: "delegate_task", detail: "Audit", command: "", purpose: "Audit"),
            now: t0.addingTimeInterval(1)
        )
        commands.apply(
            .toolStarted(callID: "cmd-2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", purpose: ""),
            now: t0.addingTimeInterval(2)
        )

        // Streaming output into `cmd-1` and nested activity on `agent-1` bump their `sequence` and `lastActivityAt`
        // past `cmd-2`, but active entries must stay pinned in their original start (`createdSequence`) order.
        commands.apply(
            .commandOutput(callID: "cmd-1", command: "make build", output: "compiling step 1\ncompiling step 2"),
            now: t0.addingTimeInterval(10)
        )
        agents.apply(
            .toolStarted(callID: "agent-1:c1", parentCallID: "agent-1", name: "read_file", detail: "App.swift", command: "", purpose: ""),
            now: t0.addingTimeInterval(20)
        )

        let merged = ActivityEntry.merged(agents: agents.rootAgents, commands: commands.commands)
        #expect(merged.map(\.id) == ["command:cmd-1", "agent:agent-1", "command:cmd-2"])
        #expect(merged.allSatisfy { $0.isActive })
    }

    @Test @MainActor
    func activityMergeGroupsSettledItemsNewestTurnFirstAndChronologicalWithinTurn() {
        let sequencer = ActivitySequencer()
        let agents = InspectorAgentsStore(sequencer: sequencer)
        let commands = InspectorCommandsStore(sequencer: sequencer)
        let t0 = Date(timeIntervalSince1970: 16_000)

        func applyBoth(_ event: HostEvent, offset: TimeInterval) {
            let now = t0.addingTimeInterval(offset)
            agents.apply(event, now: now)
            commands.apply(event, now: now)
        }

        // Turn 1: cmd-1a starts before agent-1b
        applyBoth(.turnStarted(prompt: "First turn prompt", isSide: false, runID: "turn-1"), offset: 0)
        applyBoth(.toolStarted(callID: "cmd-1a", parentCallID: "", name: "shell", detail: "git status", command: "git status", purpose: ""), offset: 1)
        applyBoth(.toolSummary(callID: "cmd-1a", parentCallID: "", name: "shell", detail: "git status", command: "git status", failed: false, elapsedSeconds: 0.2, error: "", result: "clean", isBackgroundJob: false, exitCode: 0), offset: 2)
        applyBoth(.toolStarted(callID: "agent-1b", parentCallID: "", name: "delegate_task", detail: "Inspect docs", command: "", purpose: "Inspect docs"), offset: 3)
        applyBoth(.toolSummary(callID: "agent-1b", parentCallID: "", name: "delegate_task", detail: "Inspect docs", command: "", failed: false, elapsedSeconds: 1.0, error: "", result: "ok", isBackgroundJob: false), offset: 4)

        // Turn 2: agent-2a starts before cmd-2b, even though cmd-2b settles first.
        applyBoth(.turnStarted(prompt: "Second turn prompt", isSide: false, runID: "turn-2"), offset: 10)
        applyBoth(.toolStarted(callID: "agent-2a", parentCallID: "", name: "delegate_task", detail: "Review PR", command: "", purpose: "Review PR"), offset: 11)
        applyBoth(.toolStarted(callID: "cmd-2b", parentCallID: "", name: "shell", detail: "swift test", command: "swift test", purpose: ""), offset: 12)
        applyBoth(.toolSummary(callID: "cmd-2b", parentCallID: "", name: "shell", detail: "swift test", command: "swift test", failed: false, elapsedSeconds: 0.5, error: "", result: "passed", isBackgroundJob: false, exitCode: 0), offset: 13)
        applyBoth(.toolSummary(callID: "agent-2a", parentCallID: "", name: "delegate_task", detail: "Review PR", command: "", failed: false, elapsedSeconds: 2.5, error: "", result: "LGTM", isBackgroundJob: false), offset: 15)

        let merged = ActivityEntry.merged(agents: agents.rootAgents, commands: commands.commands)
        // Newest turn (Turn 2) first, chronological by `createdSequence` ascending within each turn.
        #expect(merged.map(\.id) == [
            "agent:agent-2a", "command:cmd-2b", "command:cmd-1a", "agent:agent-1b",
        ])

        let groups = ActivityEntry.turnGroups(from: merged)
        #expect(groups.count == 2)
        #expect(groups[0].turnIndex == 2)
        #expect(groups[0].turnID == "turn-2")
        #expect(groups[0].turnTitle == "Second turn prompt")
        #expect(groups[0].summary == "1 tool · 1 agent")
        #expect(groups[0].entries.map(\.id) == ["agent:agent-2a", "command:cmd-2b"])
        #expect(groups[1].turnIndex == 1)
        #expect(groups[1].turnID == "turn-1")
        #expect(groups[1].turnTitle == "First turn prompt")
        #expect(groups[1].entries.map(\.id) == ["command:cmd-1a", "agent:agent-1b"])
    }

    @Test func agentAndCommandStatusLabels() {
        #expect(InspectorActivityView.statusLabel(for: InspectorAgentItem.Status.waiting) == "Waiting")
        #expect(InspectorActivityView.statusLabel(for: InspectorAgentItem.Status.completed) == "Done")
        let exited = InspectorCommandItem(id: "c", command: "x", status: .exitedNonZero, exitCode: 2)
        #expect(InspectorActivityView.statusLabel(for: exited) == "Exited 2")
        let running = InspectorCommandItem(id: "c", command: "x", status: .running)
        #expect(InspectorActivityView.statusLabel(for: running) == "Running")
    }

    @Test func agentReportTypographyIsDenseButFollowsZoom() {
        func snapshot(_ size: Double) -> TypographySnapshot {
            TypographySnapshot(
                style: .sansAndMono, size: size, weight: .regular, codeFamilyAvailable: true,
                proseFamily: "Avenir Next")
        }
        let dense = InspectorActivityView.reportTypography(snapshot(15))
        #expect(dense.size == 12)
        #expect(dense.proseFamily == "Avenir Next")
        #expect(InspectorActivityView.reportTypography(snapshot(20)).size == 16)
        #expect(InspectorActivityView.reportTypography(snapshot(11)).size == Typography.minSize)
    }

    // MARK: - Activity row prominence

    @Test
    func slowThresholdIsTenSecondsInclusive() {
        #expect(ActivityRowProminence.slowThreshold == 10)
        #expect(!ActivityRowProminence.isSlow(nil))
        #expect(!ActivityRowProminence.isSlow(9.99))
        #expect(ActivityRowProminence.isSlow(10))
        #expect(ActivityRowProminence.isSlow(65))
    }

    @Test
    func commandProminenceQuietsOnlyFastSuccesses() {
        typealias P = ActivityRowProminence
        #expect(P.forCommand(status: .succeeded, elapsedSeconds: 0.1) == .quiet)
        #expect(P.forCommand(status: .succeeded, elapsedSeconds: nil) == .quiet)
        #expect(P.forCommand(status: .succeeded, elapsedSeconds: 65) == .slow)
        #expect(P.forCommand(status: .running, elapsedSeconds: nil) == .running)
        // Preserve the outcome without emphasizing the whole row.
        #expect(P.forCommand(status: .exitedNonZero, elapsedSeconds: 0.1) == .nonZeroExit)
        #expect(P.forCommand(status: .failed, elapsedSeconds: 30) == .failed)
        #expect(P.nonZeroExit.muted && P.failed.muted && P.quiet.muted)
        #expect(!P.running.muted)
    }

    @Test
    func failureFilterIncludesNonzeroExitsAndNestedFailuresWithinScope() {
        let commands = [
            InspectorCommandItem(id: "exit", command: "check", status: .exitedNonZero, exitCode: 90),
            InspectorCommandItem(id: "retry", command: "check", status: .succeeded),
            InspectorCommandItem(id: "child", parentCallID: "worker", command: "test", status: .failed),
            InspectorCommandItem(id: "live", command: "build"),
        ]
        let agents = [
            InspectorAgentItem(id: "worker", role: "review", status: .completed),
            InspectorAgentItem(id: "nested", parentAgentID: "worker", role: "check", status: .failed),
        ]
        func matches(_ filter: ActivityFilter, workers: Bool = false) -> Set<String> {
            Set(ActivityEntry.failures(
                agents: agents, commands: commands, filter: filter,
                includeWorkerCommands: workers, toolFilter: .all).map(\.itemID))
        }
        #expect(commands.compactMap(\.failureNote) == ["exit 90", "failed"])
        #expect(matches(.all) == ["exit", "nested"])
        #expect(matches(.agents) == ["nested"])
        #expect(matches(.commands) == ["exit"])
        #expect(matches(.commands, workers: true) == ["exit", "child"])
    }

    @Test
    func agentProminenceTracksActivity() {
        typealias P = ActivityRowProminence
        #expect(P.forAgent(status: .running) == .running)
        #expect(P.forAgent(status: .waiting) == .running)
        #expect(P.forAgent(status: .failed) == .failed)
        #expect(P.forAgent(status: .completed) == .normal)
        #expect(P.forAgent(status: .cancelled) == .normal)
    }

    @Test
    func shellHeadingSeparatesPurposeFromCode() {
        let plain = InspectorCommandItem(id: "1", command: "git status", purpose: "git status")
        #expect(plain.titleIsCode && plain.displaySubtitle == nil)
        let item = InspectorCommandItem(id: "2", command: "git status", purpose: " Check changes ")
        #expect(item.displayTitle == "Check changes")
        #expect(!item.titleIsCode)
        #expect(item.displaySubtitle == "git status")
    }

    // MARK: - Activity: sub-agent outline

    private typealias OutlineNode = AgentOutline.Node

    @Test
    func outlineFlattensALiveTreeDepthFirstWithRails() {
        let outline = AgentOutline(nodes: [
            OutlineNode(id: "root", parentID: nil, status: .running),
            OutlineNode(id: "a", parentID: "root", status: .completed),
            OutlineNode(id: "b", parentID: "root", status: .running),
            OutlineNode(id: "b1", parentID: "b", status: .waiting),
            OutlineNode(id: "c", parentID: "root", status: .failed),
            OutlineNode(id: "other", parentID: "", status: .completed),
        ])

        let rows = outline.rows(under: "root")
        #expect(rows.map(\.agentID) == ["root", "a", "b", "b1", "c"])
        #expect(rows.map(\.depth) == [0, 1, 1, 2, 1])
        #expect(rows.map(\.isLastSibling) == [true, false, false, true, true])
        // b1's parent b has a later sibling (c), so the root's rail runs past b1.
        #expect(rows.map(\.ancestorRails) == [[], [], [], [true], []])
        #expect(rows.map(\.descendantCount) == [4, 0, 1, 0, 0])
        #expect(rows.map(\.isFolded) == [false, false, false, false, false])
        // A question outranks a failure, which outranks running work.
        #expect(rows.map(\.rollup) == [.waiting, nil, .waiting, nil, nil])

        #expect(outline.rows(under: "other").map(\.agentID) == ["other"])
        #expect(outline.rows(under: "missing").isEmpty)
    }

    @Test
    func outlineFoldsSettledSubtreesAndRollsUpTheirLoudestState() {
        let nodes = [
            OutlineNode(id: "root", parentID: nil, status: .completed),
            OutlineNode(id: "a", parentID: "root", status: .completed),
            OutlineNode(id: "a1", parentID: "a", status: .failed),
            OutlineNode(id: "b", parentID: "root", status: .cancelled),
        ]
        let outline = AgentOutline(nodes: nodes)

        #expect(!outline.isSubtreeCompleted("root"))
        #expect(!outline.isSubtreeCompleted("b"))
        #expect(AgentOutline(nodes: Array(nodes.prefix(2))).isSubtreeCompleted("root"))

        // Nothing is running, so the tree folds to its root, which flags the failure inside.
        let folded = outline.rows(under: "root")
        #expect(folded.map(\.agentID) == ["root"])
        #expect(folded[0].isFolded)
        #expect(folded[0].descendantCount == 3)
        #expect(folded[0].rollup == .failed)

        // Unfolding the root shows its children; `a` still folds its own settled subtree.
        let opened = outline.rows(under: "root", foldOverrides: ["root": false])
        #expect(opened.map(\.agentID) == ["root", "a", "b"])
        #expect(opened.map(\.isFolded) == [false, true, false])
        #expect(opened.map(\.rollup) == [.failed, .failed, nil])

        // An agent whose detail is open keeps every subtree above it open.
        let pinned = outline.rows(under: "root", pinnedOpen: ["a1"])
        #expect(pinned.map(\.agentID) == ["root", "a", "a1", "b"])
        // The user's choice wins over both.
        #expect(outline.rows(under: "root", foldOverrides: ["root": true], pinnedOpen: ["a1"])
            .map(\.agentID) == ["root"])

        // A running grandchild keeps a settled root open, and folding it by hand shows why.
        let live = AgentOutline(nodes: nodes + [OutlineNode(id: "b1", parentID: "b", status: .running)])
        #expect(live.rows(under: "root").map(\.agentID) == ["root", "a", "b", "b1"])
        let liveFolded = live.rows(under: "root", foldOverrides: ["root": true])
        #expect(liveFolded.map(\.rollup) == [.failed])
        #expect(AgentOutline(nodes: [
            OutlineNode(id: "root", parentID: nil, status: .completed),
            OutlineNode(id: "kid", parentID: "root", status: .running),
        ]).rows(under: "root", foldOverrides: ["root": true]).map(\.rollup) == [.running])

        // A failure outranks running work in the roll-up, but the subtree is still active.
        #expect(live.isSubtreeActive("root"))
        #expect(live.isSubtreeActive("b"))
        #expect(!live.isSubtreeActive("a"))
        #expect(!outline.isSubtreeActive("root"))
        #expect(!outline.isSubtreeActive("missing"))
    }

    @Test
    func activityMergeKeepsAFinishedRootActiveWhileItsSubtreeRuns() {
        let agents = [
            InspectorAgentItem(id: "done", role: "Old", status: .completed, sequence: 1, turnIndex: 1),
            InspectorAgentItem(id: "parent", role: "Parent", status: .completed, sequence: 2, turnIndex: 1),
        ]
        let merged = ActivityEntry.merged(agents: agents, commands: [], activeSubtreeAgentIDs: ["parent"])
        #expect(merged.map(\.id) == ["agent:parent", "agent:done"])
        #expect(merged.map(\.isActive) == [true, false])
    }

    @Test
    func outlineSurvivesCyclesAndDuplicateIDs() {
        let outline = AgentOutline(nodes: [
            OutlineNode(id: "root", parentID: nil, status: .running),
            OutlineNode(id: "x", parentID: "y", status: .running),
            OutlineNode(id: "y", parentID: "x", status: .running),
            OutlineNode(id: "kid", parentID: "root", status: .running),
            OutlineNode(id: "kid", parentID: "root", status: .running),
        ])
        #expect(outline.rows(under: "root").map(\.agentID) == ["root", "kid"])
        #expect(outline.rows(under: "x").map(\.agentID) == ["x", "y"])
    }

    @Test
    func railsCapIndentAndKeepTheNearestAncestors() {
        let shallow = ActivityRails(
            row: .init(agentID: "a", depth: 2, isLastSibling: false, ancestorRails: [true],
                       descendantCount: 0, isFolded: false, rollup: nil),
            elbowY: 14, hasChildStub: false)
        #expect(shallow.passThrough == [true])
        #expect(shallow.hasElbow && shallow.continuesBelow)
        #expect(shallow.width == 2 * ActivityRails.indent)

        let root = ActivityRails(
            row: .init(agentID: "r", depth: 0, isLastSibling: true, ancestorRails: [],
                       descendantCount: 2, isFolded: false, rollup: .running),
            elbowY: 14, hasChildStub: true)
        #expect(!root.hasElbow && root.width == 0 && root.hasChildStub)

        let deep = ActivityRails(
            row: .init(agentID: "d", depth: 6, isLastSibling: true,
                       ancestorRails: [true, false, false, true, false],
                       descendantCount: 0, isFolded: false, rollup: nil),
            elbowY: 14, hasChildStub: false)
        #expect(deep.levels == ActivityRails.maxIndentLevels)
        // Columns keep the outermost ancestors, so they line up with the rows above.
        #expect(deep.passThrough == [true, false, false])
        // A capped-away ancestor has a later sibling on the shared last rail.
        #expect(deep.continuesBelow)

        // At the cap a row's sub-agents sit under it on the same rail, not on a stub.
        let capped = ActivityRails(
            row: .init(agentID: "c", depth: 4, isLastSibling: true, ancestorRails: [false, false, false],
                       descendantCount: 1, isFolded: false, rollup: .running),
            elbowY: 14, hasChildStub: true)
        #expect(!capped.hasChildStub && capped.continuesBelow)
        let lastCapped = ActivityRails(
            row: .init(agentID: "e", depth: 5, isLastSibling: true, ancestorRails: [false, false, false, false],
                       descendantCount: 0, isFolded: false, rollup: nil),
            elbowY: 14, hasChildStub: false)
        #expect(lastCapped.passThrough == [false, false, false] && !lastCapped.continuesBelow)
    }

    @Test
    func subtreeChipSummaryNamesTheHiddenState() {
        #expect(AgentSubtreeChip.summary(count: 1, isFolded: false, rollup: .settled) == "1 sub-agent")
        #expect(AgentSubtreeChip.summary(count: 3, isFolded: true, rollup: .waiting)
            == "3 sub-agents, waiting on an answer (hidden)")
        #expect(AgentSubtreeChip.summary(count: 2, isFolded: true, rollup: .failed)
            == "2 sub-agents, with a failure (hidden)")
    }

    @Test @MainActor
    func activityTracksMCPAndOtherToolsWithAllowlistAndServerFiltering() {
        let store = InspectorCommandsStore()
        let t0 = Date(timeIntervalSince1970: 9_000)

        // Internal pcode bridge, workspace reads, and job-control helpers stay out of Activity.
        for excluded in [
            ("e1", "read_file", "", ""),
            ("e2", "mcp_pcode_list_hosts", "", ""),
            ("e3", "mcp_pcode_read_tool_result", "", ""),
            ("e4", "mcp_pcode_manage_worker", "", ""),
            ("e5", "schedule", "", ""),
            ("e6", "job_output", "pytest", ""),
            ("e7", "stop_job", "pytest", ""),
            ("e8", "check_command", "", ""),
        ] {
            store.apply(
                .toolStarted(
                    callID: excluded.0, parentCallID: "", name: excluded.1,
                    detail: "", command: excluded.2, purpose: "",
                    arguments: "{\"x\":1}", toolKind: excluded.3
                ),
                now: t0
            )
        }
        #expect(store.commands.isEmpty)

        // Shell command
        store.apply(
            .toolStarted(
                callID: "sh1", parentCallID: "", name: "shell", detail: "pytest",
                command: "pytest", purpose: "", toolKind: "shell"
            ),
            now: t0
        )
        store.apply(
            .toolSummary(
                callID: "sh1", parentCallID: "", name: "shell", detail: "pytest",
                command: "pytest", failed: false, elapsedSeconds: 0.4, error: "",
                result: "ok", isBackgroundJob: false, exitCode: 0, toolKind: "shell"
            ),
            now: t0.addingTimeInterval(0.4)
        )

        // Direct MCP via Antigravity double-prefix (legacy fallback without explicit toolKind too)
        store.apply(
            .toolStarted(
                callID: "mcp1", parentCallID: "", name: "mcp_pcode_mcp_github_get_issue",
                detail: "", command: "", purpose: "",
                arguments: #"{"issue_number":42,"repo":"pcode"}"#
            ),
            now: t0.addingTimeInterval(1)
        )
        store.apply(
            .toolSummary(
                callID: "mcp1", parentCallID: "", name: "mcp_pcode_mcp_github_get_issue",
                detail: "", command: "", failed: false, elapsedSeconds: 0.3, error: "",
                // Output containing a CI exit-code string must NOT mark an MCP call exitedNonZero.
                result: "CI failed [exit code: 1]", isBackgroundJob: false, exitCode: 1
            ),
            now: t0.addingTimeInterval(1.3)
        )

        // Proxied MCP call (`mcp_call`) on a second server
        store.apply(
            .toolStarted(
                callID: "mcp2", parentCallID: "", name: "mcp_pcode_mcp_call",
                detail: "linear/list_issues", command: "", purpose: "",
                arguments: #"{"server":"linear","tool":"list_issues","arguments":{"team":"ENG"}}"#,
                toolKind: "mcp", mcpServer: "linear", mcpTool: "list_issues"
            ),
            now: t0.addingTimeInterval(2)
        )
        store.apply(
            .toolSummary(
                callID: "mcp2", parentCallID: "", name: "mcp_pcode_mcp_call",
                detail: "linear/list_issues", command: "", failed: false, elapsedSeconds: 0.2,
                error: "", result: "3 issues", isBackgroundJob: false,
                toolKind: "mcp", mcpServer: "linear", mcpTool: "list_issues"
            ),
            now: t0.addingTimeInterval(2.2)
        )

        // Explicit `tool_kind: "other"` (e.g. user extension)
        store.apply(
            .toolStarted(
                callID: "ext1", parentCallID: "", name: "deploy_preview",
                detail: "staging", command: "", purpose: "",
                arguments: #"{"env":"staging"}"#, toolKind: "other"
            ),
            now: t0.addingTimeInterval(3)
        )

        #expect(store.commands.count == 4)
        #expect(store.availableToolKinds(includeWorkerCommands: false) == [.shell, .mcp, .other])
        #expect(store.availableMCPServers(includeWorkerCommands: false).map(\.server) == ["github", "linear"])

        let githubItem = store.command(for: "mcp1")!
        #expect(githubItem.toolKind == .mcp)
        #expect(githubItem.mcpServer == "github")
        #expect(githubItem.mcpTool == "get_issue")
        #expect(githubItem.displayTitle == "github / get_issue")
        #expect(githubItem.status == .succeeded)
        #expect(githubItem.exitCode == nil)

        let linearItem = store.command(for: "mcp2")!
        #expect(linearItem.displayTitle == "linear / list_issues")
        #expect(linearItem.displaySubtitle == nil)
        #expect(
            InspectorCommandsStore.formattedArguments(
                linearItem.arguments, unwrapMCPCall: linearItem.isMCPProxyCall
            ) == "{\n  \"team\" : \"ENG\"\n}"
        )

        // Filtering in Tools view vs unfiltered All view
        let mcpOnly = ActivityEntry.merged(
            agents: [], commands: store.commands, filter: .commands, toolFilter: .kind(.mcp)
        )
        #expect(Set(mcpOnly.map(\.itemID)) == Set(["mcp1", "mcp2"]))

        let githubOnly = ActivityEntry.merged(
            agents: [], commands: store.commands, filter: .commands, toolFilter: .mcpServer("github")
        )
        #expect(githubOnly.map(\.itemID) == ["mcp1"])

        let allEntries = ActivityEntry.merged(
            agents: [], commands: store.commands, filter: .all, toolFilter: .kind(.mcp)
        )
        #expect(allEntries.count == 4)
    }

    @Test
    func hostEventDecoderDecodesToolMetadataAndAllowlistsArguments() {
        let mcpEvent = HostEventDecoder.decodeRuntimeEvent(
            kind: "ToolStarted",
            fields: [
                "call_id": "m1",
                "name": "mcp_github_get_issue",
                "tool_kind": "mcp",
                "mcp_server": "github",
                "mcp_tool": "get_issue",
                "arguments": #"{"number":7}"#,
            ]
        )
        guard case .toolStarted(
            let callID, _, _, _, _, _, let args, _, _, _, _, let kind, let server, let tool
        )? = mcpEvent else {
            Issue.record("Expected toolStarted event")
            return
        }
        #expect(callID == "m1")
        #expect(kind == "mcp")
        #expect(server == "github")
        #expect(tool == "get_issue")
        #expect(args == #"{"number":7}"#)

        let internalEvent = HostEventDecoder.decodeRuntimeEvent(
            kind: "ToolStarted",
            fields: [
                "call_id": "i1",
                "name": "mcp_pcode_list_hosts",
                "arguments": #"{"state":"all"}"#,
            ]
        )
        guard case .toolStarted(_, _, _, _, _, _, let internalArgs, _, _, _, _, _, _, _)? = internalEvent else {
            Issue.record("Expected internal toolStarted event")
            return
        }
        #expect(internalArgs.isEmpty)

        // `mcp_call` without optional `arguments` key does not leak the proxy wrapper.
        #expect(
            InspectorCommandsStore.formattedArguments(
                #"{"server":"github","tool":"list_repos","toolSummary":"List repos"}"#,
                unwrapMCPCall: true
            ).isEmpty
        )

        // Legacy `read_resource` keeps external server arguments and drops internal `pcode`.
        let extResEvent = HostEventDecoder.decodeRuntimeEvent(
            kind: "ToolStarted",
            fields: [
                "call_id": "r1",
                "name": "read_resource",
                "arguments": #"{"ServerName":"github","Uri":"repo://a"}"#,
            ]
        )
        guard case .toolStarted(_, _, _, _, _, _, let extResArgs, _, _, _, _, _, _, _)? = extResEvent else {
            Issue.record("Expected external resource toolStarted")
            return
        }
        #expect(!extResArgs.isEmpty)

        let pcodeResEvent = HostEventDecoder.decodeRuntimeEvent(
            kind: "ToolStarted",
            fields: [
                "call_id": "r2",
                "name": "list_resources",
                "arguments": #"{"ServerName":"pcode"}"#,
            ]
        )
        guard case .toolStarted(_, _, _, _, _, _, let pcodeResArgs, _, _, _, _, _, _, _)? = pcodeResEvent else {
            Issue.record("Expected pcode resource toolStarted")
            return
        }
        #expect(pcodeResArgs.isEmpty)
    }

    @Test @MainActor
    func openAgentAndOpenCommandClearOppositeFocusAndReducerPreservesToolKind() {
        let state = InspectorState()
        state.openCommand(callID: "cmd-1")
        #expect(state.focusedCommandID == "cmd-1")
        #expect(state.focusedAgentID == nil)

        state.openAgent(callID: "ag-1")
        #expect(state.focusedAgentID == "ag-1")
        #expect(state.focusedCommandID == nil)

        state.openCommand(callID: "cmd-2")
        #expect(state.focusedCommandID == "cmd-2")
        #expect(state.focusedAgentID == nil)

        // Transcript reducer preserves `toolKind` when settling interrupted extension tools
        // and does not infer `exitCode` from MCP tool output.
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let doc = TranscriptDocumentView(typography: Typography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.cardHolds.minimumLiveCardSeconds = 0
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "test", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(
            .toolStarted(
                callID: "ext-1", parentCallID: "", name: "deploy_preview",
                detail: "staging", command: "", purpose: "", toolKind: "other"
            ),
            reveal: false
        )
        reducer.apply(
            .toolStarted(
                callID: "mcp-1", parentCallID: "", name: "mcp_github_get_issue",
                detail: "", command: "", purpose: "", toolKind: "mcp",
                mcpServer: "github", mcpTool: "get_issue"
            ),
            reveal: false
        )
        reducer.apply(
            .toolSummary(
                callID: "mcp-1", parentCallID: "", name: "mcp_github_get_issue",
                detail: "", command: "", failed: false, elapsedSeconds: 0.2, error: "",
                result: "Command exited with code 1.", isBackgroundJob: false,
                toolKind: "mcp", mcpServer: "github", mcpTool: "get_issue"
            ),
            reveal: false
        )
        reducer.apply(.turnEnded(status: .cancelled), reveal: false)

        var extCall: PeekToolCall?
        var mcpCall: PeekToolCall?
        for item in doc.items {
            if case .tool(let call, _) = item.payload {
                if item.id == "call-ext-1" { extCall = call }
                if item.id == "call-mcp-1" { mcpCall = call }
            }
        }
        #expect(extCall?.toolKind == "other")
        #expect(extCall?.isRunning == false)
        #expect(mcpCall?.exitCode == nil)
        #expect(mcpCall?.exitedNonZero == false)
    }

    @Test @MainActor
    func inspectorOverlayReservesComposerAndShellBottomInsetOnlyInOverlayMode() {
        // Narrow detail pane uses overlay mode; wide pane uses split mode.
        #expect(InspectorState.shouldUseOverlay(containerWidth: InspectorState.splitMinContainerWidth - 1))
        #expect(!InspectorState.shouldUseOverlay(containerWidth: InspectorState.splitMinContainerWidth))

        // Native pane tray height plus open bottom shell drawer + 1pt handle stays below the overlay,
        // clamped so the overlay keeps `minOverlayHeight`.
        let containerHeight: CGFloat = 680
        let trayHeight: CGFloat = 156
        let shellHeight = ShellDrawerLayout.clampedHeight(
            requested: 200,
            totalHeight: containerHeight,
            minShell: ShellDrawerLayout.minShell,
            minSession: ShellDrawerLayout.minSession
        )
        let combinedTrayAndShell = trayHeight + shellHeight + 1
        let insetWithShell = InspectorSplit<EmptyView>.overlayBottomInset(
            trayHeight: combinedTrayAndShell,
            containerHeight: containerHeight
        )
        #expect(insetWithShell == combinedTrayAndShell)
        #expect(containerHeight - insetWithShell >= InspectorSplit<EmptyView>.minOverlayHeight)

        // When a trust banner + tall composer + shell exceeds available margin, clamping keeps the
        // overlay readable at `minOverlayHeight`.
        let tightContainerHeight: CGFloat = 460
        let insetOnShortWindow = InspectorSplit<EmptyView>.overlayBottomInset(
            trayHeight: combinedTrayAndShell,
            containerHeight: tightContainerHeight
        )
        #expect(insetOnShortWindow == tightContainerHeight - InspectorSplit<EmptyView>.minOverlayHeight)

        // Terminal panes report default preference value 0, leaving their overlay full-height.
        #expect(
            InspectorSplit<EmptyView>.overlayBottomInset(
                trayHeight: InspectorOverlayBottomInsetKey.defaultValue,
                containerHeight: containerHeight
            ) == 0
        )
    }
}
