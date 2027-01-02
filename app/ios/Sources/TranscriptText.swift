import SwiftUI

extension EnvironmentValues {
    @Entry var quoteSelection: Binding<MessageQuote?>?
    @Entry var sideQuoteSelection: Binding<MessageQuote?>?
    @Entry var quoteActionTitle = "Add to Message"
    @Entry var quoteSource: PromptQuote.Origin = .reply
    @Entry var isBlockQuote = false
    /// A note on the way to an answer.
    @Entry var isMuted = false
    /// In a thought, how far in its first line starts, after its label. Thoughts are set smaller
    /// than other steps.
    @Entry var thoughtIndent: CGFloat?
}

extension View {
    /// Draw Markdown in a dimmer ink, as tall as before.
    func muted(_ isMuted: Bool) -> some View {
        foregroundStyle(isMuted ? Color(TranscriptText.mutedInk) : .primary).environment(\.isMuted, isMuted)
    }
}

/// SwiftUI Text doesn't expose the selected range or its edit menu on iOS.
struct TranscriptText: View {
    let text: AttributedString
    var style: UIFont.TextStyle = .body
    var weight: UIFont.Weight?
    var monospaced = false
    var spacing: CGFloat = 0
    var secondary = false
    var firstLineIndent: CGFloat = 0
    /// Of code.
    var colors: [CodeColors.Span] = []

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.quoteSource) private var source
    @Environment(\.thoughtIndent) private var thoughtIndent

    /// As it is drawn: steps are set smaller than answers, and thoughts smaller still.
    static func drawn(_ style: UIFont.TextStyle, isStep: Bool, isThought: Bool) -> UIFont.TextStyle {
        isThought ? .footnote : isStep && style == .body ? .subheadline : style
    }

    var body: some View {
        SelectableText(
            text: text, style: style, weight: weight, monospaced: monospaced, spacing: spacing, secondary: secondary,
            firstLineIndent: firstLineIndent, colors: colors)
            // For a list's marker. Asking the text view has it lay its text out again each time.
            .alignmentGuide(.firstTextBaseline) { _ in
                let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
                let drawn = Self.drawn(style, isStep: source == .activity, isThought: thoughtIndent != nil)
                return UIFont.preferredFont(forTextStyle: drawn, compatibleWith: traits).ascender
            }
    }

    /// As the Mac's secondary ink. `secondaryLabel` is too faint for whole paragraphs.
    static let mutedInk = UIColor.label.withAlphaComponent(0.68)
    typealias Coordinator = SelectableText.Coordinator
}

struct SelectableText: UIViewRepresentable {
    /// A text view takes long to move into the window, and an answer can have a hundred.
    final class Holder: PcodeMobile.Holder {
        var text: UITextView { held as! UITextView }
        weak var coordinator: Coordinator?
        /// Being written out, or with a selection that leaving would end.
        override var isBusy: Bool {
            coordinator?.reveal?.isActive == true || text.isFirstResponder || text.selectedRange.length > 0
        }
    }

    let text: AttributedString
    var style: UIFont.TextStyle = .body
    var weight: UIFont.Weight?
    var monospaced = false
    var spacing: CGFloat = 0
    var secondary = false
    var firstLineIndent: CGFloat = 0
    /// Of code.
    var colors: [CodeColors.Span] = []

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Holder {
        let view = UITextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        let holder = Holder(view, reach: 1)
        holder.coordinator = context.coordinator
        context.environment.pageWatch?.add(holder)
        return holder
    }

    func updateUIView(_ holder: Holder, context: Context) {
        let view = holder.text
        context.coordinator.picked = context.environment.quoteSelection
        context.coordinator.sidePicked = context.environment.sideQuoteSelection
        context.coordinator.quoteActionTitle = context.environment.quoteActionTitle
        context.coordinator.source = context.environment.quoteSource
        context.coordinator.openURL = context.environment.openURL
        let limit = context.environment.lineLimit ?? 0
        if view.textContainer.maximumNumberOfLines != limit {
            view.textContainer.maximumNumberOfLines = limit
            context.coordinator.forgetSizes()
        }
        view.textContainer.lineBreakMode = limit == 0 ? .byWordWrapping : .byTruncatingTail
        let isStep = context.environment.quoteSource == .activity
        let isSubdued = secondary || isStep || context.environment.isBlockQuote
        let content = styled(
            for: traits(of: holder, in: context.environment), isStep: isStep, isThought: context.environment.thoughtIndent != nil,
            ink: isSubdued ? .secondaryLabel : context.environment.isMuted ? TranscriptText.mutedInk : .label,
            links: context.environment.sourceLinks)
        context.coordinator.apply(content, to: view, reveal: context.environment.answerReveal)
    }

