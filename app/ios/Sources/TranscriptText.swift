import SwiftUI

extension EnvironmentValues {
    @Entry var addToMessage: (@MainActor (MessageQuote) -> Void)?
    @Entry var quoteSource: MessageQuote.Source = .reply
}

/// SwiftUI Text doesn't expose the selected range or its edit menu on iOS.
struct TranscriptText: UIViewRepresentable {
    let text: AttributedString
    var style: UIFont.TextStyle = .body
    var weight: UIFont.Weight?
    var monospaced = false
    var spacing: CGFloat = 0
    var secondary = false

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.add = context.environment.addToMessage
        context.coordinator.source = context.environment.quoteSource
        let limit = context.environment.lineLimit ?? 0
        view.textContainer.maximumNumberOfLines = limit
        view.textContainer.lineBreakMode = limit == 0 ? .byWordWrapping : .byTruncatingTail
        let content = styled(for: view.traitCollection)
        // Reassigning the string drops a selection, even when the words haven't changed.
        if !content.isEqual(to: view.attributedText) { view.attributedText = content }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let ideal = ceil(uiView.attributedText.size().width)
        let width = min(proposal.width ?? ideal, ideal)
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: fit.height)
    }

    /// Keep the Markdown links and presentation intents, but resolve fonts for UIKit.
    private func styled(for traits: UITraitCollection) -> NSAttributedString {
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacing
        var result = text
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = weight.map { UIFont.systemFont(ofSize: base.pointSize, weight: $0) } ?? base
            if monospaced || intent.contains(.code) {
                let size = monospaced ? base.pointSize : UIFont.preferredFont(forTextStyle: .callout, compatibleWith: traits).pointSize
                font = .monospacedSystemFont(ofSize: size, weight: .regular)
            }
            var symbolic = font.fontDescriptor.symbolicTraits
            if intent.contains(.stronglyEmphasized) { symbolic.insert(.traitBold) }
            if intent.contains(.emphasized) { symbolic.insert(.traitItalic) }
            if let descriptor = font.fontDescriptor.withSymbolicTraits(symbolic) {
                font = UIFont(descriptor: descriptor, size: font.pointSize)
            }
            result[run.range].uiKit.font = font
            result[run.range].uiKit.foregroundColor = secondary ? .secondaryLabel : .label
            result[run.range].uiKit.paragraphStyle = paragraph
            if intent.contains(.code) { result[run.range].uiKit.backgroundColor = .tertiarySystemFill }
            if intent.contains(.strikethrough) { result[run.range].uiKit.strikethroughStyle = .single }
        }
        return NSAttributedString(result)
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var add: ((MessageQuote) -> Void)?
        var source = MessageQuote.Source.reply

        func textView(
            _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard let add, let selection = Range(range, in: textView.text),
                  let quote = MessageQuote(String(textView.text[selection]), from: source) else { return nil }
            let action = UIAction(title: "Add to Message", image: UIImage(systemName: "text.quote")) {
                [weak textView] _ in
                textView?.resignFirstResponder()
                add(quote)
            }
            return UIMenu(children: [action] + suggestedActions)
        }
    }
}
