import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// How the sidebar shares its height between the top session list, the bottom-anchored
/// Running tray, and the Done footer.
@Suite
@MainActor
struct SidebarFooterLayoutTests {
    private struct MeasuredFrames {
        var list = CGRect.zero
        var running = CGRect.zero
        var footer = CGRect.zero
    }

    /// Measure placed frames inside a 600pt sidebar. `running` is how many sessions run, nil for
    /// the 2-slot layout (no Running tray). N rows take 28 + 45.5N, or 56 + 45.5N with a line
    /// for more under them.
    private func measure(
        list: CGFloat,
        running: Int? = nil,
        footer: CGFloat,
        customFooterHeight: CGFloat? = nil,
        totalHeight: CGFloat = 600
    ) -> MeasuredFrames {
        var frames = MeasuredFrames()
        let space = "sidebar-footer-test"
        let host = NSHostingView(rootView: SidebarFooterLayout(
            footerCustomHeight: customFooterHeight
        ) {
            ScrollView(.vertical) { Color.clear.frame(height: list) }
                .background(GeometryReader { geometry in
                    let _ = frames.list = geometry.frame(in: .named(space))
                    Color.clear
                })
            if let running {
                Color.clear
                .layoutValue(key: RunningTray.RowCount.self, value: running)
                .background(GeometryReader { geometry in
                    let _ = frames.running = geometry.frame(in: .named(space))
                    Color.clear
                })
            }
            VStack(spacing: 0) {
                Color.clear.frame(height: min(31, footer))
                if footer > 31 {
                    ScrollView(.vertical) { Color.clear.frame(height: footer - 31) }
                }
            }
            .background(GeometryReader { geometry in
                let _ = frames.footer = geometry.frame(in: .named(space))
                Color.clear
            })
        }
        .coordinateSpace(name: space)
        .frame(width: 240, height: totalHeight))
        host.frame = NSRect(x: 0, y: 0, width: 240, height: totalHeight)
        host.layoutSubtreeIfNeeded()
        return frames
    }

    @Test func openDoneCapsAtHalfByDefault() {
        let shortList = measure(list: 100, footer: 2000)
        #expect(shortList.footer.height == 300)
        #expect(shortList.list.height == 300)

        let longList = measure(list: 2000, footer: 2000)
        #expect(longList.footer.height == 300)
        #expect(longList.list.height == 300)
    }

    @Test func footerTakesOnlyTheRoomItNeeds() {
        #expect(measure(list: 100, footer: 200).footer.height == 200)
        #expect(measure(list: 2000, footer: 200).footer.height == 200)
        #expect(measure(list: 100, footer: 31).footer.height == 31)
    }

    @Test func runningSitsAtTheBottomAboveCollapsedDone() {
        let frames = measure(list: 100, running: 2, footer: 31)
        #expect(frames.footer.height == 31)
        #expect(frames.running.height == 119)
        // Running touches the top of Done, with open space beneath the top list's 100pt rows.
        #expect(frames.running.minY == 450)
        #expect(frames.footer.minY == 569)

        // Many runs above collapsed Done use what a short To Do leaves free: 469pt, so 9 rows.
        let shortToDo = measure(list: 100, running: 20, footer: 31)
        #expect(shortToDo.running.height == 465.5)
        #expect(shortToDo.list.height == 103.5)

        // With a long To Do they get half of the room above Done, 284.5pt: 5 rows.
        let bothLong = measure(list: 600, running: 20, footer: 31)
        #expect(bothLong.running.height == 283.5)
        #expect(bothLong.list.height == 285.5)
    }

    @Test func openDoneLeavesRunningWholeRowsOrOneLine() {
        // Two rows fit above open Done.
        #expect(measure(list: 100, running: 2, footer: 2000).running.height == 119)

        // Six fit nowhere: 200pt holds three and the line for the rest.
        let some = measure(list: 100, running: 6, footer: 2000)
        #expect(some.footer.height == 300)
        #expect(some.running.height == 192.5)
        #expect(some.list.height == 107.5)

        // A long To Do keeps its half. The other 150pt just hold two rows and the line.
        #expect(measure(list: 500, running: 6, footer: 2000).running.height == 147)

        // Less, and Running is one line. The list gets everything else.
        let line = measure(list: 500, running: 6, footer: 2000, totalHeight: 500)
        #expect(line.footer.height == 250)
        #expect(line.running.height == 28)
        #expect(line.list.height == 222)

        // Folded by the user, it is that line whatever the room.
        #expect(measure(list: 100, running: 0, footer: 31).running.height == 28)
    }

    @Test func theHeightGivenToRunningSaysWhatItShows() {
        for count in 1...14 {
            for room in stride(from: CGFloat(20), through: 700, by: 3.5) {
                let shown = RunningTray.fit(count, in: room)
                let height = RunningTray.height(shown, of: count)
                #expect(RunningTray.fit(count, in: height) == shown)
                #expect(height <= room + 0.5 || shown == .line)
            }
        }
        #expect(RunningTray.fit(1, in: 60) == .line)
        #expect(RunningTray.fit(1, in: 80) == .rows(1))
        // Never one row out of several.
        #expect(RunningTray.fit(3, in: 146) == .line)
        #expect(RunningTray.fit(3, in: 147) == .rows(2))
    }

