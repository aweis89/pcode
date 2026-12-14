import AppKit
import CoreText
import Foundation
import QuartzCore
import SwiftUI

@MainActor
protocol PCodeDiffReusableRowView: NSView {
    var rowKind: PCodeDiffRowKind { get }
    func prepareForReuse()
}

/// GPU-animated pulsing dot using CoreAnimation (zero SwiftUI view invalidations).
private final class PCodeDiffPulsingDotLayerView: NSView {
    private let haloLayer = CALayer()
    private let coreLayer = CALayer()
    private var pulseController: PCodeRepeatingAnimationController?
    private var currentColor: NSColor?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(haloLayer)
        layer?.addSublayer(coreLayer)
        pulseController = PCodeRepeatingAnimationController(
            layer: haloLayer,
            key: "pulse",
            activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 24, preferred: 20),
            inactiveFrameRate: nil,
            respectsReduceMotion: true,
            makeAnimation: { _ in
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 0.75
                scale.toValue = 1.35
                let opacity = CABasicAnimation(keyPath: "opacity")
                opacity.fromValue = 1.0
                opacity.toValue = 0.0
                let group = CAAnimationGroup()
                group.animations = [scale, opacity]
                group.duration = PCodeMotion.scaled(PCodeMotion.pulseDuration)
                group.repeatCount = .infinity
                group.isRemovedOnCompletion = false
                group.timingFunction = PCodeMotion.easeInOut
                return group
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        let controller = pulseController
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.detach()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pulseController?.attach(to: window)
    }

    override func layout() {
        super.layout()
        let cx = bounds.midX
        let cy = bounds.midY
        haloLayer.bounds = CGRect(x: 0, y: 0, width: 11, height: 11)
        haloLayer.position = CGPoint(x: cx, y: cy)
        haloLayer.cornerRadius = 5.5
        coreLayer.bounds = CGRect(x: 0, y: 0, width: 6, height: 6)
        coreLayer.position = CGPoint(x: cx, y: cy)
        coreLayer.cornerRadius = 3
    }

    func configure(color: NSColor, active: Bool) {
        isHidden = !active
        guard active else {
            pulseController?.setRequested(false)
            return
        }
        if currentColor != color {
            currentColor = color
            coreLayer.backgroundColor = color.cgColor
            haloLayer.backgroundColor = color.withAlphaComponent(0.35).cgColor
        }
        pulseController?.setRequested(true)
    }
}

/// Native AppKit file header row, reused both inline in the document and as the sticky pinned header.
final class PCodeDiffFileHeaderRowView: NSView, PCodeDiffReusableRowView {
    var rowKind: PCodeDiffRowKind { .fileHeader }
    override var isFlipped: Bool { true }

    private var diff: PCodeFileDiff?
    private var theme: PCodeDiffTheme?
    private var isCollapsed = false
    private var isFocused = false
    private var hasUnseenUpdate = false
    private var isCopied = false

    var onToggleCollapse: ((String, String) -> Void)?
    var onEditInFilesTab: ((PCodeFileDiff) -> Void)?
    var onOpenInEditor: ((PCodeFileDiff) -> Void)?
    var onCopyPath: ((String) -> Void)?

