import AppKit

/// A picture that fits its room until it is pinched, double-clicked or scrolled with ⌘ held.
final class ZoomView: NSScrollView {
    private let picture = PictureView()
    /// A drag while the whole picture shows, with where in the window it began; the last event
    /// is the button coming up.
    var onFittedDrag: ((NSEvent, NSPoint) -> Void)?
    private var fittedDragStart: NSPoint?
    private var isDragging = false

    var pictureView: NSView { documentView ?? picture }
    var pictureBounds: CGRect { pictureView.bounds }
    func add(_ text: PictureText) { picture.add(text) }

    init() {
        super.init(frame: .zero)
        let clip = CenteringClipView()
        clip.drawsBackground = false
        contentView = clip
        drawsBackground = false
        documentView = picture
        allowsMagnification = true
        hasHorizontalScroller = true
        hasVerticalScroller = true
        scrollerStyle = .overlay
        maxMagnification = 16
        minMagnification = 0.01
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ image: CGImage, size: CGSize, frames: Data?, backing: NSColor?) {
        picture.setFrameSize(size)
        picture.show(image, frames: frames, backing: backing)
        fit()
    }

    /// The document is a comparison: a drag moves its divider.
    private var comparison: ComparisonCanvas?

    /// `divides` when a drag moves the canvas's line, rather than panning.
    func show(_ canvas: ComparisonCanvas, size: CGSize, divides: Bool) {
        canvas.setFrameSize(size)
        documentView = canvas
        comparison = divides ? canvas : nil
        fit()
    }

    /// The other pictures of a group, which zoom and pan with this one.
    private final class WeakZoom { weak var value: ZoomView?; init(_ value: ZoomView) { self.value = value } }
    private var partners: [WeakZoom] = []
    private var isFollowing = false
    /// The document moved or changed size on screen.
    var onMove: () -> Void = {}

    func pair(with other: ZoomView) {
        Self.pairAll([self, other])
    }

    static func pairAll(_ zooms: [ZoomView]) {
        for zoom in zooms {
            zoom.partners = zooms.filter { $0 !== zoom }.map(WeakZoom.init)
        }
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        if clip === contentView { moved() }
    }

    private func moved() {
        let clip = contentView
        if !isFollowing {
            for ref in partners {
                guard let partner = ref.value, !partner.isFollowing else { continue }
                partner.isFollowing = true
                if partner.magnification != magnification { partner.magnification = magnification }
                partner.contentView.scroll(to: clip.bounds.origin)
                partner.reflectScrolledClipView(partner.contentView)
                partner.isFollowing = false
            }
        }
        onMove()
    }

    override var magnification: CGFloat {
        didSet { comparison?.magnification = magnification }
    }

    /// How big it shows, where 1 is whole and as large as there is room for.
    var scale: CGFloat { magnification / fitting }

    /// The least it can be made: a quarter of whole, unless that is too small to see.
    private var least: CGFloat { min(fitting, max(fitting / 4, 120 / max(1, pictureView.frame.width))) }

    private var fitting: CGFloat {
        let size = pictureView.frame.size
        guard size.width > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        return MarkdownImage.enlarged(size, in: bounds.size).width / size.width
    }

    /// Whether it still shows whole, so a resized window should refit it.
    private var isFitted = true {
        didSet {
            guard isFitted != oldValue else { return }
            for ref in partners { ref.value?.isFitted = isFitted }
        }
    }

    /// The reader made it smaller than whole. A close look in a narrow pane can come to less than
    /// whole in a wider one, and stays as close as it was.
    private var isShrunk = false

    /// Zoomed in past its room's width, so two fingers going sideways pan it.
    var canPanSideways: Bool { pictureView.frame.width > contentView.bounds.width + 1 }

    private var showsWhole: Bool { contentView.bounds.insetBy(dx: -1, dy: -1).contains(pictureView.frame) }

    func fit() {
        magnification = fitting
        isFitted = true
        isShrunk = false
    }

    /// The magnification and the middle of what shows, when it isn't the whole picture.
    var zoomedPlace: (magnification: CGFloat, center: CGPoint)? {
        let shown = contentView.bounds
        return isFitted || isShrunk ? nil : (magnification, CGPoint(x: shown.midX, y: shown.midY))
    }

    func show(_ place: (magnification: CGFloat, center: CGPoint)) {
        magnification = place.magnification
        isFitted = false
        isShrunk = false
        let size = contentView.bounds.size
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(
            x: place.center.x - size.width / 2, y: place.center.y - size.height / 2,
            width: size.width, height: size.height)).origin)
        reflectScrolledClipView(contentView)
    }

    func zoom(by factor: CGFloat, at point: CGPoint? = nil) {
        let wanted = min(maxMagnification, max(least, magnification * factor))
        let center = point ?? CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        setMagnification(wanted, centeredAt: center)
        comparison?.magnification = wanted
        isFitted = abs(wanted - fitting) < 0.001
        isShrunk = !isFitted && scale < 1
    }

    override func setFrameSize(_ newSize: NSSize) {
        let kept = scale
        super.setFrameSize(newSize)
        // Made smaller than whole, it stays that much smaller.
        if isFitted { fit() } else if isShrunk { magnification = fitting * kept }
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        comparison?.magnification = magnification
        isFitted = false
        isShrunk = scale < 1
        moved()
        guard event.phase == .ended else { return }
        // Close to whole means whole.
        if abs(scale - 1) < 0.04 { fit() } else if magnification < least { zoom(by: least / magnification) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { return super.scrollWheel(with: event) }
        zoom(by: 1 + event.scrollingDeltaY / 100, at: pictureView.convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let point = pictureView.convert(event.locationInWindow, from: nil)
        guard pictureBounds.contains(point) else { return superview?.mouseDown(with: event) ?? () }
        // With all of it showing there is nothing to pan.
        fittedDragStart = showsWhole && event.clickCount == 1 ? event.locationInWindow : nil
        guard event.clickCount == 2 else { return }
        if isFitted { zoom(by: 2.5, at: point) } else { fit() }
    }

    override func mouseDragged(with event: NSEvent) {
        if let comparison {
            let x = comparison.convert(event.locationInWindow, from: nil).x
            comparison.split = x / max(1, comparison.bounds.width)
            return
        }
        if let start = fittedDragStart, let onFittedDrag {
            let moved = hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y)
            guard isDragging || moved > 4 else { return }
            isDragging = true
            return onFittedDrag(event, start)
        }
        guard !isFitted else { return }
        let origin = contentView.bounds.origin
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(
            x: origin.x - event.deltaX / magnification, y: origin.y - event.deltaY / magnification,
            width: contentView.bounds.width, height: contentView.bounds.height)).origin)
        reflectScrolledClipView(contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging, let start = fittedDragStart { onFittedDrag?(event, start) }
        isDragging = false
        fittedDragStart = nil
    }
}
