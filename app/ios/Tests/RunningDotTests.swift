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
        // Other suites can hold up the main actor.
        for _ in 0..<300 where Self.marks(in: host.view.layer).count < 2 { try await Task.sleep(for: .milliseconds(10)) }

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

    @Test
    func pulseUsesCoreAnimationWithCappedFrameRateAndStopsOffscreenOrWithReduceMotion() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let root = try #require(window.rootViewController?.view)

        let dot = PulsingDotView(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
        dot.configure(diameter: 8.4, quiet: false, scheme: .dark, pulses: true)
        let shape = try #require(dot.layer.sublayers?.first as? CAShapeLayer)
        // Not in a window yet: no animation attached while offscreen.
        #expect(shape.animation(forKey: PulsingDotView.pulseKey) == nil)

        root.addSubview(dot)
        dot.layoutIfNeeded()
        let anim = try #require(shape.animation(forKey: PulsingDotView.pulseKey) as? CABasicAnimation)
        #expect(anim.keyPath == "opacity")
        #expect(anim.autoreverses)
        #expect(anim.repeatCount == .infinity)
        #expect(!anim.isRemovedOnCompletion)
        #expect(anim.preferredFrameRateRange.maximum <= 24)
        #expect(anim.preferredFrameRateRange.preferred == 20)

        // Switching to Reduce Motion stops the pulse and restores full opacity.
        dot.configure(diameter: 8.4, quiet: false, scheme: .dark, pulses: false)
        #expect(shape.animation(forKey: PulsingDotView.pulseKey) == nil)
        #expect(shape.opacity == 1)

        // Re-enabling starts it again; detaching from the window stops it.
        dot.configure(diameter: 8.4, quiet: false, scheme: .dark, pulses: true)
        #expect(shape.animation(forKey: PulsingDotView.pulseKey) != nil)
        dot.removeFromSuperview()
        #expect(shape.animation(forKey: PulsingDotView.pulseKey) == nil)
    }

    @Test
    func quietModeDrawsHollowCircleAndActiveDrawsSolid() throws {
        let dot = PulsingDotView(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
        let shape = try #require(dot.layer.sublayers?.first as? CAShapeLayer)

        dot.configure(diameter: 8.4, quiet: false, scheme: .light, pulses: false)
        dot.layoutIfNeeded()
        let lightFill = try #require(shape.fillColor)
        #expect(shape.strokeColor == nil)
        #expect(shape.lineWidth == 0)
        #expect(shape.path != nil)
        #expect(abs(shape.frame.midX - dot.bounds.midX) < 0.01)
        #expect(abs(shape.frame.midY - dot.bounds.midY) < 0.01)

        // Flipping color scheme updates the ink color even when quiet stays unchanged.
        dot.configure(diameter: 8.4, quiet: false, scheme: .dark, pulses: false)
        let darkFill = try #require(shape.fillColor)
        #expect(darkFill != lightFill)

        dot.configure(diameter: 8.4, quiet: true, scheme: .dark, pulses: false)
        dot.layoutIfNeeded()
        #expect(shape.fillColor == nil)
        #expect(shape.strokeColor != nil)
        #expect(shape.lineWidth == PulsingDotView.strokeWidth)
        #expect(shape.path != nil)

        // A tiny quiet dot fills rather than stroking an empty inset oval.
        dot.configure(diameter: 2.0, quiet: true, scheme: .dark, pulses: false)
        dot.layoutIfNeeded()
        #expect(shape.fillColor != nil)
        #expect(shape.strokeColor == nil)
    }

    /// The innermost small layers: the neighbour and the dot are all there is.
    private static func marks(in layer: CALayer) -> [CALayer] {
        let inner = (layer.sublayers ?? []).flatMap { marks(in: $0) }
        return inner.isEmpty && layer.bounds.width > 0 && layer.bounds.width <= 14 ? [layer] : inner
    }
}
