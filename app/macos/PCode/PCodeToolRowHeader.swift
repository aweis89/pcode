import AppKit
import QuartzCore

/// Shared geometry and styling for the transcript's collapsible rows: single tool calls,
/// tool groups, sub-agents, edits, background jobs and collapsed notes.
///
/// A row's view hangs `hang` points left of the reading column, so its disclosure chevron
/// (or status glyph) sits in the gutter and its text starts at `textX`, the same left edge
/// as the prose around it. Timed rows reserve the trailing edge for the clock and
/// controls. Untimed rows hug their content.
enum PCodeToolRowHeader {
    /// How far a collapsible row's view starts left of the column (its gutter).
    static let hang: CGFloat = 22
    /// The text's left edge inside a hung row: the prose rows' own text inset.
    static let textX: CGFloat = hang + PCodeProseRowView.textInsetX
    /// A collapsed row's (and an expanded card's header line's) height.
    static let height: CGFloat = 24
    /// The gutter glyph's box, centred on the gutter.
    static let glyphSize: CGFloat = 16
    static let glyphX: CGFloat = 5
    /// The hover highlight's inset from the row's left edge, and its padding after the content.
    static let hugMinX: CGFloat = 1
    static let hugTrailingPad: CGFloat = 7
    static let hugCornerRadius: CGFloat = 6
    static let allCorners: CACornerMask = [
        .layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner,
    ]
    /// Gap between the header text and an inline trailing badge (e.g. a delegate's model badge).
    static let badgeGap: CGFloat = 8
    /// Gap between the text (or trailing badge) and the inline duration.
    static let durationGap: CGFloat = 8
    static let durationHeight: CGFloat = 15
    /// Hover-only controls (copy, open in inspector) right after the highlight.
    static let controlGap: CGFloat = 2
    static let controlSize: CGFloat = 20
    /// Room kept clear at a row's right edge.
    static let trailingInset: CGFloat = 4

