import AppKit
import CoreGraphics
import QuartzCore

/// Visual styling tokens for answered-question rows in the transcript, derived from the
/// active `TranscriptTheme` so every palette looks balanced in both light and dark mode.
enum AnsweredPromptPalette {
    static func resolvedAccent(in theme: TranscriptTheme, isSide: Bool) -> NSColor {
        let base = isSide ? theme.palette.color(.sideThread) : theme.accent
        var resolved = base
        NSAppearance(named: theme.isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            resolved = base.usingColorSpace(.sRGB) ?? base
        }
        return resolved
    }

    static func questionColor(in theme: TranscriptTheme) -> NSColor {
        theme.foreground.withAlphaComponent(theme.isDark ? 0.72 : 0.68)
    }

    static func separatorColor(in theme: TranscriptTheme) -> NSColor {
        theme.foreground.withAlphaComponent(theme.isDark ? 0.42 : 0.40)
    }

    static func dividerColor(in theme: TranscriptTheme, isSide: Bool) -> NSColor {
        resolvedAccent(in: theme, isSide: isSide).withAlphaComponent(theme.isDark ? 0.22 : 0.16)
    }

    static func pillFill(in theme: TranscriptTheme, isSide: Bool) -> NSColor {
        resolvedAccent(in: theme, isSide: isSide).withAlphaComponent(theme.isDark ? 0.20 : 0.14)
    }

    static func pillForeground(in theme: TranscriptTheme, isSide: Bool) -> NSColor {
        let accent = resolvedAccent(in: theme, isSide: isSide)
        if theme.isDark {
            return accent.blended(withFraction: 0.34, of: .white) ?? accent
        }
        return accent.blended(withFraction: 0.22, of: .black) ?? accent
    }
}

/// One picked option chip (`✓ SQLite`) inside an answered-question prompt row.
final class AnsweredOptionPillView: NSView {
    private static let padLeading: CGFloat = 9
    private static let padTrailing: CGFloat = 11
    private static let padVertical: CGFloat = 3
    private static let iconGap: CGFloat = 6
    private static let cornerRadius: CGFloat = 8

    private let checkView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private var lastTheme: TranscriptTheme?
    private var lastIsSide = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        checkView.imageScaling = .scaleProportionallyDown
        checkView.setAccessibilityElement(false)
        addSubview(checkView)

        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.drawsBackground = false
        labelField.isBezeled = false
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.usesSingleLineMode = true
        labelField.cell?.truncatesLastVisibleLine = true
        addSubview(labelField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        label: String,
        maxWidth: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        isSide: Bool
    ) -> CGSize {
        lastTheme = theme
        lastIsSide = isSide

        let font = typography.proseNSFont(scale: 0.94, weight: .semibold)
        let symbolSize = max(9.5, round(font.pointSize * 0.68))
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .bold)
        checkView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)

        labelField.stringValue = label
        labelField.font = font
        // NSTextFieldCell adds ~2pt horizontal inset per side; remove that slack when sizing.
        let naturalLabelWidth = max(0, ceil(labelField.fittingSize.width) - 4)
        let labelHeight = ceil(max(labelField.fittingSize.height, typography.lineHeight(scale: 0.88)))
        let iconSide = ceil(symbolSize + 2)
        let chromeWidth = Self.padLeading + iconSide + Self.iconGap + Self.padTrailing
        let clampedLabelWidth = max(1, min(naturalLabelWidth, maxWidth - chromeWidth))
        let totalWidth = min(maxWidth, ceil(chromeWidth + clampedLabelWidth))
        let totalHeight = ceil(labelHeight + Self.padVertical * 2)

        checkView.frame = CGRect(
            x: Self.padLeading,
            y: floor((totalHeight - iconSide) * 0.5),
            width: iconSide,
            height: iconSide
        )
        // The field draws its line at the top of its frame, and a font's ascent and descent are
        // rarely equal, so center the capitals themselves, level with the check.
        let fieldHeight = ceil(labelField.fittingSize.height)
        labelField.frame = CGRect(
            x: Self.padLeading + iconSide + Self.iconGap - 2,
            y: 0,
            width: clampedLabelWidth + 4,
            height: fieldHeight
        )
        let capsCenter = labelField.firstBaselineOffsetFromTop - font.capHeight * 0.5
        labelField.frame.origin.y = ((totalHeight * 0.5 - capsCenter) * 2).rounded() * 0.5

        applyColors()
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(label)
        return CGSize(width: totalWidth, height: totalHeight)
    }

    func applyColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fg = AnsweredPromptPalette.pillForeground(in: theme, isSide: lastIsSide)
            let fill = AnsweredPromptPalette.pillFill(in: theme, isSide: lastIsSide)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = fill.cgColor
            CATransaction.commit()
            checkView.contentTintColor = fg
            labelField.textColor = fg
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}