    private let dotView = PCodeDiffPulsingDotLayerView(frame: .zero)
    private let editButton = NSButton(frame: .zero)
    private let openButton = NSButton(frame: .zero)
    private let copyButton = NSButton(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(dotView)

        configureIconButton(editButton, symbol: "pencil.line", tooltip: "Open as source")
        editButton.target = self
        editButton.action = #selector(handleEditClick)
        addSubview(editButton)

        configureIconButton(openButton, symbol: "arrow.up.forward.square", tooltip: "Open in External Editor (⌘O)")
        openButton.target = self
        openButton.action = #selector(handleOpenClick)
        addSubview(openButton)

        configureIconButton(copyButton, symbol: "doc.on.doc", tooltip: "Copy path")
        copyButton.target = self
        copyButton.action = #selector(handleCopyClick)
        addSubview(copyButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configureIconButton(_ button: NSButton, symbol: String, tooltip: String) {
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        button.toolTip = tooltip
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        diff = nil
        onToggleCollapse = nil
        onEditInFilesTab = nil
        onOpenInEditor = nil
        onCopyPath = nil
        dotView.configure(color: .clear, active: false)
    }

    func configure(
        diff: PCodeFileDiff,
        isCollapsed: Bool,
        isFocused: Bool,
        hasUnseenUpdate: Bool,
        isCopied: Bool,
        theme: PCodeDiffTheme
    ) {
        self.diff = diff
        self.isCollapsed = isCollapsed
        self.isFocused = isFocused
        self.hasUnseenUpdate = hasUnseenUpdate
        self.isCopied = isCopied
        self.theme = theme

        editButton.contentTintColor = theme.secondaryForeground
        editButton.isHidden = onEditInFilesTab == nil
        openButton.contentTintColor = theme.secondaryForeground
        copyButton.image = NSImage(
            systemSymbolName: isCopied ? "checkmark" : "doc.on.doc",
            accessibilityDescription: "Copy path"
        )
        copyButton.contentTintColor = isCopied ? .systemGreen : theme.secondaryForeground

        if diff.isStreaming {
            dotView.configure(color: .systemGreen, active: true)
        } else if hasUnseenUpdate {
            dotView.configure(color: theme.accent, active: true)
        } else {
            dotView.configure(color: .clear, active: false)
        }

        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let w = bounds.width
        let btnSize: CGFloat = 20
        let copyX = max(0, w - 10 - btnSize)
        let openX = max(0, copyX - 4 - btnSize)
        let editX = max(0, openX - 4 - btnSize)
        copyButton.frame = CGRect(x: copyX, y: (h - btnSize) * 0.5, width: btnSize, height: btnSize)
        openButton.frame = CGRect(x: openX, y: (h - btnSize) * 0.5, width: btnSize, height: btnSize)
        editButton.frame = CGRect(x: editX, y: (h - btnSize) * 0.5, width: btnSize, height: btnSize)

        let leftmostButtonX = editButton.isHidden ? openX : editX
        if !dotView.isHidden, let diff, let theme {
            let dotX = computeDotOriginX(diff: diff, theme: theme, openButtonMinX: leftmostButtonX)
            dotView.frame = CGRect(x: dotX, y: (h - 12) * 0.5, width: 12, height: 12)
        }
    }

    private func computeDotOriginX(diff: PCodeFileDiff, theme: PCodeDiffTheme, openButtonMinX: CGFloat) -> CGFloat {
        let statFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        var rightCursor = openButtonMinX - 6
        if diff.removed > 0 {
            rightCursor -= ("-\(diff.removed)" as NSString).size(withAttributes: [.font: statFont]).width + 5
        }
        if diff.added > 0 {
            rightCursor -= ("+\(diff.added)" as NSString).size(withAttributes: [.font: statFont]).width + 8
        }
        let maxTextX = max(47, rightCursor - 16)
        var x: CGFloat = 47 // 10 margin + 16 chevron + 21 badge
        let baseW = min((diff.basename as NSString).size(withAttributes: [.font: theme.headerTitleFont]).width + 1, max(0, maxTextX - x))
        x += baseW + 6
        if !diff.parentDirectory.isEmpty && x < maxTextX - 16 {
            let dirW = min((diff.parentDirectory as NSString).size(withAttributes: [.font: theme.headerPathFont]).width + 1, max(0, maxTextX - x))
            x += dirW + 4
        }
        return min(x, max(47, rightCursor - 12))
    }

    private var pressedFileID: String?

    override func pressureChange(with event: NSEvent) {
        if event.stage == 2 && pressedFileID != nil { quickLook(with: event) }
        else { super.pressureChange(with: event) }
    }

    override func quickLook(with event: NSEvent) {
        guard let diff, let path = diff.absolutePath ?? (diff.path.hasPrefix("/") ? diff.path : nil),
              PCodeWorkspacePreview.quickLook(URL(fileURLWithPath: path), from: self)
        else { return super.quickLook(with: event) }
        pressedFileID = nil
    }

    override func mouseDown(with event: NSEvent) {
        pressedFileID = nil
        guard let diff else { return }
        let pt = convert(event.locationInWindow, from: nil)
        // Ignore clicks on the trailing action buttons.
        let actionMinX = editButton.isHidden ? openButton.frame.minX : editButton.frame.minX
        if pt.x >= actionMinX - 4 { return }
        pressedFileID = diff.id
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedFileID = nil }
        guard let diff, pressedFileID == diff.id,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggleCollapse?(diff.id, diff.path)
    }

    @objc private func handleEditClick() {
        guard let diff else { return }
        onEditInFilesTab?(diff)
    }

    @objc private func handleOpenClick() {
        guard let diff else { return }
        onOpenInEditor?(diff)
    }

    @objc private func handleCopyClick() {
        guard let diff else { return }
        onCopyPath?(diff.path)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let diff, let theme, let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Opaque base background so sticky header cleanly covers scrolling content beneath it.
        ctx.setFillColor(theme.headerBaseFill.cgColor)
        ctx.fill(bounds)

        if isFocused {
            ctx.setFillColor(theme.headerFocusedTint.cgColor)
            ctx.fill(bounds)
        } else if diff.isStreaming {
            ctx.setFillColor(theme.headerStreamingTint.cgColor)
            ctx.fill(bounds)
        }

        // Top & bottom hairlines
        ctx.setFillColor(theme.dividerColor.withAlphaComponent(0.6).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: 1))
        ctx.setFillColor(theme.dividerColor.cgColor)
        ctx.fill(CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1))

