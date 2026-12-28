import AppKit
import CoreGraphics
import QuartzCore

// MARK: - System / Housekeeping Note Row

/// Visual severity for system and housekeeping notes emitted by the host
/// (e.g. loaded repo instructions, skill commands, warnings, errors).
enum NoteTone: String, Equatable {
    case agentHeading
    /// Heads a sectioned stretch's settled background commands (`ToolGrouper.sectionStretches`).
    case commandHeading
    /// Marks, in an expanded stretch's timeline, where a command or sub-agent listed in the
    /// sections above it ran.
    case timelineMarker
    case info
    case warning
    case error
    /// An error a later retry got past: kept for the record, drawn calm (`markErrorNotesResolved`).
    case resolvedError

    /// A section heading over a list of sub-agents or commands.
    var isHeading: Bool { self == .agentHeading || self == .commandHeading }

    /// Rows the projection writes from the rows around them, rather than notes the host sent.
    var isProjected: Bool { isHeading || self == .timelineMarker }
}

final class NoteRowView: NSView, TranscriptRowHosting {
    static let fontScale: CGFloat = 0.84

    let itemKind: TranscriptItem.Kind = .note
    let textView = TextKit2BlockView()

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    /// Bare URLs at least this long show as a short link (`host/path…`) rather than wrapping
    /// over several lines; the link itself still opens the whole URL.
    static let shortLinkThreshold = 60
    private static let shortLinkLength = 40
    private static let inlineCodeRegex = try! NSRegularExpression(pattern: #"`([^`\n]+)`"#)
    private static let bareURLRegex = try! NSRegularExpression(pattern: #"https?://[^\s<>"`]+"#)

    static func attributedText(
        for text: String,
        tone: NoteTone,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let color: NSColor
        switch tone {
        case .agentHeading, .commandHeading:
            return ToolRowHeader.sectionHeadingText(
                parts: text.components(separatedBy: ToolGrouper.headingSeparator),
                typography: typography, theme: theme)
        case .timelineMarker:
            // One quiet line: it points at a row in the sections, it is not that row.
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let lineHeight = typography.lineHeight(scale: Self.fontScale)
            paragraph.minimumLineHeight = lineHeight
            paragraph.maximumLineHeight = lineHeight
            return NSAttributedString(string: text, attributes: [
                .font: typography.proseNSFont(scale: Self.fontScale),
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.46 : 0.54),
                .paragraphStyle: paragraph,
            ])
        case .info, .resolvedError:
            color = theme.secondaryForeground
        case .warning:
            color = theme.palette.color(.attention)
        case .error:
            color = theme.palette.color(.error)
        }
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: Self.fontScale)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        let base: [NSAttributedString.Key: Any] = [
            .font: typography.proseNSFont(scale: Self.fontScale),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        var code = base
        code[.font] = TypographySnapshot.withoutLigatures(
            typography.codeNSFont(scale: Self.fontScale * typography.inlineCodeScale))
        code[.pcodeInlineCodeFill] = theme.inlineCodeFill

        // Notes are plain text, not Markdown (paths and globs are full of `*` and `_`), but
        // `code` spans and links read better drawn than spelled out, as in an answer.
        // An error or warning often says "visit <url>": show all of it, wrapped, so it can be
        // read and copied; housekeeping notes keep the short `host/path…` label.
        let shortensLinks = tone == .info
        let result = NSMutableAttributedString()
        let ns = text as NSString
        var cursor = 0
        for match in inlineCodeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            appendLinkifying(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                             attributes: base, theme: theme, shortensLinks: shortensLinks, to: result)
            result.append(NSAttributedString(string: ns.substring(with: match.range(at: 1)), attributes: code))
            cursor = NSMaxRange(match.range)
        }
        appendLinkifying(ns.substring(from: cursor), attributes: base, theme: theme,
                         shortensLinks: shortensLinks, to: result)
        return result
    }

    private static func appendLinkifying(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        theme: TranscriptTheme,
        shortensLinks: Bool,
        to result: NSMutableAttributedString
    ) {
        let ns = text as NSString
        var cursor = 0
        for match in bareURLRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            var raw = ns.substring(with: match.range)
            while let last = raw.last, ".,;:!?)".contains(last) { raw.removeLast() }
            guard let url = URL(string: raw), url.host != nil else { continue }
            result.append(NSAttributedString(
                string: ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                attributes: attributes))
            var link = attributes
            link[.link] = url
            link[.foregroundColor] = theme.linkColor
            let label = shortensLinks ? shortLinkLabel(for: raw, url: url) : raw
            result.append(NSAttributedString(string: label, attributes: link))
            cursor = match.range.location + (raw as NSString).length
        }
        result.append(NSAttributedString(string: ns.substring(from: cursor), attributes: attributes))
    }

    /// `https://accounts.example.com/o/oauth2/auth?client_id=…` reads as
    /// `accounts.example.com/o/oauth2/auth…`; a short URL is shown as written.
    static func shortLinkLabel(for raw: String, url: URL) -> String {
        guard raw.count >= shortLinkThreshold, let host = url.host else { return raw }
        let label = host + url.path
        return label.count > shortLinkLength ? String(label.prefix(shortLinkLength)) + "…" : label + "…"
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        selectedRange: NSRange?,
        tone: NoteTone = .info,
        typography: TypographySnapshot? = nil
    ) -> CGFloat {
        // Every note starts on the column the rows around it start on.
        let insets = NSEdgeInsets(top: 1, left: ProseRowView.textInsetX, bottom: 1, right: 4)
        if tone.isHeading {
            // A heading is a header line like the rows it heads: as tall, its text on the
            // same baseline, so the list under it keeps one rhythm. It has no chevron, so its
            // text takes the edge; the row a long `Commands` section folds into sits on the
            // same line, with its chevron there and the text a step in.
            let header = ToolRowHeader.self
            let typography = typography ?? Typography.shared.snapshot
            let textW = max(1, width - insets.left - insets.right)
            let textH = textView.configure(attributedText: attributedText, width: textW)
            textView.selectedRange = selectedRange
            let height = max(header.height, textH + 4)
            textView.frame = CGRect(
                x: insets.left,
                y: floor((height - textH) * 0.5) - header.baselineShift(of: textView, typography: typography),
                width: textW, height: textH)
            return height
        }
        let textW = max(1, width - insets.left - insets.right)
        let textH = textView.configure(attributedText: attributedText, width: textW)
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: insets.left, y: insets.top, width: textW, height: textH)
        return textH + insets.top + insets.bottom
    }
}