    static var durationFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    }

    // MARK: Colors

    static func delegateAccent(_ theme: PCodeTranscriptTheme) -> NSColor {
        theme.isDark
            ? NSColor(srgbRed: 0.64, green: 0.69, blue: 0.98, alpha: 1)
            : NSColor(srgbRed: 0.34, green: 0.39, blue: 0.73, alpha: 1)
    }

    /// A collapsed row's leading words (the tool name, the count): metadata, so quieter than prose.
    static func primaryColor(_ theme: PCodeTranscriptTheme, running: Bool = false) -> NSColor {
        if running { return theme.foreground.withAlphaComponent(0.94) }
        return theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.63 : 0.72)
    }

    /// The rest of a collapsed row's text (summaries, breakdowns, counts).
    static func secondaryColor(_ theme: PCodeTranscriptTheme, running: Bool = false) -> NSColor {
        if running { return theme.foreground.withAlphaComponent(0.86) }
        return theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.52 : 0.59)
    }

    static func separatorColor(_ theme: PCodeTranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(0.32)
    }

    /// A settled duration: dimmer than the text it follows.
    static func durationColor(_ theme: PCodeTranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.42 : 0.50)
    }

    static func runningDurationColor(_ theme: PCodeTranscriptTheme) -> NSColor {
        theme.accent.withAlphaComponent(0.78)
    }

    static func hoverColor(_ theme: PCodeTranscriptTheme) -> NSColor {
        theme.foreground.withAlphaComponent(theme.isDark ? 0.075 : 0.06)
    }

    // MARK: Geometry

    /// The gutter glyph's frame in a row whose header line is `headerHeight` tall.
    static func glyphFrame(headerHeight: CGFloat) -> CGRect {
        CGRect(x: glyphX, y: floor((headerHeight - glyphSize) * 0.5), width: glyphSize, height: glyphSize)
    }

    /// Width that holds `text` and every string with the same digit count, so a ticking
    /// clock in monospaced digits never changes width.
    static func durationWidth(_ text: String) -> CGFloat {
        let zeroed = String(text.map { $0.isNumber ? "0" : $0 })
        return ceil((zeroed as NSString).size(withAttributes: [.font: durationFont]).width) + 1
    }

    static func styleDuration(_ label: NSTextField, color: NSColor) {
        label.font = durationFont
        label.textColor = color
        label.alignment = .right
        label.lineBreakMode = .byClipping
    }

    /// Room for a row's controls (each `controlSize` wide) after its highlight.
    static func controlsWidth(count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return controlGap + CGFloat(count) * controlSize + CGFloat(count - 1) * controlGap
    }

    /// The most room a row's header text gets: whatever is left of `rowWidth` once the
    /// optional inline badge, the duration, the highlight's padding and the controls fit
    /// after it. Text truncates only at this edge.
    static func maxTextWidth(
        rowWidth: CGFloat,
        badgeWidth: CGFloat? = nil,
        durationWidth: CGFloat?,
        controlsWidth: CGFloat
    ) -> CGFloat {
        let badge = badgeWidth.map { $0 + badgeGap } ?? 0
        let duration = durationWidth.map { $0 + durationGap } ?? 0
        return max(1, rowWidth - textX - trailingInset - controlsWidth - hugTrailingPad - badge - duration)
    }

    struct Layout: Equatable {
        /// The inline badge's frame, when the row shows one (ahead of any duration).
        var badgeFrame: CGRect? = nil
        /// The inline duration's frame, when the row shows one.
        var durationFrame: CGRect?
        /// The hover highlight and click target: chevron through duration, and through
        /// every visible line when the row shows more than one.
        var hugRect: CGRect
        /// Where the first hover-only control starts.
        var controlsX: CGFloat
        /// Vertical centre of the first (header) line, where the controls sit.
        var headerMidY: CGFloat

        /// The hover region the controls add: their frames plus a 1pt bridge from the
        /// highlight, so moving from the highlight to a control never drops hover.
        func controlsHoverRect(_ controls: CGRect) -> CGRect {
            guard !controls.isEmpty else { return .zero }
            return controls.union(CGRect(x: hugRect.maxX, y: controls.minY, width: 1, height: controls.height))
        }
    }

    /// Where a row's first hover control goes: right after the highlight, but never past
    /// the row's right edge.
    static func controlsStartX(layout: Layout, rowWidth: CGFloat, controlsWidth: CGFloat) -> CGFloat {
        min(layout.controlsX, rowWidth - trailingInset - max(0, controlsWidth - controlGap))
    }

    /// How far below a duration label's top its baseline sits.
    @MainActor private static let durationBaselineOffset: CGFloat = {
        let label = NSTextField(labelWithString: "0.0s")
        label.font = durationFont
        label.sizeToFit()
        return label.firstBaselineOffsetFromTop
    }()

    /// The first line's baseline in `textView`'s superview coordinates, so the duration
    /// can sit on it whatever the text's font and line height.
    @MainActor static func firstBaseline(of textView: PCodeTextKit2BlockView) -> CGFloat? {
        guard let line = textView.lineFrames(limit: 1).frames.first,
              let storage = textView.textContentStorage.attributedString, storage.length > 0,
              let font = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        else { return nil }
        // Extra line height sits above the glyphs, so the baseline is the descent up from the bottom.
        return textView.frame.minY + line.maxY + font.descender
    }

    /// Lay out a header line whose text is `usedTextWidth` wide, starting at `textX`.
    /// With `baseline`, the duration sits on the text's baseline; otherwise it is centred.
    /// A row showing more lines below the header passes their widest `blockWidth` and the
    /// block's bottom `blockMaxY`, so the highlight covers all of it.
    @MainActor static func layout(
        usedTextWidth: CGFloat,
        badgeSize: CGSize? = nil,
        durationWidth: CGFloat?,
        baseline: CGFloat? = nil,
        headerHeight: CGFloat,
        blockWidth: CGFloat? = nil,
        blockMaxY: CGFloat? = nil
    ) -> Layout {
        var contentMaxX = textX + max(0, ceil(usedTextWidth))
        var badgeFrame: CGRect?
        if let badgeSize, badgeSize.width > 0, badgeSize.height > 0 {
            let y = floor((headerHeight - badgeSize.height) * 0.5)
            let frame = CGRect(
                x: contentMaxX + badgeGap,
                y: y,
                width: badgeSize.width,
                height: badgeSize.height)
            badgeFrame = frame
            contentMaxX = frame.maxX
        }
        var durationFrame: CGRect?
        if let durationWidth {
            let y = baseline.map { round($0 - durationBaselineOffset) }
                ?? floor((headerHeight - durationHeight) * 0.5)
            let frame = CGRect(
                x: contentMaxX + durationGap,
                y: y,
                width: durationWidth,
                height: durationHeight)
            durationFrame = frame
            contentMaxX = frame.maxX
        }
        if let blockWidth {
            contentMaxX = max(contentMaxX, textX + ceil(blockWidth))
        }
        let bottom = max(headerHeight - 1, (blockMaxY ?? 0) + 1)
        let hug = CGRect(
            x: hugMinX,
            y: 1,
            width: contentMaxX + hugTrailingPad - hugMinX,
            height: max(1, bottom - 1))
        return Layout(
            badgeFrame: badgeFrame,
            durationFrame: durationFrame,
            hugRect: hug,
            controlsX: hug.maxX + controlGap,
            headerMidY: headerHeight * 0.5)
    }

    /// The width a laid-out text view's lines actually use (at most `limit` lines).
    static func usedWidth(of textView: PCodeTextKit2BlockView, lines limit: Int = 1) -> CGFloat {
        let frames = textView.lineFrames(limit: limit).frames
        let widest = frames.map(\.maxX).max() ?? 0
        return min(textView.frame.width, ceil(widest))
    }
}

