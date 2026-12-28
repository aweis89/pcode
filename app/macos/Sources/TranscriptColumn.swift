import AppKit

/// The column rows are laid out in.
extension TranscriptDocumentView {
    /// Code columns an expanded code, table, or diff row fits before scrolling.
    static let wideCodeColumns: CGFloat = 128
    /// Maximum width of an expanded chart card when the window has room to spare.
    static let maxChartWidth: CGFloat = 1080
    /// Maximum width of an expanded comparison figure when the window has room to spare.
    static let maxFigureWidth: CGFloat = 1360
    /// Minimum horizontal gain required before offering an inline Expand width control.
    static let minWidthExpandGain: CGFloat = 24
    /// A code card's width beyond its text: insets on both sides plus the line slack.
    static let wideCardChrome: CGFloat = CodeBlockView.textInsetX * 2 + CodeBlockView.lineSlack
    /// English-like sample for average advance (letter frequency and spaces of real prose).
    private static let measureSample =
        "When the cache misses, the loader reads the file from disk, parses each record, "
        + "and stores the result so the next request returns quickly."

    /// Horizontal reading column. By default every row fits `proseWidth` starting at `originX`
    /// so headings, text, code, tables, diffs, charts, comparisons, and images share one clean
    /// vertical spine. When the reader clicks an inline Expand control on a top-level block, it
    /// breaks out centered around the prose column up to `wideWidth` (code, tables, diffs,
    /// standalone images), `chartWidth` (charts), or `figureWidth` (comparisons).
    struct Column: Equatable {
        let originX: CGFloat
        let proseWidth: CGFloat
        let wideWidth: CGFloat
        /// Maximum width for comparison figures on roomy displays (never narrower than `wideWidth`).
        let figureWidth: CGFloat
        /// Right edge rows stay inside: the window less `horizontalPadding`.
        let maxX: CGFloat

        /// Width for a chart card: up to `maxChartWidth` (bounded by `wideWidth`), never narrower than prose.
        var chartWidth: CGFloat {
            min(wideWidth, max(proseWidth, TranscriptDocumentView.maxChartWidth))
        }

        /// Width for a row whose content asks for `natural` points.
        func width(fitting natural: CGFloat) -> CGFloat {
            min(wideWidth, max(proseWidth, natural))
        }

        /// Left edge of a row `width` wide: the column's, unless that would run the row
        /// past `maxX`, in which case it slides left just enough to fit.
        func minX(forWidth width: CGFloat) -> CGFloat {
            max(TranscriptDocumentView.horizontalPadding, min(originX, maxX - width))
        }

        /// Left edge of a visual breakout row `width` wide centered on the prose column,
        /// clamped inside `[horizontalPadding, maxX - width]`.
        func centeredMinX(forWidth width: CGFloat) -> CGFloat {
            let centered = floor(originX + (proseWidth - width) * 0.5)
            return max(TranscriptDocumentView.horizontalPadding, min(centered, maxX - width))
        }
    }

    private static var measureCache: (typography: TypographySnapshot, prose: CGFloat, wide: CGFloat)?

    /// Unclamped prose and wide measures for `typography`: average advance of real text in
    /// the prose font times `typography.proseWidth` (characters, spaces included), and `wideCodeColumns` of the code-block
    /// font plus card padding (never narrower than prose).
    static func readingMeasures(for typography: TypographySnapshot) -> (prose: CGFloat, wide: CGFloat) {
        if let cached = measureCache, cached.typography == typography {
            return (cached.prose, cached.wide)
        }
        func averageAdvance(_ font: NSFont) -> CGFloat {
            let width = (measureSample as NSString).size(withAttributes: [.font: font]).width
            return width / CGFloat(measureSample.count)
        }
        let prose = ceil(averageAdvance(typography.proseNSFont()) * CGFloat(typography.proseWidth))
        let codeFont = typography.codeNSFont(scale: typography.codeBlockScale)
        let wide = max(prose, ceil(averageAdvance(codeFont) * wideCodeColumns + wideCardChrome))
        measureCache = (typography, prose, wide)
        return (prose, wide)
    }

