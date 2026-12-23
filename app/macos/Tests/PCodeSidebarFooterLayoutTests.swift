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

        // Dragged past the ceiling: preserves minimumTopHeight (80pt) above Done.
        let capped = measure(list: 500, footer: 2000, customFooterHeight: 590)
        #expect(capped.footer.height == 520)
        #expect(capped.list.height == 80)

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

    @Test func compactFooterBarNeverClipsInTightContainer() {
        let heights = PCodeSidebarFooterLayout.resolveHeights(
            totalHeight: 50, listIdeal: 100, middleIdeal: 0, footerIdeal: 31
        )
        #expect(heights.footer == 31)
        #expect(heights.list == 19)
    }

    @Test func upwardDividerControlsGrowOnUpArrow() {
        #expect(PCodeDividerControls.Growth.up.step(for: .upArrow) == 20)
        #expect(PCodeDividerControls.Growth.up.step(for: .downArrow) == -20)
        #expect(PCodeDividerControls.Growth.up.step(for: .leftArrow) == nil)
    }
}