/// One question + answer pair inside a `PromptAnswerStack`: optional accent topic header
/// inline with the quiet question line, followed by picked `✓` pills, regular typed prose,
/// or muted italic when skipped.
final class PromptAnswerPairView: NSView {
    private static let questionScale: CGFloat = 0.80
    private static let questionToAnswerGap: CGFloat = 5
    private static let questionToPillsGap: CGFloat = 7
    private static let pillsToTypedGap: CGFloat = 6
    private static let pillGapX: CGFloat = 6
    private static let pillGapY: CGFloat = 6

    let questionView = TextKit2BlockView()
    let typedView = TextKit2BlockView()
    private(set) var pillViews: [AnsweredOptionPillView] = []
    private var visiblePillCount = 0

    private var lastTheme: TranscriptTheme?
    private var lastIsSide = false
    /// Right edge of the first visual line of this pair, for action-bar overlap checks.
    private(set) var firstLineMaxX: CGFloat = 0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(questionView)
        addSubview(typedView)
        typedView.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func resetForReuse() {
        lastTheme = nil
        lastIsSide = false
        firstLineMaxX = 0
        visiblePillCount = 0
        questionView.markedTerms = nil
        typedView.markedTerms = nil
        typedView.isHidden = true
        typedView.frame = .zero
        for pill in pillViews {
            pill.isHidden = true
            pill.frame = .zero
        }
    }

    func setMarkedTerms(_ terms: SearchTerms?) {
        questionView.markedTerms = terms
        typedView.markedTerms = terms
    }

    func linkURL(at point: CGPoint) -> URL? {
        if !typedView.isHidden {
            let local = typedView.convert(point, from: self)
            if typedView.bounds.contains(local), let url = typedView.linkURL(at: local) { return url }
        }
        let qLocal = questionView.convert(point, from: self)
        if questionView.bounds.contains(qLocal) { return questionView.linkURL(at: qLocal) }
        return nil
    }

    func linkRect(at point: CGPoint) -> CGRect? {
        if !typedView.isHidden {
            let local = typedView.convert(point, from: self)
            if typedView.bounds.contains(local), let rect = typedView.linkRect(at: local) {
                return convert(rect, from: typedView)
            }
        }
        let qLocal = questionView.convert(point, from: self)
        if questionView.bounds.contains(qLocal), let rect = questionView.linkRect(at: qLocal) {
            return convert(rect, from: questionView)
        }
        return nil
    }

    func applyColors() {
        for pill in pillViews.prefix(visiblePillCount) {
            pill.applyColors()
        }
    }

