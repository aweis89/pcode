import SwiftUI

/// Pure UI decision helpers for `TaskDetailSheet`'s close/discard/shortcut guards.
enum TaskDetailSheetGuard {
    enum CloseAction: Equatable {
        case dismiss
        case confirmDiscard
    }

    static func hasUnsavedChanges(
        saved: BoardTask,
        title: String,
        body: String,
        model: String,
        effort: String,
        done: Bool,
        blockedBy: Set<String>
    ) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines) != saved.title.trimmingCharacters(in: .whitespacesAndNewlines)
            || body != saved.body
            || model != saved.model
            || effort != saved.effort
            || done != saved.done
            || blockedBy != Set(saved.blockedBy)
    }

    static func closeShortcutEnabled(isEditing: Bool, hasUnsavedChanges: Bool) -> Bool {
        !isEditing && !hasUnsavedChanges
    }

    static func closeHelp(isEditing: Bool, hasUnsavedChanges: Bool) -> String {
        closeShortcutEnabled(isEditing: isEditing, hasUnsavedChanges: hasUnsavedChanges)
            ? "Close (Esc)"
            : "Close"
    }

    static func closeAction(hasUnsavedChanges: Bool) -> CloseAction {
        hasUnsavedChanges ? .confirmDiscard : .dismiss
    }
}

/// Conditionally attaches `.keyboardShortcut(.cancelAction)` so Esc closes in Read mode
/// and cancels the draft in Edit mode without colliding.
struct CancelShortcutIf: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.keyboardShortcut(.cancelAction)
        } else {
            content
        }
    }
}

/// Configures the SwiftUI sheet window once on attach so it opens at a generous, readable
/// size (clamped to the parent window) and can be drag-resized by the user.
struct TaskSheetWindowSizer: NSViewRepresentable {
    let idealSize: NSSize
    let minSize: NSSize

    func makeNSView(context: Context) -> SizerView {
        SizerView(idealSize: idealSize, minSize: minSize)
    }

    func updateNSView(_ nsView: SizerView, context: Context) {}

    final class SizerView: NSView {
        private let idealSize: NSSize
        private let minSize: NSSize
        private var configuredWindow: ObjectIdentifier?

        init(idealSize: NSSize, minSize: NSSize) {
            self.idealSize = idealSize
            self.minSize = minSize
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let id = ObjectIdentifier(window)
            guard configuredWindow != id else { return }
            configuredWindow = id
            DispatchQueue.main.async { [weak window, idealSize, minSize] in
                guard let window else { return }
                window.styleMask.insert(.resizable)
                window.contentMinSize = minSize
                var target = idealSize
                if let parent = window.sheetParent {
                    let maxW = max(minSize.width, parent.frame.width - 72)
                    let maxH = max(minSize.height, parent.frame.height - 72)
                    target.width = min(target.width, maxW)
                    target.height = min(target.height, maxH)
                }
                let current = window.contentRect(forFrameRect: window.frame).size
                if abs(current.width - target.width) > 1 || abs(current.height - target.height) > 1 {
                    let oldFrame = window.frame
                    var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: target))
                    if let parent = window.sheetParent {
                        newFrame.origin.x = round(parent.frame.midX - newFrame.width / 2)
                    } else {
                        newFrame.origin.x = round(oldFrame.midX - newFrame.width / 2)
                    }
                    newFrame.origin.y = oldFrame.maxY - newFrame.height
                    window.setFrame(newFrame, display: true)
                }
            }
        }
    }
}