/// The gutter glyph of a collapsible row: a disclosure chevron or, when the row has news
/// to report, its status (a spinner while running, a tinted cross when it failed, a muted
/// mark for a non-zero exit or a group with some failures). A plain success shows no
/// status at all. Status wins at rest; hovering or expanding the row brings the chevron
/// back, so the click target always reads as one.
final class PCodeRowDisclosureGlyph: NSView {
    enum Status: Equatable {
        case none
        case running
        case succeeded
        case stopped
        case failed
        /// Worth a look but not a failure: a non-zero exit, or a group where only some failed.
        case attention
    }

    private let chevronContainer = NSView()
    private let chevronView = NSImageView()
    private let statusView = NSImageView()
    private let spinnerView = PCodeRunningSpinnerView()
    private var lastIsExpanded: Bool?
    private var lastStatus: Status = .none

    /// Whether the chevron (rather than a status) is showing (tests and accessibility).
    private(set) var showsChevron = false
    private(set) var status: Status = .none

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        chevronContainer.wantsLayer = true
        chevronView.imageScaling = .scaleNone
        chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevronContainer.addSubview(chevronView)
        addSubview(chevronContainer)
        statusView.wantsLayer = true
        statusView.imageScaling = .scaleNone
        addSubview(statusView)
        spinnerView.isHidden = true
        addSubview(spinnerView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Whether the gutter shows the chevron: always for a plain row that expands, and for a
    /// row with a status only while it is hovered or expanded.
    static func showsChevron(status: Status, canExpand: Bool, isExpanded: Bool, hovered: Bool) -> Bool {
        guard canExpand else { return false }
        return status == .none || isExpanded || hovered
    }

    static func statusSymbol(_ status: Status) -> (name: String, label: String)? {
        switch status {
        case .none, .running: return nil
        case .succeeded: return ("checkmark", "Succeeded")
        case .stopped: return ("stop.circle", "Stopped")
        case .failed: return ("xmark.circle", "Failed")
        case .attention: return ("exclamationmark.circle", "Needs attention")
        }
    }

    func configure(
        status: Status,
        canExpand: Bool,
        isExpanded: Bool,
        hovered: Bool,
        theme: PCodeTranscriptTheme,
        isDelegate: Bool = false,
        animated: Bool = false
    ) {
        self.status = status
        let chevron = Self.showsChevron(status: status, canExpand: canExpand, isExpanded: isExpanded, hovered: hovered)
        let fade = animated && showsChevron != chevron && window != nil
        showsChevron = chevron

        let box = bounds
        let chevSize: CGFloat = 12
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevronContainer.frame = CGRect(
            x: floor((box.width - chevSize) * 0.5), y: floor((box.height - chevSize) * 0.5),
            width: chevSize, height: chevSize)
        chevronView.frame = chevronContainer.bounds
        statusView.frame = box
        spinnerView.frame = CGRect(x: floor((box.width - 12) * 0.5), y: floor((box.height - 12) * 0.5), width: 12, height: 12)
        CATransaction.commit()

        chevronView.contentTintColor = theme.secondaryForeground.withAlphaComponent(hovered ? 0.85 : 0.6)
        if let symbol = Self.statusSymbol(status) {
            statusView.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: symbol.label)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10.5, weight: .regular))
            if status == .failed {
                statusView.contentTintColor = isDelegate
                    ? (theme.isDark
                        ? NSColor(srgbRed: 0.93, green: 0.56, blue: 0.63, alpha: 0.9)
                        : NSColor(srgbRed: 0.71, green: 0.26, blue: 0.35, alpha: 0.9))
                    : theme.toolFailureForeground
            } else {
                statusView.contentTintColor = theme.secondaryForeground.withAlphaComponent(0.62)
            }
        } else {
            statusView.image = nil
        }
        if status == .running {
            spinnerView.startAnimating(color: theme.accent)
        } else if lastStatus == .running {
            spinnerView.stopAnimating()
        }
        lastStatus = status

        let statusVisible = !chevron && status != .none
        PCodeMotion.runLayerTransaction(animated: fade) {
            chevronContainer.layer?.opacity = chevron ? 1 : 0
            statusView.layer?.opacity = (statusVisible && status != .running) ? 1 : 0
            spinnerView.layer?.opacity = (statusVisible && status == .running) ? 1 : 0
        }
        chevronContainer.isHidden = !canExpand
        spinnerView.isHidden = status != .running

        updateChevronRotation(isExpanded: isExpanded, animated: animated && lastIsExpanded != nil && lastIsExpanded != isExpanded)
        lastIsExpanded = isExpanded
    }

    func reset() {
        lastIsExpanded = nil
        lastStatus = .none
        status = .none
        showsChevron = false
        spinnerView.stopAnimating()
        spinnerView.isHidden = true
        chevronContainer.layer?.removeAllAnimations()
        chevronContainer.layer?.transform = CATransform3DIdentity
    }

    private func updateChevronRotation(isExpanded: Bool, animated: Bool) {
        guard let chevLayer = chevronContainer.layer else { return }
        // Clockwise a quarter turn in this flipped view: the chevron points down.
        let targetAngle: CGFloat = isExpanded ? (.pi / 2) : 0
        let oldFrame = chevLayer.frame
        if chevLayer.anchorPoint != CGPoint(x: 0.5, y: 0.5) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chevLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            chevLayer.frame = oldFrame
            CATransaction.commit()
        }
        if animated && !PCodeMotion.appKitReduceMotion && window != nil {
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = isExpanded ? 0 : (CGFloat.pi / 2)
            anim.toValue = targetAngle
            anim.duration = PCodeMotion.scaled(PCodeMotion.chevronDuration)
            anim.timingFunction = PCodeMotion.easeOutCubic
            chevLayer.add(anim, forKey: "pcode.row.chevron")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevLayer.transform = CATransform3DMakeRotation(targetAngle, 0, 0, 1)
        CATransaction.commit()
    }
}