    func configure(
        item: AnsweredQuestion,
        width: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight?,
        inlineCodeFill: NSColor?,
        isSide: Bool
    ) -> CGSize {
        lastTheme = theme
        lastIsSide = isSide

        let safeWidth = max(1, width)
        let questionAttr = Self.questionAttributedString(
            for: item, typography: typography, theme: theme, isSide: isSide
        )
        let questionHeight = ceil(questionView.configure(attributedText: questionAttr, width: safeWidth))
        questionView.frame = CGRect(x: 0, y: 0, width: safeWidth, height: questionHeight)
        let questionNaturalWidth = min(safeWidth, ceil(questionView.visibleTextMaxX))
        firstLineMaxX = min(safeWidth, ceil(questionView.firstLineFrame.maxX))

        var cursorY = questionHeight
        var maxNaturalWidth = questionNaturalWidth

        // Picked option pills (wrapped cleanly into rows).
        visiblePillCount = item.picked.count
        while pillViews.count < item.picked.count {
            let pill = AnsweredOptionPillView(frame: .zero)
            addSubview(pill)
            pillViews.append(pill)
        }
        for idx in item.picked.count..<pillViews.count {
            pillViews[idx].isHidden = true
            pillViews[idx].frame = .zero
        }

        if !item.picked.isEmpty {
            cursorY += Self.questionToPillsGap
            var rowX: CGFloat = 0
            var rowY = cursorY
            var rowHeight: CGFloat = 0
            var pillsMaxRight: CGFloat = 0

            for (idx, option) in item.picked.enumerated() {
                let pill = pillViews[idx]
                pill.isHidden = false
                let size = pill.configure(
                    label: option,
                    maxWidth: safeWidth,
                    typography: typography,
                    theme: theme,
                    isSide: isSide
                )
                if rowX > 0 && rowX + Self.pillGapX + size.width > safeWidth {
                    rowX = 0
                    rowY += rowHeight + Self.pillGapY
                    rowHeight = 0
                }
                let x = rowX == 0 ? 0 : rowX + Self.pillGapX
                pill.frame = CGRect(x: x, y: rowY, width: size.width, height: size.height)
                rowX = x + size.width
                rowHeight = max(rowHeight, size.height)
                pillsMaxRight = max(pillsMaxRight, rowX)
            }
            cursorY = rowY + rowHeight
            maxNaturalWidth = max(maxNaturalWidth, pillsMaxRight)
        }

        // Typed prose answer or muted italic skipped text.
        if !item.typed.isEmpty {
            cursorY += item.picked.isEmpty ? Self.questionToAnswerGap : Self.pillsToTypedGap
            let typedAttr = TranscriptMarkdown.attributedString(
                forHumanPrompt: item.typed,
                typography: typography,
                theme: theme,
                baseWeight: baseWeight,
                inlineCodeFill: inlineCodeFill
            )
            let typedHeight = ceil(typedView.configure(attributedText: typedAttr, width: safeWidth))
            typedView.isHidden = false
            typedView.frame = CGRect(x: 0, y: cursorY, width: safeWidth, height: typedHeight)
            cursorY += typedHeight
            maxNaturalWidth = max(maxNaturalWidth, min(safeWidth, ceil(typedView.visibleTextMaxX)))
        } else if item.skipped && item.picked.isEmpty {
            cursorY += Self.questionToAnswerGap
            let skippedAttr = Self.skippedAttributedString(typography: typography, theme: theme)
            let skippedHeight = ceil(typedView.configure(attributedText: skippedAttr, width: safeWidth))
            typedView.isHidden = false
            typedView.frame = CGRect(x: 0, y: cursorY, width: safeWidth, height: skippedHeight)
            cursorY += skippedHeight
            maxNaturalWidth = max(maxNaturalWidth, min(safeWidth, ceil(typedView.visibleTextMaxX)))
        } else {
            typedView.isHidden = true
            typedView.frame = .zero
        }

        return CGSize(width: min(safeWidth, maxNaturalWidth), height: cursorY)
    }

    private static func questionAttributedString(
        for item: AnsweredQuestion,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        isSide: Bool
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: questionScale)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping

        let out = NSMutableAttributedString()
        if !item.header.isEmpty {
            let headerFont = typography.proseNSFont(scale: questionScale, weight: .semibold)
            let accent = AnsweredPromptPalette.resolvedAccent(in: theme, isSide: isSide)
            out.append(NSAttributedString(string: item.header, attributes: [
                .font: headerFont,
                .foregroundColor: accent,
                .paragraphStyle: paragraph,
            ]))
            let sepFont = typography.proseNSFont(scale: questionScale, weight: .regular)
            out.append(NSAttributedString(string: " · ", attributes: [
                .font: sepFont,
                .foregroundColor: AnsweredPromptPalette.separatorColor(in: theme),
                .paragraphStyle: paragraph,
            ]))
        }
        let qFont = typography.proseNSFont(scale: questionScale, weight: .regular)
        out.append(NSAttributedString(string: item.question, attributes: [
            .font: qFont,
            .foregroundColor: AnsweredPromptPalette.questionColor(in: theme),
            .paragraphStyle: paragraph,
        ]))
        return out
    }

    private static func skippedAttributedString(
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: 0.96)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        let base = typography.proseNSFont(scale: 0.96, weight: .regular)
        let italic = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        return NSAttributedString(string: AnsweredQuestion.skippedText, attributes: [
            .font: italic,
            .foregroundColor: AnsweredPromptPalette.questionColor(in: theme),
            .paragraphStyle: paragraph,
        ])
    }
}

/// Vertical stack of `PromptAnswerPairView`s separated by crisp 1px hairlines inside a `PromptRowView`.
final class PromptAnswerStack: NSView {
    private static let outerVerticalInset: CGFloat = 2
    private static let dividerGap: CGFloat = 11

    private(set) var pairViews: [PromptAnswerPairView] = []
    private var dividerLayers: [CALayer] = []
    private var visibleCount = 0
    private var lastTheme: TranscriptTheme?
    private var lastIsSide = false

    override var isFlipped: Bool { true }

    var firstLineMaxX: CGFloat { pairViews.first?.firstLineMaxX ?? 0 }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setMarkedTerms(_ terms: SearchTerms?) {
        for view in pairViews.prefix(visibleCount) {
            view.setMarkedTerms(terms)
        }
    }

