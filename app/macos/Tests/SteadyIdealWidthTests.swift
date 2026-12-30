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

    /// The title bar makes room for the word before showing it, from this width.
    @Test(arguments: [1, 3]) func namingATotalTakesTheWidthItReports(total: Int) {
        func width(noun: String?) -> CGFloat {
            let counter = OutputCounter(symbol: "photo.on.rectangle", total: total, noun: noun, isLit: false)
                .modifier(SessionOutputPill(isActive: false, padding: .init()))
            return NSHostingController(rootView: counter).sizeThatFits(in: CGSize(width: 400, height: 20)).width
        }
        let added = width(noun: "attachment") - width(noun: nil)
        #expect(abs(added - OutputCounter.width(of: "attachment", total: total)) <= 1)
    }
}