/// Compact, restrained provider + model badge shown inline on a delegated sub-agent's header
/// line (collapsed and expanded, while running and after completion).
///
/// Subclassing `NSButton` keeps the badge in `PCodeTranscriptDocumentView.hitTest(_:)`'s
/// pass-through list so AppKit delivers its `toolTip` even when the row is not yet expandable,
/// while mouse presses and drags forward seamlessly to the row's disclosure header or document.
final class PCodeDelegateModelBadgeView: NSButton {
    enum ProviderKind: Equatable, Sendable {
        case claude
        case google
        case openai
        case other

        static func resolve(provider: String, model: String) -> ProviderKind {
            let trimmedProvider = provider
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let baseProvider = trimmedProvider.split(separator: "@", maxSplits: 1).first.map(String.init) ?? trimmedProvider
            switch baseProvider {
            case "claude", "anthropic":
                return .claude
            case "antigravity", "google", "google-cloud", "google-gla", "google-vertex", "gemini":
                return .google
            case "openai", "openai-codex", "openai-chat", "openai-responses", "azure", "codex":
                return .openai
            default:
                break
            }
            let rawModel = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let modelTail: String
            if let colon = rawModel.firstIndex(of: ":") {
                let prefix = String(rawModel[..<colon]).split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
                switch prefix {
                case "claude", "anthropic": return .claude
                case "antigravity", "google", "google-cloud", "google-gla", "google-vertex", "gemini": return .google
                case "openai", "openai-codex", "openai-chat", "openai-responses", "azure", "codex": return .openai
                default: break
                }
                modelTail = String(rawModel[rawModel.index(after: colon)...])
            } else {
                modelTail = rawModel
            }
            let leaf = modelTail.split(separator: "/").last.map(String.init) ?? modelTail
            if leaf.contains("claude") { return .claude }
            if leaf.contains("gemini") { return .google }
            if leaf.hasPrefix("gpt") || leaf.hasPrefix("codex")
                || leaf.hasPrefix("o1") || leaf.hasPrefix("o3") || leaf.hasPrefix("o4")
            {
                return .openai
            }
            return .other
        }