    func resetForReuse() {
        visibleCount = 0
        lastTheme = nil
        lastIsSide = false
        for view in pairViews {
            view.resetForReuse()
            view.isHidden = true
            view.frame = .zero
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for divider in dividerLayers {
            divider.isHidden = true
            divider.frame = .zero
        }
        CATransaction.commit()
        isHidden = true
    }

    func applyColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = AnsweredPromptPalette.dividerColor(in: theme, isSide: lastIsSide).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for divider in dividerLayers where !divider.isHidden {
                divider.backgroundColor = color
            }
            CATransaction.commit()
            for view in pairViews.prefix(visibleCount) {
                view.applyColors()
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDividerBackingScale()
    }

    func updateDividerBackingScale() {
        let scale = max(1.0, DisplayScale.of(self))
        let hairline = 1.0 / scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for divider in dividerLayers where !divider.isHidden {
            var frame = divider.frame
            frame.origin.y = (frame.origin.y * scale).rounded() / scale
            frame.size.height = hairline
            divider.frame = frame
        }
        CATransaction.commit()
    }

    func linkURL(at point: CGPoint) -> URL? {
        for view in pairViews.prefix(visibleCount) where !view.isHidden {
            let local = view.convert(point, from: self)
            if view.bounds.contains(local), let url = view.linkURL(at: local) { return url }
        }
        return nil
    }

    func linkRect(at point: CGPoint) -> CGRect? {
        for view in pairViews.prefix(visibleCount) where !view.isHidden {
            let local = view.convert(point, from: self)
            if view.bounds.contains(local), let rect = view.linkRect(at: local) {
                return convert(rect, from: view)
            }
        }
        return nil
    }

    /// Lay out `answers` within `width`, returning the hugged natural width (<= `width`) and total height.
    func configure(
        answers: [AnsweredQuestion],
        width: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight?,
        inlineCodeFill: NSColor?,
        isSide: Bool
    ) -> CGSize {
        guard !answers.isEmpty else {
            resetForReuse()
            return .zero
        }
        isHidden = false
        lastTheme = theme
        lastIsSide = isSide
        visibleCount = answers.count

        while pairViews.count < answers.count {
            let view = PromptAnswerPairView(frame: .zero)
            addSubview(view)
            pairViews.append(view)
        }
        for idx in answers.count..<pairViews.count {
            pairViews[idx].resetForReuse()
            pairViews[idx].isHidden = true
            pairViews[idx].frame = .zero
        }

        let neededDividers = max(0, answers.count - 1)
        while dividerLayers.count < neededDividers {
            let divider = CALayer()
            layer?.addSublayer(divider)
            dividerLayers.append(divider)
        }

        let scale = max(1.0, DisplayScale.of(self))
        let hairline = 1.0 / scale
        var y = Self.outerVerticalInset
        var maxNaturalWidth: CGFloat = 0
        var dividerYs: [CGFloat] = []

        for (idx, item) in answers.enumerated() {
            if idx > 0 {
                y += Self.dividerGap
                dividerYs.append((y * scale).rounded() / scale)
                y += hairline + Self.dividerGap
            }
            let view = pairViews[idx]
            view.isHidden = false
            let size = view.configure(
                item: item,
                width: width,
                typography: typography,
                theme: theme,
                baseWeight: baseWeight,
                inlineCodeFill: inlineCodeFill,
                isSide: isSide
            )
            view.frame = CGRect(x: 0, y: y, width: width, height: size.height)
            maxNaturalWidth = max(maxNaturalWidth, size.width)
            y += size.height
        }
        y += Self.outerVerticalInset

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in 0..<dividerLayers.count {
            let divider = dividerLayers[idx]
            if idx < dividerYs.count {
                divider.isHidden = false
                divider.frame = CGRect(x: 0, y: dividerYs[idx], width: width, height: hairline)
            } else {
                divider.isHidden = true
                divider.frame = .zero
            }
        }
        CATransaction.commit()

        applyColors()
        return CGSize(width: min(width, maxNaturalWidth), height: ceil(y))
    }

    /// Resize dividers to the hugged bubble width once `PromptRowView` finishes measuring.
    func updateDividerWidths(_ width: CGFloat) {
        let scale = max(1.0, DisplayScale.of(self))
        let hairline = 1.0 / scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for divider in dividerLayers where !divider.isHidden {
            var frame = divider.frame
            frame.size.width = width
            frame.size.height = hairline
            divider.frame = frame
        }
        CATransaction.commit()
    }
}
