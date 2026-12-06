import AppKit

extension NSView {
    /// The enclosing `NSScrollView`'s clip viewport converted into this view's
    /// coordinate space and clamped to `bounds`, ignoring ancestor clipping.
    ///
    /// `NSView.visibleRect` intersects `bounds` with every ancestor's visible rect.
    /// When a panel slides in via SwiftUI's `.transition(.move(edge:))` inside a
    /// `.clipped()` container (Inspector, `/btw` side chat, Conductor) or sits parked
    /// off-screen via `.offset(...)` (`PCodeDrawer`), `visibleRect` is empty even
    /// though `contentView.bounds` already has its final size. Virtualized document
    /// views that mount rows from `visibleRect` stay blank until the user scrolls.
    ///
    /// Falls back to `visibleRect` when this view is not inside an `NSScrollView`.
    var pcodeClipViewportRect: CGRect {
        guard let clipView = enclosingScrollView?.contentView else { return visibleRect }
        let rect = convert(clipView.bounds, from: clipView).intersection(bounds)
        return rect.isEmpty ? .zero : rect
    }

    /// Expands an AppKit `prepareContent(in:)` rect to always cover at least
    /// `pcodeClipViewportRect`. AppKit derives `prepareContent`'s rect from
    /// `visibleRect`, so while ancestor-clipped it can pass `.zero` or a strip
    /// smaller than the clip viewport.
    func pcodeEffectivePrepareRect(for requestedRect: CGRect) -> CGRect {
        let viewport = pcodeClipViewportRect
        if requestedRect.isEmpty { return viewport }
        if viewport.isEmpty { return requestedRect }
        return requestedRect.union(viewport)
    }
}

/// Document view hosted by `PCodeVirtualizedScrollView` that mounts child rows
/// lazily for its clip viewport.
@MainActor
protocol PCodeVirtualizedDocumentView: NSView {
    /// Ensure rows covering `pcodeClipViewportRect` are mounted and positioned.
    /// Invoked automatically by `PCodeVirtualizedScrollView` after `layout()`,
    /// `viewDidMoveToWindow()` (when attached), and `viewDidUnhide()`.
    func reconcileVirtualizedViewport()
}

/// Base `NSScrollView` for virtualized AppKit document views (transcript, diff,
/// and any future virtualized lists).
///
/// Guarantees that mounted rows stay reconciled across every lifecycle event
/// that can give a scroll view its viewport without posting
/// `NSView.boundsDidChangeNotification` (`layout()`, `viewDidMoveToWindow()`,
/// `viewDidUnhide()`). Pairing this with `NSView.pcodeClipViewportRect` prevents
/// ancestor-clipped slide-in transitions or off-screen parking from leaving a
/// virtualized scroll view blank until the user scrolls.
@MainActor
class PCodeVirtualizedScrollView: NSScrollView {
    private var virtualizedDocument: (any PCodeVirtualizedDocumentView)? {
        documentView as? any PCodeVirtualizedDocumentView
    }

    /// Subclasses override this instead of `layout()` to size the document view
    /// and position chrome (sticky headers, floating buttons, etc.).
    /// `PCodeVirtualizedScrollView.layout()` always reconciles the document's
    /// clip viewport afterwards so a subclass cannot forget to remount rows when
    /// the clip view gains size without posting `boundsDidChangeNotification`.
    func layoutVirtualizedContent() {}

    final override func layout() {
        super.layout()
        layoutVirtualizedContent()
        virtualizedDocument?.reconcileVirtualizedViewport()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !bounds.isEmpty {
            layoutVirtualizedContent()
            virtualizedDocument?.reconcileVirtualizedViewport()
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if !bounds.isEmpty {
            layoutVirtualizedContent()
            virtualizedDocument?.reconcileVirtualizedViewport()
        }
    }
}