    static func columnMetrics(forAvailableWidth availableWidth: CGFloat, typography: TypographySnapshot) -> Column {
        let measures = readingMeasures(for: typography)
        return columnMetrics(forAvailableWidth: availableWidth, proseMeasure: measures.prose, wideMeasure: measures.wide)
    }

    /// The prose column is centered, so replies and tool cards sit square under the
    /// composer; wider rows share its left edge and grow right (see `Column.minX`), while
    /// wide figures center over it (see `Column.centeredMinX`). All clamp to the window and
    /// never start before `horizontalPadding`.
    static func columnMetrics(forAvailableWidth availableWidth: CGFloat, proseMeasure: CGFloat, wideMeasure: CGFloat) -> Column {
        let usable = max(1, availableWidth - horizontalPadding * 2)
        let prose = min(usable, proseMeasure)
        let wide = min(usable, max(prose, wideMeasure))
        let figure = min(usable, max(wide, maxFigureWidth))
        let originX = max(horizontalPadding, floor((availableWidth - prose) * 0.5))
        return Column(originX: originX, proseWidth: prose, wideWidth: wide, figureWidth: figure, maxX: horizontalPadding + usable)
    }

    func columnMetrics(forAvailableWidth availableWidth: CGFloat) -> Column {
        Self.columnMetrics(forAvailableWidth: availableWidth, typography: typography)
    }

    /// A top-level prompt drawn as an edge-to-edge band (its text still sits in the column).
    func isFullBleedBand(_ item: TranscriptItem) -> Bool {
        item.kind == .prompt && promptStyle == .band && item.depth == 0 && item.eventCard == nil
    }

    /// Document-space x and width of `item`'s row view. Mounting, selection and
    /// accessibility frames all go through here so they agree.
    func rowHorizontalSpan(
        for item: TranscriptItem,
        column: Column,
        availableWidth: CGFloat
    ) -> (x: CGFloat, width: CGFloat) {
        if isFullBleedBand(item) { return (0, availableWidth) }
        let span = columnSpan(for: item, column: column)
        // Collapsible rows start a little left of the column, so their highlight has room
        // around a chevron that sits on the prose's left edge (`ToolRowHeader`).
        guard Self.hangsLeft(item) else { return span }
        let hang = min(ToolRowHeader.hang, max(0, span.x))
        return (span.x - hang, span.width + hang)
    }

    /// Rows whose view starts `ToolRowHeader.hang` points left of the column.
    static func hangsLeft(_ item: TranscriptItem) -> Bool {
        switch item.kind {
        case .tool, .toolGroup, .diff, .narration: return true
        // A worker's report lines up with the sub-agent rows it follows.
        case .prompt: return item.promptSource == "worker"
        default: return false
        }
    }

    /// `rowHorizontalSpan` for the row at `index` at the current width, as `mountViews` places it.
    func rowSpan(at index: Int) -> (x: CGFloat, width: CGFloat) {
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        return rowHorizontalSpan(
            for: items[index],
            column: columnMetrics(forAvailableWidth: availableWidth),
            availableWidth: availableWidth)
    }

    /// Key shared by chunks of a split code block so expanding one expands the whole fence.
    func widthExpansionKey(for item: TranscriptItem) -> String {
        item.codeBlockGroupID ?? item.id
    }

    func isWidthExpanded(_ item: TranscriptItem) -> Bool {
        expandedRowWidths.contains(widthExpansionKey(for: item))
    }

