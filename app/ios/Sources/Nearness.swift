import SwiftUI
import UIKit

extension EnvironmentValues {
    /// Whether this is on screen, or within a page of it. What takes much memory or many views to
    /// draw only holds its place while this is false.
    @Entry var isNearScreen = true
    /// The conversation's page. Nil outside of one, where everything counts as near.
    @Entry var pageWatch: PageWatch?
}

/// Something on the page that does less while it is far from the screen.
@MainActor protocol Watched: UIView {
    /// How many pages from the screen it has to be ready.
    var reach: CGFloat { get }
    var isNear: Bool { get }
    /// Whether it has to be ready wherever it is.
    var isBusy: Bool { get }
    /// Whether it may be let go of now.
    var canLeave: Bool { get }
    func setNear(_ isNear: Bool)
}

extension Watched {
    var canLeave: Bool { !isBusy }
}

/// Tells what is on a page whether it is near the screen, as the page scrolls. What takes time is
/// spread over frames, unless it already shows.
@MainActor final class PageWatch: NSObject {
    /// How many change in a frame.
    private static let atOnce = 3
    /// How much further off than `reach` something is let go of, so that it isn't at each turn.
    private static let slack: CGFloat = 0.75

    weak var page: UIScrollView? { didSet { checkSoon() } }
    private let watched = NSHashTable<UIView>.weakObjects()
    private var link: CADisplayLink?

