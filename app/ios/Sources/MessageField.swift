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
    var focus: FocusState<Bool>.Binding?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MessageTextView {
        let view = MessageTextView()
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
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
        view.isEditable = context.environment.isEnabled
        view.pasteImage = view.isEditable && attachments?.canAdd == true ? attachments?.paste(from:) : nil
        if view.text != text { view.text = text }
        if let focus, focus.wrappedValue != view.isFirstResponder {
            if focus.wrappedValue { view.becomeFirstResponder() } else { view.resignFirstResponder() }
        }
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

        init(_ field: MessageField) { self.field = field }

        func textViewDidChange(_ textView: UITextView) {
            field.text = textView.text
        }

        func textViewDidBeginEditing(_ textView: UITextView) { field.focus?.wrappedValue = true }
        func textViewDidEndEditing(_ textView: UITextView) { field.focus?.wrappedValue = false }
    }
}
