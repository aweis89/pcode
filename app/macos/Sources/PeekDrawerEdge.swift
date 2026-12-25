import SwiftUI

/// Where the Peek drawer meets the conversation. The drawer carries on the window's frame, so
/// this gives what is left of the conversation's panel the edge it has beside the sidebar:
/// a hairline that turns into the rounded corners. Sits just past the drawer's trailing edge.
struct PeekDrawerEdge: View {
    let color: Color
    let isDark: Bool

    private static var radius: CGFloat { ChromeStyle.panelCornerRadius }

    var body: some View {
        ZStack {
            Corners(radius: Self.radius).fill(color)
            Outline(radius: Self.radius).stroke(ChromeStyle.panelBorderColor(isDark: isDark), lineWidth: 1)
        }
        .frame(width: Self.radius)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// What the panel's rounded leading corners leave out of its frame.
    private struct Corners: Shape {
        let radius: CGFloat

        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.minY))
                path.addArc(
                    tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.minX, y: rect.minY + radius), radius: radius)
                path.closeSubpath()
                path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
                path.addArc(
                    tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.minX, y: rect.maxY - radius), radius: radius)
                path.closeSubpath()
            }
        }
    }

    /// The hairline, half a point in so it draws inside the panel like the panel's own.
    private struct Outline: Shape {
        let radius: CGFloat

        func path(in rect: CGRect) -> Path {
            let line = rect.insetBy(dx: 0.5, dy: 0.5)
            let radius = radius - 0.5
            return Path { path in
                path.move(to: CGPoint(x: line.minX + radius, y: line.minY))
                path.addArc(
                    tangent1End: CGPoint(x: line.minX, y: line.minY),
                    tangent2End: CGPoint(x: line.minX, y: line.minY + radius), radius: radius)
                path.addArc(
                    tangent1End: CGPoint(x: line.minX, y: line.maxY),
                    tangent2End: CGPoint(x: line.minX + radius, y: line.maxY), radius: radius)
            }
        }
    }
}