        let midY = bounds.height * 0.5
        var x: CGFloat = 10

        // Collapse chevron
        let chevronName = isCollapsed ? "chevron.right" : "chevron.down"
        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            .applying(.init(paletteColors: [theme.secondaryForeground]))
        if let img = NSImage(systemSymbolName: chevronName, accessibilityDescription: nil)?
            .withSymbolConfiguration(chevronConfig)
        {
            let sz = img.size
            img.draw(in: CGRect(x: x, y: midY - sz.height * 0.5, width: min(10, sz.width), height: sz.height))
        }
        x += 16

        // Change-kind badge (A/M/D/R)
        let badgeColor: NSColor
        switch diff.kind {
        case .added: badgeColor = .systemGreen
        case .modified: badgeColor = .systemOrange
        case .deleted: badgeColor = .systemRed
        case .renamed: badgeColor = .systemPurple
        }
        let badgeRect = CGRect(x: x, y: midY - 7.5, width: 15, height: 15)
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
        ctx.setFillColor(badgeColor.withAlphaComponent(theme.isDark ? 0.22 : 0.15).cgColor)
        ctx.addPath(badgePath)
        ctx.fillPath()

        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .bold),
            .foregroundColor: badgeColor,
        ]
        let badgeStr = diff.kind.badge as NSString
        let badgeSz = badgeStr.size(withAttributes: badgeAttrs)
        badgeStr.draw(
            at: CGPoint(x: badgeRect.midX - badgeSz.width * 0.5, y: badgeRect.midY - badgeSz.height * 0.5),
            withAttributes: badgeAttrs
        )
        x += 21

        // Compute right-hand stats area so title/path truncate cleanly before stats + buttons.
        let statFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        var rightCursor = (editButton.isHidden ? openButton.frame.minX : editButton.frame.minX) - 6

        if diff.removed > 0 {
            let remStr = "-\(diff.removed)" as NSString
            let remAttrs: [NSAttributedString.Key: Any] = [.font: statFont, .foregroundColor: theme.deletedMarkerColor]
            let sz = remStr.size(withAttributes: remAttrs)
            rightCursor -= sz.width
            remStr.draw(at: CGPoint(x: rightCursor, y: midY - sz.height * 0.5), withAttributes: remAttrs)
            rightCursor -= 5
        }
        if diff.added > 0 {
            let addStr = "+\(diff.added)" as NSString
            let addAttrs: [NSAttributedString.Key: Any] = [.font: statFont, .foregroundColor: theme.addedMarkerColor]
            let sz = addStr.size(withAttributes: addAttrs)
            rightCursor -= sz.width
            addStr.draw(at: CGPoint(x: rightCursor, y: midY - sz.height * 0.5), withAttributes: addAttrs)
            rightCursor -= 8
        }

        let dotReserve: CGFloat = (!dotView.isHidden) ? 16 : 0
        let maxTextX = max(x, rightCursor - dotReserve)

        // Basename
        let baseParagraph = NSMutableParagraphStyle()
        baseParagraph.lineBreakMode = .byTruncatingMiddle
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: theme.headerTitleFont,
            .foregroundColor: theme.foreground,
            .paragraphStyle: baseParagraph,
        ]
        let baseNS = diff.basename as NSString
        let baseIdeal = baseNS.size(withAttributes: baseAttrs)
        let baseWidth = min(baseIdeal.width + 1, max(0, maxTextX - x))
        if baseWidth > 0 {
            baseNS.draw(
                in: CGRect(x: x, y: midY - baseIdeal.height * 0.5, width: baseWidth, height: baseIdeal.height),
                withAttributes: baseAttrs
            )
            x += baseWidth + 6
        }

        // Parent directory
        if !diff.parentDirectory.isEmpty && x < maxTextX - 16 {
            let dirParagraph = NSMutableParagraphStyle()
            dirParagraph.lineBreakMode = .byTruncatingHead
            let dirAttrs: [NSAttributedString.Key: Any] = [
                .font: theme.headerPathFont,
                .foregroundColor: theme.secondaryForeground,
                .paragraphStyle: dirParagraph,
            ]
            let dirNS = diff.parentDirectory as NSString
            let dirIdeal = dirNS.size(withAttributes: dirAttrs)
            let dirWidth = min(dirIdeal.width + 1, max(0, maxTextX - x))
            if dirWidth > 0 {
                dirNS.draw(
                    in: CGRect(x: x, y: midY - dirIdeal.height * 0.5, width: dirWidth, height: dirIdeal.height),
                    withAttributes: dirAttrs
                )
                x += dirWidth + 4
            }
        }
    }
}

