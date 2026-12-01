import AppKit
import Foundation
import Testing
@testable import Ghostty

@Suite
struct PCodeSessionForkTests {
    // MARK: - Sidebar Fork Tree Layout

    private static func item(
        _ id: String,
        sessionID: String? = nil,
        forkedFrom: String? = nil,
        tier: Int = 1,
        title: String? = nil
    ) -> PCodeSidebarForkTree.Item<String> {
        PCodeSidebarForkTree.Item(
            id: id,
            sessionID: sessionID ?? id,
            forkedFrom: forkedFrom,
            tier: tier,
            title: title ?? "Title \(id)"
        )
    }

    @Test func flatListWithNoForksPreservesOrder() {
        let items = [Self.item("a"), Self.item("b"), Self.item("c")]
        let out = PCodeSidebarForkTree.layout(items: items)
        #expect(out.map(\.id) == ["a", "b", "c"])
        #expect(out.allSatisfy { $0.depth == 0 && !$0.isFork && $0.directChildCount == 0 })
    }

    @Test func directAndSiblingForksNestUnderParent() {
        let items = [
            Self.item("p1", title: "Parent One"),
            Self.item("p2", title: "Parent Two"),
            Self.item("c1", forkedFrom: "p1"),
            Self.item("c2", forkedFrom: "p1"),
        ]
        let out = PCodeSidebarForkTree.layout(items: items)
        #expect(out.map(\.id) == ["p1", "c1", "c2", "p2"])

        #expect(out[0].depth == 0)
        #expect(out[0].directChildCount == 2)
        #expect(out[0].totalDescendantCount == 2)

        #expect(out[1].depth == 1)
        #expect(out[1].isFork)
        #expect(!out[1].isLastSibling)
        #expect(out[1].parentTitle == "Parent One")

        #expect(out[2].depth == 1)
        #expect(out[2].isFork)
        #expect(out[2].isLastSibling)
        #expect(out[2].parentTitle == "Parent One")

        #expect(out[3].depth == 0)
        #expect(!out[3].isFork)
    }

    @Test func multiLevelForksCapVisualDepthAndTrackContinuationRails() {
        let items = [
            Self.item("root"),
            Self.item("c1", forkedFrom: "root"),
            Self.item("c2", forkedFrom: "root"),
            Self.item("g1", forkedFrom: "c1"),
            Self.item("gg1", forkedFrom: "g1"),
        ]
        let out = PCodeSidebarForkTree.layout(items: items)
        #expect(out.map(\.id) == ["root", "c1", "g1", "gg1", "c2"])
        #expect(out[0].totalDescendantCount == 4)
        #expect(out[1].depth == 1)
        #expect(!out[1].isLastSibling)
        // Grandchild under non-last child has a continuation rail at level 0.
        #expect(out[2].depth == 2)
        #expect(out[2].ancestorHasMoreSiblings == [true])
        // Great-grandchild caps at maxVisualDepth (2).
        #expect(out[3].depth == PCodeSidebarForkTree.maxVisualDepth)
        #expect(out[4].depth == 1)
        #expect(out[4].isLastSibling)
    }

    @Test func collapsingParentHidesDescendantsAndCountsThem() {
        let items = [
            Self.item("root"),
            Self.item("c1", forkedFrom: "root"),
            Self.item("g1", forkedFrom: "c1"),
            Self.item("other"),
        ]
        let out = PCodeSidebarForkTree.layout(items: items, collapsedParents: ["root"])
        #expect(out.map(\.id) == ["root", "other"])
        #expect(out[0].isCollapsed)
        #expect(out[0].directChildCount == 1)
        #expect(out[0].totalDescendantCount == 2)
    }

