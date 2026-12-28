import AppKit

/// The questions in an answer's text: click one to quote it above the editor and reply.
/// Found when the pointer is over the text, so rendering and streaming do nothing for them.
enum AnswerQuestions {
    private static let closers = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\"'”’»)]*_"))

    /// The sentences of `text` that end in a question mark, in order. A mark inside code
    /// (`String?`) ends nothing, and code blocks hold no questions.
    static func ranges(in text: NSAttributedString) -> [NSRange] {
        guard text.string.contains(where: { $0 == "?" || $0 == "？" }) else { return [] }
        let string = text.string as NSString
        var found: [NSRange] = []
        var start = 0
        while start < string.length {
            // A tab parts a list marker from its item, and the cells of a nested table.
            let stop = string.rangeOfCharacter(
                from: CharacterSet.newlines.union(.init(charactersIn: "\t")),
                range: NSRange(location: start, length: string.length - start))
            let end = stop.location == NSNotFound ? string.length : stop.location
            if end > start, text.attribute(.pcodeCodeBlockFill, at: start, effectiveRange: nil) == nil {
                found += questions(in: NSRange(location: start, length: end - start), of: text)
            }
            start = end + 1
        }
        return found
    }

    private static func questions(in line: NSRange, of text: NSAttributedString) -> [NSRange] {
        let string = text.string as NSString
        func isCode(_ index: Int) -> Bool {
            text.attribute(.pcodeInlineCodeFill, at: index, effectiveRange: nil) != nil
        }
        var found: [NSRange] = []
        var start = line.location
        string.enumerateSubstrings(in: line, options: [.bySentences, .substringNotRequired]) { _, _, enclosing, _ in
            let sentence = NSRange(location: start, length: NSMaxRange(enclosing) - start)
            let last = string.rangeOfCharacter(from: closers.inverted, options: .backwards, range: sentence)
            guard last.location != NSNotFound else { return }
            // `String?` in code and `/a?b=c` in an address only look like an end: the sentence goes on.
            let end = NSMaxRange(enclosing)
            let isInWord = string.character(at: last.location) == 0x3F
                && end < NSMaxRange(line) && (0x21...0x7E).contains(string.character(at: end))
                && UnicodeScalar(string.character(at: end - 1)).map(CharacterSet.whitespaces.contains) != true
            if isInWord || (isCode(last.location) && end < NSMaxRange(line)) { return }
            start = NSMaxRange(sentence)
            guard ["?", "？"].contains(string.substring(with: last)), !isCode(last.location),
                  string.rangeOfCharacter(from: .alphanumerics, range: sentence).location != NSNotFound
            else { return }
            let first = string.rangeOfCharacter(from: .whitespaces.inverted, range: sentence).location
            let final = string.rangeOfCharacter(from: .whitespaces.inverted, options: .backwards, range: sentence)
            found.append(NSRange(location: first, length: NSMaxRange(final) - first))
        }
        return found
    }
}

extension TranscriptDocumentView {
    struct AnswerQuestion {
        let itemID: String
        let range: NSRange
        let text: String
        let textView: TextKit2BlockView
    }

    /// How long a click on a question waits for a second one, which selects a word instead.
    static let questionClickDelay = min(NSEvent.doubleClickInterval, 0.25)

    /// The questions in row `index` that a click would quote; none where no composer takes them.
    func answerQuestions(at index: Int) -> [AnswerQuestion] {
        guard onAskAbout != nil, items.indices.contains(index), items[index].kind == .prose,
              let textView = mountedViews[items[index].id]?.primaryTextView, !textView.isHidden
        else { return [] }
        let string = (textView.textContentStorage.attributedString?.string ?? "") as NSString
        return textView.questionRanges.map {
            AnswerQuestion(itemID: items[index].id, range: $0, text: string.substring(with: $0), textView: textView)
        }
    }

    func answerQuestion(at point: CGPoint) -> AnswerQuestion? {
        guard let index = rowIndex(under: point),
              let textView = mountedViews[items[index].id]?.primaryTextView,
              let offset = textView.characterIndex(under: textView.convert(point, from: self))
        else { return nil }
        return answerQuestions(at: index).first { NSLocationInRange(offset, $0.range) }
    }

    /// Mark the question under the pointer as something to click, or none.
    func hoverQuestion(_ question: AnswerQuestion?) {
        if questionHover !== question?.textView { questionHover?.hoveredQuestion = nil }
        questionHover = question?.textView
        questionHover?.highlightColor = theme.linkColor.withAlphaComponent(0.16)
        questionHover?.hoveredQuestion = question?.range
    }

    /// Put `question` above the editor, as selecting it and pressing "Add to Message" would.
    /// Nothing if its row has scrolled away or its text has changed since it was found.
    func ask(about question: AnswerQuestion) {
        guard let onAskAbout, let index = indexOfItem(id: question.itemID),
              answerQuestions(at: index).contains(where: { $0.range == question.range && $0.text == question.text }),
              let quote = ComposerQuote(
                  text: question.text, origin: .reply,
                  turnPrompt: TranscriptRowTurn.owning(itemAt: index, in: items)?.promptText ?? "")
        else { return }
        onAskAbout(quote)
    }

    /// Ask about `question` unless another press follows at once, or the keyboard goes
    /// somewhere else, which quoting would take it back from.
    func askAfterClick(about question: AnswerQuestion) {
        questionClick?.cancel()
        let responder = window?.firstResponder
        questionClick = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.questionClickDelay))
            guard !Task.isCancelled, let self, self.window?.firstResponder === responder else { return }
            self.ask(about: question)
        }
    }
}
