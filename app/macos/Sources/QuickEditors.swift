import AppKit
import SwiftUI

/// The number on one editor while Quick Keys listens (tap ⌃, then the number).
struct QuickEditorTag: Equatable, Identifiable {
    /// One-based, in reading order.
    let number: Int
    /// The editor's text area, in its window from the top left.
    let frame: CGRect
    let focused: Bool
    var id: Int { number }
}

/// Every message editor on screen in one window: sessions side by side, `/btw`, Conductor.
@MainActor
struct QuickEditors {
    static let limit = 9
    /// Slivers don't count: an editor mid-animation, or squeezed out of a narrow split.
    private static let minimumSize = NSSize(width: 40, height: 12)

    private(set) var views: [Weak] = []
    private(set) var tags: [QuickEditorTag] = []

    struct Weak { weak var view: ComposerTextView? }

    init() {}

    init(in window: NSWindow?) {
        guard let window, let content = window.contentView else { return }
        var found: [(view: ComposerTextView, frame: CGRect)] = []
        Self.collect(content) { view in
            let area: NSView = view.enclosingScrollView ?? view
            // Views don't clip by default, so this can reach past the editor.
            let visible = area.visibleRect.intersection(area.bounds)
            guard visible.width >= Self.minimumSize.width, visible.height >= Self.minimumSize.height,
                  !view.isInputCovered() else { return }
            var frame = area.convert(visible, to: nil)
            guard Self.reaches(area, at: NSPoint(x: frame.midX, y: frame.midY), in: content) else { return }
            frame.origin.y = content.frame.maxY - frame.maxY
            found.append((view, frame))
        }
        // One editor needs no number.
        guard found.count > 1 else { return }
        let ordered = Self.readingOrder(found.map(\.frame)).prefix(Self.limit).map { found[$0] }
        views = ordered.map { Weak(view: $0.view) }
        tags = ordered.enumerated().map { index, editor in
            QuickEditorTag(
                number: index + 1, frame: editor.frame, focused: window.firstResponder === editor.view)
        }
    }

    /// Whether a click at `point` (in the window) lands in `area`, not on a scrim, an expanded
    /// inspector or anything else lying over it.
    private static func reaches(_ area: NSView, at point: NSPoint, in content: NSView) -> Bool {
        // From the window's frame view, which holds a `WorkspacePreview` over the content.
        let hit = content.superview?.hitTest(point) ?? content.hitTest(point)
        return hit.map { $0.isDescendant(of: area) } ?? false
    }

    func view(numbered number: Int) -> ComposerTextView? {
        views.indices.contains(number - 1) ? views[number - 1].view : nil
    }

    /// Move the keyboard to the editor with this number. False when there is none.
    func focus(_ character: Character, in workspace: Workspace) -> Bool {
        guard let number = character.wholeNumberValue, let view = view(numbered: number), view.window != nil
        else { return false }
        workspace.focusEditor(view)
        return true
    }

    /// Left to right, and top to bottom among editors in the same column.
    nonisolated static func readingOrder(_ frames: [CGRect]) -> [Int] {
        frames.indices.sorted { a, b in
            let first = frames[a], second = frames[b]
            let shared = min(first.maxX, second.maxX) - max(first.minX, second.minX)
            if shared > min(first.width, second.width) / 2 { return first.minY < second.minY }
            return first.minX < second.minX
        }
    }

    private static func collect(_ view: NSView, _ found: (ComposerTextView) -> Void) {
        // Kept mounted but out of sight.
        guard !view.isHidden, view.alphaValue > 0.05, (view.layer?.opacity ?? 1) > 0.05 else { return }
        if let editor = view as? ComposerTextView { return found(editor) }
        for child in view.subviews { collect(child, found) }
    }
}

/// The numbers over their editors, at each one's trailing edge, clear of the first words.
struct QuickEditorTags: View {
    let tags: [QuickEditorTag]

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            ForEach(tags) { tag in
                QuickKeycap(key: "\(tag.number)", highlighted: true)
                    // Already here: pressing it changes nothing.
                    .opacity(tag.focused ? 0.45 : 1)
                    .position(
                        x: tag.frame.maxX - origin.x - 16,
                        y: tag.frame.minY - origin.y + min(18, tag.frame.height / 2))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