/// Native AppKit hunk header bar (`@@ -10,4 +10,5 @@ ...`).
final class PCodeDiffHunkHeaderRowView: NSView, PCodeDiffReusableRowView {
    var rowKind: PCodeDiffRowKind { .hunkHeader }
    override var isFlipped: Bool { true }

    private var headerText = ""
    private var theme: PCodeDiffTheme?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        headerText = ""
    }

    func configure(header: String, theme: PCodeDiffTheme) {
        self.headerText = header
        self.theme = theme
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let theme, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(theme.hunkHeaderFill.cgColor)
        ctx.fill(bounds)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: theme.hunkHeaderFont,
            .foregroundColor: theme.hunkHeaderTextColor,
            .paragraphStyle: paragraph,
        ]
        let ns = headerText as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(
            in: CGRect(x: 10, y: (bounds.height - sz.height) * 0.5, width: max(0, bounds.width - 20), height: sz.height),
            withAttributes: attrs
        )
    }
}

/// Native AppKit clickable expandable context gap bar.
final class PCodeDiffExpandGapRowView: NSView, PCodeDiffReusableRowView {
    var rowKind: PCodeDiffRowKind { .expandGap }
    override var isFlipped: Bool { true }

    private var payload: PCodeDiffExpandGapPayload?
    private var theme: PCodeDiffTheme?
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    var onExpand: ((PCodeDiffExpandGapPayload) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        payload = nil
        onExpand = nil
        isHovered = false
    }

    func configure(payload: PCodeDiffExpandGapPayload, theme: PCodeDiffTheme) {
        self.payload = payload
        self.theme = theme
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let payload else { return }
        onExpand?(payload)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let payload, let theme, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor((isHovered ? theme.expandBarHoverFill : theme.expandBarFill).cgColor)
        ctx.fill(bounds)

        let midY = bounds.height * 0.5
        var x: CGFloat = 12
        let symbol = payload.fromBottom ? "arrow.up.to.line" : "chevron.up.chevron.down"
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            .applying(.init(paletteColors: [theme.secondaryForeground]))
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        {
            let sz = img.size
            img.draw(in: CGRect(x: x, y: midY - sz.height * 0.5, width: sz.width, height: sz.height))
            x += sz.width + 6
        }

        let label = payload.hiddenCount > payload.step
            ? "Show \(payload.step) more lines (\(payload.hiddenCount) hidden)"
            : "Show \(payload.hiddenCount) hidden lines"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: theme.secondaryForeground,
        ]
        let ns = label as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: CGPoint(x: x, y: midY - sz.height * 0.5), withAttributes: attrs)
    }
}

/// Native AppKit notice row (binary / renamed / empty / truncated).
final class PCodeDiffNoticeRowView: NSView, PCodeDiffReusableRowView {
    var rowKind: PCodeDiffRowKind { .notice }
    override var isFlipped: Bool { true }

    private var symbolName: String?
    private var message = ""
    private var theme: PCodeDiffTheme?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        symbolName = nil
        message = ""
    }

    func configure(symbolName: String?, message: String, theme: PCodeDiffTheme) {
        self.symbolName = symbolName
        self.message = message
        self.theme = theme
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let theme else { return }
        let midY = bounds.height * 0.5
        var x: CGFloat = 14
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            .applying(.init(paletteColors: [theme.secondaryForeground]))
        if let symbolName,
           let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        {
            let sz = img.size
            img.draw(in: CGRect(x: x, y: midY - sz.height * 0.5, width: sz.width, height: sz.height))
            x += sz.width + 6
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: theme.noticeFont,
            .foregroundColor: theme.secondaryForeground,
        ]
        let ns = message as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: CGPoint(x: x, y: midY - sz.height * 0.5), withAttributes: attrs)
    }
}