    @Test func tierRulesKeepHigherPriorityForksFromSinking() {
        // Open fork (tier 1) of a closed recent parent (tier 2) stays top-level with branch indicator.
        let openFromRecent = [
            Self.item("openFork", forkedFrom: "recentParent", tier: 1),
            Self.item("recentParent", tier: 2, title: "Old Session"),
        ]
        let out1 = PCodeSidebarForkTree.layout(items: openFromRecent)
        #expect(out1.map(\.id) == ["openFork", "recentParent"])
        #expect(out1[0].depth == 0)
        #expect(out1[0].isFork)
        #expect(out1[0].parentTitle == "Old Session")

        // Unstarred fork (tier 1) of a starred parent (tier 0) nests under the starred parent.
        let unstarredFromStarred = [
            Self.item("starredParent", tier: 0),
            Self.item("openFork", forkedFrom: "starredParent", tier: 1),
        ]
        let out2 = PCodeSidebarForkTree.layout(items: unstarredFromStarred)
        #expect(out2.map(\.id) == ["starredParent", "openFork"])
        #expect(out2[1].depth == 1)

        // Starred fork (tier 0) of an unstarred parent (tier 1) stays in the starred section.
        let starredFromUnstarred = [
            Self.item("starredFork", forkedFrom: "unstarredParent", tier: 0),
            Self.item("unstarredParent", tier: 1),
        ]
        let out3 = PCodeSidebarForkTree.layout(items: starredFromUnstarred)
        #expect(out3.map(\.id) == ["starredFork", "unstarredParent"])
        #expect(out3[0].depth == 0)
        #expect(out3[0].isFork)
    }

    @Test func missingParentUsesExternalTitleAndCyclesDoNotHang() {
        let orphan = [Self.item("child", forkedFrom: "deleted-parent")]
        let orphanOut = PCodeSidebarForkTree.layout(
            items: orphan,
            externalParentTitles: ["deleted-parent": "Deleted Parent"]
        )
        #expect(orphanOut.count == 1)
        #expect(orphanOut[0].depth == 0)
        #expect(orphanOut[0].isFork)
        #expect(orphanOut[0].parentTitle == "Deleted Parent")

        let cycle = [
            Self.item("a", forkedFrom: "b"),
            Self.item("b", forkedFrom: "a"),
        ]
        let cycleOut = PCodeSidebarForkTree.layout(items: cycle)
        #expect(cycleOut.count == 2)
    }

    // MARK: - Spawn Arguments

