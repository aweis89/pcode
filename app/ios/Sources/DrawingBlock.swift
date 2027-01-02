import SwiftUI
import UIKit

/// An `svg` or `mermaid` block in the phone's own colours. Its place is the right size before it is drawn.
/// Tap it for one that zooms.
struct DrawingBlock: View {
    let drawing: Drawing
    @State private var picture: Picture?
    @State private var isMissing = false
    @State private var isLarge = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    @Environment(\.isNearScreen) private var isNear

    struct Picture {
        let image: UIImage
        let scheme: ColorScheme
    }

    private struct Look: Equatable {
        let scheme: ColorScheme
        let isAway, isNear, isLarge: Bool
    }

    /// A drawing takes about 10 MB, so those far from the screen are let go of, the last ones later.
    private static let drawn: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    var body: some View {
        Color.clear
            .aspectRatio(drawing.size, contentMode: .fit)
            .overlay {
                if let picture {
                    Image(uiImage: picture.image).resizable()
                } else if isMissing {
                    Text("Couldn’t draw this").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: drawing.size.width)
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
            .contentShape(.rect)
            .onTapGesture { isLarge = picture != nil }
            .contextMenu {
                Button("Open Large View", systemImage: "arrow.up.left.and.arrow.down.right") { isLarge = true }
                    .disabled(picture == nil)
                Button("Copy Drawing", systemImage: "photo.on.rectangle") { UIPasteboard.general.image = picture?.image }
                    .disabled(picture == nil)
                Button("Copy \(drawing.format)", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = drawing.text(ThemedDrawing.phoneColors(isDark: scheme == .dark))
                }
            }
            .accessibilityElement()
            .accessibilityLabel(drawing.title ?? "Drawing")
            .accessibilityValue(drawing.words)
            .accessibilityAddTraits([.isImage, .isButton])
            // Again on coming back: iOS stops WebKit partway when the app leaves the screen.
            .task(id: Look(scheme: scheme, isAway: phase == .background, isNear: isNear, isLarge: isLarge)) {
                guard isNear else {
                    // Its large view is open.
                    if !isLarge { picture = nil }
                    return
                }
                guard phase != .background, picture?.scheme != scheme else { return }
                let drawn = await draw()
                guard !Task.isCancelled else { return }
                if let drawn { picture = Picture(image: drawn, scheme: scheme) }
                isMissing = drawn == nil
            }
            .sheet(isPresented: $isLarge) {
                if let picture { DrawingSheet(title: drawing.title ?? "Drawing", image: picture.image) }
            }
    }

    /// Sharp enough to zoom, on its own card so it can be copied anywhere.
    private func draw() async -> UIImage? {
        let key = "\(scheme) \(drawing.format)\n\(drawing.source)" as NSString
        if let known = Self.drawn.object(forKey: key) { return known }
        guard let made = await drawing.picture(
            ThemedDrawing.phoneColors(isDark: scheme == .dark), scale: 3, isBacked: true),
            // One that was stopped partway must not be kept.
            !Task.isCancelled else { return nil }
        let image = UIImage(cgImage: made, scale: CGFloat(made.width) / drawing.size.width, orientation: .up)
        Self.drawn.setObject(image, forKey: key, cost: made.bytesPerRow * made.height)
        return image
    }
}

/// The place of a drawing while the model writes it, which can take a minute.
struct DrawingPlaceholder: View {
    var body: some View {
        Label("Drawing…", systemImage: "scribble.variable")
            .symbolEffect(.pulse, options: .repeating)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
    }
}

private struct DrawingSheet: View {
    let title: String
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZoomingImage(image: image)
                .ignoresSafeArea(edges: .bottom)
                .background(Color(.secondarySystemBackground))
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Pinch, pan and double-tap, as in Photos.
private struct ZoomingImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomView { ZoomView(image) }
    func updateUIView(_ view: ZoomView, context: Context) {}

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        private let picture: UIImageView
        private var fittedFor = CGSize.zero

        init(_ image: UIImage) {
            picture = UIImageView(image: image)
            super.init(frame: .zero)
            delegate = self
            addSubview(picture)
            contentSize = picture.bounds.size
            let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != fittedFor, bounds.width > 0, let size = picture.image?.size {
                fittedFor = bounds.size
                minimumZoomScale = min(1, bounds.width / size.width, bounds.height / size.height)
                maximumZoomScale = max(3, minimumZoomScale * 3)
                zoomScale = minimumZoomScale
            }
            let gap = CGSize(width: max(0, bounds.width - contentSize.width) / 2, height: max(0, bounds.height - contentSize.height) / 2)
            contentInset = UIEdgeInsets(top: gap.height, left: gap.width, bottom: gap.height, right: gap.width)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

        @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard zoomScale <= minimumZoomScale * 1.05 else { return setZoomScale(minimumZoomScale, animated: true) }
            let scale = max(1, minimumZoomScale * 2.5), point = tap.location(in: picture)
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}

extension ThemedDrawing {
    /// The Mac app's own palette, on the phone's card.
    static func phoneColors(isDark: Bool) -> [String: String] {
        isDark
            ? ["text": "#f2f2f4", "muted": "#a9a9b0", "line": "#85858c", "card": "#1c1c1e", "accent": "#998af7",
               "info": "#5bd6e1", "success": "#5bcb7b", "warning": "#f5a04a", "danger": "#ff7b7b"]
            : ["text": "#1c1c1e", "muted": "#5f5f66", "line": "#85858c", "card": "#f2f2f7", "accent": "#6b54d9",
               "info": "#006d78", "success": "#1f7a3d", "warning": "#b45309", "danger": "#c62f35"]
    }
}
