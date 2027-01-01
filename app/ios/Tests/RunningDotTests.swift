import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

@MainActor
struct RunningDotTests {
    /// The pulse never ends, so whatever its animation picks up lags for the better part of a
    /// second. While a window is resized that is where the dot is, and it wandered off its line.
    @Test func thePulseDoesNotAnimateWhereTheDotIs() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: Color.clear.overlay { RunningDot() }.ignoresSafeArea())
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let root = try #require(window.rootViewController?.view)
        root.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        try await Task.sleep(for: .milliseconds(300))

        var farthest: CGFloat = 0
        // Long enough to cross a turn of the pulse, which is when it picks up a move.
        for step in 1...120 {
            host.view.frame.size.width = 100 + CGFloat(step) * 2
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            let dot = try #require(Self.dot(in: host.view.layer))
            let shown = dot.presentation() ?? dot
            let middle = shown.convert(CGPoint(x: shown.bounds.midX, y: shown.bounds.midY), to: host.view.layer.presentation())
            farthest = max(farthest, abs(middle.x - host.view.bounds.midX))
        }
        #expect(farthest < 2, "\(farthest) pt from its place")
    }

    /// The smallest layer that draws something: the dot is all there is.
    private static func dot(in layer: CALayer) -> CALayer? {
        let inner = (layer.sublayers ?? []).lazy.compactMap { dot(in: $0) }.first
        return inner ?? (layer.bounds.width > 0 && layer.bounds.width <= 14 ? layer : nil)
    }
}
