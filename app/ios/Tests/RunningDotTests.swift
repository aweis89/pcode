import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

@MainActor
struct RunningDotTests {
    /// The pulse never ends, so whatever its animation picks up lags for the better part of a
    /// second. While a window is resized that is where the dot is, and it wandered off its line.
    @Test(.enabled(if: !UIAccessibility.isReduceMotionEnabled, "Nothing pulses with Reduce Motion on"))
    func thePulseDoesNotAnimateWhereTheDotIs() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        // Measured from a still neighbour: what is on screen can be frames behind the layout.
        let host = UIHostingController(rootView: Color.clear.overlay {
            HStack { Color.black.frame(width: 6, height: 6); RunningDot() }
        }.ignoresSafeArea())
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let root = try #require(window.rootViewController?.view)
        root.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        try await Task.sleep(for: .milliseconds(300))

        @MainActor func gap() throws -> CGFloat {
            let marks = Self.marks(in: host.view.layer).map { mark in
                let shown = mark.presentation() ?? mark
                return shown.convert(CGPoint(x: shown.bounds.midX, y: 0), to: host.view.layer.presentation()).x
            }
            try #require(marks.count == 2)
            return abs(marks[1] - marks[0])
        }
        let start = try gap()
        #expect(start > 0)
        var farthest: CGFloat = 0
        // Long enough to cross a turn of the pulse, which is when it picks up a move.
        for step in 1...120 {
            host.view.frame.size.width = 100 + CGFloat(step) * 2
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            farthest = max(farthest, abs(try gap() - start))
        }
        #expect(farthest < 2, "\(farthest) pt from its place")
    }

    /// The innermost small layers: the neighbour and the dot are all there is.
    private static func marks(in layer: CALayer) -> [CALayer] {
        let inner = (layer.sublayers ?? []).flatMap { marks(in: $0) }
        return inner.isEmpty && layer.bounds.width > 0 && layer.bounds.width <= 14 ? [layer] : inner
    }
}
