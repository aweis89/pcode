import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeLiveActivityDockTests {
    @Test func dockIsDefaultAndInlinePersists() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PCodeTranscriptPreferences(defaults: defaults)
        #expect(preferences.dockActivity)
        preferences.dockActivity = false
        #expect(!PCodeTranscriptPreferences(defaults: defaults).dockActivity)
        preferences.dockActivity = true
        #expect(PCodeTranscriptPreferences(defaults: defaults).dockActivity)
    }

    @Test func keepsOriginalJobAcrossWatchesAndOrdersByStart() {
        let rows = PCodeDockActivityRow.live(agents: [
            .init(id: "done", role: "Finished", status: .completed),
            .init(id: "ask", role: "Review", status: .waiting, createdSequence: 2),
            .init(id: "work", role: "Build", activityPhase: "Testing", createdSequence: 3),
        ], commands: [
            .init(id: "job:j82", command: "build", isBackgroundJob: true, createdSequence: 4),
            .init(id: "launch", command: "build", detail: "Installing", isBackgroundJob: true,
                  createdSequence: 1, jobID: "j82"),
            .init(id: "foreground", command: "pwd"),
            .init(id: "child", parentCallID: "work", command: "test", isBackgroundJob: true),
            .init(id: "settled", command: "build", status: .failed, isBackgroundJob: true),
        ])
        #expect(rows.map(\.callID) == ["launch", "ask", "work"])
        #expect(rows.map(\.title) == ["Installing", "Review", "Build"])
        #expect(rows.filter(\.waiting).map(\.callID) == ["ask"])
        #expect(rows.last?.detail == "Testing")
    }
}