/// Lightweight spacer row between files.
final class PCodeDiffSpacerRowView: NSView, PCodeDiffReusableRowView {
    var rowKind: PCodeDiffRowKind { .spacer }
    override func prepareForReuse() {
        super.prepareForReuse()
    }
}

// MARK: - CoreText Diff Line Drawing Helper

@MainActor
private func drawCoreTextDiffLine(
    in ctx: CGContext,
    ctLines: [CTLine],
    intralineSpans: [PCodeIntralineSpan],
    lineKind: PCodeDiffLine.Kind,
    codeRect: CGRect,
    horizontalOffset: CGFloat,
    theme: PCodeDiffTheme
) {
    ctx.saveGState()
    ctx.clip(to: codeRect)

    // Compute baseline inside flipped coordinate system.
    let ascender = theme.codeFont.ascender
    let descender = theme.codeFont.descender // negative
    let textHeight = ascender - descender
    let segmentHeight = theme.lineRowHeight
    let originX = codeRect.minX - horizontalOffset
    let drawIntraline = !intralineSpans.isEmpty && (lineKind == .added || lineKind == .deleted)
    let intralineTint = (lineKind == .added) ? theme.addedIntralineFill : theme.deletedIntralineFill

    for (segmentIndex, ctLine) in ctLines.enumerated() {
        let segmentY = codeRect.minY + CGFloat(segmentIndex) * segmentHeight
        let baselineY = segmentY + (segmentHeight - textHeight) * 0.5 + ascender

        // Draw intraline word-diff highlight rects behind glyphs (CoreText ignores NSAttributedString .backgroundColor).
        if drawIntraline {
            let segRange = CTLineGetStringRange(ctLine)
            let segStart = segRange.location
            let segEnd = segRange.location + segRange.length
            ctx.setFillColor(intralineTint.cgColor)
            for span in intralineSpans where span.emphasized {
                let start = max(segStart, span.range.lowerBound)
                let end = min(segEnd, span.range.upperBound)
                guard end > start else { continue }
                let x1 = CTLineGetOffsetForStringIndex(ctLine, start, nil)
                let x2 = CTLineGetOffsetForStringIndex(ctLine, end, nil)
                let rect = CGRect(
                    x: originX + x1,
                    y: segmentY + 1,
                    width: max(2, x2 - x1),
                    height: max(0, segmentHeight - 2)
                )
                ctx.fill(rect)
            }
        }

        // CoreText expects an unflipped Y-up text matrix; flip locally around baselineY.
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: originX, y: baselineY)
        CTLineDraw(ctLine, ctx)
    }

    ctx.restoreGState()
}

/// Native AppKit unified diff line row rendered via CoreGraphics + cached CoreText `CTLine`.
final class PCodeDiffUnifiedLineRowView: NSView, PCodeDiffReusableRowView {
    var rowKind: PCodeDiffRowKind { .unifiedLine }
    override var isFlipped: Bool { true }

    private var payload: PCodeDiffUnifiedLinePayload?
    private var theme: PCodeDiffTheme?
    private var isSelected = false
    private var horizontalOffset: CGFloat = 0
    private var wrapCodeWidth: CGFloat?
    private weak var syntaxStore: PCodeDiffSyntaxStore?
    private weak var lineCache: PCodeDiffCTLineCache?
    var onLineClick: ((PCodeDiffLine, String, NSEvent.ModifierFlags) -> Void)?
    var onMeasuredWidth: ((CGFloat) -> Void)?

