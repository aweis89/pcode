import CoreGraphics

/// How tall a transcript row will probably be, before it is laid out and measured.
@MainActor
struct TranscriptHeightEstimator {
    /// The transcript's width; 0 before its first layout.
    let width: CGFloat
    let typography: TypographySnapshot
    /// Event cards the reader flipped from their default expansion.
    let toggledEventIDs: Set<String>
    let siblingInfoByTurnID: [String: TurnSiblingInfo]
    let thoughtLook: (TranscriptItem) -> ThinkingCardView.Look

    private static func utf8LineCount(of text: String, cap: Int = Int.max) -> Int {
        var lines = 1
        for byte in text.utf8 where byte == 0x0A {
            lines += 1
            if lines >= cap { return cap }
        }
        return lines
    }

    /// Characters of `scale`-sized prose that fit on one line of the reading column. The
    /// measure is `typography.proseWidth` characters whenever the pane is wide
    /// enough, fewer in a narrow one. Never assume a fixed count: paragraphs then start too
    /// tall and the document shrinks as rows are measured.
    func charsPerLine(scale: CGFloat = 1) -> CGFloat {
        var chars = CGFloat(typography.proseWidth)
        if width > 0 {
            let measure = TranscriptDocumentView.readingMeasures(for: typography).prose
            let column = TranscriptDocumentView.columnMetrics(forAvailableWidth: width, typography: typography)
            // A prose row's text sits inside `textInsetX` on both sides.
            let textWidth = column.proseWidth - ProseRowView.textInsetX * 2
            if measure > 0 { chars *= min(1, textWidth / measure) }
        }
        return max(16, chars / max(0.5, scale))
    }

    /// Lines `text` wraps to at `charsPerLine`, line by line, so lists and short lines each
    /// take a line of their own; a blank line (paragraph break) counts as half a line, about
    /// what paragraph spacing adds. Counts Unicode scalars, with East Asian wide ones (CJK,
    /// Hangul, fullwidth forms, emoji) as two columns. A trailing newline adds nothing.
    static func wrappedLineCount(of text: String, charsPerLine: CGFloat, cap: Int) -> Int {
        let perLine = max(1, Int(charsPerLine))
        let capHalves = cap * 2
        var halfLines = 0
        var run = 0
        func wrappedHalves() -> Int { 2 * ((run + perLine - 1) / perLine) }
        for scalar in text.unicodeScalars {
            if scalar.value == 0x0A {
                halfLines += run == 0 ? 1 : wrappedHalves()
                run = 0
                if halfLines >= capHalves { return cap }
            } else {
                run += isWideScalar(scalar) ? 2 : 1
                // A huge single line needn't be scanned to the end once it fills the cap.
                if halfLines + wrappedHalves() >= capHalves { return cap }
            }
        }
        if run > 0 { halfLines += wrappedHalves() }
        return max(1, min(cap, (halfLines + 1) / 2))
    }

