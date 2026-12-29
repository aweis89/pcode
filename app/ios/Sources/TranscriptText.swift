import SwiftUI

extension EnvironmentValues {
    @Entry var quoteSelection: Binding<MessageQuote?>?
    @Entry var quoteSource: MessageQuote.Source = .reply
    @Entry var isBlockQuote = false
}

/// SwiftUI Text doesn't expose the selected range or its edit menu on iOS.
struct TranscriptText: UIViewRepresentable {
    let text: AttributedString
    var style: UIFont.TextStyle = .body
    var weight: UIFont.Weight?
    var monospaced = false
    var spacing: CGFloat = 0
    var secondary = false
    var isGrowing = false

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
        context.coordinator.picked = context.environment.quoteSelection
        context.coordinator.source = context.environment.quoteSource
        let limit = context.environment.lineLimit ?? 0
        view.textContainer.maximumNumberOfLines = limit
        view.textContainer.lineBreakMode = limit == 0 ? .byWordWrapping : .byTruncatingTail
        let isStep = context.environment.quoteSource == .activity
        let content = styled(
            for: view.traitCollection, isStep: isStep, subdued: secondary || isStep || context.environment.isBlockQuote)
        context.coordinator.apply(content, to: view, reveal: isGrowing && !context.environment.accessibilityReduceMotion)
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        coordinator.reveal?.stop()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let ideal = context.coordinator.idealWidth(of: uiView)
        let width = min(proposal.width ?? ideal, ideal)
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: fit.height)
    }

    /// Keep the Markdown links and presentation intents, but resolve fonts for UIKit.
    private func styled(for traits: UITraitCollection, isStep: Bool, subdued: Bool) -> NSAttributedString {
        let base = UIFont.preferredFont(forTextStyle: isStep && style == .body ? .subheadline : style, compatibleWith: traits)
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
            result[run.range].uiKit.foregroundColor = subdued ? .secondaryLabel : .label
            if intent.contains(.code) { result[run.range].uiKit.backgroundColor = .tertiarySystemFill }
            if intent.contains(.strikethrough) { result[run.range].uiKit.strikethroughStyle = .single }
        }
        let content = NSMutableAttributedString(attributedString: NSAttributedString(result))
        if spacing > 0 {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = spacing
            content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
        }
        return content
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var picked: Binding<MessageQuote?>?
        var source = MessageQuote.Source.reply
        private var naturalWidth: CGFloat?

        private(set) var reveal: TextReveal?

        func apply(_ content: NSAttributedString, to view: UITextView, reveal shouldReveal: Bool = false) {
            if !shouldReveal { reveal?.stop() }
            // Reassigning unchanged text drops the selection. Font changes count, too.
            guard !content.isEqual(to: view.attributedText) else { return }
            let old = view.text ?? ""
            if shouldReveal, !old.isEmpty, content.length > old.utf16.count,
               content.string.utf8.starts(with: old.utf8), content.string.hasPrefix(old) {
                if reveal == nil { reveal = TextReveal() }
                reveal?.append(to: view, from: old.utf16.count)
            } else {
                reveal?.stop()
            }
            view.attributedText = content
            naturalWidth = nil
        }

        /// As on Mac, measure once per styled revision, not once per proposed width.
        func idealWidth(of view: UITextView) -> CGFloat {
            if let naturalWidth { return naturalWidth }
            let width = ceil(view.attributedText.size().width)
            naturalWidth = width
            return width
        }

        func textView(
            _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard let picked, let selection = Range(range, in: textView.text),
                  let quote = MessageQuote(String(textView.text[selection]), from: source) else { return nil }
            let action = UIAction(title: "Add to Message", image: UIImage(systemName: "text.quote")) {
                [weak textView] _ in
                textView?.resignFirstResponder()
                picked.wrappedValue = quote
            }
            return UIMenu(children: [action] + suggestedActions)
        }
    }
}