    /// Expand or collapse a top-level code block, table, diff, or figure inline; only the
    /// reader's own click changes a row's width, and grouped code chunks toggle together.
    func toggleRowWidth(for itemID: String) {
        guard let index = indexOfItem(id: itemID), items.indices.contains(index) else { return }
        let item = items[index]
        let key = widthExpansionKey(for: item)
        let expanding = !expandedRowWidths.contains(key)
        if expanding {
            expandedRowWidths.insert(key)
        } else {
            expandedRowWidths.remove(key)
        }

        // For a single-frame comparison (slider or slideshow) whose width is height-capped at prose width,
        // expanding promotes it to side-by-side (and collapsing restores it unless the
        // reader explicitly picked a layout meanwhile).
        if let figure = item.figure, case .comparison(let spec) = figure, !spec.hasClips {
            if expanding {
                let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
                let column = columnMetrics(forAvailableWidth: availableWidth)
                let sizes = imagePreviews.sizes(in: figure, row: item.id)
                let currentLayout = imagePreviews.layout(of: figure, row: item.id, width: column.proseWidth, isDrawn: false)
                let singleW = ComparisonView.fitted(sizes, width: column.figureWidth, layout: currentLayout).width
                let besideW = ComparisonView.fitted(sizes, width: column.figureWidth, layout: .sideBySide).width
                if (currentLayout == .slider || currentLayout == .slideshow),
                   imagePreviews.chosenLayouts[item.id] == nil,
                   ComparisonView.canChoose(sizes),
                   singleW <= column.proseWidth + Self.minWidthExpandGain,
                   besideW > column.proseWidth + Self.minWidthExpandGain
                {
                    autoSideBySideOnExpand.insert(item.id)
                    _ = imagePreviews.choose(.sideBySide, row: item.id)
                }
            } else if autoSideBySideOnExpand.remove(item.id) != nil {
                imagePreviews.clearChosen(row: item.id)
            }
        }

        if layoutEngine.visibleRange(in: pcodeClipViewportRect).contains(index) {
            unpinFromBottom()
        }
        for row in items where widthExpansionKey(for: row) == key {
            shrinkHolds.readerResized(row.id)
            appliedStates.removeValue(forKey: row.id)
        }
        mountViews(in: pcodeClipViewportRect)
    }

    /// Grow or shrink a picture where it stands; only the rows below it move.
    func toggleImage(_ image: Int, inRow id: String) {
        unpinFromBottom()
        imagePreviews.toggleExpanded(image, row: id)
        shrinkHolds.readerResized(id)
        appliedStates.removeValue(forKey: id)
        mountViews(in: pcodeClipViewportRect)
    }

    /// Lay a comparison's pictures out the way the reader picked; only the rows below it move.
    func showComparison(as layout: ComparisonLayout, inRow id: String) {
        autoSideBySideOnExpand.remove(id)
        guard imagePreviews.choose(layout, row: id), let index = indexOfItem(id: id) else { return }
        // If switching back to a layout that already fits inside `proseWidth` (e.g. a
        // height-capped slider), clear the width-expanded flag so the row doesn't show a
        // no-op "Fit to column" button.
        let item = items[index]
        if isWidthExpanded(item) {
            let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
            let column = columnMetrics(forAvailableWidth: availableWidth)
            if (expandedRowWidth(for: item, column: column) ?? 0) <= column.proseWidth + Self.minWidthExpandGain {
                expandedRowWidths.remove(widthExpansionKey(for: item))
            }
        }
        // From the large view, the row may have scrolled away under a live answer.
        if layoutEngine.visibleRange(in: pcodeClipViewportRect).contains(index) { unpinFromBottom() }
        shrinkHolds.readerResized(id)
        appliedStates.removeValue(forKey: id)
        mountViews(in: pcodeClipViewportRect)
    }

    /// Every file the answer around `row` shows, in order, for the large view to step through.
    func answerMedia(around row: ProseRowView) -> [URL] {
        guard let id = mountedViews.first(where: { $0.value === row })?.key,
              let index = indexOfItem(id: id) else { return [] }
        // Only prompts carry their turn, so the answer is what lies between two of them.
        func isPrompt(_ item: TranscriptItem) -> Bool { item.kind == .prompt }
        let start = items[..<index].lastIndex(where: isPrompt) ?? items.startIndex
        let end = items[index...].firstIndex(where: isPrompt) ?? items.endIndex
        return items[start..<end].flatMap { item -> [URL] in
            guard case .prose(let markdown, let definitions, _, _, let indent, _) = item.payload,
                  markdown.contains("![") else { return [] }
            let text = cachedProseAttributedString(
                for: item.id, markdown: markdown, referenceDefinitions: definitions, indent: indent)
            let files = MarkdownImage.files(in: text, directory: pathLinkBaseDirectories.first)
            return imagePreviews(files, row: item.id).filter { $0.extent != .unavailable }.map(\.file)
        }
    }