    /// Scalars that take two columns in prose fonts (East Asian wide and fullwidth, emoji).
    private static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
             0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    func height(for item: TranscriptItem) -> CGFloat {
        switch item.payload {
        case .tool(let call, false) where call.isDelegate: return ToolCardView.agentRowHeight(typography)
        case .tool: return ToolRowHeader.height
        case .toolGroup(let payload):
            let rows = payload.windowEntries.count
            let spinnerLine = payload.isLiveHeading ? LiveHeading.spinnerLineHeight : 0
            guard rows > 0 else { return spinnerLine + ToolGroupCardView.rowHeight }
            return spinnerLine + ToolGroupCardView.windowHeight(rowCount: rows, lineHeight: ToolGroupCardView.lineHeight(typography))
        case .note(_, let tone) where tone.isHeading:
            return ToolRowHeader.height
        case .note(let text, _):
            let lines = Self.wrappedLineCount(
                of: text, charsPerLine: charsPerLine(scale: NoteRowView.fontScale), cap: 40)
            return 2 + CGFloat(lines) * typography.lineHeight(scale: NoteRowView.fontScale)
        case .status: return 24
        case .continuation, .fork: return ContinuationRowView.estimatedHeight
        case .answerActions: return AnswerActionsRowView.rowHeight
        case .editFold: return EditFoldRowView.rowHeight
        case .narration(let note): return NarrationRowView.estimatedHeight(for: note, typography: typography)
        case .prompt(let label, let text, let isSide):
            if let card = item.eventCard, card.expanded == toggledEventIDs.contains(item.id) {
                return card.isThreadLine ? ToolRowHeader.height : 32
            }
            let lines: Int
            if item.eventCard == nil, !TranscriptItem.usesMarkdown(forSource: item.promptSource),
               let split = QuotedPrompt.split(of: text)
            {
                let typedLines = split.text.isEmpty ? 0 : max(
                    1, min(28, max(Self.utf8LineCount(of: split.text, cap: 28), split.text.utf8.count / 68 + 1)))
                let quoteLines = split.quotes.reduce(0) { sum, quote in
                    let body = max(1, max(Self.utf8LineCount(of: quote.text, cap: QuotedPrompt.maxCollapsedLines + 2),
                                          quote.text.utf8.count / 68 + 1))
                    let clamped = body > QuotedPrompt.maxCollapsedLines ? QuotedPrompt.maxCollapsedLines + 1 : body
                    return sum + 1 + clamped
                }
                lines = max(1, min(28, typedLines + quoteLines))
            } else if item.eventCard == nil, !TranscriptItem.usesMarkdown(forSource: item.promptSource),
                      let answers = AnsweredQuestion.parse(text)
            {
                let pairLines = answers.reduce(0) { sum, entry in
                    let qLines = max(1, entry.headingLine.utf8.count / 64 + 1)
                    let pillLines = entry.picked.isEmpty ? 0 : max(1, (entry.picked.joined(separator: "   ").utf8.count) / 48 + 1)
                    let typedLines = entry.typed.isEmpty ? (entry.skipped && entry.picked.isEmpty ? 1 : 0)
                        : max(1, max(Self.utf8LineCount(of: entry.typed, cap: 24), entry.typed.utf8.count / 60 + 1))
                    return sum + qLines + pillLines + typedLines + 1
                }
                lines = max(2, min(32, pairLines))
            } else {
                let newlineLines = Self.utf8LineCount(of: text, cap: 28)
                let wrappedLines = text.utf8.count / 68 + 1
                lines = max(1, min(28, max(newlineLines, wrappedLines)))
            }
            let siblingExtra: CGFloat = (!isSide && item.turnID.flatMap({ siblingInfoByTurnID[$0] }) != nil)
                ? (PromptRowView.siblingBarGap + PromptRowView.siblingBarHeight)
                : 0
            let images = item.promptSource.isEmpty ? PromptImages.files(in: text).count : 0
            let imageExtra = images == 0 ? 0 : ThumbnailGrid.gap + ThumbnailGrid.estimatedHeight
            let linesExtra = item.promptSource.isEmpty
                ? SentLines.shown(in: text, row: item.id).reduce(0) { $0 + LineCardView.gap + LineCardView.height($1) } : 0
            return (label.isEmpty ? 20 : 28) + CGFloat(lines) * typography.lineHeight() + siblingExtra + imageExtra + linesExtra
        case .prose(let markdown, let definitions, _, _, _, _):
            let lines = Self.wrappedLineCount(of: markdown, charsPerLine: charsPerLine(), cap: 40)
            let images = TranscriptMarkdown.localImageCount(markdown, referenceDefinitions: definitions)
            return CGFloat(lines) * typography.lineHeight() + ProseRowView.textInsetY * 2
                + CGFloat(images) * MarkdownImage.estimatedHeight
        case .codeBlock where item.figure != nil:
            let figure = item.figure!
            if case .comparison(let spec) = figure {
                let sizes: [CGSize?] = Array(repeating: CGSize(width: 640, height: 400), count: spec.sides.count)
                let layout = ComparisonView.layout(for: spec, sizes: sizes, width: 640, chosen: nil)
                return FigureRowView.height(of: figure, sizes: sizes, width: 640, layout: layout)
            }
            return FigureRowView.height(of: figure, sizes: [], width: 640)
        case .codeBlock(_, let code, _, let showHeader, _, _):
            let lineCount = Self.utf8LineCount(of: code)
            return (showHeader ? CodeBlockView.headerHeight : 0) + 20 + CGFloat(lineCount) * typography.lineHeight(scale: typography.codeBlockScale)
        case .table(let table):
            return TableBlockView.estimatedHeight(for: table, typography: typography)
        case .diff(let diff, let isExpanded):
            guard isExpanded else { return DiffCardView.headerHeight }
            let lineCount = Self.utf8LineCount(of: diff.patch, cap: 200)
            return DiffCardView.headerHeight + 40 + CGFloat(lineCount) * typography.lineHeight(scale: typography.codeBlockScale)
        case .thinking(let thinking):
            if let caption = thinking.caption {
                let scale = ThinkingCardView.captionScale
                let lines = Self.wrappedLineCount(of: caption, charsPerLine: charsPerLine(scale: scale), cap: thinking.steps == nil ? 4 : 1)
                return ThinkingCardView.captionTopPadding + CGFloat(lines) * typography.lineHeight(scale: scale)
            }
            if thoughtLook(item) == .folded {
                let scale = ToolRowHeader.lineScale
                let lines = Self.wrappedLineCount(
                    of: thinking.text, charsPerLine: charsPerLine(scale: scale), cap: ThinkingCardView.maxFoldedLines)
                return ThinkingCardView.foldedPadding * 2 + CGFloat(lines) * typography.lineHeight(scale: scale)
            }
            // Shown in full, long thoughts need an honest estimate.
            let lines = Self.wrappedLineCount(
                of: thinking.text,
                charsPerLine: charsPerLine(scale: ThinkingCardView.bodyScale),
                cap: 400)
            return (ThinkingCardView.wellMargin + ThinkingCardView.wellPadding) * 2
                + typography.lineHeight(scale: ToolRowHeader.lineScale)
                + CGFloat(lines) * typography.lineHeight(scale: ThinkingCardView.bodyScale)
        }
    }
}
