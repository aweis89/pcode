import AppKit
import Foundation
import Testing
@testable import Ghostty

@Suite
struct PCodeWorkTypesTests {
    @Test func draftOnlyBuildsFlatMetadata() {
        let fields = PCodeWorkDraft(name: "RFC: sign-off\nboard: false", objective: "Get agreement",
                                    workflow: "Ask reviewers", involve: "On conflict", result: "List decisions")
        #expect(fields.suggestedSlug == "rfc-sign-off-board-false")
        #expect(fields.markdown.hasPrefix("---\nname: RFC: sign-off board: false\n---\n"))
        #expect(fields.markdown.contains("## Objective\nGet agreement"))
        #expect(fields.markdown.contains("## Workflow\nAsk reviewers"))
        #expect(fields.markdown.contains("## When to involve me\nOn conflict"))
        #expect(fields.markdown.contains("## Result\nList decisions"))
        #expect(PCodeWorkDraft.validSlug(String(repeating: "a", count: 64)))
        for slug in ["", "../a", "Name", "a--b", "-x", "x\n", String(repeating: "a", count: 65)] {
            #expect(!PCodeWorkDraft.validSlug(slug))
        }
    }

    @Test func targetUsesTheLiveCheckoutNotTheTaskLaunchFolder() {
        var host = PCodeHostClientState()
        host.sessionID = "s1"
        host.workspace = "/project/.worktrees/s1"
        let checkout = PCodeWorkTarget.checkout(sessionID:host:saved:)
        #expect(checkout("s1", host, "/project") == host.workspace)
        #expect(checkout("s1", nil, host.workspace) == host.workspace)
        #expect(checkout("s2", host, "/project/.worktrees/s2") == nil)
        #expect(checkout(nil, host, nil) == nil)
        #expect(checkout("s1", nil, nil) == nil)
    }

