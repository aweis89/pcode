import AppKit
import Foundation
import Testing
@testable import Pcode

/// What the menu bar item and the App Intents say about sessions, and what they may answer.
@MainActor
struct AgentStatusTests {
    private func item(
        _ id: String, _ state: AgentStatusItem.State, since: TimeInterval? = nil, detail: String = "",
        paneID: UUID? = nil, approval: AgentStatusItem.Approval? = nil
    ) -> AgentStatusItem {
        AgentStatusItem(
            id: id, sessionID: id, paneID: paneID, title: "T-\(id)", project: "acme", state: state, detail: detail,
            since: since.map { Date(timeIntervalSince1970: $0) }, approval: approval)
    }

    private func approval(code: String = "npm install", _ resolve: @escaping (PendingApproval.Choice) -> Void = { _ in })
        -> PendingApproval {
        PendingApproval(
            title: "Run this?", message: "Needs the network.", detail: "Once", allowLabel: "Allow",
            denyLabel: "Deny", code: code, resolve: resolve)
    }

    private func pane(_ name: String) -> SessionPane {
        let composer = ComposerSession(
            directory: "/tmp", resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001")
        return SessionPane(composer: composer, directory: "/tmp", projectPath: "/tmp", sessionID: name)
    }

    private func workspace(_ panes: [SessionPane]) throws -> Workspace {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        workspace.resources.panes = panes
        return workspace
    }

    @Test func aMessageFromSiriNeedsAnOpenSession() throws {
        let pane = pane("open-\(UUID())")
        let workspace = try workspace([pane])
        #expect(throws: SiriPromptError.noOpenSession) {
            try AppPromptBackend.send("Go on", toOpenSessionOf: workspace)
        }
        workspace.selected = pane.id
        #expect(try AppPromptBackend.send("Go on", toOpenSessionOf: workspace).hasPrefix("Sent to"))
        #expect(pane.composer.hasSentInput)
    }

    @Test func aQuietSessionIsListedOnlyWhileUnread() {
        #expect(AgentStatusItem.state(.waiting, isUnread: false) == .needsYou)
        #expect(AgentStatusItem.state(.failed, isUnread: false) == .failed)
        #expect(AgentStatusItem.state(.running, isUnread: true) == .running)
        #expect(AgentStatusItem.state(.idle, isUnread: true) == .finished)
        #expect(AgentStatusItem.state(.idle, isUnread: false) == nil)
    }

    @Test func theLongestWaitComesFirstAndOtherwiseTheNewest() {
        let sorted = AgentStatusItem.sorted([
            item("old-run", .running, since: 1), item("new-run", .running, since: 9),
            item("new-wait", .needsYou, since: 8), item("old-wait", .needsYou, since: 2),
            item("done", .finished, since: 20), item("bad", .failed, since: 5),
        ])
        #expect(sorted.map(\.id) == ["old-wait", "new-wait", "bad", "new-run", "old-run", "done"])
    }

    @Test func onlyWaitingSessionsPutANumberInTheMenuBar() {
        func badge(_ items: [AgentStatusItem]) -> String { StatusMenu.badge(AgentStatusSummary(items)).count }
        #expect(badge([item("a", .running), item("b", .finished), item("c", .failed)]) == "")
        #expect(badge([item("a", .needsYou), item("b", .needsYou), item("c", .running)]) == "2")
        #expect(StatusMenu.badge(AgentStatusSummary([])).symbol == "terminal")
    }

    @Test func summaryWording() {
        #expect(AgentStatusSummary([]).text == "Nothing running")
        #expect(AgentStatusSummary([item("a", .needsYou), item("b", .running)]).text == "1 needs you, 1 running")
        #expect(PcodeIntentSupport.needsMeText([item("b", .running)]) == "Nothing needs you. 1 running.")
        let many = (1...5).map { item("\($0)", .needsYou, detail: "Allow?") }
        let text = PcodeIntentSupport.needsMeText(many)
        #expect(text.hasPrefix("5 sessions need you. T-1: Allow?"))
        #expect(text.hasSuffix("and 2 more"))
    }

    @Test func aConfirmationShowsTheWholeCommand() {
        let long = String(repeating: "x", count: 5000) + " && rm -rf /"
        let shown = AgentStatusItem.Approval(approval(code: long))
        #expect(shown.fullText.contains(long))
        #expect(shown.fullText.contains("Needs the network."))
    }

    @Test func anMCPRequestNamesItsServer() {
        let request = PendingApproval(
            mcpServer: "sheets", mcpToken: "t", title: "MCP request", message: "Delete?", detail: "",
            allowLabel: "Accept", denyLabel: "Decline", resolve: { _ in })
        #expect(AgentStatusItem.Approval(request).title == "MCP request from sheets")
    }

    @Test func anOpenApprovalIsListedAndAnsweredOnce() async throws {
        let pane = pane("ask-\(UUID())")
        let workspace = try workspace([pane])
        let store = AgentStatusStore()
        store.start(workspace)
        var choices: [PendingApproval.Choice] = []
        pane.composer.pendingApproval = approval { choices.append($0) }
        for _ in 0..<100 where pane.activity != .waiting { try await Task.sleep(for: .milliseconds(20)) }

        let item = try #require(store.current(pane.sessionID ?? ""))
        #expect(item.state == .needsYou)
        let shown = try #require(item.approval)
        #expect(shown.code == "npm install")
        #expect(store.resolve(shown, of: item, allow: true))
        #expect(!store.resolve(shown, of: item, allow: true))
        #expect(choices == [.accept])
    }

    /// A shortcut runs behind whatever the user is looking at.
    @Test func startingASessionFromOutsideLeavesTheSelectionAlone() throws {
        let shown = pane("shown-\(UUID())")
        let workspace = try workspace([shown])
        workspace.selected = shown.id
        #expect(workspace.startSession(directory: "/no/such/folder", prompt: "Hi") == nil)
        #expect(workspace.panes.count == 1)
        #expect(workspace.selected == shown.id)
    }

    /// The request the user read was replaced before they allowed it: the new one stays open.
    @Test func aStaleApprovalNeverAnswersItsReplacement() throws {
        let pane = pane("stale-\(UUID())")
        let workspace = try workspace([pane])
        let store = AgentStatusStore()
        store.start(workspace)
        var choices: [PendingApproval.Choice] = []
        let read = AgentStatusItem.Approval(approval(code: "ls"))
        pane.composer.pendingApproval = approval(code: "rm -rf /") { choices.append($0) }
        #expect(!store.resolve(read, of: item("x", .needsYou, paneID: pane.id, approval: read), allow: true))
        #expect(choices.isEmpty)
        #expect(pane.composer.pendingApproval?.code == "rm -rf /")
    }
}