    var currentHunkKey: String? { payload?.syntaxContext.hunkKey }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        payload = nil
        onLineClick = nil
        onMeasuredWidth = nil
        isSelected = false
        horizontalOffset = 0
        wrapCodeWidth = nil
    }

    func configure(
        payload: PCodeDiffUnifiedLinePayload,
        isSelected: Bool,
        horizontalOffset: CGFloat,
        wrapCodeWidth: CGFloat?,
        theme: PCodeDiffTheme,
        syntaxStore: PCodeDiffSyntaxStore,
        lineCache: PCodeDiffCTLineCache
    ) {
        self.payload = payload
        self.isSelected = isSelected
        self.horizontalOffset = horizontalOffset
        self.wrapCodeWidth = wrapCodeWidth
        self.theme = theme
        self.syntaxStore = syntaxStore
        self.lineCache = lineCache
        needsDisplay = true
    }

    func updateHorizontalOffset(_ offset: CGFloat) {
        guard abs(horizontalOffset - offset) > 0.25 else { return }
        horizontalOffset = offset
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let payload else { return }
        onLineClick?(payload.line, payload.filePath, event.modifierFlags)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let payload, let theme, let syntaxStore, let lineCache,
              let ctx = NSGraphicsContext.current?.cgContext
        else { return }

        let line = payload.line

        // Row background fill
        if isSelected {
            ctx.setFillColor(theme.selectedRowFill.cgColor)
            ctx.fill(bounds)
        } else {
            switch line.kind {
            case .added:
                ctx.setFillColor(theme.addedRowFill.cgColor)
                ctx.fill(bounds)
            case .deleted:
                ctx.setFillColor(theme.deletedRowFill.cgColor)
                ctx.fill(bounds)
            case .meta:
                ctx.setFillColor(theme.metaRowFill.cgColor)
                ctx.fill(bounds)
            case .context:
                break
            }
        }

        // Left selection accent bar
        if isSelected {
            ctx.setFillColor(theme.accent.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 2.5, height: bounds.height))
        }

        // Pinned single-column line-number gutter (aligned to the first visual line when wrapped).
        // Uses newLineNumber when present, falling back to oldLineNumber (slightly softer) for deletions.
        let midY = theme.lineRowHeight * 0.5
        if let displayNum = line.referenceLineNumber {
            let isOldOnly = (line.newLineNumber == nil)
            let gutterAttrs: [NSAttributedString.Key: Any] = [
                .font: theme.gutterFont,
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(isOldOnly ? 0.50 : 0.75),
            ]
            let s = String(displayNum) as NSString
            let sz = s.size(withAttributes: gutterAttrs)
            s.draw(
                at: CGPoint(x: theme.unifiedNumWidth - 3.5 - sz.width, y: midY - sz.height * 0.5),
                withAttributes: gutterAttrs
            )
        }

        // Sign marker (+ / - / space / ·)
        let (marker, markerColor): (String, NSColor) = {
            switch line.kind {
            case .added: return ("+", theme.addedMarkerColor)
            case .deleted: return ("-", theme.deletedMarkerColor)
            case .context: return (" ", theme.mutedMarkerColor)
            case .meta: return ("·", theme.mutedMarkerColor)
            }
        }()
        if marker != " " {
            let markerAttrs: [NSAttributedString.Key: Any] = [
                .font: theme.gutterFont,
                .foregroundColor: markerColor,
            ]
            let s = marker as NSString
            let sz = s.size(withAttributes: markerAttrs)
            let mx = theme.unifiedNumWidth + (theme.unifiedMarkerWidth - sz.width) * 0.5
            s.draw(at: CGPoint(x: mx, y: midY - sz.height * 0.5), withAttributes: markerAttrs)
        }

        // Syntax-highlighted CoreText line (clipped to code region, horizontally scrolled)
        let syn = payload.syntaxContext
        let perLineTokens = syntaxStore.lineTokens(
            forPrecomputedKey: syn.hunkKey,
            joinedCode: syn.joinedCode,
            lineCount: syn.lineCount,
            normalizedLanguage: syn.normalizedLanguage
        )
        let tokens = perLineTokens.flatMap { payload.lineIndex < $0.count ? $0[payload.lineIndex] : nil }
        let entry = lineCache.ctLine(
            text: line.text,
            tokens: tokens,
            lineKind: line.kind,
            hunkKeyHash: syn.hunkKeyHash,
            lineIndex: payload.lineIndex,
            theme: theme,
            wrapWidth: wrapCodeWidth
        )
        if wrapCodeWidth == nil {
            onMeasuredWidth?(entry.width + 24)
        }
        let codeRect = CGRect(
            x: theme.unifiedGutterWidth,
            y: 0,
            width: max(0, bounds.width - theme.unifiedGutterWidth),
            height: bounds.height
        )
        drawCoreTextDiffLine(
            in: ctx,
            ctLines: entry.ctLines,
            intralineSpans: line.intralineSpans,
            lineKind: line.kind,
            codeRect: codeRect,
            horizontalOffset: wrapCodeWidth == nil ? horizontalOffset : 0,
            theme: theme
        )
    }
}

