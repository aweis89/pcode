import AppKit
import CoreGraphics
import Markdown
import QuartzCore

// MARK: - Diff Card Row (`EditPreview` / `EditCompleted`)

final class DiffCardView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .diff
    let scrollView = HorizontalBlockScrollView()
    let textView = TextKit2BlockView()
    private let headerView = FlippedContainerView()
    let glyphView = RowDisclosureGlyph()
    /// `edit path +2 −1`, drawn like every other tool row's text.
    let headerText = TextKit2BlockView()
    let elapsedLabel = NSTextField(labelWithString: "")
    private let copyButton = BlockActionButton(title: "Copy", symbol: "doc.on.doc")
    let expandWidthButton = NSButton()
    private let openFileButton = NSButton()
    private let inspectButton = NSButton()
    let headerTapButton = DisclosureHeaderButton()
    private let bottomCollapseButton = NSButton()
    private let dividerLayer = CALayer()
    private let bottomDivider = CALayer()

    private var patchToCopy: String = ""
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var onInspectFile: (() -> Void)?
    private var onToggleWidth: (() -> Void)?
    private var lastCanExpandWidth: Bool = false
    private var lastIsWidthExpanded: Bool = false
    private var lastTheme: TranscriptTheme?
    private var lastPayload: DiffPayload?
    private var lastIsExpanded: Bool = false
    private var lastCanExpand: Bool = false
    private var lastHovered: Bool = false
    /// The edit this row is previewing, so settling that same edit can fade in place.
    private var previewingCallID: String?
    /// Words of the preview's line still fading out.
    private(set) var leavingWords: [CALayer] = []
    /// The character they start at, and where that was drawn; nil when the whole line goes.
    private var leavingSplit: (index: Int, x: CGFloat)?
    /// The header's hover highlight and click target (chevron through duration).
    private(set) var hugRect: CGRect = .zero
    /// Re-runs the last `configure` (hovering changes the header text's room).
    private var relayout: (() -> Void)?
    private var controlsRect: CGRect = .zero

    var primaryTextView: TextKit2BlockView? { scrollView.isHidden ? nil : textView }
    var selectableTextLength: Int { scrollView.isHidden ? 0 : (textView.textContentStorage.attributedString?.length ?? 0) }
    override var isFlipped: Bool { true }

    static let headerHeight: CGFloat = ToolRowHeader.height
    private static let bottomCollapseBarHeight: CGFloat = 24

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        headerView.wantsLayer = true
        headerView.layer?.addSublayer(dividerLayer)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.isHidden = true

        headerTapButton.target = self
        headerTapButton.action = #selector(togglePressed)

        copyButton.target = self
        copyButton.action = #selector(copyPatchPressed)
        copyButton.isHidden = true

        for button in [expandWidthButton, openFileButton, inspectButton] {
            button.isBordered = false
            button.title = ""
            button.imagePosition = .imageOnly
            button.target = self
            button.isHidden = true
        }
        expandWidthButton.action = #selector(expandWidthPressed)
        expandWidthButton.toolTip = BlockActionButton.expandWidthTitle
        openFileButton.action = #selector(openFilePressed)
        openFileButton.toolTip = "Open file in Inspector"
        inspectButton.action = #selector(inspectPressed)
        inspectButton.toolTip = "Open diff in Inspector"

        headerView.addSubview(glyphView)
        headerView.addSubview(headerText)
        headerView.addSubview(elapsedLabel)
        // Above the labels so a click on the hugged header toggles; below the buttons.
        headerView.addSubview(headerTapButton)
        headerView.addSubview(copyButton)
        headerView.addSubview(expandWidthButton)
        headerView.addSubview(openFileButton)
        headerView.addSubview(inspectButton)
        addSubview(headerView)

        scrollView.documentView = textView
        addSubview(scrollView)

        layer?.addSublayer(bottomDivider)
        bottomDivider.isHidden = true

        bottomCollapseButton.isBordered = false
        bottomCollapseButton.bezelStyle = .inline
        bottomCollapseButton.imagePosition = .imageLeading
        bottomCollapseButton.target = self
        bottomCollapseButton.action = #selector(togglePressed)
        bottomCollapseButton.isHidden = true
        addSubview(bottomCollapseButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        guard lastHovered != hovered else { return }
        lastHovered = hovered
        if !lastIsExpanded { relayout?() }
        updateHoverControls()
        if let theme = lastTheme, let payload = lastPayload {
            glyphView.configure(
                status: Self.glyphStatus(for: payload),
                canExpand: lastCanExpand,
                isExpanded: lastIsExpanded,
                hovered: hovered,
                theme: theme,
                animated: true)
        }
        applyLayerColors(animated: true)
    }

    func hoverRegionContains(_ point: CGPoint) -> Bool {
        guard !lastIsExpanded else { return bounds.contains(point) }
        return hugRect.contains(point) || controlsRect.contains(point)
    }

    var peekAnchorRect: CGRect? {
        guard !lastIsExpanded, lastCanExpand, lastPayload?.isPreview == false else { return nil }
        return hugRect
    }

    func setCurtainRevealProgress(_ progress: CGFloat?, effect: RevealEffect, params: RevealEffectParams) {
        if lastIsExpanded {
            setCurtainMask(progress, effect: effect, params: params)
        } else {
            setOneLineRevealProgress(progress)
        }
    }

    /// The line as it is drawn now, for its words to leave from.
    private struct DrawnLine {
        /// How many characters it starts with that the new line does too, and where they end.
        let sharedLength: Int
        let sharedWidth: CGFloat
        let image: CGImage
        let frame: CGRect
    }

    private func drawnLine(before text: NSAttributedString) -> DrawnLine? {
        guard window != nil, !Motion.appKitReduceMotion, headerText.bounds.width > 1, headerText.bounds.height > 1,
              let old = headerText.textContentStorage.attributedString?.string,
              let rep = headerText.bitmapImageRepForCachingDisplay(in: headerText.bounds)
        else { return nil }
        headerText.cacheDisplay(in: headerText.bounds, to: rep)
        let shared = (old.commonPrefix(with: text.string) as NSString).length
        return rep.cgImage.map {
            DrawnLine(
                sharedLength: shared, sharedWidth: headerText.firstLineX(ofCharacter: shared) ?? 0, image: $0,
                frame: headerText.frame)
        }
    }

    /// Take the line from `old` to the one now set: what both start with dims in place, and the
    /// words after it go before the new ones come in. A path cut elsewhere than before has moved,
    /// so then the whole line goes first.
    private func leave(_ old: DrawnLine) {
        let staysPut = headerText.firstLineX(ofCharacter: old.sharedLength)
            .map { abs($0 - old.sharedWidth) < 1 } ?? false
        let split = staysPut ? min(old.frame.width, ceil(old.sharedWidth)) : 0
        leavingSplit = staysPut ? (old.sharedLength, old.sharedWidth) : nil
        func ghost(from minX: CGFloat, to maxX: CGFloat, fading duration: CFTimeInterval) {
            guard maxX > minX, let host = headerView.layer else { return }
            let part = CALayer()
            part.contents = old.image
            part.contentsRect = CGRect(
                x: minX / old.frame.width, y: 0, width: (maxX - minX) / old.frame.width, height: 1)
            part.frame = CGRect(
                x: old.frame.minX + minX, y: old.frame.minY, width: maxX - minX, height: old.frame.height)
            part.opacity = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = Motion.scaled(duration)
            fade.timingFunction = Motion.easeOut
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self] in
                part.removeFromSuperlayer()
                self?.leavingWords.removeAll { $0 === part }
            }
            host.addSublayer(part)
            part.add(fade, forKey: "pcode.row.words")
            CATransaction.commit()
            leavingWords.append(part)
        }
        ghost(from: 0, to: split, fading: Motion.callSettleDuration)
        ghost(from: split, to: old.frame.width, fading: Motion.wordsLeaveDuration)
        headerText.setWipeIn(from: split, after: Motion.wordsLeaveDuration)
    }

    private func cancelSettle() {
        Motion.cancelCrossfade(glyphView)
        headerText.setWipeIn(from: nil)
        elapsedLabel.layer?.removeAllAnimations()
        leavingWords.forEach { $0.removeFromSuperlayer() }
        leavingWords.removeAll()
        leavingSplit = nil
    }

    func resetForTranscriptReuse() {
        cancelSettle()
        lastHovered = false
        lastIsExpanded = false
        lastCanExpand = false
        lastPayload = nil
        relayout = nil
        previewingCallID = nil
        hugRect = .zero
        controlsRect = .zero
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        scrollView.resetScrollOrigin()
        copyButton.cancelCopiedFlash()
        copyButton.isHidden = true
        expandWidthButton.isHidden = true
        openFileButton.isHidden = true
        inspectButton.isHidden = true
        headerTapButton.setHoverTint(nil)
        glyphView.reset()
        onToggle = nil
        onInspect = nil
        onInspectFile = nil
        onToggleWidth = nil
        lastCanExpandWidth = false
        lastIsWidthExpanded = false
        bottomCollapseButton.isHidden = true
        bottomDivider.isHidden = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    static func diffLineCount(for payload: DiffPayload) -> Int {
        var s = payload.patch[...]
        if s.last?.isNewline == true {
            s = s.dropLast()
        }
        guard !s.isEmpty else { return 0 }
        return s.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    static func summaryLine(for payload: DiffPayload) -> String {
        var parts = [payload.displayToolName, payload.path]
        if payload.added > 0 || payload.removed > 0 {
            parts.append("+\(payload.added) −\(payload.removed)")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The collapsed header's text: tool, path (marked while previewing), and line stats.
    static func headerText(
        for payload: DiffPayload,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: ToolRowHeader.lineScale)
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byTruncatingMiddle
        // The tool's name is a word; the path and the line stats are quoted (`ToolRowHeader`).
        let label = ToolRowHeader.labelFont(typography)
        let font = ToolRowHeader.literalFont(typography)
        let small = typography.codeNSFont(scale: 0.78)
        let out = NSMutableAttributedString()
        func append(_ text: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: text,
                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        append(payload.displayToolName, label, ToolRowHeader.primaryColor(theme, running: payload.isPreview))
        let path = payload.isPreview ? "\(payload.path) (preview)" : payload.path
        if !path.isEmpty {
            let secondary = ToolRowHeader.secondaryColor(theme, running: payload.isPreview)
            append("  ", label, secondary)
            append(path, font, secondary)
        }
        let statsAlpha: CGFloat = theme.isDark ? 0.72 : 0.80
        if payload.added > 0 {
            append("  +\(payload.added)", small, NSColor.systemGreen.withAlphaComponent(statsAlpha))
        }
        if payload.removed > 0 {
            append(payload.added > 0 ? " −\(payload.removed)" : "  −\(payload.removed)", small, NSColor.systemRed.withAlphaComponent(statsAlpha))
        }
        return out
    }

    /// What an expanded card takes from its column beside the patch: the patch starts at the
    /// header text's `textX`, though the row itself starts `hang` left of the column.
    static let bodyChrome: CGFloat = ToolRowHeader.textX - ToolRowHeader.hang + CodeBlockView.textInsetX

    /// Column width that shows `patch` without scrolling sideways.
    static func naturalWidth(patch: String, typography: TypographySnapshot) -> CGFloat {
        CodeBlockView.naturalWidth(code: patch, typography: typography) - CodeBlockView.textInsetX * 2 + bodyChrome
    }

    /// The glyph status for an edit: a live preview spins, a failed edit gets the cross,
    /// and an applied one shows just its chevron.
    static func glyphStatus(for payload: DiffPayload) -> RowDisclosureGlyph.Status {
        if payload.isPreview { return .running }
        return payload.failed ? .failed : .none
    }

    static func attributedPatch(
        for payload: DiffPayload,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        attributedPatch(payload.patch, maxLines: 200, typography: typography, theme: theme)
    }

    /// `patch` coloured line by line, at most `maxLines` of it (the hover peek shows the start).
    static func attributedPatch(
        _ patch: String,
        maxLines: Int,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let font = typography.codeNSFont(scale: typography.codeBlockScale)
        let lh = typography.lineHeight(scale: typography.codeBlockScale)
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = lh
        para.maximumLineHeight = lh

        let addBg = NSColor.systemGreen.withAlphaComponent(theme.isDark ? 0.16 : 0.12)
        let delBg = NSColor.systemRed.withAlphaComponent(theme.isDark ? 0.16 : 0.12)
        let hunkColor = theme.accent.withAlphaComponent(0.85)
        let addFg = theme.isDark ? NSColor(calibratedRed: 0.56, green: 0.90, blue: 0.62, alpha: 1) : NSColor(calibratedRed: 0.08, green: 0.45, blue: 0.18, alpha: 1)
        let delFg = theme.isDark ? NSColor(calibratedRed: 0.98, green: 0.56, blue: 0.56, alpha: 1) : NSColor(calibratedRed: 0.65, green: 0.12, blue: 0.14, alpha: 1)

        let out = NSMutableAttributedString()
        let rawLines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        let capped = rawLines.prefix(maxLines)
        for (idx, lineSub) in capped.enumerated() {
            let line = String(lineSub) + (idx < capped.count - 1 ? "\n" : "")
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: theme.foreground,
                .paragraphStyle: para,
            ]
            if lineSub.hasPrefix("+") && !lineSub.hasPrefix("+++") {
                attrs[.foregroundColor] = addFg
                attrs[.backgroundColor] = addBg
            } else if lineSub.hasPrefix("-") && !lineSub.hasPrefix("---") {
                attrs[.foregroundColor] = delFg
                attrs[.backgroundColor] = delBg
            } else if lineSub.hasPrefix("@@") {
                attrs[.foregroundColor] = hunkColor
            }
            out.append(NSAttributedString(string: line, attributes: attrs))
        }
        if rawLines.count > maxLines {
            out.append(NSAttributedString(
                string: "\n… (\(rawLines.count - maxLines) more diff lines)",
                attributes: [.font: font, .foregroundColor: theme.secondaryForeground, .paragraphStyle: para]))
        }
        return out
    }

    func configure(
        payload: DiffPayload,
        isExpanded: Bool,
        attributedPatch: NSAttributedString,
        width: CGFloat,
        naturalWidth: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        documentView: TranscriptDocumentView?,
        selectedRange: NSRange?,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        onInspectFile: (() -> Void)? = nil,
        canExpandWidth: Bool = false,
        isWidthExpanded: Bool = false,
        onToggleWidth: (() -> Void)? = nil
    ) -> CGFloat {
        let header = ToolRowHeader.self
        let isSameCall = lastPayload?.callID == payload.callID
        let expansionChanged = isSameCall && lastIsExpanded != isExpanded
        scrollView.transcriptDocumentView = documentView
        patchToCopy = payload.patch
        self.onToggle = onToggle
        self.onInspect = onInspect
        self.onInspectFile = onInspectFile
        self.onToggleWidth = onToggleWidth
        lastTheme = theme
        lastPayload = payload
        lastIsExpanded = isExpanded
        lastCanExpandWidth = canExpandWidth
        lastIsWidthExpanded = isWidthExpanded

        let canExpand = !payload.patch.isEmpty
        lastCanExpand = canExpand
        let padX = CodeBlockView.textInsetX
        let padY: CGFloat = 8
        let headerHeight = Self.headerHeight

        // The same edit going from preview to applied. Its line swaps only the words after the
        // path; an open card fades between the two looks.
        let settles = !payload.isPreview && previewingCallID == payload.callID
        let settlesLine = settles && !isExpanded && !expansionChanged
        if settles || expansionChanged { cancelSettle() }
        let headerAttr = Self.headerText(for: payload, typography: typography, theme: theme)
        let oldLine = settlesLine ? drawnLine(before: headerAttr) : nil
        if settlesLine {
            Motion.crossfadeSettle(glyphView, duration: Motion.callSettleDuration)
        } else if settles {
            Motion.crossfadeSettle(self, duration: Motion.callSettleDuration)
        }
        previewingCallID = payload.isPreview ? payload.callID : nil

        headerView.frame = CGRect(x: 0, y: 0, width: width, height: headerHeight)
        glyphView.frame = header.glyphFrame(headerHeight: headerHeight, typography: typography)
        glyphView.configure(
            status: Self.glyphStatus(for: payload),
            canExpand: canExpand,
            isExpanded: isExpanded,
            hovered: lastHovered,
            theme: theme,
            animated: expansionChanged)

        // One quiet line, like every other collapsed tool row: `edit path +2 −1  0.1s`.
        let elapsedText = payload.formattedElapsed
        let durationWidth = elapsedText.map(header.durationWidth)
        let showBody = canExpand && isExpanded
        let showExpandWidth = showBody && canExpandWidth && onToggleWidth != nil
        let copyW: CGFloat = showBody ? max(54, copyButton.frame.width + 8) : 0
        let controlCount = (onInspect != nil ? 1 : 0) + (onInspectFile != nil ? 1 : 0) + (showExpandWidth ? 1 : 0)
        let controlsWidth = header.controlsWidth(count: controlCount) + (showBody ? copyW + header.controlGap : 0)
        let maxTextWidth = header.maxTextWidth(
            rowWidth: width,
            durationWidth: durationWidth,
            controlsWidth: header.reservedControlsWidth(
                controlsWidth, hasTrailing: durationWidth != nil, hovered: isExpanded || lastHovered))

        let headerTextHeight = headerText.configure(attributedText: headerAttr, width: maxTextWidth)
        headerText.frame = CGRect(
            x: header.textX,
            y: floor((headerHeight - headerTextHeight) * 0.5)
                - header.baselineShift(of: headerText, typography: typography),
            width: maxTextWidth,
            height: headerTextHeight)
        let usedWidth = durationWidth == nil ? header.usedWidth(of: headerText) : maxTextWidth
        if let oldLine {
            leave(oldLine)
        } else if !leavingWords.isEmpty, let split = leavingSplit,
                  abs((headerText.firstLineX(ofCharacter: split.index) ?? 0) - split.x) >= 1 {
            // Laid out again in less room: the words left behind no longer line up.
            cancelSettle()
        }

        let layout = header.layout(
            usedTextWidth: usedWidth,
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: headerText),
            headerHeight: headerHeight)
        hugRect = layout.hugRect
        // The time can come after the edit itself, in an update of its own.
        let clockArrives = isSameCall && !isExpanded && elapsedLabel.isHidden && window != nil
        elapsedLabel.isHidden = elapsedText == nil
        elapsedLabel.stringValue = elapsedText ?? ""
        if let frame = layout.durationFrame {
            header.styleDuration(elapsedLabel, color: header.durationColor(theme))
            elapsedLabel.frame = frame
            if clockArrives { elapsedLabel.layer?.fadeInPart() }
        }

        headerTapButton.isHidden = !canExpand
        headerTapButton.frame = layout.hugRect
        headerTapButton.setAccessibilityLabel(
            "\(isExpanded ? "Collapse" : "Expand") \(payload.displayToolName) \(payload.path)"
                + (payload.failed ? ", Failed" : ""))

        // Hover-only controls right after the highlight: inspect, open file, then copy.
        var controlsX = header.controlsStartX(layout: layout, rowWidth: width, controlsWidth: controlsWidth)
        var controls = CGRect.zero
        func place(_ view: NSView, width controlWidth: CGFloat) {
            view.frame = CGRect(
                x: controlsX,
                y: layout.headerMidY - header.controlSize * 0.5,
                width: controlWidth,
                height: header.controlSize)
            controls = controls.isEmpty ? view.frame : controls.union(view.frame)
            controlsX = view.frame.maxX + header.controlGap
        }
        let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        if onInspect != nil {
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Open diff in Inspector")?
                .withSymbolConfiguration(symCfg)
            inspectButton.contentTintColor = theme.secondaryForeground
            place(inspectButton, width: header.controlSize)
        }
        if onInspectFile != nil {
            openFileButton.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: "Open file in Inspector")?
                .withSymbolConfiguration(symCfg)
            openFileButton.contentTintColor = theme.secondaryForeground
            place(openFileButton, width: header.controlSize)
        }
        if showExpandWidth {
            let symbol = isWidthExpanded ? BlockActionButton.collapseWidthSymbol : BlockActionButton.expandWidthSymbol
            let label = isWidthExpanded ? BlockActionButton.collapseWidthTitle : BlockActionButton.expandWidthTitle
            expandWidthButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(symCfg)
            expandWidthButton.toolTip = label
            expandWidthButton.setAccessibilityLabel(label)
            expandWidthButton.contentTintColor = theme.secondaryForeground
            place(expandWidthButton, width: header.controlSize)
        }
        if showBody {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
            place(copyButton, width: copyW)
        }
        controlsRect = layout.controlsHoverRect(controls)
        updateHoverControls()
        relayout = (!isExpanded && controlCount > 0)
            ? { [weak self] in
                _ = self?.configure(
                    payload: payload, isExpanded: isExpanded, attributedPatch: attributedPatch, width: width,
                    naturalWidth: naturalWidth, typography: typography, theme: theme, documentView: documentView,
                    selectedRange: selectedRange, onToggle: onToggle, onInspect: onInspect,
                    onInspectFile: onInspectFile, canExpandWidth: canExpandWidth,
                    isWidthExpanded: isWidthExpanded, onToggleWidth: onToggleWidth)
            }
            : nil

        dividerLayer.isHidden = !showBody
        dividerLayer.frame = CGRect(x: 0, y: headerHeight - 1, width: width, height: 1)

        if !showBody {
            scrollView.isHidden = true
            bottomCollapseButton.isHidden = true
            bottomDivider.isHidden = true
            applyLayerColors()
            return headerHeight
        }

        // The patch starts on the same left edge as the header text.
        let bodyX = header.textX
        let contentWidth = max(1, width - bodyX - padX)
        // `naturalWidth` is `Self.naturalWidth` of the patch, cached per revision.
        let layoutWidth = max(contentWidth, naturalWidth - Self.bodyChrome)
        let textHeight = attributedPatch.length > 0
            ? textView.configure(attributedText: attributedPatch, width: layoutWidth)
            : 0
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: 0, y: 0, width: layoutWidth, height: textHeight)

        scrollView.isHidden = textHeight <= 0
        scrollView.frame = CGRect(x: bodyX, y: headerHeight + padY, width: contentWidth, height: textHeight)

        let contentBottom = headerHeight + (textHeight > 0 ? textHeight + padY * 2 : 0)
        let lineCount = Self.diffLineCount(for: payload)
        let collapseTitle = lineCount > 1 ? " Collapse (\(lineCount) lines)" : " Collapse"
        bottomCollapseButton.isHidden = false
        bottomDivider.isHidden = false
        bottomCollapseButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Collapse")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        bottomCollapseButton.contentTintColor = theme.secondaryForeground
        bottomCollapseButton.attributedTitle = NSAttributedString(
            string: collapseTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: theme.secondaryForeground,
            ])
        bottomCollapseButton.frame = CGRect(
            x: 8,
            y: contentBottom + 1,
            width: max(1, width - 16),
            height: Self.bottomCollapseBarHeight - 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bottomDivider.frame = CGRect(x: 8, y: contentBottom, width: max(0, width - 16), height: 1)
        CATransaction.commit()

        applyLayerColors()
        return contentBottom + Self.bottomCollapseBarHeight
    }

    private func updateHoverControls() {
        inspectButton.isHidden = onInspect == nil || !lastHovered
        openFileButton.isHidden = onInspectFile == nil || !lastHovered
        let showBody = lastCanExpand && lastIsExpanded
        expandWidthButton.isHidden = !(showBody && lastCanExpandWidth && onToggleWidth != nil) || !lastHovered
        copyButton.isHidden = !showBody || !lastHovered
    }

    private func applyLayerColors(animated: Bool = false) {
        guard let theme = lastTheme else { return }
        let expanded = lastIsExpanded
        headerTapButton.setHoverTint(
            lastHovered && lastCanExpand ? ToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: ToolRowHeader.hugCornerRadius,
            maskedCorners: ToolRowHeader.allCorners,
            animated: animated)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            Motion.runLayerTransaction(animated: animated) {
                // Collapsed, an edit is a line of quiet text; expanded, a code card.
                layer?.backgroundColor = expanded ? theme.codeBackground.cgColor : nil
                layer?.cornerRadius = 8
                layer?.borderWidth = expanded ? 1 : 0
                layer?.borderColor = expanded
                    ? theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.12).cgColor
                    : nil
                dividerLayer.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.08 : 0.10).cgColor
                bottomDivider.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.12).cgColor
            }
        }
    }

    @objc private func openFilePressed() {
        onInspectFile?()
    }

    @objc private func inspectPressed() {
        onInspect?()
    }

    @objc private func togglePressed() {
        onToggle?()
    }

    @objc private func expandWidthPressed() {
        onToggleWidth?()
    }

    @objc private func copyPatchPressed() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(patchToCopy, forType: .string)
        copyButton.flashCopied()
    }
}

