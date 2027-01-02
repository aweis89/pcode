import SwiftUI

extension EnvironmentValues {
    /// Whether this is on screen, or within a page of it. A conversation isn't lazy, and SwiftUI goes
    /// through all there is in it for each frame of a scroll, in sight or not. So what takes many
    /// views or much memory to draw only holds its place while this is false.
    @Entry var isNearScreen = true
}

extension View {
    /// Tells what is in this whether it is near the screen. It must be as large either way, or the
    /// text below it would move.
    func tracksNearness() -> some View { modifier(Nearness()) }
}

private struct Nearness: ViewModifier {
    @State private var isNear = false

    func body(content: Content) -> some View {
        content
            .environment(\.isNearScreen, isNear)
            .onGeometryChange(for: Bool.self) { place in
                // Out of a scroll view, all of it shows.
                guard let page = place.bounds(of: .scrollView(axis: .vertical)) else { return true }
                // A page ahead is time enough to draw it, and mostly to fetch a picture, before it shows.
                return place.size.height >= page.minY - page.height && page.maxY + page.height >= 0
            } action: { isNear = $0 }
    }
}