// MARK: - Turn Continuation Divider Row

/// Lightweight inline marker separating a failed/interrupted attempt from a `/continue`
/// or background resumption without repeating the user's prompt bubble. Also marks where a
/// fork's copied conversation ends (`ForkOrigin`).
final class ContinuationRowView: NSView, TranscriptRowHosting {
    static let fontScale: CGFloat = 0.82
    static let estimatedHeight: CGFloat = 22

    let itemKind: TranscriptItem.Kind
    let textView = TextKit2BlockView()
    private let iconView = NSImageView()
    private let ruleLayer = CALayer()
    private var lastIconPointSize: CGFloat = 0

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    init(kind: TranscriptItem.Kind = .continuation) {
        itemKind = kind
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(ruleLayer)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    static func attributedText(
        for kind: ContinuationKind,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        attributedText(kind.label, typography: typography, theme: theme)
    }

    static func attributedText(
        for mark: ForkOrigin,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let text = NSMutableAttributedString(
            attributedString: attributedText(mark.label, typography: typography, theme: theme))
        if let url = mark.sourceURL {
            text.addAttributes([.link: url, .foregroundColor: theme.linkColor], range: NSRange(
                location: (ForkOrigin.lead as NSString).length, length: (mark.sourceName as NSString).length))
        }
        return text
    }

    private static func attributedText(
        _ label: String,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: Self.fontScale)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: label,
            attributes: [
                .font: typography.proseNSFont(scale: Self.fontScale, weight: .medium),
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.88),
                .paragraphStyle: paragraph,
            ])
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        selectedRange: NSRange?
    ) -> CGFloat {
        let insetX: CGFloat = 4
        let insetY: CGFloat = 3
        let iconGap: CGFloat = 5
        let ruleGap: CGFloat = 10
        let symbolSize = max(9.5, (CGFloat(typography.size) * 0.78).rounded(.toNearestOrAwayFromZero))
        if abs(symbolSize - lastIconPointSize) > 0.05 || iconView.image == nil {
            lastIconPointSize = symbolSize
            let config = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium)
            iconView.image = NSImage(
                systemSymbolName: itemKind == .fork ? ForkTree.symbol : "arrow.clockwise",
                accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }
        iconView.contentTintColor = theme.secondaryForeground.withAlphaComponent(0.75)

        let iconBox = ceil(symbolSize + 2)
        let textX = insetX + iconBox + iconGap
        let maxTextW = max(1, width - textX - insetX)
        let naturalTextW = ceil(attributedText.size().width) + 2
        let textW = min(maxTextW, naturalTextW)
        let textH = textView.configure(attributedText: attributedText, width: textW)
        textView.selectedRange = selectedRange

        let rowH = max(Self.estimatedHeight, ceil(textH) + insetY * 2)
        let textY = ((rowH - textH) * 0.5).rounded(.down)
        textView.frame = CGRect(x: textX, y: textY, width: textW, height: textH)

        let iconY = ((rowH - iconBox) * 0.5).rounded(.down)
        iconView.frame = CGRect(x: insetX, y: iconY, width: iconBox, height: iconBox)

        let ruleStartX = textView.frame.maxX + ruleGap
        let ruleEndX = width - insetX
        let ruleW = ruleEndX - ruleStartX
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ruleW >= 16 {
            ruleLayer.isHidden = false
            let ruleY = (rowH * 0.5).rounded(.down)
            ruleLayer.frame = CGRect(x: ruleStartX, y: ruleY, width: ruleW, height: 1)
            ruleLayer.backgroundColor = theme.secondaryForeground
                .withAlphaComponent(theme.isDark ? 0.16 : 0.14).cgColor
        } else {
            ruleLayer.isHidden = true
        }
        CATransaction.commit()

        return rowH
    }
}

// MARK: - Status Badge Row

final class StatusRowView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .status
    let textView = TextKit2BlockView()

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    /// Single source of truth for rendered status text (shared by drawing and copy).
    static func displayLabel(for status: PeekTurn.Status) -> String {
        switch status {
        case .running: return "In progress"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        case .interrupted: return "Interrupted"
        case .complete: return "Complete"
        }
    }

    static func attributedText(
        for status: PeekTurn.Status,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let color: NSColor
        switch status {
        case .running: color = theme.palette.color(.running)
        case .cancelled: color = theme.palette.color(.attention)
        case .failed: color = theme.palette.color(.error)
        case .interrupted: color = theme.palette.color(.attention)
        case .complete: color = theme.secondaryForeground
        }
        return NSAttributedString(
            string: displayLabel(for: status),
            attributes: [
                .font: typography.proseNSFont(scale: 0.80, weight: .medium),
                .foregroundColor: color,
            ])
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        selectedRange: NSRange?
    ) -> CGFloat {
        let textW = min(width, ceil(attributedText.size().width) + 2)
        let textH = textView.configure(attributedText: attributedText, width: textW)
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: 8, y: 3, width: textW, height: textH)
        return textH + 6
    }
}