// MARK: - Thinking Row (Inline Reasoning)

/// Thinking sits in a soft well: the full text, a little smaller and a step back from the
/// answer's colour, under `Thought 6s`. It is meant to be read while the work happens
/// (`dev/session-display.md`), so the well sets it apart from the answer, not faint ink.
/// Folded (`TranscriptPreferences.foldThoughts`), it is a row like the calls around it: no
/// well, the label run into two lines of preview. Label and text keep their left edge either
/// way. pcode's `show_thinking` decides whether these rows show at all.
///
/// A thought that is only a title (`ThinkingPayload.caption`) names the calls under it, so it
/// is set as their heading instead: a label's size, no rule, close to the row below and apart
/// from the one above. Several of them in a row are one line that opens (`ThinkingSteps`).
final class ThinkingCardView: NSView, TranscriptRowHosting {
    /// How a written-out thought is drawn.
    enum Look {
        /// Arriving, or the last thing the model did: open, and not to be folded yet.
        case live
        case open
        case folded
    }

    static let maxFoldedLines = 2
    /// Between the row's edge and the well, and between the well and its text.
    static let wellMargin: CGFloat = 2
    static let wellPadding: CGFloat = 7
    /// How far the well reaches past the prose's column, so its text can stay in line with the rows'.
    private static let wellOutset: CGFloat = 6
    private static let wellCornerRadius: CGFloat = 8
    static let foldedPadding: CGFloat = 2
    private static let labelGap: CGFloat = 8
    /// Where the label and the text start: in line with the text of the calls' rows.
    private static let textX = ToolRowHeader.textX - ToolRowHeader.hang
    static let bodyScale: CGFloat = 0.94
    /// A caption's space above it; it has none below, where its calls start.
    static let captionTopPadding: CGFloat = 3
    static let captionScale: CGFloat = ToolRowHeader.lineScale
    /// Clearer than the settled calls it heads, quieter than a thought written out.
    private static let captionAlpha: CGFloat = 0.82
    /// How much of the answer's ink thinking keeps (the secondary colour keeps 0.68).
    static let foregroundAlpha: CGFloat = 0.84
    /// Matches `ProseRowView`'s left inset so captions line up with the answer.
    private static let leadingInset: CGFloat = 4
    private static let chevronGap: CGFloat = 3
    private static let pulseKey = "thinkingPulse"