    @Test func theOpenSessionIsAlwaysAmongTheRowsShown() {
        func split(_ open: Int?, _ shown: Int) -> [[Int]] {
            let parts = RunningTray.split(Array(1...6), showing: shown) { $0 == open }
            return [parts.shown, parts.hidden]
        }
        #expect(split(nil, 3) == [[1, 2, 3], [4, 5, 6]])
        #expect(split(2, 3) == [[1, 2, 3], [4, 5, 6]])
        #expect(split(5, 3) == [[1, 2, 5], [3, 4, 6]])
        #expect(split(6, 6) == [[1, 2, 3, 4, 5, 6], []])
        // One line shows none, so the card has them all.
        #expect(split(5, 0) == [[], [1, 2, 3, 4, 5, 6]])
    }

    /// The tray counts on this to never cut a row.
    @Test func rowsAreAsTallAsTheTrayTakesThemFor() {
        let row = SessionRow(
            title: "Trace slow checkout requests", subtitle: "", folderName: "acme-api", folderPath: "/acme-api",
            isSelected: false, flatSection: .running, onSelect: {}
        ) { EmptyView() }
        let host = NSHostingView(rootView: row.frame(width: 236))
        #expect(host.fittingSize.height == RunningTray.rowHeight)
    }

    @Test func draggingDoneResizesPastAndBelowHalfWithinBounds() {
        // Dragged up past half: expands to requested 440pt, Running rides on top.
        let taller = measure(list: 100, running: 1, footer: 2000, customFooterHeight: 440)
        #expect(taller.footer.height == 440)
        #expect(taller.running.height == 73.5)
        #expect(taller.list.height == 86.5)

        // Dragged past the ceiling without Running: preserves minimumTopHeight (80pt).
        let capped = measure(list: 500, footer: 2000, customFooterHeight: 590)
        #expect(capped.footer.height == 520)
        #expect(capped.list.height == 80)

        // Dragged past the ceiling with Running: reserves room for both To Do and Running (140pt).
        let cappedWithRunning = measure(list: 500, running: 11, footer: 2000, customFooterHeight: 590)
        #expect(cappedWithRunning.footer.height == 460)
        #expect(cappedWithRunning.running.height == 28)
        #expect(cappedWithRunning.list.height == 112)

        // Dragged shorter than half: shrinks down to the requested height, floored at minimum.
        let shorter = measure(list: 100, footer: 2000, customFooterHeight: 140)
        #expect(shorter.footer.height == 140)

        let floored = measure(list: 100, footer: 2000, customFooterHeight: 20)
        #expect(floored.footer.height == SidebarFooterLayout.minimumResizableFooterHeight)

        // Never leaves empty space past Done's actual content height.
        let shortContent = measure(list: 100, footer: 160, customFooterHeight: 440)
        #expect(shortContent.footer.height == 160)

        // A collapsed Done bar ignores any stored custom height.
        let collapsed = measure(list: 100, footer: 31, customFooterHeight: 440)
        #expect(collapsed.footer.height == 31)
    }

    @Test func draggingShortDoneUpwardResetsToAutoInsteadOfPinning() {
        // Done content is 160pt (< half of 600pt): dragging up to or past 160pt clears custom height.
        #expect(SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 180, totalHeight: 600, footerIdeal: 160, hasMiddle: false
        ) == nil)
        #expect(SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 160, totalHeight: 600, footerIdeal: 160, hasMiddle: false
        ) == nil)

        // Dragging it smaller than 160pt keeps the explicit shrunk height.
        #expect(SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 110, totalHeight: 600, footerIdeal: 160, hasMiddle: false
        ) == 110)

        // When content overflows half (500pt > 300pt), dragging past half keeps the explicit height.
        #expect(SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 420, totalHeight: 600, footerIdeal: 500, hasMiddle: true
        ) == 420)

        // Respects Running ceiling (600 - 140 = 460pt).
        #expect(SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 550, totalHeight: 600, footerIdeal: 500, hasMiddle: true
        ) == 460)
    }

    @Test func tightContainersProtectCompactBarsAndHandleZeroHeight() {
        let zero = SidebarFooterLayout.resolveHeights(
            totalHeight: 0, listIdeal: 100, runningRows: 1, footerIdeal: 200
        )
        #expect(zero == .init(list: 0, middle: 0, footer: 0))

        let tightCollapsedDone = SidebarFooterLayout.resolveHeights(
            totalHeight: 50, listIdeal: 100, runningRows: nil, footerIdeal: 31
        )
        #expect(tightCollapsedDone.footer == 31)
        #expect(tightCollapsedDone.list == 19)

        // Shrinking window with persisted customHeight still protects a collapsed 28pt Running bar.
        let tightWithRunning = SidebarFooterLayout.resolveHeights(
            totalHeight: 140, listIdeal: 200, runningRows: 0, footerIdeal: 500, footerCustomHeight: 440
        )
        #expect(tightWithRunning.middle == 28)
        #expect(tightWithRunning.footer == 91)
        #expect(tightWithRunning.list == 20)
    }

    @Test func upwardDividerControlsGrowOnUpArrow() {
        #expect(DividerControls.Growth.up.step(for: .upArrow) == 20)
        #expect(DividerControls.Growth.up.step(for: .downArrow) == -20)
        #expect(DividerControls.Growth.up.step(for: .leftArrow) == nil)
    }
}
