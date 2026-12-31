import SwiftUI

/// A plain text editor that accepts pictures without inserting an attachment character.
final class MessageTextView: UITextView {
    var pasteboard = UIPasteboard.general
    var pasteImage: ((UIPasteboard) -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), pasteImage != nil, pasteboard.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if let pasteImage, pasteboard.hasImages {
            pasteImage(pasteboard)
        } else {
            super.paste(sender)
        }
    }
}

struct MessageField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let lines: ClosedRange<Int>
    let attachments: AttachmentInput?
    var focus: Binding<Bool>?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MessageTextView {
        let view = MessageTextView()
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        context.coordinator.watch(view)
        view.addSubview(context.coordinator.hint)
        return view
    }

    func updateUIView(_ view: MessageTextView, context: Context) {
        context.coordinator.field = self
        let hint = context.coordinator.hint
        hint.text = placeholder
        hint.textColor = .placeholderText
        hint.font = view.font
        hint.sizeToFit()
        hint.isHidden = !text.isEmpty
        view.accessibilityLabel = placeholder
        let isEnabled = context.environment.isEnabled
        context.coordinator.isEnabled = isEnabled
        view.pasteImage = isEnabled && attachments?.canAdd == true ? attachments?.paste(from:) : nil
        context.coordinator.render(text, in: view)
        context.coordinator.settle(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MessageTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, let line = uiView.font?.lineHeight else { return nil }
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let height = min(max(fit.height, line * CGFloat(lines.lowerBound)), line * CGFloat(lines.upperBound))
        return CGSize(width: width, height: ceil(height))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var field: MessageField
        let hint = UILabel()
        var isEnabled = true
        private var isSettling = false

        init(_ field: MessageField) { self.field = field }

        private weak var editor: MessageTextView?
        private var lastText: String?
        private var interrupted = false
        private var awake: KeepAwake?
        private var timeout: Task<Void, Never>?

        func watch(_ view: MessageTextView) {
            editor = view
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(pause), name: UIApplication.willResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        // Keyboard dictation can change the visible composition before reporting an edit.
        // Don't replace it on an unrelated SwiftUI refresh, but honor an external edit or send.
        func render(_ text: String, in view: MessageTextView) {
            if text == lastText, view.isFirstResponder, !interrupted { return }
            lastText = text
            if view.text != text { view.text = text }
        }

        @objc private func pause() {
            guard let editor, editor.isFirstResponder, isEnabled else { return }
            interrupted = true
            releaseDisplay()
            if field.text == lastText, editor.text != lastText, editor.text.count >= field.text.count {
                lastText = editor.text
                field.text = editor.text
            }
        }

        @objc private func resume() {
            guard interrupted else { return }
            interrupted = false
            if let editor, editor.text != field.text { editor.text = field.text }
        }

        // UIKit has no keyboard dictation start callback. Renew a bounded grace period
        // as words arrive rather than keeping an unattended keyboard awake forever.
        private func editing() {
            if awake == nil { awake = KeepAwake() }
            timeout?.cancel()
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                self?.releaseDisplay()
            }
        }

        private func releaseDisplay() {
            timeout?.cancel()
            timeout = nil
            awake = nil
        }

        /// Turn `view` on or off and give it the keyboard or take that away. What moves the
        /// keyboard waits for SwiftUI's update to end. UIKit looks for the next responder on the
        /// way, which asks SwiftUI for what it is still working out: under a long conversation
        /// that never ended, and iOS killed the app.
        func settle(_ view: MessageTextView) {
            // Turning off a box that has the keyboard takes it away too.
            if !view.isFirstResponder { view.isEditable = isEnabled }
            guard !isSettling, view.isEditable != isEnabled || isFocusStale(view) else { return }
            isSettling = true
            Task { [weak self, weak view] in
                guard let self else { return }
                isSettling = false
                guard let view else { return }
                // As things are by now: a tap in the box can have come in between.
                view.isEditable = isEnabled
                guard isFocusStale(view) else { return }
                if view.isFirstResponder {
                    view.resignFirstResponder()
                } else if isEnabled {
                    view.becomeFirstResponder()
                }
            }
        }

        private func isFocusStale(_ view: MessageTextView) -> Bool {
            guard let focus = field.focus else { return false }
            return focus.wrappedValue != view.isFirstResponder
        }

        func textViewDidChange(_ textView: UITextView) {
            // Losing the keyboard can retract provisional text while the phone locks.
            if interrupted {
                guard field.text == lastText, textView.text.count >= field.text.count else { return }
            } else if textView.isFirstResponder { editing() }
            lastText = textView.text
            field.text = textView.text
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !interrupted { editing() }
            field.focus?.wrappedValue = true
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            releaseDisplay()
            field.focus?.wrappedValue = false
        }
    }
}
