import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct ConversationTreeTests {
    private static func jsonl(_ records: [[String: Any]]) -> Data {
        var out = Data()
        for record in records {
            if let data = try? JSONSerialization.data(withJSONObject: record) {
                out.append(data)
                out.append(0x0A)
            }
        }
        return out
    }

    @Test func parsesLinearJournalWithToolsAndEdits() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Hello world"],
            ["kind": "ToolStarted", "run_id": "t1", "call_id": "c1", "name": "read_file"],
            ["kind": "ToolStarted", "run_id": "t1", "call_id": "c2", "parent_call_id": "c1", "name": "nested"],
            ["kind": "EditCompleted", "run_id": "t1", "call_id": "e1", "path": "a.swift"],
            ["kind": "Message", "run_id": "t1", "markdown": "Done editing."],
            ["kind": "turn_completed", "run_id": "t1"],
            ["kind": "turn_started", "run_id": "t2", "parent_id": "t1", "prompt": "Second question"],
            ["kind": "Message", "run_id": "t2", "markdown": "Second answer."],
            ["kind": "turn_completed", "run_id": "t2"],
        ])

        let tree = ConversationTree.parse(journalData: data)
        #expect(tree.turnCount == 2)
        #expect(tree.activeID == "t2")
        #expect(tree.activePath() == ["t1", "t2"])
        #expect(!tree.hasBranches)
        #expect(tree.branchTipCount == 1)

        let t1 = tree.nodesByID["t1"]
        #expect(t1?.toolCount == 1)
        #expect(t1?.editCount == 1)
        #expect(t1?.status == .completed)
        #expect(t1?.response == "Done editing.")

        let rows = tree.flattenedRows()
        #expect(rows.count == 2)
        #expect(rows[0].turnNumber == 1)
        #expect(rows[0].indentLevel == 0)
        #expect(rows[0].isOnActivePath)
        #expect(!rows[0].isActiveHead)
        #expect(rows[1].turnNumber == 2)
        #expect(rows[1].isActiveHead)
    }

    @Test func parsesBranchesTreeSelectedAsidesAndCompaction() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Root prompt"],
            ["kind": "Message", "run_id": "t1", "markdown": "Root reply"],
            ["kind": "turn_completed", "run_id": "t1"],
            // Branch A
            ["kind": "turn_started", "run_id": "t2a", "parent_id": "t1", "prompt": "Branch A step 1"],
            ["kind": "turn_completed", "run_id": "t2a"],
            ["kind": "turn_started", "run_id": "t3a", "parent_id": "t2a", "prompt": "Branch A step 2"],
            ["kind": "turn_completed", "run_id": "t3a"],
            // /btw aside off t1 (must not advance activeID)
            ["kind": "turn_started", "run_id": "s1", "parent_id": "t1", "prompt": "Quick side?", "side": ["thread": "x"]],
            ["kind": "Message", "run_id": "s1", "markdown": "Side answer"],
            ["kind": "turn_completed", "run_id": "s1"],
            // Fork Branch B from t1
            ["kind": "tree_selected", "node_id": "t1"],
            ["kind": "turn_started", "run_id": "t2b", "parent_id": "t1", "prompt": "Branch B step 1"],
            ["kind": "turn_completed", "run_id": "t2b"],
            // Compaction on Branch B
            ["kind": "compaction_checkpoint", "node_id": "cmp1", "parent_id": "t2b", "focus": "keep auth", "before": 50000, "after": 8000],
        ])

        let tree = ConversationTree.parse(journalData: data)
        #expect(tree.activeID == "cmp1")
        #expect(tree.activePath() == ["t1", "t2b", "cmp1"])
        #expect(tree.hasBranches)
        #expect(tree.branchTipCount == 3)
        #expect(tree.nodesByID["s1"]?.kind == .aside)
        #expect(tree.nodesByID["cmp1"]?.kind == .compaction)
        #expect(tree.nodesByID["cmp1"]?.response.contains("50000") == true)

        // Full rows include all 6 nodes, with inactive branch root collapsible.
        let allRows = tree.flattenedRows()
        #expect(allRows.count == 6)
        let row2a = allRows.first { $0.id == "t2a" }
        #expect(row2a?.isOnActivePath == false)
        #expect(row2a?.isCollapsibleBranchRoot == true)
        #expect(row2a?.isForkChild == true)

        // Collapsing t2a hides t3a.
        let collapsedRows = tree.flattenedRows(collapsedBranchRoots: ["t2a"])
        #expect(collapsedRows.count == 5)
        #expect(collapsedRows.first { $0.id == "t2a" }?.collapsedDescendantCount == 1)

        // Active-only filter leaves only the active path.
        let activeOnly = tree.flattenedRows(activeBranchOnly: true)
        #expect(activeOnly.map(\.id) == ["t1", "t2b", "cmp1"])

        // Hiding asides & compactions filters them out.
        let filtered = tree.flattenedRows(includeAsides: false, includeCompactions: false)
        #expect(!filtered.contains { $0.id == "s1" || $0.id == "cmp1" })

        // Search query matches prompt or response text.
        let searched = tree.flattenedRows(searchQuery: "side answer")
        #expect(searched.map(\.id) == ["s1"])
    }

    @Test func treeSelectedNullSelectsConversationStart() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "First"],
            ["kind": "turn_completed", "run_id": "t1"],
            ["kind": "tree_selected", "node_id": NSNull()],
        ])
        let tree = ConversationTree.parse(journalData: data)
        #expect(tree.activeID == nil)
        #expect(tree.activePath().isEmpty)
    }

    @Test @MainActor func liveTreeStoreTracksStreamingTurnAndBusyState() {
        let store = ConversationTreeStore()
        store.apply(.sessionState(HostSessionDelta(busy: true)))
        #expect(store.isBusy)

        store.apply(.turnStarted(prompt: "Live prompt", isSide: false, runID: "live-1"))
        #expect(store.tree.turnCount == 1)
        #expect(store.tree.activeID == "live-1")
        #expect(store.tree.nodesByID["live-1"]?.status == .running)

        store.apply(.toolStarted(callID: "c1", parentCallID: "", name: "shell", detail: "", command: "ls", purpose: ""))
        store.apply(.message(markdown: "All done"))
        store.apply(.turnEnded(status: .complete))
        store.apply(.sessionState(HostSessionDelta(busy: false)))

        #expect(!store.isBusy)
        #expect(store.tree.nodesByID["live-1"]?.status == .completed)
        #expect(store.tree.nodesByID["live-1"]?.toolCount == 1)
        #expect(store.tree.nodesByID["live-1"]?.response == "All done")
    }

    @Test @MainActor func streamingUpdatesOnlyPublishChangesOfVisibleTurn() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scroll = TranscriptScrollView(typography: .shared, theme: theme)
        defer { withExtendedLifetime(scroll) {} }
        scroll.frame = NSRect(x: 0, y: 0, width: 640, height: 500)
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.showThinking = true
        var observed: [String?] = []
        doc.onVisibleTurnChanged = { observed.append($0) }
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.loadHistory([.turnStarted(prompt: "Hello", isSide: false, runID: "first")])
        #expect(doc.currentVisibleTurnID() == "first")
        observed.removeAll()
        for _ in 0..<10 { reducer.apply(.thinkingDelta("word "), reveal: true) }
        #expect(observed.isEmpty)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        reducer.apply(.turnStarted(prompt: "Next", isSide: false, runID: "next"), reveal: false)
        #expect(observed.last == "next")
    }

    @Test @MainActor func showingActivityPublishesOnlyTheLatestTurnAfterLayout() async throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: nil)
        let controller = LiveTranscriptController(retryInterval: 60)
        defer { controller.detach() }
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let host = NSHostingView(rootView: LiveTranscriptRepresentable(
            sessionID: nil, theme: theme, typography: .shared, controller: controller, nativePane: pane))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.layoutIfNeeded()
        func drainMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        await drainMainQueue() // The representable attaches asynchronously.
        let view = try #require(pane.shownTranscript)
        let doc = view.transcriptDocumentView
        doc.showThinking = true
        view.paneActivityProvider = { .init(isActive: true, isOnScreen: true, isCovered: false) }
        view.refreshPaneActiveState()
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.loadHistory([
            .turnStarted(prompt: "First", isSide: false, runID: "first"),
            .message(markdown: "Short answer"), .turnEnded(status: .complete),
        ])
        // A live turn dwells on return. A turn replayed as history would snap to bottom.
        reducer.apply(.turnStarted(prompt: "Second", isSide: false, runID: "second"), reveal: true)
        reducer.apply(.thinkingDelta("Start"), reveal: true)
        await drainMainQueue()
        #expect(pane.treeStore.visibleTurnID == "second")
        view.isContentVisible = false
        view.refreshPaneActiveState()
        reducer.apply(.thinkingDelta(String(repeating: "\nMore", count: 40)), reveal: true)
        view.isContentVisible = true
        view.refreshPaneActiveState()
        #expect(doc.following.mode == .resumingDwell)
        #expect(doc.currentVisibleTurnID() == "first")
        #expect(pane.treeStore.visibleTurnID == "second")
        await drainMainQueue()
        #expect(pane.treeStore.visibleTurnID == "first")
        #expect(doc.scrollToTurn("second"))
        pane.transcriptScrollView = nil
        window.contentView = nil
        await drainMainQueue()
        #expect(pane.treeStore.visibleTurnID == "first")

        // A parked transcript returns with the same rows and scroll position. The
        // notification dropped on detach must be delivered even without a new scroll.
        doc.releaseCachesForParking()
        #expect(doc.isParkedUnmounted)
        pane.transcriptScrollView = view
        window.contentView = host
        window.layoutIfNeeded()
        #expect(!doc.isParkedUnmounted)
        #expect(doc.currentVisibleTurnID() == "second")
        await drainMainQueue()
        #expect(pane.treeStore.visibleTurnID == "second")
    }

    @Test @MainActor func transcriptScrollToTurnAndVisibleTurnSpy() {
        let typography = Typography.shared
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: typography, theme: theme)
        scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        var observed: [String?] = []
        doc.onVisibleTurnChanged = { observed.append($0) }

        doc.reloadHistory {
            for i in 1...6 {
                doc.beginStreamingTurn(prompt: "Prompt \(i)", isSide: false, turnID: "turn-\(i)", forcePin: false, reveal: false)
                doc.beginStreamingMessage(id: "m-\(i)")
                doc.appendStreamingDelta(String(repeating: "Line of response text for turn \(i).\n\n", count: 8), reveal: false)
                doc.finishStreamingMessage(reveal: false)
            }
        }

        #expect(doc.scrollToTurn("turn-2"))
        #expect(doc.currentVisibleTurnID() == "turn-2")
        #expect(observed.last == "turn-2")

        #expect(doc.scrollToTurn("turn-5"))
        #expect(doc.currentVisibleTurnID() == "turn-5")
        #expect(!doc.scrollToTurn("nonexistent"))

        #expect(doc.scrollToTurn("turn-2", offset: 24))
        guard case .turn(let id, let offset) = doc.navigationPosition() else {
            Issue.record("Expected a turn-relative navigation anchor")
            return
        }
        #expect(id == "turn-2")
        #expect(abs(offset - 24) < 1)
        #expect(doc.scrollToTurn("turn-5"))
        #expect(doc.scrollToTurn(id, offset: offset))
        #expect(doc.currentVisibleTurnID() == id)
    }

    @Test func hidingCompactionPreservesSubsequentTurns() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Before compaction"],
            ["kind": "turn_completed", "run_id": "t1"],
            ["kind": "compaction_checkpoint", "node_id": "cmp1", "parent_id": "t1", "focus": "", "before": 40000, "after": 6000],
            ["kind": "turn_started", "run_id": "t2", "parent_id": "cmp1", "prompt": "After compaction"],
            ["kind": "turn_completed", "run_id": "t2"],
        ])
        let tree = ConversationTree.parse(journalData: data)
        #expect(tree.activePath() == ["t1", "cmp1", "t2"])

        let withoutCompactions = tree.flattenedRows(includeCompactions: false)
        #expect(withoutCompactions.map(\.id) == ["t1", "t2"])
        #expect(withoutCompactions.last?.isActiveHead == true)
    }

    @Test @MainActor func reconcilePromptTurnIDsBackfillsLivePrompts() {
        let typography = Typography.shared
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: typography, theme: theme)
        scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        doc.beginStreamingTurn(prompt: "Turn 1", isSide: false, turnID: nil, forcePin: false, reveal: false)
        doc.beginStreamingTurn(prompt: "Turn 2", isSide: false, turnID: nil, forcePin: false, reveal: false)
        #expect(!doc.scrollToTurn("uuid-2"))

        doc.reconcilePromptTurnIDs(["uuid-1", "uuid-2"])
        #expect(doc.scrollToTurn("uuid-2"))
        #expect(doc.currentVisibleTurnID() == "uuid-2")
    }

    @Test func activeSpineStaysOnLaneZeroAndBranchesPeelOffWithContinuousTones() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Root"],
            ["kind": "turn_completed", "run_id": "t1"],
            // Inactive branch off t1 (2 turns)
            ["kind": "turn_started", "run_id": "t2a", "parent_id": "t1", "prompt": "Alt 1"],
            ["kind": "turn_completed", "run_id": "t2a"],
            ["kind": "turn_started", "run_id": "t3a", "parent_id": "t2a", "prompt": "Alt 2"],
            ["kind": "turn_completed", "run_id": "t3a"],
            // /btw off t1
            ["kind": "turn_started", "run_id": "s1", "parent_id": "t1", "prompt": "Aside?", "side": ["thread": "a"]],
            ["kind": "turn_completed", "run_id": "s1"],
            // Active branch off t1
            ["kind": "tree_selected", "node_id": "t1"],
            ["kind": "turn_started", "run_id": "t2b", "parent_id": "t1", "prompt": "Main 2"],
            ["kind": "turn_completed", "run_id": "t2b"],
            ["kind": "turn_started", "run_id": "t3b", "parent_id": "t2b", "prompt": "Main 3"],
            ["kind": "turn_completed", "run_id": "t3b"],
        ])

        let tree = ConversationTree.parse(journalData: data)
        let rows = tree.flattenedRows()
        #expect(rows.map(\.id) == ["t1", "t2a", "t3a", "s1", "t2b", "t3b"])

        // Active spine stays at lane 0 throughout.
        #expect(rows[0].indentLevel == 0)
        #expect(rows[0].outgoingLaneTone == .active)
        #expect(rows[0].visibleChildCount == 3)

        // Inactive branch root peels off lane 0 -> lane 1, while active trunk passes through lane 0.
        #expect(rows[1].id == "t2a")
        #expect(rows[1].indentLevel == 1)
        #expect(rows[1].parentTurnNumber == 1)
        #expect(rows[1].incomingLaneTone == nil)
        #expect(rows[1].outgoingLaneTone == .inactive)
        #expect(rows[1].railColumns == [.branch(trunkAbove: .active, trunkBelow: .active, arm: .inactive)])

        // Linear child on inactive branch stays on lane 1 with continuous gray vertical + active lane 0 pass-through.
        #expect(rows[2].id == "t3a")
        #expect(rows[2].indentLevel == 1)
        #expect(rows[2].incomingLaneTone == .inactive)
        #expect(rows[2].outgoingLaneTone == nil)
        #expect(rows[2].railColumns == [.vertical(tone: .active)])

        // /btw aside peels off lane 0 with purple arm, active trunk still passes through lane 0.
        #expect(rows[3].id == "s1")
        #expect(rows[3].indentLevel == 1)
        #expect(rows[3].railColumns == [.branch(trunkAbove: .active, trunkBelow: .active, arm: .aside)])

        // Active continuation stays on lane 0 with unbroken active vertical.
        #expect(rows[4].id == "t2b")
        #expect(rows[4].indentLevel == 0)
        #expect(rows[4].incomingLaneTone == .active)
        #expect(rows[4].outgoingLaneTone == .active)
        #expect(rows[4].railColumns.isEmpty)

        // Active HEAD terminates lane 0 cleanly.
        #expect(rows[5].id == "t3b")
        #expect(rows[5].indentLevel == 0)
        #expect(rows[5].incomingLaneTone == .active)
        #expect(rows[5].outgoingLaneTone == nil)
    }

    @Test func headWithOnlyInactiveChildrenPeelsAllChildrenOffInInactiveTone() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Root"],
            ["kind": "turn_completed", "run_id": "t1"],
            ["kind": "turn_started", "run_id": "t2a", "parent_id": "t1", "prompt": "Branch A"],
            ["kind": "turn_completed", "run_id": "t2a"],
            ["kind": "tree_selected", "node_id": "t1"],
            ["kind": "turn_started", "run_id": "t2b", "parent_id": "t1", "prompt": "Branch B"],
            ["kind": "turn_completed", "run_id": "t2b"],
            ["kind": "tree_selected", "node_id": "t1"],
        ])

        let tree = ConversationTree.parse(journalData: data)
        let rows = tree.flattenedRows()
        #expect(rows.map(\.id) == ["t1", "t2a", "t2b"])
        #expect(rows[0].isActiveHead)
        #expect(rows[0].outgoingLaneTone == .inactive)
        #expect(rows[1].indentLevel == 1)
        #expect(rows[1].railColumns == [.branch(trunkAbove: .inactive, trunkBelow: .inactive, arm: .inactive)])
        #expect(rows[2].indentLevel == 1)
        #expect(rows[2].railColumns == [.branch(trunkAbove: .inactive, trunkBelow: nil, arm: .inactive)])
    }

    @Test func nestedForksMultipleRootsToneTransitionsAndSearchFlattening() {
        let data = Self.jsonl([
            // Inactive root 1 with nested fork
            ["kind": "turn_started", "run_id": "r1", "parent_id": NSNull(), "prompt": "Old root"],
            ["kind": "turn_completed", "run_id": "r1"],
            ["kind": "turn_started", "run_id": "r1a", "parent_id": "r1", "prompt": "Sub branch A"],
            ["kind": "turn_completed", "run_id": "r1a"],
            ["kind": "tree_selected", "node_id": "r1"],
            ["kind": "turn_started", "run_id": "r1b", "parent_id": "r1", "prompt": "Sub branch B"],
            ["kind": "turn_completed", "run_id": "r1b"],
            // Active root 2 with compaction and a fork off compaction
            ["kind": "tree_selected", "node_id": NSNull()],
            ["kind": "turn_started", "run_id": "r2", "parent_id": NSNull(), "prompt": "Active root"],
            ["kind": "turn_completed", "run_id": "r2"],
            ["kind": "compaction_checkpoint", "node_id": "c1", "parent_id": "r2", "focus": "ctx", "before": 20000, "after": 4000],
            ["kind": "turn_started", "run_id": "after_c_inactive", "parent_id": "c1", "prompt": "Fork off compaction"],
            ["kind": "turn_completed", "run_id": "after_c_inactive"],
            ["kind": "tree_selected", "node_id": "c1"],
            ["kind": "turn_started", "run_id": "s_on_c", "parent_id": "c1", "prompt": "Aside on compaction", "side": ["thread": "t"]],
            ["kind": "turn_completed", "run_id": "s_on_c"],
        ])

        let tree = ConversationTree.parse(journalData: data)
        let rows = tree.flattenedRows()
        #expect(rows.map(\.id) == ["r1", "r1a", "r1b", "r2", "c1", "after_c_inactive", "s_on_c"])

        // Inactive root peels off Conversation start (parentTurnNumber == nil, parentKind == nil).
        #expect(rows[0].indentLevel == 1)
        #expect(rows[0].parentTurnNumber == nil)
        #expect(rows[0].parentKind == nil)
        #expect(rows[0].railColumns == [.branch(trunkAbove: .active, trunkBelow: .active, arm: .inactive)])

        // Nested fork inside inactive root peels to lane 2.
        #expect(rows[1].id == "r1a")
        #expect(rows[1].indentLevel == 2)
        #expect(rows[1].parentTurnNumber == 1)
        #expect(rows[1].parentKind == .turn)
        #expect(rows[1].railColumns == [
            .vertical(tone: .active),
            .branch(trunkAbove: .inactive, trunkBelow: .inactive, arm: .inactive),
        ])

        // Second child continues in-lane on lane 1.
        #expect(rows[2].id == "r1b")
        #expect(rows[2].indentLevel == 1)
        #expect(rows[2].incomingLaneTone == .inactive)
        #expect(rows[2].railColumns == [.vertical(tone: .active)])

        // Fork off compaction records parentKind == .compaction and transitions trunk from inactive -> aside.
        let forkOffCompaction = rows.first { $0.id == "after_c_inactive" }
        #expect(forkOffCompaction?.parentKind == .compaction)
        #expect(forkOffCompaction?.railColumns == [.branch(trunkAbove: .inactive, trunkBelow: .aside, arm: .inactive)])

        let asideOnCompaction = rows.first { $0.id == "s_on_c" }
        #expect(asideOnCompaction?.railColumns == [.branch(trunkAbove: .aside, trunkBelow: nil, arm: .aside)])

        // Collapsing r1 hides descendants but keeps active lane-0 trunkBelow intact.
        let collapsed = tree.flattenedRows(collapsedBranchRoots: ["r1"])
        #expect(collapsed.first?.id == "r1")
        #expect(collapsed.first?.outgoingLaneTone == nil)
        #expect(collapsed.first?.railColumns == [.branch(trunkAbove: .active, trunkBelow: .active, arm: .inactive)])

        // Search flattens rails and finds matches even inside collapsed branches.
        let searched = tree.flattenedRows(collapsedBranchRoots: ["r1"], searchQuery: "Sub branch A")
        #expect(searched.count == 1)
        #expect(searched[0].id == "r1a")
        #expect(searched[0].indentLevel == 0)
        #expect(searched[0].railColumns.isEmpty)
        #expect(searched[0].incomingLaneTone == nil)
        #expect(searched[0].outgoingLaneTone == nil)
    }

    @Test func siblingInfoTracksMainBranchesSkipsAsidesAndTargetsBranchTips() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Root"],
            ["kind": "turn_completed", "run_id": "t1"],
            // Branch A: t2a -> cmpA -> t3a
            ["kind": "turn_started", "run_id": "t2a", "parent_id": "t1", "prompt": "Branch A1"],
            ["kind": "turn_completed", "run_id": "t2a"],
            ["kind": "compaction_checkpoint", "node_id": "cmpA", "parent_id": "t2a", "focus": "", "before": 10000, "after": 2000],
            ["kind": "turn_started", "run_id": "t3a", "parent_id": "cmpA", "prompt": "Branch A2"],
            ["kind": "turn_completed", "run_id": "t3a"],
            // /btw aside off t1 (must not count as a sibling branch)
            ["kind": "turn_started", "run_id": "s1", "parent_id": "t1", "prompt": "Side?", "side": ["thread": "x"]],
            ["kind": "turn_completed", "run_id": "s1"],
            // Branch B: t2b (active)
            ["kind": "tree_selected", "node_id": "t1"],
            ["kind": "turn_started", "run_id": "t2b", "parent_id": "t1", "prompt": "Branch B1"],
            ["kind": "turn_completed", "run_id": "t2b"],
            // Branch C: t2c -> t3c
            ["kind": "tree_selected", "node_id": "t1"],
            ["kind": "turn_started", "run_id": "t2c", "parent_id": "t1", "prompt": "Branch C1"],
            ["kind": "turn_completed", "run_id": "t2c"],
            ["kind": "turn_started", "run_id": "t3c", "parent_id": "t2c", "prompt": "Branch C2"],
            ["kind": "turn_completed", "run_id": "t3c"],
            // Select Branch B as active
            ["kind": "tree_selected", "node_id": "t2b"],
        ])

        let tree = ConversationTree.parse(journalData: data)
        #expect(tree.siblingInfo(for: "t1") == nil)
        #expect(tree.siblingInfo(for: "s1") == nil)

        let infoB = tree.siblingInfo(for: "t2b")
        #expect(infoB == TurnSiblingInfo(
            index: 1,
            count: 3,
            previousTargetID: "t3a",
            nextTargetID: "t3c"))

        let infoA = tree.siblingInfo(for: "t2a")
        #expect(infoA == TurnSiblingInfo(
            index: 0,
            count: 3,
            previousTargetID: nil,
            nextTargetID: "t2b"))

        let activeSiblings = tree.activeTurnSiblingInfoByID()
        #expect(Array(activeSiblings.keys) == ["t2b"])
        #expect(activeSiblings["t2b"] == infoB)
    }

    @Test func primaryActionDefaultsToEditAndForkOnActiveAndContinueOnInactive() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "First prompt"],
            ["kind": "turn_completed", "run_id": "t1"],
            ["kind": "turn_started", "run_id": "t2a", "parent_id": "t1", "prompt": "Inactive branch"],
            ["kind": "turn_completed", "run_id": "t2a"],
            ["kind": "tree_selected", "node_id": "t1"],
            ["kind": "turn_started", "run_id": "t2b", "parent_id": "t1", "prompt": "Active branch"],
            ["kind": "turn_completed", "run_id": "t2b"],
            ["kind": "compaction_checkpoint", "node_id": "cmp1", "parent_id": "t2b", "focus": "", "before": 20000, "after": 4000],
        ])

        let tree = ConversationTree.parse(journalData: data)
        let rows = tree.flattenedRows()
        let rowT1 = rows.first { $0.id == "t1" }!
        let rowT2a = rows.first { $0.id == "t2a" }!
        let rowT2b = rows.first { $0.id == "t2b" }!
        let rowCmp = rows.first { $0.id == "cmp1" }!

        #expect(ConversationTreePrimaryAction.forRow(rowT1) == .editAndFork(nodeID: "t1"))
        #expect(ConversationTreePrimaryAction.forRow(rowT2b) == .editAndFork(nodeID: "t2b"))
        #expect(ConversationTreePrimaryAction.forRow(rowT2a) == .continueFromHere(nodeID: "t2a"))
        #expect(ConversationTreePrimaryAction.forRow(rowCmp) == .jump(nodeID: "cmp1"))
    }

    @Test @MainActor func continuationNodesExcludedFromActivePromptsAndNotEditableAsPrimaryAction() {
        let data = Self.jsonl([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Fix parser"],
            ["kind": "turn_failed", "run_id": "t1"],
            ["kind": "turn_started", "run_id": "t2", "parent_id": "t1", "prompt": "Fix parser", "continuation": false, "continue_kind": "retry"],
            ["kind": "turn_completed", "run_id": "t2"],
            ["kind": "turn_started", "run_id": "t3", "parent_id": "t2", "prompt": "Add tests"],
            ["kind": "turn_completed", "run_id": "t3"],
        ])

        let tree = ConversationTree.parse(journalData: data)
        #expect(tree.nodesByID["t2"]?.continuation == true)
        #expect(tree.nodesByID["t2"]?.continuationKind == .retry)

        let rows = tree.flattenedRows()
        let rowT2 = rows.first { $0.id == "t2" }!
        // Continuation before HEAD defaults to "Continue from here", not "Edit prompt".
        #expect(ConversationTreePrimaryAction.forRow(rowT2) == .continueFromHere(nodeID: "t2"))

        let store = ConversationTreeStore()
        store.apply(.history([
            .turnStarted(prompt: "Fix parser", isSide: false, runID: "t1"),
            .turnEnded(status: .failed),
            .turnStarted(prompt: "Fix parser", isSide: false, runID: "t2", continuation: .retry),
            .turnEnded(status: .complete),
            .turnStarted(prompt: "Add tests", isSide: false, runID: "t3"),
            .turnEnded(status: .complete),
        ]))
        let snap = store.currentTranscriptSnapshot()
        #expect(snap.activePromptTurnIDs == ["t1", "t3"])
        #expect(snap.continuationsByPromptTurnID == ["t1": ["t2"]])
        #expect(snap.activeHeadTurnID == "t3")

        // A live synthetic turn after t3 keeps activeHeadTurnID at t3 (not earlier continuation t2).
        store.apply(.turnStarted(prompt: "Follow up", isSide: false, runID: ""))
        let liveSnap = store.currentTranscriptSnapshot()
        #expect(liveSnap.activeHeadTurnID == "t3")
    }

    @Test @MainActor func promptHoverActionsAndSiblingBranchSwitcher() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let row = PromptRowView()
        row.pasteboard = pasteboard
        let attr = NSAttributedString(string: "Refactor the parser")

        var edited = false
        var switchedTo: String?

        let baseHeight = row.configure(
            attributedText: attr,
            isSidePrompt: false,
            style: .band,
            width: 600,
            theme: theme,
            selectedRange: nil,
            promptText: "Refactor the parser",
            turnActions: TurnRowActions(
                turnID: "t2",
                promptText: "Refactor the parser",
                isActiveHead: true,
                isBusy: false,
                onEditAndFork: { edited = true },
                onBranchFromHere: {},
                onBuildMoreMenu: { NSMenu() }))

        #expect(!row.isBranchSwitcherVisible)
        // Quiet but findable at rest, with room beside the prompt.
        #expect(row.isActionBarVisible)
        row.setHovered(true)
        #expect(row.isActionBarVisible)
        #expect(!row.editButton.isHidden && row.editButton.isEnabled)
        #expect(!row.copyButton.isHidden)
        #expect(!row.moreButton.isHidden)

        row.editButton.performClick(nil)
        #expect(edited)
        row.copyButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == "Refactor the parser")

        let branchedHeight = row.configure(
            attributedText: attr,
            isSidePrompt: false,
            style: .band,
            width: 600,
            theme: theme,
            selectedRange: nil,
            promptText: "Refactor the parser",
            turnActions: TurnRowActions(
                turnID: "t2",
                promptText: "Refactor the parser",
                isActiveHead: true,
                isBusy: false,
                onEditAndFork: { edited = true },
                onBranchFromHere: {},
                onBuildMoreMenu: { NSMenu() }),
            siblingActions: PromptSiblingActions(
                info: TurnSiblingInfo(index: 1, count: 3, previousTargetID: "t2a-tip", nextTargetID: "t2c-tip"),
                isBusy: false,
                onSelectTarget: { switchedTo = $0 }))

        #expect(branchedHeight == baseHeight + PromptRowView.siblingBarGap + PromptRowView.siblingBarHeight)
        #expect(row.isBranchSwitcherVisible)
        #expect(row.branchCountLabel.stringValue == "2/3")
        #expect(row.previousBranchButton.isEnabled)
        #expect(row.nextBranchButton.isEnabled)

        row.previousBranchButton.performClick(nil)
        #expect(switchedTo == "t2a-tip")
        row.nextBranchButton.performClick(nil)
        #expect(switchedTo == "t2c-tip")

        // Busy state disables mutating controls with an explanatory tooltip.
        _ = row.configure(
            attributedText: attr,
            isSidePrompt: false,
            style: .band,
            width: 600,
            theme: theme,
            selectedRange: nil,
            promptText: "Refactor the parser",
            turnActions: TurnRowActions(
                turnID: "t2",
                promptText: "Refactor the parser",
                isActiveHead: true,
                isBusy: true,
                onEditAndFork: { edited = true },
                onBranchFromHere: {},
                onBuildMoreMenu: { NSMenu() }),
            siblingActions: PromptSiblingActions(
                info: TurnSiblingInfo(index: 1, count: 3, previousTargetID: "t2a-tip", nextTargetID: "t2c-tip"),
                isBusy: true,
                onSelectTarget: { switchedTo = $0 }))
        #expect(!row.editButton.isEnabled)
        #expect(!row.previousBranchButton.isEnabled)
        #expect(!row.nextBranchButton.isEnabled)
        #expect(row.editButton.toolTip?.localizedCaseInsensitiveContains("cancel") == true)
    }

    @Test @MainActor func answerActionClusterAndContextMenuWireTreeActions() throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        var editedTurn: String?
        var branchedTurn: String?
        var forkedTurn: String?
        var shownInTree: String?
        doc.menus.onEditAndForkTurn = { editedTurn = $0 }
        doc.menus.onBranchFromTurn = { branchedTurn = $0 }
        doc.menus.onForkSessionFromTurn = { turnID, _, _ in forkedTurn = turnID }
        doc.menus.onShowTurnInTree = { shownInTree = $0 }

        doc.reloadHistory {
            doc.beginStreamingTurn(prompt: "First prompt", isSide: false, turnID: "t1", forcePin: false, reveal: false)
            doc.beginStreamingMessage(id: "m1")
            doc.appendStreamingDelta("First answer.", reveal: false)
            doc.finishStreamingTurn(status: .complete, reveal: false)

            doc.beginStreamingTurn(prompt: "Second prompt", isSide: false, turnID: "t2", forcePin: false, reveal: false)
            doc.beginStreamingMessage(id: "m2")
            doc.appendStreamingDelta("Second answer.", reveal: false)
            doc.finishStreamingTurn(status: .complete, reveal: false)
        }
        doc.applyTreeSnapshot(TranscriptTreeSnapshot(
            activePromptTurnIDs: ["t1", "t2"],
            activeHeadTurnID: "t2",
            siblingInfoByTurnID: [:],
            turnNumberByID: ["t1": 1, "t2": 2],
            isBusy: false))

        let proseRows = doc.subviews
            .compactMap { $0 as? ProseRowView }
            .sorted { $0.frame.minY < $1.frame.minY }
        #expect(proseRows.count == 2)

        // Turn 1 (non-HEAD) shows Copy, Branch from here, and ⋯.
        let firstAnswer = proseRows[0]
        #expect(!firstAnswer.copyButton.isHidden)
        #expect(!firstAnswer.branchButton.isHidden && firstAnswer.branchButton.isEnabled)
        #expect(!firstAnswer.moreButton.isHidden)
        firstAnswer.branchButton.performClick(nil)
        #expect(branchedTurn == "t1")

        // Turn 2 (HEAD) shows Copy and ⋯, and omits redundant Branch from here.
        let headAnswer = proseRows[1]
        #expect(!headAnswer.copyButton.isHidden)
        #expect(headAnswer.branchButton.isHidden)
        #expect(!headAnswer.moreButton.isHidden)

        // Answer overflow menu stays answer-scoped (no prompt editing or Copy Prompt).
        let answerMoreMenu = try #require(doc.menus.turnMoreMenu(
            for: .init(turnID: "t1", promptText: "First prompt", isPromptRow: false),
            answerMarkdown: "First answer."))
        let answerTitles = answerMoreMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(answerTitles == [
            "Branch from Here",
            "Copy Answer as Markdown",
            "Show in Tree",
        ])

        // Fork has a button of its own on every answer.
        #expect(!firstAnswer.forkButton.isHidden && !headAnswer.forkButton.isHidden)
        firstAnswer.forkButton.performClick(nil)
        #expect(forkedTurn == "t1")
        headAnswer.forkButton.performClick(nil)
        #expect(forkedTurn == "t2")
        doc.menus.showTurnInTreeFromMenu(answerMoreMenu.items.first { $0.title == "Show in Tree" })
        #expect(shownInTree == "t1")

        // HEAD answer overflow menu omits redundant Branch from Here.
        let headAnswerMoreMenu = try #require(doc.menus.turnMoreMenu(
            for: .init(turnID: "t2", promptText: "Second prompt", isPromptRow: false),
            answerMarkdown: "Second answer."))
        let headAnswerTitles = headAnswerMoreMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(headAnswerTitles == [
            "Copy Answer as Markdown",
            "Show in Tree",
        ])

        // Prompt overflow menu stays prompt-scoped (Edit Prompt, no Branch from Here).
        let promptMoreMenu = try #require(doc.menus.turnMoreMenu(
            for: .init(turnID: "t1", promptText: "First prompt", isPromptRow: true),
            answerMarkdown: nil))
        let promptTitles = promptMoreMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(promptTitles == [
            "Edit Prompt",
            "Fork into New Session…",
            "Copy Prompt",
            "Show in Tree",
        ])
        doc.menus.forkSessionFromTurnFromMenu(promptMoreMenu.items.first { $0.title == "Fork into New Session…" })
        #expect(forkedTurn == "t1")
        doc.menus.editAndForkTurnFromMenu(promptMoreMenu.items.first { $0.title == "Edit Prompt" })
        #expect(editedTurn == "t1")

        // Busy state disables mutating buttons and context-menu items.
        doc.applyTreeSnapshot(TranscriptTreeSnapshot(
            activePromptTurnIDs: ["t1", "t2"],
            activeHeadTurnID: "t2",
            siblingInfoByTurnID: [:],
            turnNumberByID: ["t1": 1, "t2": 2],
            isBusy: true))
        #expect(!firstAnswer.branchButton.isEnabled)

        let firstPoint = CGPoint(x: firstAnswer.frame.minX + 12, y: firstAnswer.frame.midY)
        let answerEvent = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: doc.convert(firstPoint, to: nil),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1))
        let answerContextMenu = try #require(doc.menu(for: answerEvent))
        #expect(answerContextMenu.items.first { $0.title == "Edit Prompt" } == nil)
        #expect(answerContextMenu.items.first { $0.title == "Copy Prompt" } == nil)
        let branchMenuItem = try #require(answerContextMenu.items.first { $0.title == "Branch from Here" })
        let forkMenuItem = try #require(answerContextMenu.items.first { $0.title == "Fork into New Session…" })
        #expect(!doc.menus.validateUserInterfaceItem(branchMenuItem))
        #expect(doc.menus.validateUserInterfaceItem(forkMenuItem))
        // AppKit asks the items' own target when the menu opens.
        answerContextMenu.update()
        #expect(!branchMenuItem.isEnabled)
        #expect(forkMenuItem.isEnabled)

        let promptRows = doc.subviews
            .compactMap { $0 as? PromptRowView }
            .sorted { $0.frame.minY < $1.frame.minY }
        let firstPrompt = try #require(promptRows.first)
        let promptPoint = CGPoint(x: firstPrompt.frame.minX + 12, y: firstPrompt.frame.midY)
        let promptEvent = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: doc.convert(promptPoint, to: nil),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1))
        let promptContextMenu = try #require(doc.menu(for: promptEvent))
        let editMenuItem = try #require(promptContextMenu.items.first { $0.title == "Edit Prompt" })
        #expect(promptContextMenu.items.first { $0.title == "Copy Prompt" } != nil)
        #expect(promptContextMenu.items.first { $0.title == "Copy Answer as Markdown" } == nil)
        #expect(promptContextMenu.items.first { $0.title == "Branch from Here" } == nil)
        #expect(!doc.menus.validateUserInterfaceItem(editMenuItem))

        // Busy state also disables mutating items directly in overflow menus.
        let busyAnswerMore = try #require(doc.menus.turnMoreMenu(
            for: .init(turnID: "t1", promptText: "First prompt", isPromptRow: false),
            answerMarkdown: "First answer."))
        #expect(busyAnswerMore.items.first { $0.title == "Branch from Here" }?.isEnabled == false)
        #expect(firstAnswer.forkButton.isEnabled)
        let busyPromptMore = try #require(doc.menus.turnMoreMenu(
            for: .init(turnID: "t1", promptText: "First prompt", isPromptRow: true),
            answerMarkdown: nil))
        #expect(busyPromptMore.items.first { $0.title == "Edit Prompt" }?.isEnabled == false)
        #expect(busyPromptMore.items.first { $0.title == "Fork into New Session…" }?.isEnabled == true)

        // HEAD answer context menu omits Branch from Here and never emits double separators
        // even when fork/tree callbacks are nil.
        doc.menus.onForkSessionFromTurn = nil
        doc.menus.onShowTurnInTree = nil
        let headPoint = CGPoint(x: headAnswer.frame.minX + 12, y: headAnswer.frame.midY)
        let headEvent = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: doc.convert(headPoint, to: nil),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1))
        let headContextMenu = try #require(doc.menu(for: headEvent))
        #expect(headContextMenu.items.first { $0.title == "Branch from Here" } == nil)
        #expect(headContextMenu.items.first { $0.title == "Edit Prompt" } == nil)
        for pair in zip(headContextMenu.items, headContextMenu.items.dropFirst()) {
            #expect(!(pair.0.isSeparatorItem && pair.1.isSeparatorItem))
        }
    }

    @Test @MainActor func reconcileAndOwningTurnSkipSideSteeringShellAndUntaggedTurns() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        // Turn 1 (untagged live) + mid-turn steering + answer
        doc.beginStreamingTurn(prompt: "Main 1", isSide: false, turnID: nil, forcePin: false, reveal: false)
        doc.beginStreamingTurn(prompt: "Steer mid-turn", isSide: false, turnID: nil, forcePin: false, reveal: false, isMainTurn: false)
        doc.beginStreamingMessage(id: "m1")
        doc.appendStreamingDelta("Main 1 answer.", reveal: false)
        doc.finishStreamingTurn(status: .complete, reveal: false)

        // /btw side turn (must not steal a main turn ID or inherit Main 1's ID)
        doc.beginStreamingTurn(prompt: "Quick side?", isSide: true, turnID: nil, forcePin: false, reveal: false)
        doc.beginStreamingMessage(id: "s1")
        doc.appendStreamingDelta("Side answer.", reveal: false)
        doc.finishStreamingTurn(status: .complete, reveal: false)

        // !command shell row outside turns
        doc.beginStreamingTurn(prompt: "!ls", isSide: false, turnID: nil, forcePin: false, reveal: false, isMainTurn: false)
        doc.beginStreamingMessage(id: "sh1")
        doc.appendStreamingDelta("Shell output.", reveal: false)
        doc.finishStreamingTurn(status: .complete, reveal: false)

        // Turn 2 (main) + Turn 3 (still untagged live turn)
        doc.beginStreamingTurn(prompt: "Main 2", isSide: false, turnID: nil, forcePin: false, reveal: false)
        doc.beginStreamingMessage(id: "m2")
        doc.appendStreamingDelta("Main 2 answer.", reveal: false)
        doc.finishStreamingTurn(status: .complete, reveal: false)

        doc.beginStreamingTurn(prompt: "Live 3", isSide: false, turnID: nil, forcePin: false, reveal: false)
        doc.beginStreamingMessage(id: "m3")
        doc.appendStreamingDelta("Live 3 streaming.", reveal: false)
        doc.finishStreamingMessage(reveal: false)

        // Reconcile only the 2 settled main turn IDs: steering, /btw, and !ls must not steal them.
        doc.reconcilePromptTurnIDs(["uuid-1", "uuid-2"])

        let indexOf: (String) -> Int = { snippet in
            doc.items.firstIndex { $0.plainText.contains(snippet) }!
        }

        // Main 1 and its post-steering answer belong to uuid-1; steering prompt itself is not a turn root.
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Main 1"), in: doc.items)?.turnID == "uuid-1")
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Steer mid-turn"), in: doc.items) == nil)
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Main 1 answer."), in: doc.items)?.turnID == "uuid-1")

        // Side turn and !command rows must not inherit uuid-1.
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Quick side?"), in: doc.items) == nil)
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Side answer."), in: doc.items) == nil)
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("!ls"), in: doc.items) == nil)
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Shell output."), in: doc.items) == nil)

        // Main 2 got uuid-2 (not shifted by steering/side/!ls).
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Main 2"), in: doc.items)?.turnID == "uuid-2")
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Main 2 answer."), in: doc.items)?.turnID == "uuid-2")

        // Live 3 is untagged and must not inherit uuid-2.
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Live 3"), in: doc.items) == nil)
        #expect(TranscriptRowTurn.owning(itemAt: indexOf("Live 3 streaming."), in: doc.items) == nil)
    }

    @Test @MainActor func hiddenPromptActionBarDoesNotStealClicksAndStaysWithinBounds() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let row = PromptRowView()
        let h = row.configure(
            attributedText: NSAttributedString(string: "Prompt text"),
            isSidePrompt: false,
            style: .band,
            width: 500,
            theme: theme,
            selectedRange: nil,
            promptText: "Prompt text",
            turnActions: TurnRowActions(
                turnID: "t1",
                promptText: "Prompt text",
                isActiveHead: true,
                isBusy: false,
                onEditAndFork: {},
                onBranchFromHere: {},
                onBuildMoreMenu: { NSMenu() }),
            siblingActions: PromptSiblingActions(
                info: TurnSiblingInfo(index: 1, count: 2, previousTargetID: "t1a", nextTargetID: nil),
                isBusy: false,
                onSelectTarget: { _ in }))
        row.frame = CGRect(x: 0, y: 0, width: 500, height: h)
        // hitTest takes a point in the superview's coordinates. With no superview AppKit
        // converts from window space, which flips y for this flipped row, so host it the way
        // the document view does and convert explicitly.
        let container = NSView(frame: row.frame)
        container.addSubview(row)

        let editRect = row.convert(row.editButton.bounds, from: row.editButton)
        let editCenter = container.convert(CGPoint(x: editRect.midX, y: editRect.midY), from: row)
        // Action bar must fit cleanly inside row bounds (no vertical overflow).
        #expect(editRect.maxY <= row.bounds.maxY)
        // Beside the prompt the buttons show at rest, and take clicks.
        #expect(row.hitTest(editCenter) === row.editButton)

        // Over the prompt's text they wait for the pointer, and must not take clicks unseen.
        let long = NSAttributedString(string: String(repeating: "Refactor the parser ", count: 12))
        let longHeight = row.configure(
            attributedText: long, isSidePrompt: false, style: .band, width: 500, theme: theme, selectedRange: nil,
            promptText: long.string,
            turnActions: TurnRowActions(
                turnID: "t1", promptText: long.string, isActiveHead: true, isBusy: false,
                onEditAndFork: {}, onBranchFromHere: {}, onBuildMoreMenu: { NSMenu() }))
        row.frame = CGRect(x: 0, y: 0, width: 500, height: longHeight)
        container.frame = row.frame
        let covering = row.convert(row.editButton.bounds, from: row.editButton)
        let coveringCenter = container.convert(CGPoint(x: covering.midX, y: covering.midY), from: row)
        #expect(!row.isActionBarVisible)
        #expect(!(row.hitTest(coveringCenter) is NSButton))
        row.setHovered(true)
        #expect(row.hitTest(coveringCenter) === row.editButton)
    }
}
