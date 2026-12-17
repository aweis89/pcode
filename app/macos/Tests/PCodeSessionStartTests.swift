import Foundation
import Testing
@testable import Ghostty

/// The rules behind what the Files tab's viewer shows before a session's first edit
/// (`PCodeSessionStartView`).
struct PCodeSessionStartTests {
    @Test func showsOnlyWhileTheSessionHasNoEditsAndNothingElseToShow() {
        func shows(
            edits: Bool = false, filter: PCodeFileListFilter = .changed, scope: PCodeDiffScope = .session,
            mode: PCodeFileViewerMode = .diff, openFile: Bool = false
        ) -> Bool {
            PCodeSessionStart.showsInViewer(
                hasSessionEdits: edits, filter: filter, scope: scope, viewerMode: mode, hasOpenFile: openFile)
        }

        // The session's empty diff, and the tree with no file picked.
        #expect(shows())
        #expect(shows(filter: .all, mode: .source))
        #expect(shows(mode: .source))
        // A remembered branch scope doesn't matter while the list is the tree.
        #expect(shows(filter: .all, scope: .branch, mode: .source))

        // Edits, the branch's own list, one edit from the transcript, or a file being read.
        #expect(!shows(edits: true))
        #expect(!shows(edits: true, filter: .all, mode: .source))
        #expect(!shows(scope: .branch))
        #expect(!shows(scope: .singleEdit(callID: "c1")))
        #expect(!shows(filter: .all, mode: .source, openFile: true))
        #expect(!shows(mode: .source, openFile: true))
    }

    @Test func titleFollowsWhatTheSessionHasDone() {
        #expect(PCodeSessionStart.title(isBlank: true, readCount: 0) == "New session")
        #expect(PCodeSessionStart.title(isBlank: false, readCount: 0) == "No edits by this session yet")
        // The session's own edits and a tree that was already dirty are told apart.
        #expect(PCodeSessionStart.subtitle(isBlank: false, readCount: 0).contains("this session"))
        #expect(PCodeSessionStart.subtitle(isBlank: false, readCount: 3).contains("This session hasn't edited"))
        #expect(PCodeSessionStart.workingTreeTitle.contains("working-tree"))
        #expect(PCodeSessionStart.workingTreeDetail.contains("outside this session"))
        #expect(PCodeSessionStart.title(isBlank: false, readCount: 3) == "Reading")
        #expect(PCodeSessionStart.subtitle(isBlank: false, readCount: 3).contains("read so far"))
        #expect(
            PCodeSessionStart.subtitle(isBlank: true, readCount: 0)
                == PCodeSessionStart.subtitle(isBlank: false, readCount: 0))
        // One symbol per title.
        let symbols = [(true, 0), (false, 0), (false, 3)].map {
            PCodeSessionStart.symbol(isBlank: $0.0, readCount: $0.1)
        }
        #expect(Set(symbols).count == 3)
    }

    @Test func backlogListsOnlyTasksASessionCouldStart() {
        let tasks = [
            PCodeTask(id: "open", title: "Open"),
            PCodeTask(id: "done", title: "Done", done: true),
            PCodeTask(id: "started", title: "Started", sessionID: "s1"),
            PCodeTask(id: "starting", title: "Starting"),
            PCodeTask(id: "blocked", title: "Blocked", blockedBy: ["open"]),
            PCodeTask(id: "unblocked", title: "Unblocked", blockedBy: ["done"]),
            PCodeTask(
                id: "archived", title: "Archived",
                extra: [PCodeTaskExtraField(key: "archived", value: "true")]),
        ]
        let backlog = PCodeSessionStart.backlog(tasks: tasks, startingIDs: ["starting"])
        #expect(backlog.shown.map(\.id) == ["open", "unblocked"])
        #expect(backlog.more == 0)

        let many = (1...8).map { PCodeTask(id: "t\($0)", title: "Task \($0)") }
        let capped = PCodeSessionStart.backlog(tasks: many, startingIDs: [], limit: 5)
        #expect(capped.shown.map(\.id) == ["t1", "t2", "t3", "t4", "t5"])
        #expect(capped.more == 3)
        #expect(PCodeSessionStart.backlog(tasks: [], startingIDs: []).shown.isEmpty)
    }

    @Test func workingTreeSummaryIsQuietWhenClean() {
        #expect(PCodeSessionStart.workingTreeSummary(uncommitted: 0, branchChanged: 0, baseBranch: "main") == nil)
        #expect(
            PCodeSessionStart.workingTreeSummary(uncommitted: 1, branchChanged: 1, baseBranch: "main")
                == "1 uncommitted file")
        #expect(
            PCodeSessionStart.workingTreeSummary(uncommitted: 3, branchChanged: 12, baseBranch: "main")
                == "3 uncommitted files · 12 changed since main")
        #expect(
            PCodeSessionStart.workingTreeSummary(uncommitted: 0, branchChanged: 4, baseBranch: "master")
                == "4 changed since master")
        // No base branch: the branch list is the working tree, so it isn't counted twice.
        #expect(
            PCodeSessionStart.workingTreeSummary(uncommitted: 2, branchChanged: 5, baseBranch: nil)
                == "2 uncommitted files")
    }

    @Test func summariesStayOnOneLine() {
        #expect(PCodeSessionStart.modelSummary(model: "", effort: "high") == nil)
        #expect(PCodeSessionStart.modelSummary(model: "opus", effort: "") == "opus")
        #expect(PCodeSessionStart.modelSummary(model: "opus", effort: "high") == "opus · high")
    }

    @Test func instructionPathsReadAsTheSessionSeesThem() {
        let home = "/Users/me"
        let session = "/Users/me/p/app"
        #expect(
            PCodeSessionStart.displayPath("/Users/me/p/app/AGENTS.md", sessionDirectory: session, home: home)
                == "AGENTS.md")
        #expect(
            PCodeSessionStart.displayPath("/Users/me/p/app/docs/AGENTS.md", sessionDirectory: session, home: home)
                == "docs/AGENTS.md")
        #expect(
            PCodeSessionStart.displayPath("/Users/me/AGENTS.md", sessionDirectory: session, home: home)
                == "~/AGENTS.md")
        #expect(
            PCodeSessionStart.displayPath("/etc/agents/AGENTS.md", sessionDirectory: session, home: home)
                == "/etc/agents/AGENTS.md")
        // A sibling whose name starts the same is not inside the session's directory.
        #expect(
            PCodeSessionStart.displayPath("/Users/me/p/app2/AGENTS.md", sessionDirectory: session, home: home)
                == "~/p/app2/AGENTS.md")
    }
}
