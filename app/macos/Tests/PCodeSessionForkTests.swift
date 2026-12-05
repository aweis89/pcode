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
        title: String? = nil,
        isActive: Bool = false
    ) -> PCodeSidebarForkTree.Item<String> {
        PCodeSidebarForkTree.Item(
            id: id,
            sessionID: sessionID ?? id,
            forkedFrom: forkedFrom,
            tier: tier,
            title: title ?? "Title \(id)",
            isActive: isActive
        )
    }

    @Test func railGeometryNeverEntersLeftStatusGutterAndAlignsUnderParent() {
        let rootTitleX = PCodeSidebarForkTree.titleX(forDepth: 0)
        #expect(rootTitleX == PCodeSidebarLayout.rowTitleInset)

        // Level-0 trunk sits strictly at or right of root title (never inside 0..<rowTitleInset gutter)
        // and to the left of depth-1's highlight pill.
        let rail0 = PCodeSidebarForkTree.railX(forParentDepth: 0)
        let pill1 = PCodeSidebarForkTree.pillLeadingX(forDepth: 1)
        let title1 = PCodeSidebarForkTree.titleX(forDepth: 1)
        #expect(rail0 >= rootTitleX)
        #expect(rail0 < pill1)
        #expect(pill1 + PCodeSidebarForkTree.nestedPillLeadingPadding == title1)

        // Level-1 trunk sits strictly at or right of depth-1's title and left of depth-2's pill.
        let rail1 = PCodeSidebarForkTree.railX(forParentDepth: 1)
        let pill2 = PCodeSidebarForkTree.pillLeadingX(forDepth: 2)
        let title2 = PCodeSidebarForkTree.titleX(forDepth: 2)
        #expect(rail1 >= title1)
        #expect(rail1 < pill2)
        #expect(pill2 + PCodeSidebarForkTree.nestedPillLeadingPadding == title2)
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
        #expect(out[1].isFirstSibling)
        #expect(!out[1].isLastSibling)
        #expect(out[1].ancestorHasMoreSiblings.isEmpty)
        #expect(out[1].parentTitle == "Parent One")

        #expect(out[2].depth == 1)
        #expect(out[2].isFork)
        #expect(!out[2].isFirstSibling)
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
            Self.item("g2", forkedFrom: "c1"),
        ]
        let out = PCodeSidebarForkTree.layout(items: items)
        #expect(out.map(\.id) == ["root", "c1", "g1", "gg1", "g2", "c2"])
        #expect(out[0].totalDescendantCount == 5)
        #expect(out[1].depth == 1)
        #expect(!out[1].isLastSibling)
        // Grandchild g1 has sibling g2 below and level-0 continuation rail for c2.
        #expect(out[2].depth == 2)
        #expect(out[2].isFirstSibling)
        #expect(!out[2].isLastSibling)
        #expect(out[2].ancestorHasMoreSiblings == [true])
        // Great-grandchild gg1 caps at maxVisualDepth (2), connects smoothly from g1, and keeps
        // level-1 trunk continuing because g1 still has sibling g2 below.
        #expect(out[3].depth == PCodeSidebarForkTree.maxVisualDepth)
        #expect(!out[3].isFirstSibling)
        #expect(!out[3].isLastSibling)
        #expect(out[3].ancestorHasMoreSiblings == [true])
        // g2 terminates level-1 trunk while level-0 rail still continues to c2.
        #expect(out[4].depth == 2)
        #expect(!out[4].isFirstSibling)
        #expect(out[4].isLastSibling)
        #expect(out[4].ancestorHasMoreSiblings == [true])
        // c2 terminates level-0 trunk.
        #expect(out[5].depth == 1)
        #expect(out[5].isLastSibling)

        // When g1 is the last child of c1 with a clamped child gg1, g1 keeps the trunk open for gg1
        // and gg1 terminates it.
        let tailClamp = PCodeSidebarForkTree.layout(items: [
            Self.item("root"),
            Self.item("c1", forkedFrom: "root"),
            Self.item("g1", forkedFrom: "c1"),
            Self.item("gg1", forkedFrom: "g1"),
        ])
        #expect(tailClamp.map(\.id) == ["root", "c1", "g1", "gg1"])
        #expect(!tailClamp[2].isLastSibling)
        #expect(tailClamp[3].isLastSibling)
        #expect(tailClamp[0].hasVisibleChildren && !tailClamp[0].endsFamily)
        #expect(tailClamp[1].hasVisibleChildren && !tailClamp[1].endsFamily)
        #expect(tailClamp[2].hasVisibleChildren && !tailClamp[2].endsFamily)
        #expect(!tailClamp[3].hasVisibleChildren && tailClamp[3].endsFamily)

        // Only the final trailing member of a multi-branch family ends the family (no broken ancestor rails).
        #expect(out.map(\.endsFamily) == [false, false, false, false, false, true])
    }

    @Test func familySpacingTracksCollapsedParentsAndQuietForkToggles() {
        let collapsed = PCodeSidebarForkTree.layout(
            items: [
                Self.item("root"),
                Self.item("c1", forkedFrom: "root"),
            ],
            collapsedParents: ["root"]
        )
        #expect(collapsed.count == 1)
        #expect(!collapsed[0].hasVisibleChildren)
        #expect(!collapsed[0].endsFamily)

        // Mixed active + quiet children: the trailing quiet-forks toggle ends the family.
        let mixedNodes = PCodeSidebarForkTree.layoutNodes(
            items: [
                Self.item("p", isActive: false),
                Self.item("c1", forkedFrom: "p", tier: 0, isActive: true),
                Self.item("c2", forkedFrom: "p", tier: 4, isActive: false),
            ],
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        #expect(mixedNodes.count == 3)
        if case .item(let p) = mixedNodes[0],
           case .item(let c1) = mixedNodes[1],
           case .quietToggle(let toggle) = mixedNodes[2] {
            #expect(p.hasVisibleChildren)
            #expect(!c1.endsFamily)
            #expect(toggle.endsFamily)
        } else {
            Issue.record("Expected [parent, active child, quiet toggle]")
        }

        // Nested quiet toggle beneath a sibling with more level-0 siblings below does NOT end the family.
        let nestedQuiet = PCodeSidebarForkTree.layoutNodes(
            items: [
                Self.item("root", isActive: false),
                Self.item("c1", forkedFrom: "root", tier: 0, isActive: true),
                Self.item("g1", forkedFrom: "c1", tier: 0, isActive: true),
                Self.item("g2", forkedFrom: "c1", tier: 4, isActive: false),
                Self.item("c2", forkedFrom: "root", tier: 0, isActive: true),
            ],
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        let toggle = nestedQuiet.compactMap { node -> PCodeSidebarForkTree.QuietToggle? in
            if case .quietToggle(let t) = node { return t }
            return nil
        }.first
        #expect(toggle != nil)
        #expect(toggle?.endsFamily == false)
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
        #expect(out[0].collapseControl == .manual(count: 2, isCollapsed: true))
    }

    @Test func familiesStayTogetherAndPromoteParentToHighestPriorityTier() {
        // Open fork (tier 1) of a closed recent parent (tier 2) promotes the family together.
        let openFromRecent = [
            Self.item("openFork", forkedFrom: "recentParent", tier: 1),
            Self.item("otherOpen", tier: 1),
            Self.item("recentParent", tier: 2, title: "Old Session"),
        ]
        let out1 = PCodeSidebarForkTree.layout(items: openFromRecent)
        #expect(out1.map(\.id) == ["recentParent", "openFork", "otherOpen"])
        #expect(out1[0].depth == 0)
        #expect(out1[1].depth == 1)
        #expect(out1[1].isFork)
        #expect(out1[1].parentTitle == "Old Session")

        // Unstarred fork (tier 1) of a starred parent (tier 0) nests under the starred parent.
        let unstarredFromStarred = [
            Self.item("starredParent", tier: 0),
            Self.item("openFork", forkedFrom: "starredParent", tier: 1),
        ]
        let out2 = PCodeSidebarForkTree.layout(items: unstarredFromStarred)
        #expect(out2.map(\.id) == ["starredParent", "openFork"])
        #expect(out2[1].depth == 1)

        // Starred fork (tier 0) of an unstarred parent (tier 1) floats the family into the starred band.
        let starredFromUnstarred = [
            Self.item("starredFork", forkedFrom: "unstarredParent", tier: 0),
            Self.item("otherOpen", tier: 1),
            Self.item("unstarredParent", tier: 1),
        ]
        let out3 = PCodeSidebarForkTree.layout(items: starredFromUnstarred)
        #expect(out3.map(\.id) == ["unstarredParent", "starredFork", "otherOpen"])
        #expect(out3[0].depth == 0)
        #expect(out3[1].depth == 1)
        #expect(out3[1].isFork)
    }

    @Test func activeSectionFoldingTucksQuietForksBehindPillOrInlineToggle() {
        // Case 1: Active parent with only quiet children -> tucked behind parent's pill (no extra row).
        let activeParentItems = [
            Self.item("p", isActive: true),
            Self.item("c1", forkedFrom: "p", isActive: false),
            Self.item("g1", forkedFrom: "c1", isActive: false),
        ]
        let folded1 = PCodeSidebarForkTree.layoutNodes(
            items: activeParentItems,
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        #expect(folded1.count == 1)
        if case .item(let pEntry) = folded1[0] {
            #expect(pEntry.id == "p")
            #expect(pEntry.isCollapsed)
            #expect(pEntry.collapseControl == .activeQuiet(count: 2, isExpanded: false))
        } else {
            Issue.record("Expected parent item")
        }

        // Expanding "p" reveals both c1 and its grandchild g1 cleanly without re-folding g1.
        let expanded1 = PCodeSidebarForkTree.layoutNodes(
            items: activeParentItems,
            expandedActiveParents: ["p"],
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        let expanded1IDs = expanded1.compactMap { node -> String? in
            if case .item(let entry) = node { return entry.id }
            return nil
        }
        #expect(expanded1IDs == ["p", "c1", "g1"])
        if case .item(let pEntry) = expanded1[0] {
            #expect(!pEntry.isCollapsed)
            #expect(pEntry.collapseControl == .activeQuiet(count: 2, isExpanded: true))
        }

        // Case 2: Mixed children (c1 active, c2 + g2 quiet) -> c1 visible + inline quiet toggle row.
        let mixedItems = [
            Self.item("p", isActive: false),
            Self.item("c1", forkedFrom: "p", tier: 0, isActive: true),
            Self.item("c2", forkedFrom: "p", tier: 4, isActive: false),
            Self.item("g2", forkedFrom: "c2", tier: 4, isActive: false),
        ]
        let mixedFolded = PCodeSidebarForkTree.layoutNodes(
            items: mixedItems,
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        #expect(mixedFolded.count == 3)
        if case .item(let pEntry) = mixedFolded[0],
           case .item(let c1Entry) = mixedFolded[1],
           case .quietToggle(let toggle) = mixedFolded[2] {
            #expect(pEntry.id == "p")
            #expect(pEntry.collapseControl == .none)
            #expect(c1Entry.id == "c1")
            #expect(c1Entry.depth == 1)
            #expect(c1Entry.isFirstSibling)
            #expect(!c1Entry.isLastSibling) // trunk continues into quiet toggle below
            #expect(toggle.parentSessionID == "p")
            #expect(toggle.hiddenDirectCount == 1)
            #expect(toggle.hiddenTotalCount == 2)
            #expect(toggle.depth == 1)
            #expect(!toggle.isFirstSibling)
            #expect(toggle.isLastSibling)
        } else {
            Issue.record("Expected [parent, active child, quiet toggle]")
        }

        // Expanding "p" replaces the inline toggle with c2 + g2 and shows the hide pill on "p"
        // with the exact count of idle forks it hides (`quietTotal == 2`).
        let mixedExpanded = PCodeSidebarForkTree.layoutNodes(
            items: mixedItems,
            expandedActiveParents: ["p"],
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        let mixedExpandedIDs = mixedExpanded.compactMap { node -> String? in
            if case .item(let entry) = node { return entry.id }
            return nil
        }
        #expect(mixedExpandedIDs == ["p", "c1", "c2", "g2"])
        if case .item(let pEntry) = mixedExpanded[0] {
            #expect(pEntry.collapseControl == .activeQuiet(count: 2, isExpanded: true))
        }

        // With 2 active children + 1 idle child, expanded pill count must be 1 (quietTotal), not 3 (direct.count).
        let twoActiveOneIdle = PCodeSidebarForkTree.layoutNodes(
            items: [
                Self.item("p", tier: 4, isActive: false),
                Self.item("a1", forkedFrom: "p", tier: 0, isActive: true),
                Self.item("a2", forkedFrom: "p", tier: 2, isActive: true),
                Self.item("q1", forkedFrom: "p", tier: 4, isActive: false),
            ],
            expandedActiveParents: ["p"],
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        if case .item(let pEntry) = twoActiveOneIdle[0] {
            #expect(pEntry.collapseControl == .activeQuiet(count: 1, isExpanded: true))
        } else {
            Issue.record("Expected parent entry")
        }

        // Selecting an expanded idle fork (isActive = true, same idle tier 4) keeps sibling order stable
        // instead of jumping the selected fork above its earlier idle siblings.
        let selectedIdleExpanded = PCodeSidebarForkTree.layoutNodes(
            items: [
                Self.item("p", tier: 2, isActive: true),
                Self.item("f1", forkedFrom: "p", tier: 4, isActive: false),
                Self.item("f2", forkedFrom: "p", tier: 4, isActive: false),
                Self.item("f3", forkedFrom: "p", tier: 4, isActive: true), // selected!
            ],
            expandedActiveParents: ["p"],
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        let selectedIdleIDs = selectedIdleExpanded.compactMap { node -> String? in
            if case .item(let entry) = node { return entry.id }
            return nil
        }
        #expect(selectedIdleIDs == ["p", "f1", "f2", "f3"])
        if case .item(let pEntry) = selectedIdleExpanded[0] {
            #expect(pEntry.collapseControl == .activeQuiet(count: 2, isExpanded: true))
        }

        // Case 3: All children active -> no collapse pill and no quiet toggle.
        let allActive = PCodeSidebarForkTree.layoutNodes(
            items: [
                Self.item("p", isActive: false),
                Self.item("c1", forkedFrom: "p", isActive: true),
            ],
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        #expect(allActive.count == 2)
        if case .item(let pEntry) = allActive[0], case .item(let c1Entry) = allActive[1] {
            #expect(pEntry.collapseControl == .none)
            #expect(c1Entry.isFirstSibling && c1Entry.isLastSibling)
        }
    }

    @Test func lollipopCycleBreaksOnlyBackEdgeAndPreservesTail() {
        // tail -> a <-> b: cycle is between a and b, so tail should remain nested under a.
        let out = PCodeSidebarForkTree.layout(items: [
            Self.item("tail", forkedFrom: "a"),
            Self.item("a", forkedFrom: "b"),
            Self.item("b", forkedFrom: "a"),
        ])
        #expect(out.count == 3)
        let tail = out.first { $0.id == "tail" }
        #expect(tail?.depth ?? 0 >= 1)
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
        // A prompt goes with the fork, so a turn the source is running stays under it.
        #expect(
            PCodeComposerSession.spawnArguments(
                resume: nil,
                trust: nil,
                fork: PCodeForkSpawnOptions(sourceSessionID: "parent-1", keepsRunningTurn: true)
            ) == ["--host", "--spawn-only", "-c", "parent-1", "--fork", "--worktree", "--fork-keep-turn"]
        )
    }

    // MARK: - Mid-turn Fork Draft

    @Test func forkDraftGoesOnlyIntoAnIdleEmptyComposer() {
        let offers = PCodeComposerSession.offersForkDraft
        #expect(offers("ask again", "", false, false))
        #expect(!offers("", "", false, false))
        #expect(!offers("ask again", "typed already", false, false))
        #expect(!offers("ask again", "", true, false))
        #expect(!offers("ask again", "", false, true))
    }

    @Test func forkSheetSaysARunningTipComesBackAsADraft() {
        let running = Self.makeTree(records: [
            ["kind": "turn_started", "run_id": "t1", "prompt": "Initial setup"],
            ["kind": "Message", "run_id": "t1", "markdown": "Set up project"],
            ["kind": "turn_completed", "run_id": "t1"],
            ["kind": "turn_started", "run_id": "t2", "parent_id": "t1", "prompt": "Add sqlite cache"],
            ["kind": "Message", "run_id": "t2", "markdown": "Looking at the store"],
        ])
        let options = PCodeForkTurnList.snapshot(from: running, sourceIsWorking: true).options
        #expect(options.map(\.id) == ["t2", "t1"])
        #expect(options[0].subtitle == PCodeForkPointOption.unansweredHint)
        #expect(options[1].subtitle == "Set up project")

        // A tip a crash left unfinished is forked as it is, for /continue.
        #expect(PCodeForkTurnList.snapshot(from: running).options[0].subtitle == "Looking at the store")

        // Once it has ended, the tip is an answer like any other.
        var ended = running
        ended.consume(record: ["kind": "turn_completed", "run_id": "t2"])
        let settled = PCodeForkTurnList.snapshot(from: ended, sourceIsWorking: true).options
        #expect(settled[0].subtitle == "Looking at the store")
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
