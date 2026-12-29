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
    /// the 2-slot layout (no Running tray). N rows take 28 + 46N, or 56 + 46N with a line
    /// for more under them.
    private func measure(
        list: CGFloat,
        running: Int? = nil,
        footer: CGFloat,
        customFooterHeight: CGFloat? = nil,
        readLevel: SidebarReadLevel? = nil,
        totalHeight: CGFloat = 600
    ) -> MeasuredFrames {
        var frames = MeasuredFrames()
        let space = "sidebar-footer-test"
        let host = NSHostingView(rootView: SidebarFooterLayout(
            footerCustomHeight: customFooterHeight, readLevel: readLevel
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
        #expect(frames.running.height == 120)
        // Running touches the top of Done, with open space beneath the top list's 100pt rows.
        #expect(frames.running.minY == 449)
        #expect(frames.footer.minY == 569)

        // Many runs above collapsed Done use what a short To Do leaves free: 469pt, so 8 rows.
        let shortToDo = measure(list: 100, running: 20, footer: 31)
        #expect(shortToDo.running.height == 424)
        #expect(shortToDo.list.height == 145)

        // With a long To Do they get half of the room above Done, 284.5pt: 4 rows.
        let bothLong = measure(list: 600, running: 20, footer: 31)
        #expect(bothLong.running.height == 240)
        #expect(bothLong.list.height == 329)
    }

    @Test func openDoneLeavesRunningWholeRowsOrOneLine() {
        // Two rows fit above open Done.
        #expect(measure(list: 100, running: 2, footer: 2000).running.height == 120)

        // Six fit nowhere: 200pt holds three and the line for the rest.
        let some = measure(list: 100, running: 6, footer: 2000)
        #expect(some.footer.height == 300)
        #expect(some.running.height == 194)
        #expect(some.list.height == 106)

        // A long To Do keeps its half. The other 150pt just hold two rows and the line.
        #expect(measure(list: 500, running: 6, footer: 2000).running.height == 148)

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
        #expect(RunningTray.fit(3, in: 147) == .line)
        #expect(RunningTray.fit(3, in: 148) == .rows(2))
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
        #expect(host.fittingSize.height <= RunningTray.rowHeight)
    }

    @Test func draggingDoneResizesPastAndBelowHalfWithinBounds() {
        // Dragged up past half: expands to requested 440pt, Running rides on top.
        let taller = measure(list: 100, running: 1, footer: 2000, customFooterHeight: 440)
        #expect(taller.footer.height == 440)
        #expect(taller.running.height == 74)
        #expect(taller.list.height == 86)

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

    @Test func readOpensOneLevelAtATime() {
        func read(_ level: SidebarReadLevel, running: Int? = 3, list: CGFloat = 150) -> MeasuredFrames {
            measure(list: list, running: running, footer: 2000, readLevel: level, totalHeight: 800)
        }
        // Three runs take 166pt. Everything above Read shows in full, and Read has the rest.
        let first = read(.belowRunning)
        #expect(first.list.height == 150)
        #expect(first.running.height == 166)
        #expect(first.footer.height == 484)

        // Running gives up its rows, and none of the room goes to a half share of them.
        let second = read(.belowList, list: 300)
        #expect(second.list.height == 300)
        #expect(second.running.height == 28)
        #expect(second.footer.height == 472)

        let third = read(.full)
        #expect(third.list.height == 112)
        #expect(third.running.height == 28)
        #expect(third.footer.height == 660)
        // A list shorter than what is kept for it leaves no gap.
        #expect(read(.full, list: 60).footer.height == 712)

        // At the same level, Read grows as sessions leave Unread and as runs end.
        #expect(read(.belowRunning, list: 104).footer.height == 530)
        #expect(read(.belowRunning, running: nil).footer.height == 650)
    }

    @Test func openReadKeepsItsLevelAsSessionsMove() {
        func read(_ list: CGFloat, running: Int, custom: CGFloat? = nil) -> MeasuredFrames {
            measure(list: list, running: running, footer: 2000, customFooterHeight: custom,
                    readLevel: .belowRunning, totalHeight: 800)
        }
        // Four sessions and the header take 221pt. With less room than that Read keeps them, first
        // at Running's expense, and doesn't go on to cover the list.
        #expect(read(413, running: 3).footer.height == 221)
        let short = read(460, running: 3)
        #expect(short.footer.height == 221)
        #expect(short.list.height >= 460)
        #expect(read(600, running: 3).footer.height == 221)

        // More rows above never make Read taller.
        let byList = stride(from: CGFloat(50), through: 700, by: 46).map { read($0, running: 3).footer.height }
        #expect(byList == byList.sorted(by: >))
        let byRuns = (1...12).map { read(300, running: $0).footer.height }
        #expect(byRuns == byRuns.sorted(by: >))

        // With fewer than four sessions, all of them are enough.
        #expect(measure(list: 600, running: 3, footer: 120, readLevel: .belowRunning, totalHeight: 800).footer.height == 120)

        // At a dragged height, Running keeps its share beside a long list.
        #expect(read(600, running: 3, custom: 200).running.height == 166)
    }

    @Test func theArrowsStepBetweenLevelsThatDiffer() {
        func room(list: CGFloat, running: Int?, read: CGFloat = 2000) -> SidebarReadLevel.Room {
            .init(total: 800, list: list, runningRows: running, read: read)
        }
        let all = room(list: 200, running: 3)  // 434, 572, 660
        #expect(all.level(above: 0) == .belowRunning)
        #expect(all.level(above: 434) == .belowList)
        #expect(all.level(above: 572) == .full)
        #expect(all.full == 660)
        #expect(all.level(below: 660) == .belowList)
        #expect(all.level(below: 572) == .belowRunning)
        #expect(all.level(below: 434) == nil)
        // From a dragged height, to the nearest level either way.
        #expect(all.level(above: 300) == .belowRunning)
        #expect(all.level(below: 500) == .belowRunning)

        // With nothing running, the first two levels are one, and it is the first.
        let idle = room(list: 200, running: nil)  // 600, 600, 720
        #expect(idle.level(above: 600) == .full)
        #expect(idle.level(below: 720) == .belowRunning)
        #expect(idle.level(below: 600) == nil)

        // A press skips a level without room for four sessions.
        let busy = room(list: 420, running: 5)  // 122, 352, 660
        #expect(busy.level(above: 0) == .belowList)
        #expect(busy.level(below: 660) == .belowList)
        #expect(busy.level(below: 352) == nil)
        #expect(room(list: 600, running: 3).level(above: 0) == .full)
        // Unless there are only that many.
        #expect(room(list: 420, running: 5, read: 120).level(above: 0) == .belowRunning)
    }

    @Test func draggingReadToAllItsRowsKeepsItAutomatic() {
        #expect(SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 520, totalHeight: 800, footerIdeal: 500, listIdeal: 100, automaticHeight: 500) == nil)
        #expect(SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 520, totalHeight: 800, footerIdeal: 500, listIdeal: 400, automaticHeight: 400) == 500)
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
        #expect(tightWithRunning.list == 21)
    }

    @Test func upwardDividerControlsGrowOnUpArrow() {
        #expect(DividerControls.Growth.up.step(for: .upArrow) == 20)
        #expect(DividerControls.Growth.up.step(for: .downArrow) == -20)
        #expect(DividerControls.Growth.up.step(for: .leftArrow) == nil)
    }

    @Test func doneTrayShowsPersistentResizeGripOnlyWhenOpenAndResizable() {
        // Done has no step chevrons, so it shows a persistent grip whenever open and resizable.
        #expect(SidebarReadLevel.showsPersistentResizeGrip(canResize: true, hasStepControls: false))
        #expect(!SidebarReadLevel.showsPersistentResizeGrip(canResize: false, hasStepControls: false))
        // Read uses always-visible step chevrons rather than a redundant grip.
        #expect(!SidebarReadLevel.showsPersistentResizeGrip(canResize: true, hasStepControls: true))
    }

    @Test func readLevelAccessibilityValuesDescribeCollapsedLevelsAndCustomHeights() {
        #expect(SidebarReadLevel.accessibilityValue(
            collapsed: true, level: .belowRunning, hasCustomHeight: false
        ) == "Collapsed")
        #expect(SidebarReadLevel.accessibilityValue(
            collapsed: false, level: .belowRunning, hasCustomHeight: false
        ) == "Expanded, below running sessions")
        #expect(SidebarReadLevel.accessibilityValue(
            collapsed: false, level: .belowList, hasCustomHeight: false
        ) == "Expanded, below session list")
        #expect(SidebarReadLevel.accessibilityValue(
            collapsed: false, level: .full, hasCustomHeight: false
        ) == "Expanded, full height")
        #expect(SidebarReadLevel.accessibilityValue(
            collapsed: false, level: .belowRunning, hasCustomHeight: true, renderedHeight: 240.4
        ) == "Expanded, custom height, 240 points")
        #expect(SidebarReadLevel.accessibilityValue(
            collapsed: false, level: .belowRunning, hasCustomHeight: true
        ) == "Expanded, custom height")
    }

    @Test func collapsingOrReopeningReadClearsStaleCustomDragHeight() {
        // User opens Read, drags to a custom height, then collapses it.
        var state = SidebarReadLevel.TrayState(level: .belowRunning, customHeight: 180, collapsed: false)
        state.transition(to: nil)
        #expect(state.collapsed)
        #expect(state.customHeight == 0)
        #expect(state.level == .belowRunning)

        // Stepping up from collapsed opens to the target level with customHeight cleared.
        state.transition(to: .belowList)
        #expect(!state.collapsed)
        #expect(state.level == .belowList)
        #expect(state.customHeight == 0)

        // Even if a stale customHeight existed on disk before a fork link reveals a Read session,
        // reopening for reveal clears it so the tray uses its intended level.
        var stale = SidebarReadLevel.TrayState(level: .belowList, customHeight: 145, collapsed: true)
        stale.reopenForReveal()
        #expect(!stale.collapsed)
        #expect(stale.customHeight == 0)
        #expect(stale.level == .belowList)
    }
}
