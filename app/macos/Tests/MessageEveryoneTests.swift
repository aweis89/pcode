import AppKit
import Combine
import Foundation
import Testing
@testable import Pcode

struct MessageEveryoneTests {
    @Test func onlySessionsAtWorkGetIt() throws {
        let json = #"{"id":"s","workspace":"/tmp","updated":"2026-01-01T00:00:00Z","turns":1}"#
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        func atWork(_ state: String, outcome: String = "done", waiting: Bool = false, commands: Int = 0) -> Bool {
            let host = HostStatus(
                hostID: "h", pid: 1, sessionID: "s", state: state, title: "", outcome: outcome, turns: 1,
                unseen: false, updated: 1, waitingForUser: waiting, runningCommands: commands)
            return SidebarRowFacts(historyByID: ["s": info], hosts: ["s": host])
                .isAtWork(.hosted(.init(info: info, host: host)))
        }
        #expect(atWork("working") && atWork("working", waiting: true))
        // Its turn is over, however it ended, but its commands aren't.
        #expect(atWork("idle", commands: 1) && atWork("idle", outcome: "failed", commands: 1))
        // Finished: a message would start a new turn.
        #expect(!atWork("idle") && !atWork("idle", outcome: "failed"))
        // Asked outside a turn, by `/login` say.
        #expect(!atWork("idle", waiting: true))
    }

    @Test @MainActor func aNoticeForFinishedWorkIsDropped() async throws {
        let session = ComposerSession(
            directory: "/tmp", resumeSessionID: nil, launchHostID: "c03b0009", existingHostID: "c03b0009")
        defer { session.stop() }
        session.submitNotice("late")
        #expect(session.outbox.isEmpty)
        session.attachForTesting()
        try await Task.sleep(for: .milliseconds(50))
        // Attached with no turn running: nothing is started.
        #expect(session.outbox.isEmpty)
    }

    @Test func theGridsGhostTextSaysHow() {
        #expect(ComposerSession.gridPlaceholder(SendMode.steering.placeholder()) == "Steer the reply… ⌘↩ sends to all")
        #expect(ComposerSession.gridPlaceholder("Message pcode… / for commands") == "Message pcode… ⌘↩ sends to all")
        #expect(ComposerTextView.action(
            keyCode: 36, characters: "\r", modifiers: .command, onFirstLine: true, onLastLine: true) == .submitToEveryone)
    }

    @Test func saysHowManyItReached() {
        #expect(EveryoneMessage.outcome(sent: 4, missed: 0) == "Sent to 4")
        #expect(EveryoneMessage.outcome(sent: 4, missed: 1) == "Sent to 4, couldn’t reach 1")
        #expect(EveryoneMessage.outcome(sent: 0, missed: 2) == "Not sent, couldn’t reach 2")
        #expect(EveryoneMessage.placeholder(1) == "Message the running session")
        #expect(EveryoneMessage.placeholder(6) == "Message all 6 running sessions")
    }

    @Test @MainActor func goesToEveryWorkingSessionAsSteering() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let root = Paths.normalize("/tmp/everyone-\(UUID())")
        let panes = (0..<3).map { index in
            let hostID = "c03b000\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: "everyone-\(index)")
        }
        defer {
            workspace.browserRegistry.stop()
            for pane in panes { pane.browserStore.teardown(); pane.composer.stop() }
        }
        workspace.presentedSpaceID = workspace.browserRegistry.activeSpaceID
        workspace.resources.panes = panes
        workspace.resources.allHostStatuses = Dictionary(uniqueKeysWithValues: panes.enumerated().map { index, pane in
            let id = pane.sessionID ?? ""
            return (id, HostStatus(
                hostID: "c03b000\(index)", pid: 1, sessionID: id, state: index == 2 ? "idle" : "working",
                title: "", outcome: "", turns: 1, unseen: false, updated: 1))
        })
        panes.forEach { $0.composer.attachForTesting() }
        // One session's own next send would interrupt: that is not for this message.
        panes[0].composer.selectSendMode("interrupt")
        var submits = 0
        let watching = panes[0].composer.userSubmits.sink { _ in submits += 1 }
        defer { watching.cancel() }

        workspace.everyoneMessage.draft = "  \n"
        workspace.messageEveryone()
        #expect(panes.allSatisfy { $0.composer.outbox.isEmpty })

        // Literal, even when it looks like a command.
        workspace.everyoneMessage.draft = "/tmp is full, clean up \n"
        workspace.messageEveryone()
        let sent = ComposerSession.Outgoing.submit(text: "/tmp is full, clean up", mode: "steering")
        #expect(panes.map(\.composer.outbox) == [[sent], [sent], []])
        #expect(panes[0].composer.nextSendMode == "interrupt" && submits == 0)
        #expect(workspace.everyoneMessage.draft.isEmpty && workspace.everyoneMessage.outcome == "Sent to 2")

        // From a tile's own editor, only while the grid is open.
        let editor = panes[0].composer.editor.textView
        editor.string = "disk is full"
        workspace.everyoneMessage.draft = "kept"
        panes[0].composer.sendDraftToEveryone(through: workspace)
        #expect(editor.string.isEmpty && panes[1].composer.outbox.count == 2 && workspace.everyoneMessage.draft == "kept")
        editor.string = "/compact"
        panes[0].composer.sendDraftToEveryone(through: workspace)
        #expect(editor.string == "/compact" && panes[1].composer.outbox.count == 2)

        // Only the grid's focused tile: not another session peeked at over it.
        #expect(!workspace.sendsToEveryone(from: panes[0]))
        var grid = RunningGrid(returnSplit: SessionSplit())
        grid.update(running: [panes[0].id, panes[1].id], replaceable: [], exists: { _ in true })
        workspace.runningGrid = grid
        workspace.selected = panes[0].id
        #expect(panes.map(workspace.sendsToEveryone) == [true, false, false])
        workspace.runningGrid = nil

        // One in a plain terminal has no host: opening it would fork it.
        let json = #"{"id":"terminal","workspace":"\#(root)","updated":"2026-01-01T00:00:00Z","turns":1}"#
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        #expect(workspace.attachInBackground(.recent(info)) == nil && workspace.panes.count == 3)
    }
}