    /// Whether `item` can expand horizontally past the prose column at `column`.
    func canExpandRowWidth(for item: TranscriptItem, column: Column) -> Bool {
        let isLiveWork = indexOfItem(id: item.id).map { $0 >= liveWorkStart } ?? false
        let indent = item.leadingIndent(typography: typography) + (isLiveWork ? TranscriptItem.depthIndent : 0)
        guard indent == 0, item.depth == 0 else { return false }
        if isWidthExpanded(item) { return true }
        if case .table = item.payload {
            guard item.usesWideMeasure, let metrics = naturalMeasure(for: item).tableMetrics else { return false }
            // Check raw unwrapped width (without expandReserve) so a borderline table that already
            // fits cleanly inside `proseWidth` is never forced to wrap just to host an Expand icon.
            return min(column.wideWidth, metrics.naturalRowWidth) > column.proseWidth + Self.minWidthExpandGain
        }
        guard let target = expandedRowWidth(for: item, column: column) else { return false }
        return target > column.proseWidth + Self.minWidthExpandGain
    }

    /// Target width when the reader expands `item` inline, or `nil` for rows that do not
    /// have an inline width expansion.
    func expandedRowWidth(for item: TranscriptItem, column: Column) -> CGFloat? {
        if let figure = item.figure {
            guard item.usesWideMeasure else { return nil }
            return figureExpandedWidth(for: figure, itemID: item.id, column: column)
        }
        switch item.payload {
        case .codeBlock:
            guard item.usesWideMeasure else { return nil }
            return column.width(fitting: naturalWidth(for: item))
        case .diff(_, let isExpanded):
            guard isExpanded, item.usesWideMeasure else { return nil }
            return column.width(fitting: naturalWidth(for: item))
        case .table:
            guard item.usesWideMeasure, let metrics = naturalMeasure(for: item).tableMetrics else { return nil }
            let expandReserve = metrics.trailingReserve > 0
                ? TableBlockView.expandExtraReserve : TableBlockView.chartReserve
            return min(column.wideWidth, max(column.proseWidth, metrics.naturalRowWidth + expandReserve))
        default:
            return nil
        }
    }

    /// Whether `item` is a top-level single standalone image that can widen on a roomy display.
    func canExpandStandaloneImage(for item: TranscriptItem, column: Column) -> Bool {
        guard column.wideWidth > column.proseWidth + Self.minWidthExpandGain,
              item.depth == 0,
              case .prose(let markdown, _, _, _, let mdIndent, let quoteCopyText) = item.payload,
              mdIndent == .none, quoteCopyText?.isEmpty != false, markdown.contains("![")
        else { return false }
        let isLiveWork = indexOfItem(id: item.id).map { $0 >= liveWorkStart } ?? false
        return !isLiveWork
    }

    private func columnSpan(for item: TranscriptItem, column: Column) -> (x: CGFloat, width: CGFloat) {
        let isLiveWork = indexOfItem(id: item.id).map { $0 >= liveWorkStart } ?? false
        let indent = item.leadingIndent(typography: typography) + (isLiveWork ? TranscriptItem.depthIndent : 0)
        // A top-level single standalone image widens symmetrically when the reader expands it in place.
        if case .prose(let markdown, let refDefs, _, _, let mdIndent, let quoteCopyText) = item.payload,
           indent == 0, mdIndent == .none, quoteCopyText?.isEmpty != false, markdown.contains("![")
        {
            let attr = cachedProseAttributedString(
                for: item.id, markdown: markdown, referenceDefinitions: refDefs, indent: .none)
            let files = MarkdownImage.files(in: attr, directory: pathLinkBaseDirectories.first)
            if files.count == 1 {
                let previews = imagePreviews(files, row: item.id)
                if MarkdownImage.replacesText(attr, with: previews),
                   previews[0].isExpanded,
                   case .size = previews[0].extent
                {
                    let insetX = ProseRowView.textInsetX * 2
                    let maxImageWidth = max(1, column.wideWidth - insetX)
                    let needed = previews[0].size(fitting: maxImageWidth).width
                    let width = min(column.wideWidth, max(column.proseWidth, ceil(needed + insetX)))
                    return (column.centeredMinX(forWidth: width), width)
                }
            }
        }
        if indent == 0, item.depth == 0, isWidthExpanded(item),
           let width = expandedRowWidth(for: item, column: column),
           width > column.proseWidth
        {
            return (column.centeredMinX(forWidth: width), width)
        }
        return (column.originX + indent, max(1, column.proseWidth - indent))
    }

