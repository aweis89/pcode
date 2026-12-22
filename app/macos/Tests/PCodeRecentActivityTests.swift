import Foundation
import Testing
@testable import Pcode

@Suite
struct PCodeRecentActivityTests {
    private func host(_ state: String, at time: Double, waiting: Bool = false) -> PCodeHostStatus {
        PCodeHostStatus(
            hostID: "h", pid: 1, sessionID: "s", state: state, title: "", outcome: "", turns: 1,
            unseen: false, updated: time, waitingForUser: waiting)
    }

    @Test func runningTurnMovesOnceAndKeepsItsPlaceUntilItFinishes() {
        let previous = Date(timeIntervalSince1970: 100)
        let start = Date(timeIntervalSince1970: 200)
        let checkpoint = Date(timeIntervalSince1970: 300)
        #expect(PCodeSidebarRowFacts.recentActivityDate(
            host: host("working", at: 200), updated: previous, completed: previous, created: nil) == start)
        #expect(PCodeSidebarRowFacts.recentActivityDate(
            host: host("working", at: 200, waiting: true), updated: checkpoint, completed: previous,
            created: nil) == start)
        #expect(PCodeSidebarRowFacts.recentActivityDate(
            host: host("idle", at: 400), updated: checkpoint, completed: nil,
            created: nil) == Date(timeIntervalSince1970: 400))
    }

    @Test func staleHostOrStartupDoesNotDisplaceRealActivity() {
        let saved = Date(timeIntervalSince1970: 200)
        let live = Date(timeIntervalSince1970: 300)
        #expect(PCodeSidebarRowFacts.recentActivityDate(
            host: host("starting", at: 400), updated: saved, completed: nil, created: nil) == saved)
        #expect(PCodeSidebarRowFacts.recentActivityDate(
            host: host("idle", at: 100), updated: saved, completed: live, created: nil) == live)
        #expect(PCodeSidebarRowFacts.recentActivityDate(
            host: host("working", at: 0), updated: nil, completed: nil, created: saved) == saved)
        #expect(PCodeSidebarRowFacts.recentActivityDate(
            host: nil, updated: saved, completed: nil, created: nil) == saved)
    }
}
