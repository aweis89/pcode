import AppKit

/// The column rows are laid out in.
extension TranscriptDocumentView {
    /// Code columns a wide row (code, table, diff) fits before wrapping or scrolling.
    static let wideCodeColumns: CGFloat = 106
    /// A code card's width beyond its text: insets on both sides plus the line slack.
    static let wideCardChrome: CGFloat = CodeBlockView.textInsetX * 2 + CodeBlockView.lineSlack
    /// English-like sample for average advance (letter frequency and spaces of real prose).
    private static let measureSample =
        "When the cache misses, the loader reads the file from disk, parses each record, "
        + "and stores the result so the next request returns quickly."

    /// Horizontal reading column. Rows are `proseWidth` wide and start at `originX`; code
    /// and diffs grow to fit their content up to `wideWidth`, and a table that cannot fit
    /// the prose measure takes all of `wideWidth`. A wider top-level row
    /// shares `originX` unless `minX(forWidth:)` slides it left to stay inside `maxX`;
    /// indented rows keep `originX + indent` and are capped at `maxX` instead.
    struct Column: Equatable {
        let originX: CGFloat
        let proseWidth: CGFloat
        let wideWidth: CGFloat
        /// Right edge rows stay inside: the window less `horizontalPadding`.
        let maxX: CGFloat

        /// Width for a row whose content asks for `natural` points.
        func width(fitting natural: CGFloat) -> CGFloat {
            min(wideWidth, max(proseWidth, natural))
        }

        /// Left edge of a row `width` wide: the column's, unless that would run the row
        /// past `maxX`, in which case it slides left just enough to fit.
        func minX(forWidth width: CGFloat) -> CGFloat {
            max(TranscriptDocumentView.horizontalPadding, min(originX, maxX - width))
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
    /// composer; wider rows share its left edge and grow right (see `Column.minX`). Both
    /// clamp to the window and never start before `horizontalPadding`.
    static func columnMetrics(forAvailableWidth availableWidth: CGFloat, proseMeasure: CGFloat, wideMeasure: CGFloat) -> Column {
        let usable = max(1, availableWidth - horizontalPadding * 2)
        let prose = min(usable, proseMeasure)
        let wide = min(usable, max(prose, wideMeasure))
        let originX = max(horizontalPadding, floor((availableWidth - prose) * 0.5))
        return Column(originX: originX, proseWidth: prose, wideWidth: wide, maxX: horizontalPadding + usable)
    }
}