    static func dismantleUIView(_ holder: Holder, coordinator: Coordinator) {
        coordinator.reveal?.finish(holder.text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Holder, context: Context) -> CGSize? {
        context.coordinator.size(of: uiView.text, proposed: proposal.width)
    }

    /// Out of the window a view doesn't know the reader's text size.
    private func traits(of view: UIView, in environment: EnvironmentValues) -> UITraitCollection {
        view.traitCollection.modifyingTraits {
            $0.preferredContentSizeCategory = UIContentSizeCategory(environment.dynamicTypeSize)
        }
    }

    /// Keep the Markdown links and presentation intents, but resolve fonts for UIKit.
    private func styled(
        for traits: UITraitCollection, isStep: Bool, isThought: Bool, ink: UIColor, links: SourceLinks
    ) -> NSAttributedString {
        let style = TranscriptText.drawn(style, isStep: isStep, isThought: isThought)
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        let text = links.applied(to: text)
        var result = text
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = weight.map { UIFont.systemFont(ofSize: base.pointSize, weight: $0) } ?? base
            if monospaced || intent.contains(.code) {
                let size = monospaced ? base.pointSize : UIFont.preferredFont(forTextStyle: isThought ? .caption1 : .callout, compatibleWith: traits).pointSize
                font = .monospacedSystemFont(ofSize: size, weight: .regular)
            }
            var symbolic = font.fontDescriptor.symbolicTraits
            if intent.contains(.stronglyEmphasized) { symbolic.insert(.traitBold) }
            if intent.contains(.emphasized) { symbolic.insert(.traitItalic) }
            if let descriptor = font.fontDescriptor.withSymbolicTraits(symbolic) {
                font = UIFont(descriptor: descriptor, size: font.pointSize)
            }
            result[run.range].uiKit.font = font
            result[run.range].uiKit.foregroundColor = ink
            if intent.contains(.code) { result[run.range].uiKit.backgroundColor = .tertiarySystemFill }
            if intent.contains(.strikethrough) { result[run.range].uiKit.strikethroughStyle = .single }
        }
        let content = NSMutableAttributedString(attributedString: NSAttributedString(result))
        for span in colors where span.range.upperBound <= content.length {
            content.addAttribute(.foregroundColor, value: span.kind.color, range: span.range)
        }
        if spacing > 0 || firstLineIndent > 0 {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = spacing
            content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
            if firstLineIndent > 0 {
                let first = NSMutableParagraphStyle()
                first.setParagraphStyle(paragraph)
                first.firstLineHeadIndent = firstLineIndent
                // A line break within the block starts a paragraph of its own.
                content.addAttribute(
                    .paragraphStyle, value: first,
                    range: (content.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0)))
            }
        }
        return content
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var picked: Binding<MessageQuote?>?
        var sidePicked: Binding<MessageQuote?>?
        var quoteActionTitle = "Add to Message"
        var source = PromptQuote.Origin.reply
        var openURL: OpenURLAction?
        private var naturalSize: CGSize?
        /// Heights by width, for the text there is now.
        private var heights: [CGFloat: CGFloat] = [:]

        private(set) weak var reveal: AnswerReveal?

        func apply(_ content: NSAttributedString, to view: UITextView, reveal: AnswerReveal? = nil) {
            self.reveal = reveal
            // Reassigning unchanged text drops the selection. Font changes count, too.
            guard !content.isEqual(to: view.attributedText) else { return }
            let selection = view.selectedRange
            let isSameText = content.string == view.text
            reveal?.willChange(view, to: content.string)
            view.attributedText = content
            // Only its colors came.
            if isSameText, selection.length > 0 { view.selectedRange = selection }
            forgetSizes()
        }

        func forgetSizes() {
            naturalSize = nil
            heights = [:]
        }

        /// Laying text out is most of the work of opening a conversation, and stacks ask for a
        /// size over and over: at no width and at any, to see how far a view gives, then at theirs.
        func size(of view: UITextView, proposed: CGFloat?) -> CGSize {
            // Nothing is shown at this width, where each letter would get a line of its own.
            if let proposed, proposed <= 0 { return CGSize(width: 0, height: view.font?.lineHeight ?? 0) }
            let natural = naturalSize(of: view)
            if proposed == .infinity, view.textContainer.maximumNumberOfLines == 0 { return natural }
            let width = min(proposed ?? natural.width, natural.width)
            if let height = heights[width] { return CGSize(width: width, height: height) }
            let height = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            heights[width] = height
            return CGSize(width: width, height: height)
        }

        /// With no line wrapped. As on Mac, measured once per styled revision.
        func naturalSize(of view: UITextView) -> CGSize {
            if let naturalSize { return naturalSize }
            let text = view.attributedText ?? NSAttributedString()
            let size = text.size()
            // `size()` leaves out the indent.
            let first = text.length > 0 ? text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil
            let rounded = CGSize(width: ceil(size.width + (first?.firstLineHeadIndent ?? 0)), height: ceil(size.height))
            naturalSize = rounded
            return rounded
        }

        func textView(
            _ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction
        ) -> UIAction? {
            guard case .link(let url) = textItem.content, SourceReference(url: url) != nil else { return defaultAction }
            return UIAction { [weak self] _ in self?.openURL?(url) }
        }

        func textView(
            _ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu
        ) -> UITextItem.MenuConfiguration? {
            // Its address means nothing outside the app.
            if case .link(let url) = textItem.content, SourceReference(url: url) != nil { return nil }
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }

        func textView(
            _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard picked != nil || sidePicked != nil,
                  let selection = Range(range, in: textView.text),
                  let quote = MessageQuote(String(textView.text[selection]), from: source) else { return nil }
            var actions: [UIMenuElement] = []
            if let picked {
                actions.append(UIAction(title: quoteActionTitle, image: UIImage(systemName: "text.quote")) {
                    [weak textView] _ in
                    textView?.resignFirstResponder()
                    picked.wrappedValue = quote
                })
            }
            if let sidePicked {
                actions.append(UIAction(
                    title: "Ask in Side Thread", image: UIImage(systemName: "arrow.turn.down.right")
                ) { [weak textView] _ in
                    textView?.resignFirstResponder()
                    sidePicked.wrappedValue = quote
                })
            }
            return UIMenu(children: actions + suggestedActions)
        }
    }
}
