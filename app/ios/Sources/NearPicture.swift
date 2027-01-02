import SwiftUI
import UIKit

/// A picture's file, decoded while it is near the screen and let go of while it is far: an answer
/// can have dozens. It comes and goes without SwiftUI, which would make its surroundings again each
/// time, in the middle of a scroll.
struct NearPicture: UIViewRepresentable {
    /// Which version of which file it is.
    let id: String
    /// Nil until the file is here.
    let place: URL?
    /// For its longer side.
    let maxPixels: Int
    var fills = false
    /// It is near, so the file is wanted.
    let wanted: () -> Void
    /// Whether the file turned out to be no picture.
    let read: (_ isUnreadable: Bool) -> Void

    final class View: UIImageView, Watched {
        let reach: CGFloat = 1
        let isBusy = false
        private(set) var isNear = false
        fileprivate var wanted: () -> Void = {}
        fileprivate var read: (Bool) -> Void = { _ in }
        private var file: (id: String, place: URL?, maxPixels: Int) = ("", nil, 0)
        private var decoding: Task<Void, Never>?
        private var ink: CGFloat?
        fileprivate weak var watch: PageWatch?

        init() {
            super.init(frame: .zero)
            clipsToBounds = true
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: View, _) in view.back() }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { watch?.checkSoon() }
        }

        func setNear(_ isNear: Bool) {
            guard isNear != self.isNear else { return }
            self.isNear = isNear
            // iOS, or newer files, may have taken the room of one that was here.
            if isNear { wanted() }
            load()
        }

        fileprivate func show(_ id: String, at place: URL?, maxPixels: Int) {
            guard id != file.id || place != file.place || maxPixels != file.maxPixels else { return }
            let isGone = id != file.id || place == nil && file.place != nil
            file = (id, place, maxPixels)
            load()
            // It changed while it is near. Not while SwiftUI is still updating.
            guard isNear, isGone else { return }
            Task { [weak self] in if let self, isNear, file.id == id { wanted() } }
        }

        private func load() {
            decoding?.cancel()
            guard isNear, let place = file.place else {
                (image, ink) = (nil, nil)
                return back()
            }
            back()
            decoding = Task { [weak self, maxPixels = file.maxPixels] in
                let made = await Thumbnail.of(place, maxPixels: maxPixels)
                // Or the main thread copies it as it first shows.
                let ready = if let made { await UIImage(cgImage: made.image).byPreparingForDisplay() } else { nil as UIImage? }
                guard !Task.isCancelled, let self else { return }
                (image, ink) = (ready ?? made.map { UIImage(cgImage: $0.image) }, made?.ink)
                back()
                read(made == nil)
            }
        }

        /// What shows behind it: its place until it is decoded, then paper if its ink needs some.
        private func back() {
            backgroundColor = image == nil
                ? (file.place == nil ? nil : .tertiarySystemFill)
                : InkBacking.color(behind: ink, isDark: traitCollection.userInterfaceStyle == .dark)
        }
    }

    func makeUIView(context: Context) -> View {
        let view = View()
        view.watch = context.environment.pageWatch
        view.watch?.add(view)
        return view
    }

    func updateUIView(_ view: View, context: Context) {
        (view.wanted, view.read) = (wanted, read)
        view.contentMode = fills ? .scaleAspectFill : .scaleAspectFit
        view.show(id, at: place, maxPixels: maxPixels)
        // Nothing scrolls it away, so it is near. Not while SwiftUI is still updating.
        if context.environment.pageWatch == nil, !view.isNear { Task { view.setNear(true) } }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: View, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}