/// Native AppKit side-by-side diff row rendered via CoreGraphics + cached CoreText `CTLine`.
final class PCodeDiffSideBySideRowView: NSView, PCodeDiffReusableRowView {
    var rowKind: PCodeDiffRowKind { .sideBySideRow }
    override var isFlipped: Bool { true }

    private var payload: PCodeDiffSideBySidePayload?
    private var theme: PCodeDiffTheme?
    private var leftSelected = false
    private var rightSelected = false
    private var leftHorizontalOffset: CGFloat = 0
    private var rightHorizontalOffset: CGFloat = 0
    private var wrapCodeWidth: CGFloat?
    private weak var syntaxStore: PCodeDiffSyntaxStore?
    private weak var lineCache: PCodeDiffCTLineCache?
    var onLineClick: ((PCodeDiffLine, String, NSEvent.ModifierFlags) -> Void)?
    var onMeasuredSideWidths: ((CGFloat, CGFloat) -> Void)?

    var currentHunkKey: String? { payload?.syntaxContext.hunkKey }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        payload = nil
        onLineClick = nil
        onMeasuredSideWidths = nil
        leftSelected = false
        rightSelected = false
        leftHorizontalOffset = 0
        rightHorizontalOffset = 0
        wrapCodeWidth = nil
    }

    func configure(
        payload: PCodeDiffSideBySidePayload,
        leftSelected: Bool,
        rightSelected: Bool,
        leftHorizontalOffset: CGFloat,
        rightHorizontalOffset: CGFloat,
        wrapCodeWidth: CGFloat?,
        theme: PCodeDiffTheme,
        syntaxStore: PCodeDiffSyntaxStore,
        lineCache: PCodeDiffCTLineCache
    ) {
        self.payload = payload
        self.leftSelected = leftSelected
        self.rightSelected = rightSelected
        self.leftHorizontalOffset = leftHorizontalOffset
        self.rightHorizontalOffset = rightHorizontalOffset
        self.wrapCodeWidth = wrapCodeWidth
        self.theme = theme
        self.syntaxStore = syntaxStore
        self.lineCache = lineCache
        needsDisplay = true
    }

    func updateHorizontalOffsets(left: CGFloat, right: CGFloat) {
        guard abs(leftHorizontalOffset - left) > 0.25 || abs(rightHorizontalOffset - right) > 0.25 else { return }
        leftHorizontalOffset = left
        rightHorizontalOffset = right
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let payload else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let halfW = floor((bounds.width - 1) * 0.5)
        if pt.x <= halfW {
            if let left = payload.row.left {
                onLineClick?(left, payload.filePath, event.modifierFlags)
            }
        } else {
            if let right = payload.row.right {
                onLineClick?(right, payload.filePath, event.modifierFlags)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let payload, let theme, let syntaxStore, let lineCache,
              let ctx = NSGraphicsContext.current?.cgContext
        else { return }

        let halfW = floor((bounds.width - 1) * 0.5)
        let leftRect = CGRect(x: 0, y: 0, width: halfW, height: bounds.height)
        let rightRect = CGRect(x: halfW + 1, y: 0, width: max(0, bounds.width - halfW - 1), height: bounds.height)

        let syn = payload.syntaxContext
        let perLineTokens = syntaxStore.lineTokens(
            forPrecomputedKey: syn.hunkKey,
            joinedCode: syn.joinedCode,
            lineCount: syn.lineCount,
            normalizedLanguage: syn.normalizedLanguage
        )

        if payload.row.isMeta {
            ctx.setFillColor(theme.metaRowFill.cgColor)
            ctx.fill(bounds)
            if let meta = payload.row.left {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: theme.gutterFont,
                    .foregroundColor: theme.secondaryForeground,
                ]
                let ns = meta.text as NSString
                let sz = ns.size(withAttributes: attrs)
                ns.draw(
                    at: CGPoint(x: 10, y: (bounds.height - sz.height) * 0.5),
                    withAttributes: attrs
                )
            }
        } else {
            let leftW = drawHalf(
                ctx: ctx,
                rect: leftRect,
                line: payload.row.left,
                lineNumber: payload.row.left?.oldLineNumber,
                lineIndex: payload.leftLineIndex,
                isSelected: leftSelected,
                horizontalOffset: leftHorizontalOffset,
                perLineTokens: perLineTokens,
                hunkKeyHash: syn.hunkKeyHash,
                theme: theme,
                lineCache: lineCache
            )
            let rightW = drawHalf(
                ctx: ctx,
                rect: rightRect,
                line: payload.row.right,
                lineNumber: payload.row.right?.newLineNumber,
                lineIndex: payload.rightLineIndex,
                isSelected: rightSelected,
                horizontalOffset: rightHorizontalOffset,
                perLineTokens: perLineTokens,
                hunkKeyHash: syn.hunkKeyHash,
                theme: theme,
                lineCache: lineCache
            )
            if wrapCodeWidth == nil {
                onMeasuredSideWidths?(leftW + 20, rightW + 20)
            }
        }

        // Center divider
        ctx.setFillColor(theme.dividerColor.cgColor)
        ctx.fill(CGRect(x: halfW, y: 0, width: 1, height: bounds.height))
    }

    @discardableResult
    private func drawHalf(
        ctx: CGContext,
        rect: CGRect,
        line: PCodeDiffLine?,
        lineNumber: Int?,
        lineIndex: Int?,
        isSelected: Bool,
        horizontalOffset: CGFloat,
        perLineTokens: [[PCodeSyntaxToken]]?,
        hunkKeyHash: Int,
        theme: PCodeDiffTheme,
        lineCache: PCodeDiffCTLineCache
    ) -> CGFloat {
        guard let line else {
            ctx.setFillColor(theme.fillerCellFill.cgColor)
            ctx.fill(rect)
            return 0
        }

        if isSelected {
            ctx.setFillColor(theme.selectedRowFill.cgColor)
            ctx.fill(rect)
            ctx.setFillColor(theme.accent.cgColor)
            ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: 2.5, height: rect.height))
        } else {
            switch line.kind {
            case .added:
                ctx.setFillColor(theme.addedRowFill.cgColor)
                ctx.fill(rect)
            case .deleted:
                ctx.setFillColor(theme.deletedRowFill.cgColor)
                ctx.fill(rect)
            case .meta:
                ctx.setFillColor(theme.metaRowFill.cgColor)
                ctx.fill(rect)
            case .context:
                break
            }
        }

        let midY = rect.minY + theme.lineRowHeight * 0.5
        if let num = lineNumber {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: theme.gutterFont,
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.75),
            ]
            let s = String(num) as NSString
            let sz = s.size(withAttributes: attrs)
            s.draw(
                at: CGPoint(x: rect.minX + theme.sideBySideNumWidth - 3.5 - sz.width, y: midY - sz.height * 0.5),
                withAttributes: attrs
            )
        }

        let (marker, markerColor): (String, NSColor) = {
            switch line.kind {
            case .added: return ("+", theme.addedMarkerColor)
            case .deleted: return ("-", theme.deletedMarkerColor)
            case .context: return (" ", theme.mutedMarkerColor)
            case .meta: return ("·", theme.mutedMarkerColor)
            }
        }()
        if marker != " " {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: theme.gutterFont,
                .foregroundColor: markerColor,
            ]
            let s = marker as NSString
            let sz = s.size(withAttributes: attrs)
            s.draw(
                at: CGPoint(x: rect.minX + theme.sideBySideNumWidth + (theme.sideBySideMarkerWidth - sz.width) * 0.5, y: midY - sz.height * 0.5),
                withAttributes: attrs
            )
        }

        let tokens: [PCodeSyntaxToken]? = {
            guard let lineIndex, let perLineTokens, lineIndex < perLineTokens.count else { return nil }
            return perLineTokens[lineIndex]
        }()
        let entry = lineCache.ctLine(
            text: line.text,
            tokens: tokens,
            lineKind: line.kind,
            hunkKeyHash: hunkKeyHash,
            lineIndex: lineIndex ?? 0,
            theme: theme,
            wrapWidth: wrapCodeWidth
        )
        let codeRect = CGRect(
            x: rect.minX + theme.sideBySideHalfGutterWidth,
            y: rect.minY,
            width: max(0, rect.width - theme.sideBySideHalfGutterWidth),
            height: rect.height
        )
        drawCoreTextDiffLine(
            in: ctx,
            ctLines: entry.ctLines,
            intralineSpans: line.intralineSpans,
            lineKind: line.kind,
            codeRect: codeRect,
            horizontalOffset: wrapCodeWidth == nil ? horizontalOffset : 0,
            theme: theme
        )
        return entry.width
    }
}

// MARK: - Virtualized Document View
