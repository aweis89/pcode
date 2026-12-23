import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// How the sidebar shares its height between the session list and the open Done section.
@Suite
@MainActor
struct PCodeSidebarFooterLayoutTests {
    /// The footer's height in a 600pt sidebar, for a list and a footer with this much content.
    private func footerHeight(list: CGFloat, footer: CGFloat) -> CGFloat {
        var measured: CGFloat = -1
        let host = NSHostingView(rootView: PCodeSidebarFooterLayout {
            ScrollView(.vertical) { Color.clear.frame(height: list) }
            VStack(spacing: 0) {
                Color.clear.frame(height: 30)
                ScrollView(.vertical) { Color.clear.frame(height: footer - 30) }
            }
            .background(GeometryReader { geometry in
                let _ = measured = geometry.size.height
                Color.clear
            })
        }
        .frame(width: 240, height: 600))
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        host.layoutSubtreeIfNeeded()
        return measured
    }

    @Test func longFooterFillsWhatAShortListLeaves() {
        #expect(footerHeight(list: 100, footer: 2000) == 500)
    }

    @Test func footerTakesOnlyTheRoomItNeeds() {
        #expect(footerHeight(list: 100, footer: 200) == 200)
        #expect(footerHeight(list: 100, footer: 400) == 400)
        #expect(footerHeight(list: 2000, footer: 200) == 200)
    }

    @Test func twoLongListsShareTheSidebar() {
        #expect(footerHeight(list: 2000, footer: 2000) == 300)
    }
}
