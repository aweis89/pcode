import CoreGraphics

/// Which part of the display a recording shows, and where it goes in the video.
///
/// A video's size can't change while its windows move, resize, open and close. So the size is
/// picked when it starts, from the windows there are then, and the crop follows them: it moves
/// when they leave it, and takes in more, drawn smaller, only while they don't fit.
struct GUIRecordingShot: Equatable {
    /// Room kept around the windows, for their shadows.
    static let margin: CGFloat = 16
    /// The smallest picture, in pixels, so a tiny window still leaves room for a caption.
    private static let least = CGSize(width: 480, height: 320)

    /// The whole display, in pixels, and how many of them make a point.
    let display: CGSize
    let scale: CGFloat
    /// The picture in the video, in pixels. Even, as the encoder needs, and never changes.
    let size: CGSize
    /// The part of the display showing, in whole pixels from its top left. It may reach past
    /// the display's edge, where there is nothing to see.
    private(set) var crop: CGRect

    /// `windows` are in points from the display's top left. With none it shows everything.
    init(display: CGSize, scale: CGFloat, windows: [CGRect]) {
        self.display = display
        self.scale = scale
        let whole = CGRect(origin: .zero, size: display)
        let wanted = Self.area(around: windows, in: whole, scale: scale) ?? whole
        size = CGSize(
            width: Self.even(min(display.width, max(Self.least.width, wanted.width))),
            height: Self.even(min(display.height, max(Self.least.height, wanted.height))))
        crop = Self.rect(of: size, around: wanted)
    }

    /// Keep `windows` in the picture. Nothing moves while they already are.
    mutating func follow(_ windows: [CGRect]) {
        guard let wanted = Self.area(around: windows, in: CGRect(origin: .zero, size: display), scale: scale) else { return }
        let zoom = max(1, wanted.width / size.width, wanted.height / size.height)
        if zoom == 1, crop.size == size, crop.contains(wanted) { return }
        crop = Self.rect(
            of: CGSize(width: (size.width * zoom).rounded(.up), height: (size.height * zoom).rounded(.up)), around: wanted)
    }

    /// Where a point on the display, in pixels, is in the picture.
    func place(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - crop.minX) * size.width / crop.width, y: (point.y - crop.minY) * size.height / crop.height)
    }

    /// The part of a display a close-up of `windows` shows, in points, and the size to show it
    /// at: every pixel, up to what a model still reads without shrinking it.
    static func closeUp(display: CGSize, scale: CGFloat, windows: [CGRect]) -> (part: CGRect, size: CGSize)? {
        guard let pixels = area(around: windows, in: CGRect(origin: .zero, size: display), scale: scale) else { return nil }
        let shrink = min(1, 2000 / max(pixels.width, pixels.height))
        return (
            CGRect(x: pixels.minX / scale, y: pixels.minY / scale, width: pixels.width / scale, height: pixels.height / scale),
            CGSize(width: (pixels.width * shrink).rounded(), height: (pixels.height * shrink).rounded()))
    }

    private static func area(around windows: [CGRect], in whole: CGRect, scale: CGFloat) -> CGRect? {
        let shown = windows
            .map { CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale) }
            .map(whole.intersection).filter { !$0.isEmpty }
        guard let first = shown.first else { return nil }
        let union = shown.dropFirst().reduce(first) { $0.union($1) }
        return union.insetBy(dx: -margin * scale, dy: -margin * scale).intersection(whole).integral
    }

    private static func rect(of size: CGSize, around wanted: CGRect) -> CGRect {
        CGRect(
            x: (wanted.midX - size.width / 2).rounded(.down), y: (wanted.midY - size.height / 2).rounded(.down),
            width: size.width, height: size.height)
    }

    static func even(_ length: CGFloat) -> CGFloat { (length / 2).rounded(.up) * 2 }
}
