import AppKit
import CodeEditSourceEditor

/// Coordinator that bridges programmatic jump-to-line requests onto `TextViewController`,
/// scrolling the target line into view once the editor it is meant for is on screen.
@MainActor
final class SourceEditorJumpCoordinator: TextViewCoordinator {
    typealias Editor = (path: String, id: String)

    /// The editor the viewer is building, so a new controller knows which one it belongs to.
    var mountingEditor: Editor?
    private weak var controller: TextViewController?
    private var controllerEditorID: String?
    private var pendingJump: (editor: Editor, positions: [CursorPosition])?

    private static let layoutRetryDelay: TimeInterval = 0.05
    private static let maxLayoutRetries = 40

    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
        controllerEditorID = mountingEditor?.id
        // The file was reloaded into a new editor before the jump happened.
        if let mountingEditor, pendingJump?.editor.path == mountingEditor.path {
            pendingJump?.editor = mountingEditor
        }
        schedulePendingJump()
    }

    /// Nothing to drop: an editor goes away after its replacement is prepared, so clearing
    /// `controller` here would lose the new one.
    func destroy() {}

    func jump(to positions: [CursorPosition], in editor: Editor) {
        pendingJump = (editor: editor, positions: positions)
        schedulePendingJump()
    }

    /// On a later turn, when the editor has its text and SwiftUI has mounted it.
    private func schedulePendingJump() {
        guard pendingJump != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.applyPendingJump(retries: Self.maxLayoutRetries) }
    }

    private func applyPendingJump(retries: Int) {
        // Another file's editor: the right one picks the jump up in `prepareCoordinator`.
        guard let pendingJump, let controller, controllerEditorID == pendingJump.editor.id else { return }
        guard let scrollView = controller.scrollView, scrollView.window != nil,
              scrollView.contentView.bounds.height > 0
        else {
            guard retries > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.layoutRetryDelay) { [weak self] in
                self?.applyPendingJump(retries: retries - 1)
            }
            return
        }
        self.pendingJump = nil
        controller.setCursorPositions(pendingJump.positions)
        revealSelectionStart(in: controller, scrollView: scrollView)
    }

    /// The library's own `scrollToVisible` does nothing unless the editor has keyboard focus,
    /// which a click on a link elsewhere leaves where it was.
    private func revealSelectionStart(in controller: TextViewController, scrollView: NSScrollView) {
        guard let textView = controller.textView,
              let start = textView.selectionManager.textSelections.first?.range.location
        else { return }
        let clipView = scrollView.contentView
        // Heights of wrapped lines are estimates until they are laid out, so the line can move
        // as the view gets there.
        for _ in 0..<8 {
            guard let line = textView.layoutManager.rectForOffset(start) else { return }
            let visible = clipView.bounds
            if line.minY >= visible.minY, line.maxY <= visible.maxY { return }
            // A third of the way down, leaving more room for what follows the line.
            var target = visible
            target.origin = CGPoint(x: 0, y: line.minY - visible.height / 3)
            clipView.scroll(to: clipView.constrainBoundsRect(target).origin)
            scrollView.reflectScrolledClipView(clipView)
            textView.layoutManager.layoutLines()
        }
    }
}
