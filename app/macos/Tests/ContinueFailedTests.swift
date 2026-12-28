import AppKit
import Combine
import Foundation
import Testing
@testable import Pcode

struct ContinueFailedTests {
    private func info(_ status: String, daysAgo: Double = 0) throws -> SessionInfo {
        let updated = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: -daysAgo * 86400))
        let json = #"{"id":"s","workspace":"/tmp","updated":"\#(updated)","turns":1,"status":"\#(status)"}"#
        return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
    }

    @Test func onlyFailedTurnsWorthResuming() throws {
        func offered(_ info: SessionInfo, acknowledged: String? = nil, locked: Bool = false) -> Bool {
            SidebarRowFacts(
                historyByID: ["s": info], lockedRunningIDs: locked ? ["s"] : [],
                acknowledgedFailures: acknowledged.map { ["s": $0] } ?? [:]
            ).canContinueFailure(.recent(info))
        }
        #expect(try offered(info("failed")) && offered(info("interrupted")))
        // Ended mid-turn, unless something still runs it.
        #expect(try offered(info("running")) && !offered(info("running"), locked: true))
        #expect(try !offered(info("completed")))
        // Dismissed, or left behind long ago.
        #expect(try !offered(info("failed"), acknowledged: "1:failed"))
        #expect(try !offered(info("failed", daysAgo: 90)))
    }

    @Test @MainActor func offeredForSeveralUntilDismissed() {
        let offer = FailedSessionsOffer()
        offer.update(failed: ["a"])
        #expect(offer.count == nil)
        offer.update(failed: ["a", "b"])
        #expect(offer.count == 2)
        offer.dismiss()
        #expect(offer.count == nil)
        offer.update(failed: ["a", "b", "c"])
        #expect(offer.count == nil)
        offer.update(failed: ["a", "b", "c", "d"])
        #expect(offer.count == 4)
        // "a" ran again, and then failed again.
        offer.update(failed: ["b"])
        offer.update(failed: ["a", "b", "c"])
        #expect(offer.count == 3)
    }

    @Test @MainActor func followsTheWorkspace() async throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let offer = workspace.failedOffer
        offer.follow(workspace)
        offer.update(failed: ["gone", "too"])
        workspace.objectWillChange.send()
        try await Task.sleep(for: .milliseconds(700))
        #expect(offer.count == nil)
    }

    @Test func saysHowItWent() {
        #expect(FailedSessionsOffer.outcome(continued: 3, missed: 0) == "Continuing 3 sessions")
        #expect(FailedSessionsOffer.outcome(continued: 1, missed: 2) == "Continuing 1 session, couldn’t reach 2")
        #expect(FailedSessionsOffer.outcome(continued: 0, missed: 2) == "Nothing continued, couldn’t reach 2")
    }

    @Test @MainActor func continuesEveryFailedSessionOnce() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let root = Paths.normalize("/tmp/continue-\(UUID())")
        let panes = (0..<4).map { index in
            let hostID = "c03b001\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: "failed-\(index)")
        }
        defer { panes.forEach { $0.composer.stop() } }
        workspace.presentedSpaceID = workspace.spaceStore.activeSpaceID
        workspace.resources.panes = panes
        let states = [("idle", "failed"), ("idle", "interrupted"), ("idle", "done"), ("working", "failed")]
        workspace.resources.allHostStatuses = Dictionary(uniqueKeysWithValues: states.enumerated().map { index, state in
            ("failed-\(index)", HostStatus(
                hostID: "c03b001\(index)", pid: 1, sessionID: "failed-\(index)", state: state.0, title: "",
                outcome: state.1, turns: 1, unseen: false, updated: Date().timeIntervalSince1970))
        })
        #expect(workspace.sidebarList.continuableRows.count == 2)

        workspace.continueAllFailed()
        let sent = ComposerSession.Outgoing.command("/continue")
        #expect(panes.map(\.composer.outbox) == [[sent], [sent], [], []])
        #expect(workspace.failedOffer.outcome == "Continuing 2 sessions")

        // They wait for their hosts: no second /continue.
        #expect(workspace.sidebarList.continuableRows.isEmpty)
        workspace.continueAllFailed()
        #expect(panes.map(\.composer.outbox.count) == [1, 1, 0, 0])
    }
}