    /// Expanded width for a top-level `chart` or `compare` figure: charts take `chartWidth`,
    /// while comparisons hug their fitted pictures up to `figureWidth`.
    func figureExpandedWidth(for figure: TranscriptFigure, itemID: String, column: Column) -> CGFloat {
        switch figure {
        case .chart:
            return column.chartWidth
        case .drawing(let drawing):
            let needed = drawing.fitted(column.wideWidth).width + FigureRowView.padding.width * 2
            return min(column.wideWidth, max(column.proseWidth, needed))
        case .pending:
            return column.proseWidth
        case .comparison(let spec) where spec.hasClips:
            let sizes = imagePreviews.sizes(in: figure, row: itemID)
            let fitted = ClipComparisonView.fitted(sizes, width: column.figureWidth).width
            return min(column.figureWidth, max(column.proseWidth, fitted))
        case .comparison:
            let sizes = imagePreviews.sizes(in: figure, row: itemID)
            let layout = imagePreviews.layout(of: figure, row: itemID, width: column.proseWidth, isDrawn: false)
            var fitted = ComparisonView.fitted(sizes, width: column.figureWidth, layout: layout).width
            // When a single-frame comparison (slider or slideshow) barely grows at wide width
            // (height-capped), expanding promotes it to side-by-side if the reader has not pinned it.
            if (layout == .slider || layout == .slideshow),
               imagePreviews.chosenLayouts[itemID] == nil,
               ComparisonView.canChoose(sizes),
               fitted <= column.proseWidth + Self.minWidthExpandGain
            {
                fitted = max(fitted, ComparisonView.fitted(sizes, width: column.figureWidth, layout: .sideBySide).width)
            }
            return min(column.figureWidth, max(column.proseWidth, fitted))
        }
    }

    /// Draw quote bars beside a code card split out of a blockquote, aligned with the prose
    /// rows' bars (at the column edge) and bridging the gaps to neighbouring quoted rows.
    func updateQuoteBars(_ view: CodeBlockView, at index: Int, frame: CGRect, column: Column) {
        let quoteDepth = items[index].codeBlockMarkdownIndent?.quoteDepth ?? 0
        guard quoteDepth > 0 else {
            view.setQuoteBars(depth: 0, columnOffset: 0, extendAbove: 0, extendBelow: 0)
            return
        }
        let entries = layoutEngine.entries
        func isQuoted(_ i: Int) -> Bool {
            guard items.indices.contains(i), entries.indices.contains(i) else { return false }
            switch items[i].payload {
            case .prose(_, _, _, _, let indent, _): return indent.quoteDepth > 0
            case .codeBlock(_, _, _, _, _, let indent): return indent.quoteDepth > 0
            default: return false
            }
        }
        // Reach across the row gap and the prose row's text inset to its bars.
        let rowInset = ProseRowView.textInsetY
        let gapAbove = isQuoted(index - 1)
            ? max(0, frame.minY - (entries[index - 1].yOffset + entries[index - 1].height)) + rowInset : 0
        let gapBelow = isQuoted(index + 1)
            ? max(0, entries[index + 1].yOffset - frame.maxY) + rowInset : 0
        // Prose rows draw their bars from their text view's edge, inset inside the row.
        let columnEdge = column.originX + CGFloat(items[index].depth) * TranscriptItem.depthIndent
            + ProseRowView.textInsetX
        view.setQuoteBars(
            depth: quoteDepth,
            calloutColor: items[index].codeBlockMarkdownIndent?.callout?.color(in: theme),
            columnOffset: frame.minX - columnEdge,
            extendAbove: gapAbove,
            extendBelow: gapBelow)
    }
}
