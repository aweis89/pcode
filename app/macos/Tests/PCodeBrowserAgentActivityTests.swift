import Foundation
import Testing
@testable import Ghostty

struct PCodeBrowserAgentActivityTests {
    typealias Feed = PCodeBrowserActivityFeed
    typealias Activity = PCodeBrowserAssistant.Activity

    private func tab(_ title: String, closable: Bool = true) -> Feed.TabItem {
        Feed.TabItem(id: UUID(), title: title, host: "\(title.lowercased()).example.com", closable: closable)
    }

    @Test func ordersActiveRequestsFirstThenNewestFinished() {
        let a = tab("Service A")
        let b = tab("Service B")
        let oldDone = Activity(id: "t1", title: "Old task", state: .done, tabIDs: [a.id], startedAt: Date(timeIntervalSince1970: 10))
        let running = Activity(id: "t2", title: "Comparing plans", state: .running, tabIDs: [a.id, b.id], startedAt: Date(timeIntervalSince1970: 20))
        let newDone = Activity(id: "t3", title: "Newer task", state: .done, tabIDs: [b.id], startedAt: Date(timeIntervalSince1970: 30))

        let feed = Feed(activities: [oldDone, running, newDone], tabsByID: [a.id: a, b.id: b])
        #expect(feed.entries.map(\.id) == ["t2", "t3", "t1"])
        #expect(feed.hasActive)
        #expect(!feed.hasAttention)
        #expect(feed.hasFinished)
        #expect(feed.finishedIDs == ["t3", "t1"])
    }

    @Test func dismissedIDsHideOnlyFinishedRequestsNeverActiveOnes() {
        let waiting = Activity(id: "t1", title: "Sign in", state: .needsHuman, tabIDs: [], startedAt: Date())
        let done = Activity(id: "t2", title: "Summary", state: .done, tabIDs: [], startedAt: Date())
        let failed = Activity(id: "t3", title: "Broken", state: .failed, tabIDs: [], startedAt: Date())

        let feed = Feed(activities: [waiting, done, failed], tabsByID: [:], dismissedIDs: ["t1", "t2"])
        #expect(feed.entries.map(\.id) == ["t1", "t3"])
        #expect(feed.hasAttention)
    }

    @Test func deduplicatesTabsDropsClosedTabsAndProtectsNonClosableTabs() {
        let loose = tab("Scratch", closable: true)
        let pinned = tab("Pinned", closable: false)
        let closedID = UUID()
        let act = Activity(id: "t1", title: "Research", state: .done, tabIDs: [loose.id, closedID, pinned.id, loose.id], startedAt: Date())

        let feed = Feed(activities: [act], tabsByID: [loose.id: loose, pinned.id: pinned])
        let entry = feed.entries.first
        #expect(entry?.tabs.map(\.id) == [loose.id, pinned.id])
        #expect(entry?.closableTabIDs == [loose.id])
    }

    @Test func capsFinishedEntriesToMaxFinished() {
        let acts = (1...7).map { i in
            Activity(id: "t\(i)", title: "Task \(i)", state: .done, tabIDs: [], startedAt: Date(timeIntervalSince1970: Double(i)))
        }
        let feed = Feed(activities: acts, tabsByID: [:], maxFinished: 3)
        #expect(feed.entries.map(\.id) == ["t7", "t6", "t5"])
        // Clear must dismiss every finished item, not just the visible 3.
        #expect(feed.finishedIDs == ["t7", "t6", "t5", "t4", "t3", "t2", "t1"])
    }

    @Test func statusLabelsMatchStates() {
        let cases: [(Activity.State, String, Bool, Bool)] = [
            (.running, "Working", true, false),
            (.waitingApproval, "Needs approval", true, true),
            (.paused, "Paused", true, false),
            (.needsHuman, "Waiting for sign-in", true, true),
            (.done, "Done", false, false),
            (.cancelled, "Stopped", false, false),
            (.failed, "Failed", false, false),
        ]
        for (state, label, active, attention) in cases {
            let entry = Feed.Entry(id: "x", title: "T", state: state, tabs: [])
            #expect(entry.statusLabel == label)
            #expect(entry.isActive == active)
            #expect(entry.needsAttention == attention)
        }
    }
}