        var symbolName: String {
            switch self {
            case .claude: return "asterisk"
            case .google: return "sparkle"
            case .openai: return "hexagon"
            case .other: return "cpu"
            }
        }

        var accessibilityProviderName: String {
            switch self {
            case .claude: return "Claude"
            case .google: return "Gemini"
            case .openai: return "OpenAI"
            case .other: return "Model"
            }
        }

        func tint(_ theme: PCodeTranscriptTheme) -> NSColor {
            switch self {
            case .claude:
                return theme.isDark
                    ? NSColor(srgbRed: 0.88, green: 0.62, blue: 0.45, alpha: 1)
                    : NSColor(srgbRed: 0.68, green: 0.37, blue: 0.19, alpha: 1)
            case .google:
                return theme.isDark
                    ? NSColor(srgbRed: 0.56, green: 0.74, blue: 0.98, alpha: 1)
                    : NSColor(srgbRed: 0.21, green: 0.44, blue: 0.78, alpha: 1)
            case .openai:
                return theme.isDark
                    ? NSColor(srgbRed: 0.48, green: 0.80, blue: 0.68, alpha: 1)
                    : NSColor(srgbRed: 0.14, green: 0.52, blue: 0.40, alpha: 1)
            case .other:
                return PCodeToolRowHeader.delegateAccent(theme)
            }
        }
    }

    static let height: CGFloat = 16
    static let leadingPad: CGFloat = 5
    static let trailingPad: CGFloat = 5.5
    static let iconSize: CGFloat = 11
    static let iconGap: CGFloat = 3.5
    static let labelHeight: CGFloat = 13
    static let cornerRadius: CGFloat = 4.5
    static let minimumWidth: CGFloat = 36
    static let maxWidth: CGFloat = 160

    static var labelFont: NSFont {
        NSFont.systemFont(ofSize: 10.5, weight: .medium)
    }

