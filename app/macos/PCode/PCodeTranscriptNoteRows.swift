import AppKit
import CoreGraphics
import QuartzCore

/// Visual severity for system and housekeeping notes emitted by the host
/// (e.g. loaded repo instructions, skill commands, warnings, errors).
enum PCodeNoteTone: String, Equatable {
    case agentHeading
    case info
    case warning
    case error
    /// An error a later retry got past: kept for the record, drawn calm (`markErrorNotesResolved`).
    case resolvedError
}

final class PCodeNoteRowView: NSView, PCodeTranscriptRowHosting {
    static let fontScale: CGFloat = 0.84

    let itemKind: PCodeTranscriptItem.Kind = .note
    let textView = PCodeTextKit2BlockView()
    private lazy var branchIcon: NSImageView = {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        addSubview(icon)
        return icon
    }()

    var primaryTextView: PCodeTextKit2BlockView? { textView }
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
        tone: PCodeNoteTone,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let color: NSColor
        switch tone {
        case .agentHeading:
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.minimumLineHeight = typography.lineHeight(scale: Self.fontScale)
            let size = typography.proseNSFont(scale: Self.fontScale).pointSize
            let heading = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular),
                .foregroundColor: theme.secondaryForeground,
                .paragraphStyle: paragraph,
            ])
            guard let title = text.range(of: "Sub-agents") else { return heading }
            heading.addAttributes([
                .font: NSFont.systemFont(ofSize: size, weight: .semibold),
                .foregroundColor: theme.foreground.withAlphaComponent(0.84),
            ], range: NSRange(title, in: text))
            return heading
        case .info, .resolvedError:
            color = theme.secondaryForeground
        case .warning:
            color = theme.isDark
                ? .systemOrange
                : NSColor(calibratedRed: 0.70, green: 0.34, blue: 0.0, alpha: 1.0)
        case .error:
            color = .systemRed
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
        code[.font] = PCodeTypographySnapshot.withoutLigatures(
            typography.codeNSFont(scale: Self.fontScale * typography.inlineCodeScale))
        code[.pcodeInlineCodeFill] = theme.inlineCodeFill

        // Notes are plain text, not Markdown (paths and globs are full of `*` and `_`), but
        // `code` spans and links read better drawn than spelled out, as in an answer.
        let result = NSMutableAttributedString()
        let ns = text as NSString
        var cursor = 0
        for match in inlineCodeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            appendLinkifying(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                             attributes: base, theme: theme, to: result)
            result.append(NSAttributedString(string: ns.substring(with: match.range(at: 1)), attributes: code))
            cursor = NSMaxRange(match.range)
        }
        appendLinkifying(ns.substring(from: cursor), attributes: base, theme: theme, to: result)
        return result
    }

    private static func appendLinkifying(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        theme: PCodeTranscriptTheme,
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
            result.append(NSAttributedString(string: shortLinkLabel(for: raw, url: url), attributes: link))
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
        isAgentHeading: Bool = false
    ) -> CGFloat {
        let insets = NSEdgeInsets(top: 1, left: isAgentHeading ? 22 : 4, bottom: 1, right: 4)
        branchIcon.isHidden = !isAgentHeading
        if isAgentHeading, attributedText.length > 0 {
            branchIcon.contentTintColor = attributedText.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            branchIcon.frame = CGRect(x: 3, y: 1, width: 14, height: 16)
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
/// or background resumption without repeating the user's prompt bubble.
final class PCodeContinuationRowView: NSView, PCodeTranscriptRowHosting {
    static let fontScale: CGFloat = 0.82
    static let estimatedHeight: CGFloat = 22

    let itemKind: PCodeTranscriptItem.Kind = .continuation
    let textView = PCodeTextKit2BlockView()
    private let iconView = NSImageView()
    private let ruleLayer = CALayer()
    private var lastIconPointSize: CGFloat = 0

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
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
        for kind: PCodeContinuationKind,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: Self.fontScale)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: kind.label,
            attributes: [
                .font: typography.proseNSFont(scale: Self.fontScale, weight: .medium),
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.88),
                .paragraphStyle: paragraph,
            ])
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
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
                systemSymbolName: "arrow.clockwise",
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

final class PCodeStatusRowView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .status
    let textView = PCodeTextKit2BlockView()

    var primaryTextView: PCodeTextKit2BlockView? { textView }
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
    static func displayLabel(for status: PCodePeekTurn.Status) -> String {
        switch status {
        case .running: return "In progress"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        case .complete: return "Complete"
        }
    }

    static func attributedText(
        for status: PCodePeekTurn.Status,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let color: NSColor
        switch status {
        case .running: color = theme.accent
        case .cancelled: color = .systemOrange
        case .failed: color = .systemRed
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

// MARK: - Diff Card Row (`EditPreview` / `EditCompleted`)
