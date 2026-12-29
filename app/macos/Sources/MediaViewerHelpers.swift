import AppKit

/// The picture under a `ZoomView`: a layer, so zooming never draws it again.
final class PictureView: NSView {
    private var animated: AnimatedImageLayer?
    private var text: PictureText?

    override var isFlipped: Bool { true }

    func add(_ text: PictureText) {
        self.text = text
        text.overlay.frame = bounds
        addSubview(text.overlay)
    }

    func show(_ image: CGImage, frames: Data?, backing: NSColor?) {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contents = image
        layer?.contentsGravity = .resize
        layer?.backgroundColor = backing?.cgColor
        guard let frames else { return }
        let made = AnimatedImageLayer(data: frames, view: self, isAskedFor: true) { [weak self] in
            self?.layer?.contents = nil
        }
        made.frame = bounds
        layer?.addSublayer(made)
        animated = made
        made.update()
    }

    // The scroll view handles the mouse, except on text.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let text, text.holdsText(at: text.overlay.convert(point, from: superview)) || text.selected != nil
        else { return nil }
        return super.hitTest(point)
    }
}

/// Keeps a document smaller than its scroll view in the middle.
final class CenteringClipView: NSClipView {
    override var isFlipped: Bool { true }

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let size = documentView?.frame.size else { return rect }
        if size.width < rect.width { rect.origin.x = (size.width - rect.width) / 2 }
        if size.height < rect.height { rect.origin.y = (size.height - rect.height) / 2 }
        return rect
    }
}
