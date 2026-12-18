import Foundation
import Testing
@testable import Ghostty

struct PCodeShellTabsTests {
    @Test func closingATabKeepsAnAdjacentTabActive() {
        func next(_ removed: Int, _ active: Int, _ remaining: Int) -> Int {
            PCodeSessionPane.activeShellIndex(afterRemoving: removed, active: active, remaining: remaining)
        }
        // Closing the active tab moves to its right neighbour, or left when it was last.
        #expect(next(1, 1, 2) == 1)
        #expect(next(2, 2, 2) == 1)
        // Closing a tab before the active one keeps the same tab active.
        #expect(next(0, 2, 2) == 1)
        // Closing a tab after the active one changes nothing.
        #expect(next(2, 0, 2) == 0)
        // Closing the only tab leaves index 0.
        #expect(next(0, 0, 0) == 0)
    }

    @Test func tabLabelPrefersTitleThenDirectoryName() {
        #expect(PCodeShellTab.label(title: "  vim  ", pwd: "/tmp/a", fallback: "/b") == "vim")
        #expect(PCodeShellTab.label(title: "", pwd: "/tmp/proj", fallback: "/b") == "proj")
        #expect(PCodeShellTab.label(title: "", pwd: nil, fallback: "/Users/me/repo") == "repo")
    }

    @Test func longLabelsLoseTheirMiddle() {
        let long = String(repeating: "a", count: 20) + String(repeating: "b", count: 20)
        let label = PCodeShellTab.label(title: long, pwd: nil, fallback: "/")
        #expect(label.count == PCodeShellTab.maxLabelLength)
        #expect(label.hasPrefix("aaaa") && label.hasSuffix("bbbb") && label.contains("…"))
    }
}