    private static let iconSymbolConfig = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)

    let iconView = NSImageView()
    let labelView = NSTextField(labelWithString: "")
    weak var forwardingHeaderButton: PCodeDisclosureHeaderButton?

    private weak var activeMouseTarget: NSView?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastRunning = false
    private(set) var providerKind: ProviderKind?
    private(set) var labelText: String = ""
    private(set) var helpText: String?

    var symbolName: String? { providerKind?.symbolName }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        focusRingType = .none
        refusesFirstResponder = true
        if let buttonCell = cell as? NSButtonCell {
            buttonCell.highlightsBy = []
            buttonCell.showsStateBy = []
        }
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.borderWidth = 0.5

        iconView.imageScaling = .scaleNone
        addSubview(iconView)

        labelView.isEditable = false
        labelView.isSelectable = false
        labelView.drawsBackground = false
        labelView.isBezeled = false
        labelView.font = Self.labelFont
        labelView.lineBreakMode = .byTruncatingTail
        labelView.maximumNumberOfLines = 1
        labelView.usesSingleLineMode = true
        labelView.cell?.truncatesLastVisibleLine = true
        addSubview(labelView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func displayLabel(for identity: PCodeWorkerIdentity) -> String? {
        let short = identity.shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !short.isEmpty { return short }
        let rawModel = identity.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawModel.isEmpty else { return nil }
        if let colon = rawModel.firstIndex(of: ":") {
            let tail = rawModel[rawModel.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { return tail }
        }
        return rawModel
    }

    static func resolvedHelp(for identity: PCodeWorkerIdentity) -> String? {
        let trimmed = identity.help.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let model = identity.model.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty ? nil : model
    }

    static func intrinsicWidth(for label: String) -> CGFloat {
        let textWidth = ceil((label as NSString).size(withAttributes: [.font: labelFont]).width)
        let raw = leadingPad + iconSize + iconGap + textWidth + trailingPad + 1
        return min(maxWidth, max(minimumWidth, raw))
    }

    func configure(identity: PCodeWorkerIdentity, running: Bool, theme: PCodeTranscriptTheme) {
        guard let label = Self.displayLabel(for: identity) else {
            reset()
            return
        }
        let kind = ProviderKind.resolve(provider: identity.provider, model: identity.model)
        let help = Self.resolvedHelp(for: identity)

        providerKind = kind
        labelText = label
        helpText = help
        lastTheme = theme
        lastRunning = running

        iconView.image = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: kind.accessibilityProviderName)?
            .withSymbolConfiguration(Self.iconSymbolConfig)
        labelView.stringValue = label
        toolTip = help

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(label)
        setAccessibilityHelp(help)

        layoutContent()
        applyAppearance()
    }

    func applyAppearance() {
        guard let theme = lastTheme, let kind = providerKind else { return }
        let tint = kind.tint(theme)
        let iconAlpha: CGFloat = lastRunning ? 0.92 : 0.74
        let labelColor: NSColor = lastRunning
            ? theme.foreground.withAlphaComponent(theme.isDark ? 0.86 : 0.84)
            : theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.74 : 0.78)
        let fillAlpha: CGFloat = lastRunning
            ? (theme.isDark ? 0.14 : 0.10)
            : (theme.isDark ? 0.09 : 0.065)
        let borderAlpha: CGFloat = lastRunning
            ? (theme.isDark ? 0.28 : 0.22)
            : (theme.isDark ? 0.18 : 0.14)

        iconView.contentTintColor = tint.withAlphaComponent(iconAlpha)
        labelView.textColor = labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = tint.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = tint.withAlphaComponent(borderAlpha).cgColor
            layer?.borderWidth = 0.5
            layer?.cornerRadius = Self.cornerRadius
            CATransaction.commit()
        }
    }

    func reset() {
        isHidden = true
        activeMouseTarget = nil
        toolTip = nil
        providerKind = nil
        labelText = ""
        helpText = nil
        lastTheme = nil
        lastRunning = false
        iconView.image = nil
        labelView.stringValue = ""
        setAccessibilityLabel(nil)
        setAccessibilityHelp(nil)
    }

    override func layout() {
        super.layout()
        layoutContent()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func layoutContent() {
        let h = bounds.height
        let iconY = floor((h - Self.iconSize) * 0.5)
        iconView.frame = CGRect(x: Self.leadingPad, y: iconY, width: Self.iconSize, height: Self.iconSize)
        let labelX = Self.leadingPad + Self.iconSize + Self.iconGap
        let labelWidth = max(1, bounds.width - labelX - Self.trailingPad)
        let labelY = floor((h - Self.labelHeight) * 0.5)
        labelView.frame = CGRect(x: labelX, y: labelY, width: labelWidth, height: Self.labelHeight)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    private var transcriptDocumentView: PCodeTranscriptDocumentView? {
        var ancestor = superview
        while let current = ancestor {
            if let doc = current as? PCodeTranscriptDocumentView { return doc }
            ancestor = current.superview
        }
        return nil
    }

    private func resolveMouseTarget() -> NSView? {
        if let header = forwardingHeaderButton, !header.isHidden {
            return header
        }
        return transcriptDocumentView
    }

    override func mouseDown(with event: NSEvent) {
        let target = resolveMouseTarget()
        activeMouseTarget = transcriptDocumentView != nil ? target : nil
        target?.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        activeMouseTarget?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let target = activeMouseTarget
        activeMouseTarget = nil
        target?.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        resolveMouseTarget()?.menu(for: event) ?? super.menu(for: event)
    }
}
