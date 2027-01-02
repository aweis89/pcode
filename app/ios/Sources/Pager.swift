import SwiftUI
import UIKit

/// Pages side by side, to swipe through in order. The ones beside the current one are there
/// already, so what they show is asked for before it is reached.
struct Pager<Item: Identifiable, Page: View>: View where Item.ID: Sendable {
    let items: [Item]
    @Binding var current: Item.ID
    /// Leaves sideways drags to the page. `PagerControls` still turns it.
    var isLocked = false
    /// What an item shows, and whether it is the one being looked at.
    @ViewBuilder let page: (Item, Bool) -> Page
    /// The page under the reader's finger. It becomes the current one when the scrolling ends,
    /// so nothing heavy starts, and no lock falls, in the middle of a swipe.
    @State private var reached = ScrollPosition(idType: Item.ID.self)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let place = items.firstIndex { $0.id == current } ?? 0
        // The scroll view keeps the safe area it had while it was pushed, which left the top of
        // a page under the bar. So it has none, and its pages get the one around it.
        GeometryReader { room in
            ScrollView(.horizontal) {
                // Not lazy, which would only make a page once it is on screen.
                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        ZStack {
                            // A page with nothing to show yet still takes its place in the row.
                            Color.clear
                            if abs(index - place) <= 1 { page(item, index == place) }
                        }
                        .safeAreaPadding(room.safeAreaInsets)
                        .frame(
                            width: room.size.width + room.safeAreaInsets.leading + room.safeAreaInsets.trailing,
                            height: room.size.height + room.safeAreaInsets.top + room.safeAreaInsets.bottom)
                        .accessibilityHidden(index != place)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
            .scrollPosition($reached)
            .scrollIndicators(.hidden)
            .scrollDisabled(isLocked)
            .onScrollPhaseChange { _, phase in
                // Also as the next swipe starts, before the last one came to rest.
                guard phase == .idle || phase == .interacting, let id = reached.viewID(type: Item.ID.self) else { return }
                current = id
            }
            .onChange(of: current, initial: true) { old, new in
                guard reached.viewID(type: Item.ID.self) != new else { return }
                withAnimation(old == new || reduceMotion ? nil : .snappy) { reached.scrollTo(id: new) }
            }
            // Turning the device keeps how far it had scrolled, which is then another page.
            .onChange(of: room.size.width) { reached.scrollTo(id: current) }
            // So does a page that comes or goes before this one.
            .onChange(of: items.map(\.id)) { reached.scrollTo(id: current) }
            .ignoresSafeArea(.container)
        }
        .background { ContentPopBlocker() }
    }
}

/// Where a `Pager` is, between the buttons that turn it. Nothing when there is one page.
struct PagerControls<Item: Identifiable>: ToolbarContent {
    let items: [Item]
    @Binding var current: Item.ID
    /// Off for a page that has its own use for them.
    var usesArrowKeys = true

    var body: some ToolbarContent {
        if items.count > 1 {
            let place = items.firstIndex { $0.id == current } ?? 0
            ToolbarItem(placement: .bottomBar) {
                Button("Previous", systemImage: "chevron.left") { turn(to: place - 1) }
                    .disabled(place == 0)
                    .keyboardShortcut(usesArrowKeys ? KeyboardShortcut(.leftArrow, modifiers: []) : nil)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Text("\(place + 1) of \(items.count)")
                    .font(.subheadline.monospacedDigit())
                    .fixedSize()
                    .accessibilityIdentifier("page")
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button("Next", systemImage: "chevron.right") { turn(to: place + 1) }
                    .disabled(place == items.count - 1)
                    .keyboardShortcut(usesArrowKeys ? KeyboardShortcut(.rightArrow, modifiers: []) : nil)
            }
        }
    }

    private func turn(to place: Int) {
        if items.indices.contains(place) { current = items[place].id }
    }
}

/// Keeps a swipe to the previous page from going back in the navigation instead, which iOS
/// does from anywhere on the screen. From the left edge it still does.
private struct ContentPopBlocker: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        /// Its navigation, which is already gone from here once the page is.
        private weak var blocked: UINavigationController?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            blocked = navigationController
            blocked?.interactiveContentPopGestureRecognizer?.isEnabled = false
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            blocked?.interactiveContentPopGestureRecognizer?.isEnabled = true
        }
    }
}