    @Test func composerSpawnArgumentsIncludeForkWorktreeAndTurn() {
        #expect(
            PCodeComposerSession.spawnArguments(resume: "s1", trust: nil)
                == ["--host", "--spawn-only", "-c", "s1"]
        )
        #expect(
            PCodeComposerSession.spawnArguments(
                resume: nil,
                trust: nil,
                fork: PCodeForkSpawnOptions(sourceSessionID: "parent-1")
            ) == ["--host", "--spawn-only", "-c", "parent-1", "--fork", "--worktree"]
        )
        #expect(
            PCodeComposerSession.spawnArguments(
                resume: nil,
                trust: "trust",
                fork: PCodeForkSpawnOptions(sourceSessionID: "parent-1", turnID: "turn-42", worktree: true)
            ) == ["--host", "--spawn-only=trust", "-c", "parent-1", "--fork", "--worktree", "--fork-turn", "turn-42"]
        )
        #expect(
            PCodeComposerSession.spawnArguments(
                resume: nil,
                trust: nil,
                fork: PCodeForkSpawnOptions(sourceSessionID: "parent-1", turnID: nil, worktree: false)
            ) == ["--host", "--spawn-only", "-c", "parent-1", "--fork"]
        )
    }

    // MARK: - Decoding `forked_from`

    @Test func sessionInfoAndHostStatusDecodeForkedFrom() throws {
        let jsonWithParent = """
        {
          "id": "child-1",
          "workspace": "/tmp/proj",
          "updated": "2026-04-01T12:00:00Z",
          "turns": 2,
          "forked_from": "parent-1"
        }
        """
        let info = try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(jsonWithParent.utf8))
        #expect(info.forkedFrom == "parent-1")

        let jsonEmpty = """
        {
          "id": "child-2",
          "workspace": "/tmp/proj",
          "updated": "2026-04-01T12:00:00Z",
          "turns": 1,
          "forked_from": ""
        }
        """
        let emptyInfo = try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(jsonEmpty.utf8))
        #expect(emptyInfo.forkedFrom == nil)

        let hostJSON = """
        {
          "id": "ab12cd34",
          "pid": 1234,
          "session_id": "child-1",
          "forked_from": "parent-1",
          "state": "idle",
          "title": "Child",
          "outcome": "done",
          "turns": 2,
          "unseen": false,
          "updated": 1700000000
        }
        """
        let host = try #require(PCodeHostStatus.parse(Data(hostJSON.utf8)))
        #expect(host.forkedFrom == "parent-1")
    }

    // MARK: - Git Workspace Probe

    @Test func workspaceProbeDetectsNotGitNoCommitsCleanAndDirty() throws {
        #expect(PCodeForkWorkspaceProbe.parsePorcelainCount("") == 0)
        #expect(PCodeForkWorkspaceProbe.parsePorcelainCount(" M a.py\n?? b.py\n") == 2)

        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("pcode-fork-probe-\(UUID().uuidString)")
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        // Not a git checkout.
        #expect(PCodeForkWorkspaceProbe.inspectSync(directory: temp.path) == .notGit)

        // Git repo with no commits yet.
        try runGit(["init", "-q"], in: temp.path)
        #expect(PCodeForkWorkspaceProbe.inspectSync(directory: temp.path) == .noCommits)

        // Commit a file -> clean git.
        let file = temp.appendingPathComponent("hello.txt")
        try Data("hello\n".utf8).write(to: file)
        try runGit(["add", "hello.txt"], in: temp.path)
        try runGit(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "init"], in: temp.path)
        #expect(PCodeForkWorkspaceProbe.inspectSync(directory: temp.path) == .cleanGit)

        // Modify file + add untracked file -> dirty git with 2 changes.
        try Data("changed\n".utf8).write(to: file)
        try Data("new\n".utf8).write(to: temp.appendingPathComponent("other.txt"))
        #expect(PCodeForkWorkspaceProbe.inspectSync(directory: temp.path) == .dirtyGit(changedFiles: 2))

        // Deleted worktree falls back to its existing project directory.
        let missingWorktree = temp.appendingPathComponent("gone-worktree").path
        #expect(PCodeForkWorkspaceProbe.resolveExistingDirectory(missingWorktree, fallback: temp.path) == temp.path)
        #expect(PCodeForkWorkspaceProbe.resolveExistingDirectory(temp.path, fallback: missingWorktree) == temp.path)
    }

    private func runGit(_ args: [String], in directory: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", directory] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    // MARK: - File Menu

    @Test @MainActor func forkMenuInstallsOnceAfterFindSessionWithShortcut() throws {
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(NSMenuItem(title: "New Session", action: NSSelectorFromString("newTab:"), keyEquivalent: "n"))
        PCodeSessionSearchMenu.shared.install(in: fileMenu)
        PCodeForkMenu.shared.install(in: fileMenu)
        PCodeForkMenu.shared.install(in: fileMenu) // idempotent

        let forkItems = fileMenu.items.filter { $0.title == PCodeForkMenu.title }
        #expect(forkItems.count == 1)
        let item = try #require(forkItems.first)
        #expect(item.keyEquivalent == "b")
        #expect(item.keyEquivalentModifierMask == [.command, .shift])

        let searchIndex = try #require(fileMenu.items.firstIndex { $0.title == PCodeSessionSearchMenu.title })
        let forkIndex = try #require(fileMenu.items.firstIndex { $0.title == PCodeForkMenu.title })
        #expect(forkIndex == searchIndex + 1)
    }

    // MARK: - Fork Turn Picker

    private static func makeTree(records: [[String: Any]]) -> PCodeConversationTree {
        var tree = PCodeConversationTree()
        for record in records {
            tree.consume(record: record)
        }
        return tree
    }

    @Test func forkTurnListOrdersNewestFirstWithLatestHeadAndNilTurnID() {
        let tree = Self.makeTree(records: [
            ["kind": "turn_started", "run_id": "t1", "prompt": "Initial setup"],
            ["kind": "Message", "run_id": "t1", "markdown": "Set up project"],
            ["kind": "turn_completed", "run_id": "t1"],
            ["kind": "turn_started", "run_id": "t2", "parent_id": "t1", "prompt": "Add sqlite cache"],
            ["kind": "Message", "run_id": "t2", "markdown": "Implemented sqlite store"],
            ["kind": "turn_completed", "run_id": "t2"],
            ["kind": "turn_started", "run_id": "t3", "parent_id": "t2", "prompt": "Write unit tests"],
            ["kind": "Message", "run_id": "t3", "markdown": "All tests pass"],
            ["kind": "turn_completed", "run_id": "t3"],
        ])

        let snap = PCodeForkTurnList.snapshot(from: tree)
        #expect(!snap.hasInactiveBranches)
        #expect(snap.options.map(\.id) == ["t3", "t2", "t1"])
        #expect(snap.options[0].isLatest)
        #expect(snap.options[0].turnID == nil) // Active tip uses standard bare fork.
        #expect(snap.options[0].turnNumber == 3)
        #expect(!snap.options[1].isLatest)
        #expect(snap.options[1].turnID == "t2")
        #expect(snap.options[1].turnNumber == 2)
        #expect(snap.options[2].turnID == "t1")
        #expect(snap.options[2].turnNumber == 1)
    }

    @Test func forkTurnListHandlesInactiveBranchesAsidesCompactionAndSearch() {
        let tree = Self.makeTree(records: [
            ["kind": "turn_started", "run_id": "t1", "prompt": "Start refactor"],
            ["kind": "Message", "run_id": "t1", "markdown": "Refactored core"],
            ["kind": "turn_completed", "run_id": "t1"],
            // Inactive branch off t1
            ["kind": "turn_started", "run_id": "t2a", "parent_id": "t1", "prompt": "Redis experiment"],
            ["kind": "Message", "run_id": "t2a", "markdown": "Tried Redis"],
            ["kind": "turn_completed", "run_id": "t2a"],
            // Rewind to t1 and continue on active branch
            ["kind": "tree_selected", "node_id": "t1"],
            ["kind": "turn_started", "run_id": "t2b", "parent_id": "t1", "prompt": "SQLite path"],
            ["kind": "Message", "run_id": "t2b", "markdown": "Used SQLite"],
            ["kind": "turn_completed", "run_id": "t2b"],
            // Side question (should be hidden unless pinned)
            ["kind": "turn_started", "run_id": "side1", "parent_id": "t2b", "prompt": "Quick aside", "side": ["id": "a1"]],
            ["kind": "turn_completed", "run_id": "side1"],
            // Compaction checkpoint on active branch
            ["kind": "compaction_checkpoint", "node_id": "c1", "parent_id": "t2b", "messages": []],
            ["kind": "turn_started", "run_id": "t3", "parent_id": "c1", "prompt": "Final polish"],
            ["kind": "Message", "run_id": "t3", "markdown": "Polished UI"],
            ["kind": "turn_completed", "run_id": "t3"],
        ])

        // Active branch only by default: hides t2a and side1, keeps compaction c1.
        let activeOnly = PCodeForkTurnList.snapshot(from: tree)
        #expect(activeOnly.hasInactiveBranches)
        #expect(!activeOnly.pinnedIsInactive)
        #expect(activeOnly.options.map(\.id) == ["t3", "c1", "t2b", "t1"])
        #expect(activeOnly.options[1].kind == .compaction)
        #expect(activeOnly.options[1].title == "Compacted checkpoint")

        // All branches toggle reveals t2a while still excluding /btw aside.
        let allBranches = PCodeForkTurnList.snapshot(from: tree, includeInactiveBranches: true)
        #expect(allBranches.options.map(\.id).contains("t2a"))
        #expect(!allBranches.options.map(\.id).contains("side1"))
        let inactive = allBranches.options.first { $0.id == "t2a" }
        #expect(inactive?.isActiveBranch == false)
        #expect(inactive?.turnID == "t2a")

        // Pinning an inactive turn flags pinnedIsInactive and includes it.
        let pinnedInactive = PCodeForkTurnList.snapshot(from: tree, includeInactiveBranches: false, pinnedNodeID: "t2a")
        #expect(pinnedInactive.pinnedIsInactive)
        #expect(pinnedInactive.options.map(\.id).contains("t2a"))

        // Pinning a side question includes it explicitly without marking it as an inactive branch.
        let pinnedAside = PCodeForkTurnList.snapshot(from: tree, includeInactiveBranches: false, pinnedNodeID: "side1")
        #expect(pinnedAside.options.map(\.id).contains("side1"))
        #expect(!pinnedAside.pinnedIsInactive)

        // Search filters by #number, prompt, response, and "latest".
        #expect(PCodeForkTurnList.snapshot(from: tree, includeInactiveBranches: true, query: "redis").options.map(\.id) == ["t2a"])
        #expect(PCodeForkTurnList.snapshot(from: tree, query: "#1").options.map(\.id) == ["t1"])
        #expect(PCodeForkTurnList.snapshot(from: tree, query: "latest").options.map(\.id) == ["t3"])
        #expect(PCodeForkTurnList.snapshot(from: tree, query: "polished ui").options.map(\.id) == ["t3"])
    }

    @Test func forkTurnNumberSearchMatchesExactTurnInMultiDigitSessions() {
        var records: [[String: Any]] = []
        var parent: String? = nil
        for i in 1...12 {
            let id = "t\(i)"
            var start: [String: Any] = ["kind": "turn_started", "run_id": id, "prompt": "Step \(i)"]
            if let parent { start["parent_id"] = parent }
            records.append(start)
            records.append(["kind": "turn_completed", "run_id": id])
            parent = id
        }
        let tree = Self.makeTree(records: records)
        // Typing "#1" must match turn #1 exactly, not #10/#11/#12.
        #expect(PCodeForkTurnList.snapshot(from: tree, query: "#1").options.map(\.id) == ["t1"])
        #expect(PCodeForkTurnList.snapshot(from: tree, query: "#11").options.map(\.id) == ["t11"])
    }

    @Test func forkPlaceholderReflectsBareOrPinnedTarget() {
        let bare = PCodeForkTarget(
            sourceSessionID: "s1", sourceTitle: "Session", directory: "/tmp", projectPath: "/tmp"
        )
        let bareOption = PCodeForkPointOption.placeholder(for: bare)
        #expect(bareOption.id == PCodeForkPointOption.latestPlaceholderID)
        #expect(bareOption.turnID == nil)
        #expect(bareOption.isLatest)

        let pinned = PCodeForkTarget(
            sourceSessionID: "s1", sourceTitle: "Session", directory: "/tmp", projectPath: "/tmp",
            turnID: "t2", turnNumber: 2, turnPromptExcerpt: "Try sqlite"
        )
        let pinnedOption = PCodeForkPointOption.placeholder(for: pinned)
        #expect(pinnedOption.id == "t2")
        #expect(pinnedOption.turnID == "t2")
        #expect(pinnedOption.turnNumber == 2)
        #expect(pinnedOption.title == "Try sqlite")
        #expect(!pinnedOption.isLatest)
    }
}
