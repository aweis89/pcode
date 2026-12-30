import SwiftUI
import Testing

@testable import Pcode

/// The room the title bar gives a session's changes (`WorkStatus.swift`).
@MainActor
struct SteadyIdealWidthTests {
    private func width(offered: CGFloat) -> CGFloat {
        let status = SteadyIdealWidth(minIdeal: 184, leaving: 100) {
            ViewThatFits(in: .horizontal) {
                Color.clear.frame(width: 160, height: 20)
                Color.clear.frame(width: 90, height: 20)
            }
        }
        return NSHostingController(rootView: status).sizeThatFits(in: CGSize(width: offered, height: 20)).width
    }

    @Test func theStatusDropsItsWordsBeforeTheNamesRunOut() {
        #expect(width(offered: 270) == 160)
        // The words alone would fit, but leave the project and branch 80 pt.
        #expect(width(offered: 240) == 90)
        #expect(width(offered: 60) == 90)
    }

    @Test func theAttachmentsNameThemselvesOnlyWhereThatFits() {
        func width(offered: CGFloat, showsWords: Bool = true) -> CGFloat {
            NSHostingController(rootView: SessionAssetsLabel(count: 3, showsWords: showsWords))
                .sizeThatFits(in: CGSize(width: offered, height: 20)).width
        }
        let named = width(offered: 300)
        let bare = width(offered: 300, showsWords: false)
        #expect(named > bare)
        #expect(width(offered: named - 1) == bare)
    }
}