    override init() {
        super.init()
        for name in [UIAccessibility.voiceOverStatusDidChangeNotification, UIAccessibility.switchControlStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(checkSoon), name: name, object: nil)
        }
    }

    func add(_ view: some Watched) {
        watched.add(view)
        checkSoon()
    }

    /// The page moved, or what is on it did.
    func update() {
        // An item brings the texts in it.
        for _ in 0..<2 {
            let changes = changes()
            let shown = changes.filter { $0.pages == 0 }
            for change in shown { apply(change) }
            // Also after these, whose insides may not be laid out yet.
            if !changes.isEmpty { checkSoon() }
            if shown.isEmpty { return }
        }
    }

    @objc func checkSoon() {
        guard link == nil else { return }
        let link = CADisplayLink(target: DisplayTarget(self) { watch, _ in watch.tick() }, selector: #selector(DisplayTarget.tick))
        link.preferredFrameRateRange = .smooth
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func tick() {
        let changes = changes().sorted { $0.isNear == $1.isNear ? $0.pages < $1.pages : $0.isNear }
        for (index, change) in changes.enumerated() where index < Self.atOnce || change.isNear && change.pages == 0 {
            apply(change)
        }
        // With no page in a window there is nothing to do either. It is set again once there is.
        guard changes.isEmpty else { return }
        link?.invalidate()
        link = nil
    }

    private typealias Change = (view: any Watched, isNear: Bool, pages: CGFloat)

    private func apply(_ change: Change) {
        guard !change.isNear, let held = (change.view as? Holder)?.held else { return change.view.setNear(change.isNear) }
        let inside = watched.allObjects.compactMap { $0 as? any Watched }
            .filter { $0.isNear && $0 !== change.view && $0.isDescendant(of: held) }
        // SwiftUI may not hear of it once out of the window, and would keep the pictures. So these first,
        // and the whole on a later frame.
        let drawn = inside.filter { !($0 is Holder) }
        guard drawn.isEmpty else { return drawn.forEach { $0.setNear(false) } }
        change.view.setNear(false)
        // All the texts would come back at once. Out of the window, letting go of them takes no time.
        for text in inside where text.canLeave { text.setNear(false) }
    }

    /// What isn't as it should be, and how many pages from the screen it is.
    private func changes() -> [Change] {
        guard let page, page.window != nil, page.bounds.height > 0 else { return [] }
        let seen = page.bounds
        // VoiceOver goes from one thing to the next, however far that is.
        let isRead = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
        return watched.allObjects.compactMap { view in
            guard view.window != nil, let view = view as? any Watched else { return nil }
            let place = view.convert(view.bounds, to: page)
            let pages = max(0, seen.minY - place.maxY, place.minY - seen.maxY) / seen.height
            if view.isNear {
                return isRead || pages <= view.reach + Self.slack || !view.canLeave ? nil : (view, false, pages)
            }
            return isRead || view.isBusy || pages <= view.reach ? (view, true, pages) : nil
        }
    }
}

extension View {
    /// Tells what is in this whether it is near the screen. It must be as large either way, or the
    /// text below it would move.
    func tracksNearness() -> some View { modifier(Nearness()) }
}

private struct Nearness: ViewModifier {
    @Environment(\.pageWatch) private var watch
    @State private var isNear = false

    func body(content: Content) -> some View {
        content
            .environment(\.isNearScreen, isNear || watch == nil)
            .background {
                if let watch { Probe(watch: watch, isNear: $isNear) }
            }
    }

    private struct Probe: UIViewRepresentable {
        let watch: PageWatch
        @Binding var isNear: Bool

        final class View: UIView, Watched {
            let reach: CGFloat = 1
            let isBusy = false
            private(set) var isNear = false
            var found: ((Bool) -> Void)?

            func setNear(_ isNear: Bool) {
                self.isNear = isNear
                found?(isNear)
            }
        }

        func makeUIView(context: Context) -> View {
            let view = View()
            view.isUserInteractionEnabled = false
            watch.add(view)
            return view
        }

        func updateUIView(_ view: View, context: Context) { view.found = { isNear = $0 } }
    }
}

/// Holds a view that is only in the window while it is near the screen. It stays as it is meanwhile:
/// making it again as it scrolls in is what takes long.
class Holder: UIView, Watched {
    let held: UIView
    let reach: CGFloat
    private(set) var isNear = true

    init(_ held: UIView, reach: CGFloat) {
        (self.held, self.reach) = (held, reach)
        super.init(frame: .zero)
        addSubview(held)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    var isBusy: Bool { false }
    var canLeave: Bool { !isBusy }

    func setNear(_ isNear: Bool) {
        guard isNear != self.isNear else { return }
        self.isNear = isNear
        if isNear {
            place()
            addSubview(held)
        } else {
            held.removeFromSuperview()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    private func place() {
        if held.frame != bounds { held.frame = bounds }
    }
}

/// One item of the conversation, in a SwiftUI tree of its own.
///
/// The conversation isn't lazy, and for each frame of a scroll SwiftUI goes through all there is in the
/// page's tree, in sight or not. This way that is one view an item.
struct HostedItem<Content: View & Equatable>: UIViewRepresentable, Equatable {
    let content: Content
    /// More of it is still to come, which has to be laid out also out of sight.
    let isGrowing: Bool

    nonisolated static func == (a: Self, b: Self) -> Bool { a.content == b.content && a.isGrowing == b.isGrowing }

    final class Host: Holder {
        let controller: UIHostingController<AnyView>
        var isGrowing = false
        override var isBusy: Bool { isGrowing }
        /// Not from under a sheet, nor with a selection in it.
        override var canLeave: Bool { !isBusy && controller.presentedViewController == nil && !Self.isInUse(held) }

        private static func isInUse(_ view: UIView) -> Bool {
            view.subviews.contains { ($0 as? Holder)?.canLeave == false || isInUse($0) }
        }

        init(_ root: AnyView) {
            controller = UIHostingController(rootView: root)
            controller.safeAreaRegions = []
            controller.view.backgroundColor = .clear
            super.init(controller.view, reach: 1.5)
        }

        override func setNear(_ isNear: Bool) {
            // What it presents needs a controller to do it from.
            if isNear { adopt() } else { controller.willMove(toParent: nil) }
            super.setNear(isNear)
            if isNear { controller.didMove(toParent: controller.parent) } else { controller.removeFromParent() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, isNear else { return }
            adopt()
            controller.didMove(toParent: controller.parent)
        }

        private func adopt() {
            var next = self.next
            while let now = next, !(now is UIViewController) { next = now.next }
            if let parent = next as? UIViewController, parent !== controller.parent { parent.addChild(controller) }
        }
    }

    func makeUIView(context: Context) -> Host {
        let host = Host(AnyView(EmptyView()))
        context.environment.pageWatch?.add(host)
        return host
    }

    func updateUIView(_ host: Host, context: Context) {
        host.isGrowing = isGrowing
        host.controller.rootView = AnyView(
            FromTop { [weak host] in host?.invalidateIntrinsicContentSize() } content: { content }
                .environment(\.self, context.environment))
    }

    static func dismantleUIView(_ host: Host, coordinator: ()) {
        host.controller.willMove(toParent: nil)
        host.controller.removeFromParent()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView host: Host, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width < .infinity else { return nil }
        let fitted = host.controller.sizeThatFits(in: CGSize(width: width, height: .infinity))
        return CGSize(width: width, height: fitted.height)
    }
}

/// Keeps what grows where it begins, and says so, until the page has made room for it. A hosting
/// view would center it in the room it has.
private struct FromTop<Content: View>: View {
    let resized: () -> Void
    @ViewBuilder let content: Content

    private struct Place: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            if let width = proposal.width, let height = proposal.height, width < .infinity, height < 1e6 {
                return CGSize(width: width, height: height)
            }
            let natural = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
            return CGSize(width: proposal.width ?? natural.width, height: natural.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }

    var body: some View {
        Place {
            content.frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                    if old != new { resized() }
                }
        }
    }
}
