import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// How the sidebar shares its height between the top session list, the bottom-anchored
/// Running tray, and the Done footer.
@Suite
@MainActor
struct PCodeSidebarFooterLayoutTests {
    private struct MeasuredFrames {
        var list = CGRect.zero
        var running = CGRect.zero
        var footer = CGRect.zero
    }

    /// Measure placed frames inside a 600pt sidebar. Pass `running: nil` for the 2-slot
    /// layout (no Running tray).
    private func measure(
        list: CGFloat,
        running: CGFloat? = nil,
        footer: CGFloat,
        customFooterHeight: CGFloat? = nil,
        totalHeight: CGFloat = 600
    ) -> MeasuredFrames {
        var frames = MeasuredFrames()
        let space = "sidebar-footer-test"
        let host = NSHostingView(rootView: PCodeSidebarFooterLayout(
            footerCustomHeight: customFooterHeight
        ) {
            ScrollView(.vertical) { Color.clear.frame(height: list) }
                .background(GeometryReader { geometry in
                    let _ = frames.list = geometry.frame(in: .named(space))
                    Color.clear
                })
            if let running {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 28)
                    ScrollView(.vertical) { Color.clear.frame(height: max(0, running - 28)) }
                }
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
        let frames = measure(list: 100, running: 120, footer: 31)
        #expect(frames.footer.height == 31)
        #expect(frames.running.height == 120)
        #expect(frames.list.height == 449)
        // Running touches the top of Done, with open space beneath the top list's 100pt rows.
        #expect(frames.running.minY == 449)
        #expect(frames.footer.minY == 569)

        // Overflowing Running above collapsed Done uses what a short To Do leaves free.
        let shortToDoLongRunning = measure(list: 100, running: 600, footer: 31)
        #expect(shortToDoLongRunning.footer.height == 31)
        #expect(shortToDoLongRunning.list.height == 100)
        #expect(shortToDoLongRunning.running.height == 469)

        // When both To Do and Running overflow above collapsed Done, they split the room above Done.
        let bothLong = measure(list: 600, running: 600, footer: 31)
        #expect(bothLong.footer.height == 31)
        #expect(bothLong.list.height == 284.5)
        #expect(bothLong.running.height == 284.5)
    }

    @Test func runningFloatsDirectlyOnTopOfOpenDone() {
        let frames = measure(list: 100, running: 120, footer: 2000)
        #expect(frames.footer.height == 300)
        #expect(frames.running.height == 120)
        #expect(frames.list.height == 180)
        #expect(frames.running.minY == 180)
        #expect(frames.footer.minY == 300)
    }

    @Test func overflowingToDoAndRunningShareTheSpaceAboveDone() {
        // Both exceed half of the 300pt above open Done -> split evenly (150 each).
        let bothLong = measure(list: 500, running: 500, footer: 2000)
        #expect(bothLong.footer.height == 300)
        #expect(bothLong.running.height == 150)
        #expect(bothLong.list.height == 150)

        // Short To Do lets a long Running tray use what To Do leaves free above Done.
        let shortToDo = measure(list: 80, running: 500, footer: 2000)
        #expect(shortToDo.footer.height == 300)
        #expect(shortToDo.list.height == 80)
        #expect(shortToDo.running.height == 220)
    }

    @Test func draggingDoneResizesPastAndBelowHalfWithinBounds() {
        // Dragged up past half: expands to requested 440pt, Running rides on top.
        let taller = measure(list: 100, running: 80, footer: 2000, customFooterHeight: 440)
        #expect(taller.footer.height == 440)
        #expect(taller.running.height == 80)
        #expect(taller.list.height == 80)

        // Dragged past the ceiling without Running: preserves minimumTopHeight (80pt).
        let capped = measure(list: 500, footer: 2000, customFooterHeight: 590)
        #expect(capped.footer.height == 520)
        #expect(capped.list.height == 80)

        // Dragged past the ceiling with Running: reserves room for both To Do and Running (140pt).
        let cappedWithRunning = measure(list: 500, running: 500, footer: 2000, customFooterHeight: 590)
        #expect(cappedWithRunning.footer.height == 460)
        #expect(cappedWithRunning.running.height == 70)
        #expect(cappedWithRunning.list.height == 70)

        // Dragged shorter than half: shrinks down to the requested height, floored at minimum.
        let shorter = measure(list: 100, footer: 2000, customFooterHeight: 140)
        #expect(shorter.footer.height == 140)

        let floored = measure(list: 100, footer: 2000, customFooterHeight: 20)
        #expect(floored.footer.height == PCodeSidebarFooterLayout.minimumResizableFooterHeight)

        // Never leaves empty space past Done's actual content height.
        let shortContent = measure(list: 100, footer: 160, customFooterHeight: 440)
        #expect(shortContent.footer.height == 160)

        // A collapsed Done bar ignores any stored custom height.
        let collapsed = measure(list: 100, footer: 31, customFooterHeight: 440)
        #expect(collapsed.footer.height == 31)
    }

    @Test func draggingShortDoneUpwardResetsToAutoInsteadOfPinning() {
        // Done content is 160pt (< half of 600pt): dragging up to or past 160pt clears custom height.
        #expect(PCodeSidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 180, totalHeight: 600, footerIdeal: 160, hasMiddle: false
        ) == nil)
        #expect(PCodeSidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 160, totalHeight: 600, footerIdeal: 160, hasMiddle: false
        ) == nil)

        // Dragging it smaller than 160pt keeps the explicit shrunk height.
        #expect(PCodeSidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 110, totalHeight: 600, footerIdeal: 160, hasMiddle: false
        ) == 110)

        // When content overflows half (500pt > 300pt), dragging past half keeps the explicit height.
        #expect(PCodeSidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 420, totalHeight: 600, footerIdeal: 500, hasMiddle: true
        ) == 420)

        // Respects Running ceiling (600 - 140 = 460pt).
        #expect(PCodeSidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: 550, totalHeight: 600, footerIdeal: 500, hasMiddle: true
        ) == 460)
    }

    @Test func tightContainersProtectCompactBarsAndHandleZeroHeight() {
        let zero = PCodeSidebarFooterLayout.resolveHeights(
            totalHeight: 0, listIdeal: 100, middleIdeal: 50, footerIdeal: 200
        )
        #expect(zero == .init(list: 0, middle: 0, footer: 0))

        let tightCollapsedDone = PCodeSidebarFooterLayout.resolveHeights(
            totalHeight: 50, listIdeal: 100, middleIdeal: 0, footerIdeal: 31
        )
        #expect(tightCollapsedDone.footer == 31)
        #expect(tightCollapsedDone.list == 19)

        // Shrinking window with persisted customHeight still protects a collapsed 29pt Running bar.
        let tightWithRunning = PCodeSidebarFooterLayout.resolveHeights(
            totalHeight: 140, listIdeal: 200, middleIdeal: 29, footerIdeal: 500, footerCustomHeight: 440
        )
        #expect(tightWithRunning.middle == 29)
        #expect(tightWithRunning.footer == 91)
        #expect(tightWithRunning.list == 20)
    }

    @Test func upwardDividerControlsGrowOnUpArrow() {
        #expect(PCodeDividerControls.Growth.up.step(for: .upArrow) == 20)
        #expect(PCodeDividerControls.Growth.up.step(for: .downArrow) == -20)
        #expect(PCodeDividerControls.Growth.up.step(for: .leftArrow) == nil)
    }
}
