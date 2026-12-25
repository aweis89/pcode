import AppKit
import Combine
import Foundation
import Testing
@testable import Pcode

struct MessageEveryoneTests {
    private func status(
        _ activity: SessionPane.Activity, flagOnly: Bool = false, commands: Int = 0
    ) -> SidebarStatus.Resolution {
        .init(activity: activity, hasUnderlyingFailure: false, isFailureAcknowledged: false, failureReason: nil,
              waitsOnFlagOnly: flagOnly, runningCommands: commands)
    }

    @Test func onlySessionsAtWorkGetIt() {
        #expect(EveryoneMessage.reaches(status(.running)))
        #expect(EveryoneMessage.reaches(status(.waiting)))
        #expect(EveryoneMessage.reaches(status(.idle, commands: 1)))
        // Finished: a message would start a new turn.
        #expect(!EveryoneMessage.reaches(status(.idle)))
        #expect(!EveryoneMessage.reaches(status(.waiting, flagOnly: true)))
        #expect(!EveryoneMessage.reaches(status(.failed)))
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
        // One in a plain terminal has no host: opening it would fork it.
        let json = #"{"id":"terminal","workspace":"\#(root)","updated":"2026-01-01T00:00:00Z","turns":1}"#
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        #expect(workspace.attachInBackground(.recent(info)) == nil && workspace.panes.count == 3)
        #expect(workspace.everyoneMessage.draft.isEmpty && workspace.everyoneMessage.outcome == "Sent to 2")
    }
}