    let itemKind: TranscriptItem.Kind = .thinking
    let textView = TextKit2BlockView()
    private let well = NSView()
    private let label = TextKit2BlockView()
    private var pulseController: RepeatingAnimationController?
    /// A caption has no label, so its text pulses.
    private var captionPulseController: RepeatingAnimationController?
    private var lastTheme: TranscriptTheme?
    /// The chevron, at the start of a thought and at the end of merged steps' line, and its
    /// click target.
    private let glyphView = RowDisclosureGlyph()
    let tapButton = DisclosureHeaderButton()
    private var steps: ThinkingSteps?
    private(set) var look: Look?
    private var wellHeight: CGFloat = 0
    /// How much of its end is not shown yet (`concealTail`).
    private(set) var concealedTail: CGFloat = 0
    /// A click folds or unfolds the thought: it is too long for the preview, and settled.
    private(set) var isExpandable = false
    /// Where thoughts fold on their own, an open one always shows that it can.
    private var foldsByItself = false
    private var isHovered = false
    private var onToggle: (() -> Void)?

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        well.wantsLayer = true
        well.layer?.cornerRadius = Self.wellCornerRadius
        well.layer?.cornerCurve = .continuous
        addSubview(well)
        addSubview(textView)
        label.wantsLayer = true
        addSubview(label)
        addSubview(glyphView)
        tapButton.target = self
        tapButton.action = #selector(togglePressed)
        addSubview(tapButton)
        textView.wantsLayer = true
        pulseController = label.layer.map { Self.pulse($0, to: 0.45) }
        captionPulseController = textView.layer.map { Self.pulse($0, to: 0.55) }
    }

    private static func pulse(_ layer: CALayer, to opacity: Double) -> RepeatingAnimationController {
        RepeatingAnimationController(
            layer: layer,
            key: pulseKey,
            activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15),
            inactiveFrameRate: nil,
            makeAnimation: { _ in
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1.0
                pulse.toValue = opacity
                pulse.duration = Motion.scaled(Motion.pulseDuration)
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.isRemovedOnCompletion = false
                pulse.timingFunction = Motion.easeInOut
                return pulse
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let controllers = [pulseController, captionPulseController]
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                for controller in controllers { controller?.detach() }
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pulseController?.attach(to: window)
        captionPulseController?.attach(to: window)
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    /// "Thinking" while streaming, then "Thought for 12s" (or "Thought" when no duration was
    /// recorded): the row's accessibility label.
    static func accessibilityTitle(for thinking: ThinkingPayload) -> String {
        if thinking.isStreaming { return "Thinking" }
        return ["Thought", elapsedText(for: thinking).map { "for \($0)" }].compactMap(\.self).joined(separator: " ")
    }

    private static func elapsedText(for thinking: ThinkingPayload) -> String? {
        guard let seconds = thinking.elapsedSeconds else { return nil }
        let whole = max(1, Int(seconds.rounded()))
        let minutes = whole / 60, rest = whole % 60
        if minutes == 0 { return "\(whole)s" }
        return rest == 0 ? "\(minutes)m" : "\(minutes)m \(rest)s"
    }

    /// On a folded thought's text, what it says with its line breaks, for copying.
    private static let unfoldedText = NSAttributedString.Key("pcode.unfoldedThought")

    static func plainText(of drawn: NSAttributedString) -> String {
        guard drawn.length > 0 else { return "" }
        return drawn.attribute(unfoldedText, at: 0, effectiveRange: nil) as? String ?? drawn.string
    }

    /// `Thinking 4s`, then `Thought 6s`.
    static func labelText(
        for thinking: ThinkingPayload, typography: TypographySnapshot, theme: TranscriptTheme
    ) -> NSAttributedString {
        let text = NSMutableAttributedString(
            string: thinking.isStreaming ? "Thinking" : "Thought",
            attributes: [.font: ToolRowHeader.labelFont(typography), .foregroundColor: ToolRowHeader.primaryColor(theme)])
        if let elapsed = elapsedText(for: thinking) {
            text.append(NSAttributedString(string: " \(elapsed)", attributes: [
                .font: ToolRowHeader.labelFont(typography), .foregroundColor: ToolRowHeader.secondaryColor(theme),
            ]))
        }
        return text
    }

    /// The selectable body: muted Markdown once settled, plain text while streaming
    /// (re-parsing Markdown on every delta would be quadratic in the block's length).
    ///
    /// Folded, the same characters run on as one dim paragraph, so a selection or a match
    /// found in one is at the same place in the other.
    static func attributedText(
        for thinking: ThinkingPayload,
        isFolded: Bool = false,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        if isFolded, thinking.caption == nil {
            let open = attributedText(for: thinking, typography: typography, theme: theme).string
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = typography.lineHeight(scale: ToolRowHeader.lineScale)
            style.maximumLineHeight = style.minimumLineHeight
            return NSAttributedString(
                string: String(String.UnicodeScalarView(open.unicodeScalars.map {
                    CharacterSet.newlines.contains($0) ? " " : $0
                })),
                attributes: [
                    .font: typography.proseNSFont(scale: ToolRowHeader.lineScale, italic: true),
                    .foregroundColor: ToolRowHeader.primaryColor(theme),
                    .paragraphStyle: style,
                    unfoldedText: open,
                ])
        }
        let trimmed = thinking.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return NSAttributedString() }
        if let caption = thinking.caption {
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = typography.lineHeight(scale: captionScale)
            style.maximumLineHeight = style.minimumLineHeight
            let title = NSAttributedString(string: caption, attributes: [
                .font: ToolRowHeader.labelFont(typography, weight: .medium),
                .foregroundColor: theme.foreground.withAlphaComponent(captionAlpha),
                .paragraphStyle: style,
            ])
            guard let steps = thinking.steps else { return title }
            // One line whatever the title, so a new one never moves the rows below.
            style.lineBreakMode = .byTruncatingTail
            let line = NSMutableAttributedString()
            if !steps.isExpanded {
                line.append(title)
                line.append(NSAttributedString(string: " · ", attributes: [
                    .font: ToolRowHeader.labelFont(typography),
                    .foregroundColor: ToolRowHeader.separatorColor(theme),
                ]))
            }
            line.append(NSAttributedString(string: steps.label, attributes: [
                .font: ToolRowHeader.labelFont(typography),
                .foregroundColor: ToolRowHeader.secondaryColor(theme),
            ]))
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            return line
        }
        let muted = thinkingTheme(theme)
        if !thinking.isStreaming {
            return TranscriptMarkdown.attributedString(
                forProse: trimmed,
                typography: typography,
                theme: muted,
                scale: bodyScale)
        }
        let style = NSMutableParagraphStyle()
        let lh = typography.lineHeight(scale: bodyScale)
        style.minimumLineHeight = lh
        style.maximumLineHeight = lh
        style.paragraphSpacing = 6
        return NSAttributedString(
            string: trimmed.replacingOccurrences(of: "\n\n", with: "\n"),
            attributes: [
                .font: typography.proseNSFont(scale: bodyScale),
                .foregroundColor: muted.foreground,
                .paragraphStyle: style,
            ])
    }

    /// The transcript theme for thinking: the answer's colours a step back, still easy to
    /// read at length.
    static func thinkingTheme(_ theme: TranscriptTheme) -> TranscriptTheme {
        let ink = theme.foreground.withAlphaComponent(foregroundAlpha)
        return TranscriptTheme(
            palette: theme.palette,
            isDark: theme.isDark,
            background: theme.background,
            foreground: ink,
            secondaryForeground: theme.secondaryForeground,
            accent: theme.accent,
            linkColor: theme.linkColor,
            promptBackground: theme.promptBackground,
            codeBackground: theme.codeBackground,
            inlineCodeFill: theme.inlineCodeFill,
            inlineCodeForeground: ink,
            toolBackground: theme.toolBackground,
            toolFailureForeground: theme.toolFailureForeground)
    }

    /// The transcript theme with prose pushed back to the secondary colour (dimmed notes,
    /// `NarrationRowView`).
    static func mutedTheme(_ theme: TranscriptTheme) -> TranscriptTheme {
        TranscriptTheme(
            palette: theme.palette,
            isDark: theme.isDark,
            background: theme.background,
            foreground: theme.secondaryForeground,
            secondaryForeground: theme.secondaryForeground.withAlphaComponent(0.55),
            accent: theme.accent,
            linkColor: theme.linkColor,
            promptBackground: theme.promptBackground,
            codeBackground: theme.codeBackground,
            inlineCodeFill: theme.inlineCodeFill,
            inlineCodeForeground: theme.secondaryForeground,
            toolBackground: theme.toolBackground,
            toolFailureForeground: theme.toolFailureForeground)
    }

    func configure(
        thinking: ThinkingPayload,
        attributedText: NSAttributedString,
        width: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        selectedRange: NSRange?,
        look: Look = .open,
        foldsByItself: Bool = false,
        onToggle: (() -> Void)? = nil
    ) -> CGFloat {
        lastTheme = theme
        let previousLook = self.look
        let turnsChevron = steps != nil && thinking.steps != nil && steps?.isExpanded != thinking.steps?.isExpanded
        steps = thinking.steps
        self.onToggle = onToggle
        let isCaption = thinking.caption != nil
        setPulsing(thinking.isStreaming, isCaption: isCaption)
        textView.layer?.mask = nil
        label.isHidden = isCaption
        well.isHidden = isCaption || look == .folded
        self.look = isCaption ? nil : look
        self.foldsByItself = foldsByItself
        guard isCaption else {
            let height = layoutThought(
                thinking, attributedText: attributedText, look: look, width: width,
                typography: typography, theme: theme, animatesChevron: previousLook != nil && previousLook != look)
            textView.selectedRange = selectedRange
            applyLayerColors()
            return height
        }
        isExpandable = false

        let inset = Self.leadingInset
        let chevronRoom = steps == nil ? 0 : Self.chevronGap + ToolRowHeader.chevronSize
        let textWidth = max(1, width - inset * 2 - chevronRoom)
        let textHeight = attributedText.length > 0
            ? textView.configure(attributedText: attributedText, width: textWidth)
            : 0
        textView.isHidden = attributedText.length == 0
        textView.selectedRange = selectedRange
        let top = Self.captionTopPadding
        textView.frame = CGRect(x: inset, y: top, width: textWidth, height: textHeight)
        layoutChevron(height: top + textHeight, animated: turnsChevron)
        return textHeight + top
    }

    /// Lay out a written-out thought and return its height.
    private func layoutThought(
        _ thinking: ThinkingPayload, attributedText: NSAttributedString, look: Look, width: CGFloat,
        typography: TypographySnapshot, theme: TranscriptTheme, animatesChevron: Bool
    ) -> CGFloat {
        let header = ToolRowHeader.self
        let labelText = Self.labelText(for: thinking, typography: typography, theme: theme)
        let labelWidth = ceil(labelText.size().width) + 1
        let labelTextHeight = label.configure(attributedText: labelText, width: labelWidth)
        let textWidth = max(1, width - Self.textX - Self.leadingInset)
        let runIn = labelWidth + Self.labelGap
        // Settled, a thought that fits beside its label takes one line. Not before: the text
        // still being read would jump up beside it.
        let fitsBesideLabel = look == .open && !attributedText.string.contains(where: \.isNewline)
            && ceil(attributedText.size().width) + runIn <= textWidth
        let runsIn = look == .folded || fitsBesideLabel
        textView.isHidden = attributedText.length == 0
        let fullHeight = textView.isHidden ? 0 : textView.configure(
            attributedText: runsIn ? Self.indentingFirstLine(of: attributedText, by: runIn) : attributedText,
            width: textWidth)

        let top = look == .folded ? Self.foldedPadding : Self.wellMargin + Self.wellPadding
        let preview = look == .folded ? textView.lineFrames(limit: Self.maxFoldedLines) : nil
        let lastPreviewLine = preview?.hasMore == true ? preview?.frames.last : nil
        let textHeight = lastPreviewLine.map { ceil($0.maxY) } ?? fullHeight
        // One the reader folded opens again, even if the preview shows all of it.
        isExpandable = lastPreviewLine != nil || (look == .open && !fitsBesideLabel)
            || (look == .live && !thinking.isStreaming && fullHeight > 2 * typography.lineHeight(scale: Self.bodyScale))
            || (look == .folded && !foldsByItself)
        let labelHeight = typography.lineHeight(scale: header.lineScale)
        let textY = runsIn ? top : top + labelHeight
        textView.frame = CGRect(x: Self.textX, y: textY, width: textWidth, height: textHeight)
        if let lastPreviewLine { textView.fadeEnd(ofLine: lastPreviewLine) }
        let baseline = (runsIn ? header.firstBaseline(of: textView) : nil)
            ?? top + (labelHeight - header.headerDescent(typography)).rounded(.down)
        label.frame = CGRect(
            x: Self.textX, y: (baseline - (label.firstLineBaseline() ?? 0)).rounded(),
            width: labelWidth, height: labelTextHeight)
        let height = textY + textHeight + top
        wellHeight = max(0, height - Self.wellMargin * 2)
        well.frame = CGRect(
            x: -Self.wellOutset, y: Self.wellMargin, width: width + Self.wellOutset * 2, height: wellHeight)
        concealedTail = 0
        textView.layer?.mask = nil

        let midY = baseline - header.opticalRise(header.labelFont(typography))
        glyphView.frame = header.glyphFrame(midY: midY, within: height).offsetBy(dx: -header.hang, dy: 0)
        // Open, only the label folds it: the text is there to be selected.
        let tapMaxX = look == .folded ? Self.textX + header.usedWidth(of: textView, lines: Self.maxFoldedLines) : label.frame.maxX
        let tapHeight = look == .folded ? textHeight + 2 : labelHeight + 2
        tapButton.frame = CGRect(
            x: header.hugMinX - header.hang, y: top - 1,
            width: tapMaxX + header.hugTrailingPad - header.hugMinX + header.hang, height: tapHeight)
        tapButton.isHidden = !isExpandable
        glyphView.isHidden = !isExpandable
        tapButton.setAccessibilityLabel(look == .folded ? "Show the whole thought" : "Fold this thought")
        configureChevron(animated: animatesChevron)
        return height
    }

    /// End the well `tail` points early, hiding the text past it. What just arrived shows as
    /// the view scrolls to it, while the spinner under the well stays where it is.
    func concealTail(_ tail: CGFloat) {
        // The label's line always shows.
        let tail = look == .live ? min(max(0, tail), max(0, wellHeight - textView.frame.minY)) : 0
        guard abs(tail - concealedTail) > 0.01 else { return }
        concealedTail = tail
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        well.frame.size.height = wellHeight - tail
        if tail > 0 {
            let mask = textView.layer?.mask ?? CALayer()
            mask.backgroundColor = .black
            mask.frame = CGRect(
                x: 0, y: 0, width: textView.bounds.width, height: max(0, well.frame.maxY - textView.frame.minY))
            textView.layer?.mask = mask
        } else {
            textView.layer?.mask = nil
        }
        CATransaction.commit()
    }

    /// `text` with its first line starting `indent` points in, after the label.
    private static func indentingFirstLine(of text: NSAttributedString, by indent: CGFloat) -> NSAttributedString {
        guard text.length > 0 else { return text }
        let indented = NSMutableAttributedString(attributedString: text)
        let paragraph = (text.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
        let current = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle ?? .default
        let style = NSMutableParagraphStyle()
        style.setParagraphStyle(current)
        style.firstLineHeadIndent += indent
        indented.addAttribute(.paragraphStyle, value: style, range: paragraph)
        return indented
    }

    /// Merged steps say they open right after their text, so the titles keep the prose's edge.
    private func layoutChevron(height: CGFloat, animated: Bool) {
        glyphView.isHidden = steps == nil
        tapButton.isHidden = steps == nil
        guard let steps else { return }
        let header = ToolRowHeader.self
        let textEnd = min(textView.frame.maxX, textView.frame.minX + (textView.lineFrames(limit: 1).frames.first?.maxX ?? 0))
        let midY = header.textMidY(of: textView) ?? textView.frame.midY
        glyphView.frame = header.glyphFrame(midY: midY, within: height)
        glyphView.frame.origin.x = ceil(textEnd) + Self.chevronGap + header.chevronOutset
        configureChevron(animated: animated)
        tapButton.frame = CGRect(
            x: 0, y: Self.captionTopPadding - 1,
            width: glyphView.frame.minX - header.chevronOutset + header.chevronSize + 2, height: height - Self.captionTopPadding + 1)
        tapButton.setAccessibilityLabel(steps.isExpanded ? "Collapse steps" : "Show \(steps.count) steps")
    }

    private func configureChevron(animated: Bool) {
        guard let theme = lastTheme, steps != nil || isExpandable else { return }
        let isExpanded = steps?.isExpanded ?? (look != .folded)
        glyphView.alphaValue = steps != nil || !isExpanded || foldsByItself || isHovered ? 1 : 0
        glyphView.configure(
            status: .none, canExpand: true, isExpanded: isExpanded, hovered: isHovered, theme: theme,
            animated: animated)
        tapButton.setHoverTint(
            isHovered ? ToolRowHeader.hoverColor(theme) : nil, cornerRadius: ToolRowHeader.hugCornerRadius,
            maskedCorners: ToolRowHeader.allCorners, animated: animated)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        configureChevron(animated: true)
    }

    func hoverRegionContains(_ point: CGPoint) -> Bool {
        // An open thought shows its chevron from anywhere on it.
        (steps == nil && look != .folded) || tapButton.frame.contains(point)
    }

    @objc private func togglePressed() { onToggle?() }

    func resetForTranscriptReuse() {
        steps = nil
        look = nil
        isExpandable = false
        textView.layer?.mask = nil
        isHovered = false
        onToggle = nil
        glyphView.reset()
        tapButton.setHoverTint(nil)
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        setPulsing(false, isCaption: false)
    }

    func setEnvironmentVisible(_ visible: Bool) {
        pulseController?.setEnvironmentVisible(visible)
        captionPulseController?.setEnvironmentVisible(visible)
    }

    private func setPulsing(_ pulsing: Bool, isCaption: Bool) {
        pulseController?.setRequested(pulsing && !isCaption)
        captionPulseController?.setRequested(pulsing && isCaption)
    }

    private func applyLayerColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            well.layer?.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.055 : 0.05).cgColor
        }
    }
}