    @MainActor @Test func targetRejectsAChangedCheckoutOrConversation() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = PCodeWorkspace(ghostty: ghostty)
        let root = PCodeWorkspace.normalizePath("/tmp/work-\(UUID())")
        let id = UUID().uuidString.lowercased()
        let composer = PCodeComposerSession(directory: root, resumeSessionID: nil, launchHostID: "cafe1234")
        let pane = PCodeSessionPane(composer: composer, directory: root, sessionID: id)
        defer {
            workspace.browserRegistry.stop()
            pane.browserStore.teardown()
            composer.stop()
        }
        workspace.resources.panes = [pane]
        #expect(PCodeWorkTarget(.pane(pane), in: workspace).project.isEmpty)
        let checkout = root + "/.worktrees/one"
        composer.receive("session_state", [["session_id": id, "workspace": checkout]], [:])
        let target = PCodeWorkTarget(.pane(pane), in: workspace)
        #expect(target.project == checkout)
        #expect(target.stillInCheckout(in: workspace))
        #expect(!target.canSend(to: composer)) // Requested ID, not attached yet.
        composer.attachForTesting()
        #expect(target.canSend(to: composer))
        composer.receive("session_state", [["session_id": "fork", "workspace": checkout]], [:])
        #expect(!target.canSend(to: composer))
        composer.receive("session_state", [["session_id": id, "workspace": root]], [:])
        #expect(!target.canSend(to: composer))
        #expect(!target.stillInCheckout(in: workspace))
        composer.receive("session_state", [["session_id": id, "workspace": checkout]], [:])
        pane.sessionID = "another"
        #expect(!target.stillInCheckout(in: workspace))
    }

    @Test func submitsSessionSlashCommandsOnly() {
        #expect(PCodeWorkPrompt.start("rfc").command("  Review\npart 2 ") == "/work rfc Review\npart 2")
        #expect(PCodeWorkPrompt.start("rfc").command(" ") == nil)
        #expect(PCodeWorkPrompt.start("a b").command("task") == nil)
        #expect(PCodeWorkPrompt.fromSession.command(" ") == "/work-from-session")
        #expect(PCodeWorkPrompt.fromSession.command("reviews") == "/work-from-session reviews")
        #expect(PCodeWorkPrompt.describe.command("") == nil)
        #expect(PCodeWorkPrompt.describe.command("Review RFCs") == "/add-work-type Review RFCs")
    }

    @Test func catalogAndProjectOverridePreserveBytes() throws {
        let project = "/tmp/a project's checkout"
        let markdown = "\u{FEFF}---\r\n# notes\r\nname: RFC\r\n---\r\n$HOME 'β'  \r\n\r\n"
        let cli = PCodeWorkCLI(project: project, trusted: { $0 == project }) { args, stdin in
            #expect(Array(args.prefix(3)) == ["work", "--project", project])
            if args.dropFirst(3).first == "catalog" {
                #expect(Array(args.dropFirst(3)) == ["catalog", "--json"])
                #expect(stdin == nil)
                return PCodeCLIOutput(stdout: #"""
                {"types":[{"slug":"rfc","name":"RFC","description":"","icon":"","scope":"user","board":true,"inbox":false,
                  "version":"v1","markdown":"\ufeff---\r\n# notes\r\nname: RFC\r\n---\r\n$HOME 'β'  \r\n\r\n"}],
                  "policy":"suggest","proposals":[{"id":"p1","slug":"rfc","diff":"+ new","markdown":"new"}]}
                """#, stderr: "", status: 0)
            }
            #expect(Array(args.dropFirst(3)) == ["save", "rfc", "--version", "v1"])
            #expect(stdin == Data(markdown.utf8))
            return PCodeCLIOutput(stdout: "", stderr: "", status: 0)
        }
        let catalog = try cli.catalog()
        #expect(catalog.policy == .suggest)
        #expect(catalog.proposals.first?.diff == "+ new")
        let type = try #require(catalog.types.first)
        #expect(Data(type.markdown.utf8) == Data(markdown.utf8))
        try cli.apply(.save(slug: type.slug, version: type.version, markdown: type.markdown))
    }

    @Test func scopedMaintenanceCommands() throws {
        let cases: [(PCodeWorkCLI.Mutation, [String])] = [
            (.save(slug: "rfc", version: "", markdown: "draft"), ["save", "rfc", "--version", ""]),
            (.restore(slug: "rfc", id: "rev", version: "v2"), ["restore", "rfc", "rev", "--version", "v2"]),
            (.accept("p1"), ["accept", "p1"]), (.reject("p2"), ["reject", "p2"]),
            (.policy(.auto), ["policy", "auto"]), (.policy(.never), ["policy", "never"]),
        ]
        for (mutation, expected) in cases {
            let cli = PCodeWorkCLI(project: "/tmp/project", trusted: { _ in true }) { args, stdin in
                #expect(args == ["work", "--project", "/tmp/project"] + expected)
                #expect(stdin == (expected.first == "save" ? Data("draft".utf8) : nil))
                return PCodeCLIOutput(stdout: "", stderr: "", status: 0)
            }
            try cli.apply(mutation)
        }
    }

    @Test func trustAndConflictErrors() throws {
        let blocked = PCodeWorkCLI(project: "/tmp/project", trusted: { _ in false }) { _, _ in
            Issue.record("Untrusted projects must not launch the CLI")
            return PCodeCLIOutput(stdout: "", stderr: "", status: 0)
        }
        #expect(throws: PCodeWorkCLI.Failure.self) { try blocked.catalog() }
        #expect(throws: PCodeWorkCLI.Failure.self) { try blocked.apply(.accept("proposal")) }
        let cli = PCodeWorkCLI(project: "/tmp/project", trusted: { _ in true }) { args, _ in
            if args.contains("history") {
                #expect(Array(args.suffix(3)) == ["history", "rfc", "--json"])
                return PCodeCLIOutput(stdout: #"[{"id":"rev","created_at":"today","diff":"- old"}]"#, stderr: "", status: 0)
            }
            return PCodeCLIOutput(stdout: "", stderr: "warning\nstale revision\n", status: 1)
        }
        #expect(try cli.history("rfc").first?.id == "rev")
        do {
            try cli.apply(.restore(slug: "rfc", id: "rev", version: "v1"))
            Issue.record("Expected stale restore to fail")
        } catch { #expect(error.localizedDescription == "stale revision") }
    }
}
