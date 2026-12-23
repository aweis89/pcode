import AppKit
import CoreText
import Foundation
import QuartzCore
import SwiftUI

// MARK: - Weak CADisplayLink Proxy

private final class PCodeDiffDisplayLinkProxy: NSObject {
    weak var target: PCodeDiffDocumentView?
    init(target: PCodeDiffDocumentView) { self.target = target }
    @objc func tick(_ sender: CADisplayLink) {
        MainActor.assumeIsolated {
            target?.handleDisplayLinkTick(sender)
        }
    }
}

// MARK: - Virtualized Document View

/// Native AppKit virtualized diff document view with responsive scrolling (`prepareContent(in:)`),
/// view pooling, targeted syntax-highlight redraws, and 120Hz `CADisplayLink` follow glide.
@MainActor
final class PCodeDiffDocumentView: NSView, PCodeVirtualizedDocumentView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    private(set) var snapshot: PCodeDiffLayoutSnapshot = .empty
    private var theme: PCodeDiffTheme
    private let syntaxStore: PCodeDiffSyntaxStore
    private let lineCache = PCodeDiffCTLineCache()

    private var mountedViews: [Int: PCodeDiffReusableRowView] = [:]
    private var reusePools: [PCodeDiffRowKind: [PCodeDiffReusableRowView]] = [:]

    private var currentLayout: PCodeDiffLayout = .unified
    private var currentSelection: PCodeDiffSelection?
    private var wrapLines: Bool { snapshot.wrapCodeWidth != nil }

    // Horizontal scroll offsets (in points, >= 0) and dynamically measured max code widths
    private(set) var unifiedHorizontalOffset: CGFloat = 0
    private(set) var leftHorizontalOffset: CGFloat = 0
    private(set) var rightHorizontalOffset: CGFloat = 0
    private var measuredUnifiedCodeWidth: CGFloat = 0
    private var measuredLeftCodeWidth: CGFloat = 0
    private var measuredRightCodeWidth: CGFloat = 0

    // 120Hz smooth follow-agent glide (reusing PCodeSmoothScrollGlide from transcript)
    static func makeStreamingGlide() -> PCodeSmoothScrollGlide {
        PCodeSmoothScrollGlide()
    }

    /// Snappy catch-up glide used when the user explicitly clicks Follow from scrolled-up content,
    /// zipping to the bottom quickly before settling back into normal streaming conveyor speed.
    static func makeCatchUpGlide() -> PCodeSmoothScrollGlide {
        PCodeSmoothScrollGlide(
            minSpeed: 900.0,
            maxSpeed: 8500.0,
            catchUpSeconds: 0.2,
            maxOffset: 100_000.0,
            landingDeceleration: 12_000.0
        )
    }

    private var smoothGlide = PCodeDiffDocumentView.makeStreamingGlide()
    private var isCatchUpGlide = false
    private var displayLink: CADisplayLink?
    private var lastDisplayTick: CFTimeInterval = 0
    private var programmaticScrollDepth = 0
    private var scrollAnimationGeneration = 0
    private var isAnimatingScrollToFile = false
    private var isFollowPinnedToBottom = false
    private var lastDocumentHeight: CGFloat = 0

    // Callbacks wired by Coordinator
    var onToggleCollapse: ((String, String) -> Void)?
    var onEditInFilesTab: ((PCodeFileDiff) -> Void)?
    var onOpenInEditor: ((PCodeFileDiff) -> Void)?
    var onCopyPath: ((String) -> Void)?
    var onExpandGap: ((PCodeDiffExpandGapPayload) -> Void)?
    var onLineClick: ((PCodeDiffLine, String, NSEvent.ModifierFlags) -> Void)?
    var onPrevFile: (() -> Void)?
    var onNextFile: (() -> Void)?
    var onEscape: (() -> Bool)?
    var onReferenceSelection: (() -> Bool)?
    var onOpenFocusedInEditor: (() -> Bool)?
    var onUserScrolledAwayFromBottom: (() -> Void)?
    var onToggleWrap: (() -> Void)?

    init(theme: PCodeDiffTheme, syntaxStore: PCodeDiffSyntaxStore) {
        self.theme = theme
        self.syntaxStore = syntaxStore
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        displayLink?.invalidate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if smoothGlide.isActive {
            ensureDisplayLinkRunning()
        }
    }

    /// Responsive-scrolling hook: AppKit passes the visible rect plus its own overscan band.
    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        mountViews(in: pcodeEffectivePrepareRect(for: rect))
    }

    func reconcileVirtualizedViewport() {
        mountViews(in: viewportRect)
        (enclosingScrollView as? PCodeDiffScrollView)?.updateStickyHeader()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    private func withProgrammaticScroll(_ body: () -> Void) {
        programmaticScrollDepth += 1
        defer { programmaticScrollDepth = max(0, programmaticScrollDepth - 1) }
        body()
    }

    private var effectiveMaxUnifiedCodeWidth: CGFloat {
        max(snapshot.maxUnifiedCodeWidth, measuredUnifiedCodeWidth)
    }

    private var effectiveMaxLeftCodeWidth: CGFloat {
        max(snapshot.maxLeftCodeWidth, measuredLeftCodeWidth)
    }

    private var effectiveMaxRightCodeWidth: CGFloat {
        max(snapshot.maxRightCodeWidth, measuredRightCodeWidth)
    }

    // MARK: - Snapshot & Theme Application

    func apply(
        snapshot newSnapshot: PCodeDiffLayoutSnapshot,
        layout: PCodeDiffLayout,
        selection: PCodeDiffSelection?,
        theme newTheme: PCodeDiffTheme,
        followBottom: Bool,
        allowSmoothGlide: Bool
    ) {
        let themeChanged = (newTheme != theme)
        let layoutChanged = (layout != currentLayout)
        let wrapChanged = ((newSnapshot.wrapCodeWidth != nil) != (snapshot.wrapCodeWidth != nil))
        let wrapWidthChanged = (newSnapshot.wrapCodeWidth != snapshot.wrapCodeWidth)
        if themeChanged || wrapWidthChanged {
            theme = newTheme
            lineCache.clear()
        }
        if layoutChanged || wrapChanged || wrapWidthChanged {
            currentLayout = layout
            unifiedHorizontalOffset = 0
            leftHorizontalOffset = 0
            rightHorizontalOffset = 0
        }
        let effectiveAllowSmoothGlide = allowSmoothGlide && !layoutChanged && !wrapChanged && !wrapWidthChanged
        currentSelection = selection

        let oldHeight = lastDocumentHeight
        let previousClipY = enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let wasNearBottom: Bool = {
            guard let sv = enclosingScrollView else { return true }
            let viewportH = sv.contentView.bounds.height
            let maxOriginY = max(0, oldHeight - viewportH)
            return previousClipY + smoothGlide.remainingOffset >= maxOriginY - 24
        }()
        // What the viewport shows now, so a following glide keeps it in place when a section
        // above it changes height (a parallel edit's preview growing, or a preview swapped
        // for its finished diff) instead of measuring from the bottom and pushing it down.
        let viewportAnchor = followBottom ? snapshot.contentAnchor(atY: previousClipY) : nil
        // Wrapping (or a new wrap width) keeps every row and changes only heights: keep the
        // row at the top of the viewport there, so line references stay where the reader is.
        let rowAnchor = (wrapChanged || wrapWidthChanged) && !layoutChanged
            ? snapshot.rowAnchor(atY: previousClipY) : nil
        var keptBottom = false

        snapshot = newSnapshot
        measuredUnifiedCodeWidth = 0
        measuredLeftCodeWidth = 0
        measuredRightCodeWidth = 0

        let viewportW = max(1, enclosingScrollView?.contentSize.width ?? bounds.width)
        let viewportH = enclosingScrollView?.contentView.bounds.height ?? 0
        let targetDocHeight = max(newSnapshot.totalHeight, viewportH)
        lastDocumentHeight = targetDocHeight

        withProgrammaticScroll {
            frame = CGRect(x: 0, y: 0, width: viewportW, height: targetDocHeight)
        }
        // Clamp horizontal offsets *after* resizing frame to the new viewport width.
        clampHorizontalOffsets()

        if followBottom, let scrollView = enclosingScrollView {
            let maxOriginY = max(0, targetDocHeight - scrollView.contentView.bounds.height)
            let growth = targetDocHeight - oldHeight
            // Distance left to glide once the viewport stays on the content it showed; without
            // an anchor, assume the growth landed below the viewport.
            let anchoredRemaining = viewportAnchor
                .flatMap { newSnapshot.y(of: $0) }
                .map { max(0, maxOriginY - $0) }
            let glideDelta = anchoredRemaining.map { $0 - smoothGlide.remainingOffset } ?? growth
            if effectiveAllowSmoothGlide && window != nil && wasNearBottom && (glideDelta > 0.5 || smoothGlide.isActive) {
                isFollowPinnedToBottom = true
                keptBottom = true
                if glideDelta > 0.5 {
                    smoothGlide.addOffset(glideDelta)
                } else if glideDelta < -0.5 {
                    smoothGlide.absorbShrink(-glideDelta)
                }
                let scale = window?.backingScaleFactor ?? 2.0
                let rawY = round((maxOriginY - smoothGlide.remainingOffset) * scale) / scale
                setClipOriginY(max(0, min(maxOriginY, rawY)), in: scrollView)
                if smoothGlide.isActive {
                    ensureDisplayLinkRunning()
                }
            } else if wasNearBottom || oldHeight == 0 {
                smoothGlide.reset()
                stopDisplayLink()
                isFollowPinnedToBottom = true
                keptBottom = true
                setClipOriginY(maxOriginY, in: scrollView)
            }
        } else if !followBottom {
            isFollowPinnedToBottom = false
            resetToStreamingGlide()
            stopDisplayLink()
        }

        if !keptBottom, let rowAnchor, let scrollView = enclosingScrollView,
           let anchoredY = newSnapshot.y(of: rowAnchor)
        {
            let maxOriginY = max(0, targetDocHeight - scrollView.contentView.bounds.height)
            setClipOriginY(max(0, min(maxOriginY, anchoredY)), in: scrollView)
        }

        // Reconcile mounted views in-place instead of wholesale unmount/remount,
        // preserving hover state and CoreAnimation pulsing dots across updates.
        mountViews(in: viewportRect, reconfigureExisting: true)
        (enclosingScrollView as? PCodeDiffScrollView)?.updateStickyHeader(forceReconfigure: true)
    }

    /// Targeted redraw when async Prism tokenization finishes for one hunk key.
    func handleTokensReady(forHunkKey hunkKey: String) {
        for (_, view) in mountedViews {
            if let unified = view as? PCodeDiffUnifiedLineRowView, unified.currentHunkKey == hunkKey {
                unified.needsDisplay = true
            } else if let sbs = view as? PCodeDiffSideBySideRowView, sbs.currentHunkKey == hunkKey {
                sbs.needsDisplay = true
            }
        }
    }

    // MARK: - Programmatic Scrolling

    private func resetToStreamingGlide() {
        isCatchUpGlide = false
        smoothGlide = Self.makeStreamingGlide()
    }

    func scrollToBottom(animated: Bool) {
        guard let scrollView = enclosingScrollView else { return }
        let maxOriginY = max(0, bounds.height - scrollView.contentView.bounds.height)
        let currentY = scrollView.contentView.bounds.origin.y
        isFollowPinnedToBottom = true

        if animated && window != nil && maxOriginY - currentY > 1 {
            isCatchUpGlide = true
            smoothGlide = Self.makeCatchUpGlide()
            smoothGlide.addOffset(maxOriginY - currentY)
            ensureDisplayLinkRunning()
        } else {
            resetToStreamingGlide()
            stopDisplayLink()
            setClipOriginY(maxOriginY, in: scrollView)
            mountViews(in: viewportRect)
            (scrollView as? PCodeDiffScrollView)?.updateStickyHeader()
        }
    }

    @discardableResult
    func scrollToFile(idOrPath: String, animated: Bool) -> Bool {
        guard let scrollView = enclosingScrollView else { return false }
        guard let targetY = snapshot.anchorYByID[idOrPath] ?? snapshot.anchorYByPath[idOrPath] else {
            return false
        }
        resetToStreamingGlide()
        stopDisplayLink()
        let maxOriginY = max(0, bounds.height - scrollView.contentView.bounds.height)
        let clampedY = max(0, min(maxOriginY, targetY))
        if animated && window != nil && !PCodeMotion.appKitReduceMotion {
            scrollAnimationGeneration += 1
            let generation = scrollAnimationGeneration
            isAnimatingScrollToFile = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = PCodeMotion.scaled(PCodeMotion.scrollDuration)
                ctx.timingFunction = PCodeMotion.easeOutCubic
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: clampedY))
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if self.scrollAnimationGeneration == generation {
                        self.isAnimatingScrollToFile = false
                    }
                    guard let sv = self.enclosingScrollView else { return }
                    sv.reflectScrolledClipView(sv.contentView)
                    self.mountViews(in: self.viewportRect)
                    (sv as? PCodeDiffScrollView)?.updateStickyHeader()
                }
            }
        } else {
            scrollAnimationGeneration += 1
            isAnimatingScrollToFile = false
            setClipOriginY(clampedY, in: scrollView)
            mountViews(in: viewportRect)
            (scrollView as? PCodeDiffScrollView)?.updateStickyHeader()
        }
        return true
    }

    // MARK: - Horizontal Scrolling (Axis-Latched from PCodeDiffScrollView)

    var canScrollHorizontally: Bool {
        guard !wrapLines else { return false }
        if currentLayout == .sideBySide {
            let halfCodeW = max(0, floor((bounds.width - 1) * 0.5) - theme.sideBySideHalfGutterWidth)
            return effectiveMaxLeftCodeWidth > halfCodeW + 1 || effectiveMaxRightCodeWidth > halfCodeW + 1
        }
        let codeW = max(0, bounds.width - theme.unifiedGutterWidth)
        return effectiveMaxUnifiedCodeWidth > codeW + 1
    }

    func adjustHorizontalScroll(deltaX: CGFloat, locationInView: NSPoint) {
        if currentLayout == .sideBySide {
            let halfW = floor((bounds.width - 1) * 0.5)
            let halfCodeW = max(0, halfW - theme.sideBySideHalfGutterWidth)
            if locationInView.x <= halfW {
                let maxOff = max(0, effectiveMaxLeftCodeWidth - halfCodeW)
                leftHorizontalOffset = max(0, min(maxOff, leftHorizontalOffset - deltaX))
            } else {
                let maxOff = max(0, effectiveMaxRightCodeWidth - halfCodeW)
                rightHorizontalOffset = max(0, min(maxOff, rightHorizontalOffset - deltaX))
            }
            pushHorizontalOffsetsToMountedRows()
        } else {
            let codeW = max(0, bounds.width - theme.unifiedGutterWidth)
            let maxOff = max(0, effectiveMaxUnifiedCodeWidth - codeW)
            unifiedHorizontalOffset = max(0, min(maxOff, unifiedHorizontalOffset - deltaX))
            pushHorizontalOffsetsToMountedRows()
        }
    }

    private func pushHorizontalOffsetsToMountedRows() {
        for (_, view) in mountedViews {
            if let unified = view as? PCodeDiffUnifiedLineRowView {
                unified.updateHorizontalOffset(unifiedHorizontalOffset)
            } else if let sbs = view as? PCodeDiffSideBySideRowView {
                sbs.updateHorizontalOffsets(left: leftHorizontalOffset, right: rightHorizontalOffset)
            }
        }
    }

    private func clampHorizontalOffsets() {
        if currentLayout == .sideBySide {
            let halfW = floor((bounds.width - 1) * 0.5)
            let halfCodeW = max(0, halfW - theme.sideBySideHalfGutterWidth)
            leftHorizontalOffset = min(leftHorizontalOffset, max(0, effectiveMaxLeftCodeWidth - halfCodeW))
            rightHorizontalOffset = min(rightHorizontalOffset, max(0, effectiveMaxRightCodeWidth - halfCodeW))
        } else {
            let codeW = max(0, bounds.width - theme.unifiedGutterWidth)
            unifiedHorizontalOffset = min(unifiedHorizontalOffset, max(0, effectiveMaxUnifiedCodeWidth - codeW))
        }
    }

    // MARK: - Scroll Notifications & 120Hz CADisplayLink

    func handleLiveScrollBegan() {
        if smoothGlide.isActive {
            // Let user take over immediately without fighting their fingers.
            resetToStreamingGlide()
            stopDisplayLink()
        }
    }

    func handleClipBoundsDidChange() {
        guard programmaticScrollDepth == 0 else { return }
        mountViews(in: viewportRect)
        (enclosingScrollView as? PCodeDiffScrollView)?.updateStickyHeader()

        guard !isAnimatingScrollToFile else { return }

        if let scrollView = enclosingScrollView {
            let maxOriginY = max(0, bounds.height - scrollView.contentView.bounds.height)
            let currentY = scrollView.contentView.bounds.origin.y
            let distFromBottom = max(0, maxOriginY - currentY)
            if smoothGlide.isActive {
                smoothGlide.clampToRemaining(distFromBottom)
            }
            if isFollowPinnedToBottom && distFromBottom > 36 {
                isFollowPinnedToBottom = false
                onUserScrolledAwayFromBottom?()
            }
        }
    }

    func handleViewportSizeChanged(newSize: NSSize) {
        let newWidth = newSize.width
        let targetH = max(snapshot.totalHeight, newSize.height)
        let widthChanged = newWidth > 1 && abs(frame.width - newWidth) > 0.5
        let heightChanged = abs(frame.height - targetH) > 0.5
        guard widthChanged || heightChanged else { return }

        let resolvedW = newWidth > 1 ? newWidth : frame.width
        lastDocumentHeight = targetH
        withProgrammaticScroll {
            frame = CGRect(x: 0, y: 0, width: resolvedW, height: targetH)
        }
        if widthChanged {
            clampHorizontalOffsets()
            for (idx, view) in mountedViews {
                guard idx < snapshot.rows.count else { continue }
                view.frame = CGRect(x: 0, y: snapshot.yOffsets[idx], width: resolvedW, height: snapshot.heights[idx])
                view.needsDisplay = true
            }
            pushHorizontalOffsetsToMountedRows()
        }
    }

    private func ensureDisplayLinkRunning() {
        guard displayLink == nil, window != nil else { return }
        let proxy = PCodeDiffDisplayLinkProxy(target: self)
        let link = self.displayLink(target: proxy, selector: #selector(PCodeDiffDisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        lastDisplayTick = CACurrentMediaTime()
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayTick = 0
    }

    fileprivate func handleDisplayLinkTick(_ sender: CADisplayLink) {
        guard smoothGlide.isActive, let scrollView = enclosingScrollView else {
            if isCatchUpGlide {
                resetToStreamingGlide()
            }
            stopDisplayLink()
            return
        }
        let now = CACurrentMediaTime()
        let dt = lastDisplayTick > 0 ? (now - lastDisplayTick) : (1.0 / 120.0)
        lastDisplayTick = now

        let remaining = smoothGlide.step(dt: dt)
        let maxOriginY = max(0, bounds.height - scrollView.contentView.bounds.height)
        let scale = window?.backingScaleFactor ?? 2.0
        let targetY = max(0, min(maxOriginY, round((maxOriginY - remaining) * scale) / scale))

        setClipOriginY(targetY, in: scrollView)
        mountViews(in: viewportRect)
        (scrollView as? PCodeDiffScrollView)?.updateStickyHeader()

        if !smoothGlide.isActive {
            if isCatchUpGlide {
                resetToStreamingGlide()
            }
            stopDisplayLink()
        }
    }

    private func setClipOriginY(_ y: CGFloat, in scrollView: NSScrollView) {
        withProgrammaticScroll {
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    // MARK: - View Mounting & Pooling

    /// The clip view's viewport in document coordinates, ignoring ancestor clipping.
    var viewportRect: CGRect { pcodeClipViewportRect }

    func mountViews(in rect: CGRect, reconfigureExisting: Bool = false) {
        let range = snapshot.visibleRange(in: rect)

        // Recycle rows that scrolled out of range.
        for (idx, view) in mountedViews where !range.contains(idx) {
            recycle(view)
            mountedViews.removeValue(forKey: idx)
        }

        let width = max(1, bounds.width)
        for idx in range {
            let row = snapshot.rows[idx]
            let rowFrame = CGRect(x: 0, y: snapshot.yOffsets[idx], width: width, height: snapshot.heights[idx])
            if let existing = mountedViews[idx] {
                if existing.rowKind == row.kind {
                    if existing.frame != rowFrame {
                        existing.frame = rowFrame
                    }
                    if reconfigureExisting {
                        configure(view: existing, for: row)
                    }
                    continue
                }
                recycle(existing)
                mountedViews.removeValue(forKey: idx)
            }
            let view = dequeueView(for: row.kind)
            view.frame = rowFrame
            configure(view: view, for: row)
            addSubview(view)
            mountedViews[idx] = view
        }
    }

    private func dequeueView(for kind: PCodeDiffRowKind) -> PCodeDiffReusableRowView {
        if var pool = reusePools[kind], let recycled = pool.popLast() {
            reusePools[kind] = pool
            return recycled
        }
        switch kind {
        case .fileHeader: return PCodeDiffFileHeaderRowView(frame: .zero)
        case .hunkHeader: return PCodeDiffHunkHeaderRowView(frame: .zero)
        case .expandGap: return PCodeDiffExpandGapRowView(frame: .zero)
        case .unifiedLine: return PCodeDiffUnifiedLineRowView(frame: .zero)
        case .sideBySideRow: return PCodeDiffSideBySideRowView(frame: .zero)
        case .notice: return PCodeDiffNoticeRowView(frame: .zero)
        case .spacer: return PCodeDiffSpacerRowView(frame: .zero)
        }
    }

    private func recycle(_ view: PCodeDiffReusableRowView) {
        view.prepareForReuse()
        view.removeFromSuperview()
        var pool = reusePools[view.rowKind] ?? []
        if pool.count < 96 {
            pool.append(view)
            reusePools[view.rowKind] = pool
        }
    }

    private func recycleAllMountedViews() {
        for (_, view) in mountedViews {
            recycle(view)
        }
        mountedViews.removeAll(keepingCapacity: true)
    }

    private func isLineSelected(_ line: PCodeDiffLine?, filePath: String) -> Bool {
        guard let line,
              let sel = currentSelection,
              sel.path == filePath,
              let num = line.referenceLineNumber
        else { return false }
        return num >= sel.startLine && num <= sel.endLine
    }

    private func configure(view: PCodeDiffReusableRowView, for row: PCodeDiffFlatRow) {
        switch row {
        case .fileHeader(let diff, let isCollapsed, let isFocused, let hasUnseen, let isCopied):
            guard let headerView = view as? PCodeDiffFileHeaderRowView else { return }
            headerView.onToggleCollapse = { [weak self] id, path in
                self?.window?.makeFirstResponder(self)
                self?.onToggleCollapse?(id, path)
            }
            headerView.onEditInFilesTab = onEditInFilesTab
            headerView.onOpenInEditor = onOpenInEditor
            headerView.onCopyPath = onCopyPath
            headerView.configure(
                diff: diff,
                isCollapsed: isCollapsed,
                isFocused: isFocused,
                hasUnseenUpdate: hasUnseen,
                isCopied: isCopied,
                theme: theme
            )

        case .hunkHeader(_, _, let header):
            guard let hunkView = view as? PCodeDiffHunkHeaderRowView else { return }
            hunkView.configure(header: header, theme: theme)

        case .expandGap(let payload):
            guard let gapView = view as? PCodeDiffExpandGapRowView else { return }
            gapView.onExpand = { [weak self] gap in
                self?.window?.makeFirstResponder(self)
                self?.onExpandGap?(gap)
            }
            gapView.configure(payload: payload, theme: theme)

        case .unifiedLine(let payload):
            guard let lineView = view as? PCodeDiffUnifiedLineRowView else { return }
            lineView.onLineClick = { [weak self] line, path, flags in
                self?.window?.makeFirstResponder(self)
                self?.onLineClick?(line, path, flags)
            }
            lineView.onMeasuredWidth = { [weak self] w in
                guard let self, w > self.measuredUnifiedCodeWidth else { return }
                self.measuredUnifiedCodeWidth = w
            }
            lineView.configure(
                payload: payload,
                isSelected: isLineSelected(payload.line, filePath: payload.filePath),
                horizontalOffset: unifiedHorizontalOffset,
                wrapCodeWidth: snapshot.wrapCodeWidth,
                theme: theme,
                syntaxStore: syntaxStore,
                lineCache: lineCache
            )

        case .sideBySideRow(let payload):
            guard let sbsView = view as? PCodeDiffSideBySideRowView else { return }
            sbsView.onLineClick = { [weak self] line, path, flags in
                self?.window?.makeFirstResponder(self)
                self?.onLineClick?(line, path, flags)
            }
            sbsView.onMeasuredSideWidths = { [weak self] leftW, rightW in
                guard let self else { return }
                if leftW > self.measuredLeftCodeWidth { self.measuredLeftCodeWidth = leftW }
                if rightW > self.measuredRightCodeWidth { self.measuredRightCodeWidth = rightW }
            }
            sbsView.configure(
                payload: payload,
                leftSelected: isLineSelected(payload.row.left, filePath: payload.filePath),
                rightSelected: isLineSelected(payload.row.right, filePath: payload.filePath),
                leftHorizontalOffset: leftHorizontalOffset,
                rightHorizontalOffset: rightHorizontalOffset,
                wrapCodeWidth: snapshot.wrapCodeWidth,
                theme: theme,
                syntaxStore: syntaxStore,
                lineCache: lineCache
            )

        case .notice(_, let symbolName, let message):
            guard let noticeView = view as? PCodeDiffNoticeRowView else { return }
            noticeView.configure(symbolName: symbolName, message: message, theme: theme)

        case .spacer:
            break
        }
    }

    func showMagnifiedDiff(headerIndex: Int) {
        guard snapshot.rows.indices.contains(headerIndex),
              case .fileHeader(let diff, _, _, _, _) = snapshot.rows[headerIndex],
              !diff.rawPatch.isEmpty else { return }
        let palette = PCodeTranscriptTheme.make(background: theme.background, foreground: theme.foreground)
        let patch = PCodeDiffCardView.attributedPatch(
            diff.rawPatch, maxLines: .max, typography: PCodeTypography.shared.snapshot, theme: palette)
        PCodeWorkspacePreview.show(patch, background: theme.background, from: self)
    }

    func configureStickyHeader(_ headerView: PCodeDiffFileHeaderRowView, rowIndex: Int) {
        guard rowIndex < snapshot.rows.count,
              case .fileHeader(let diff, let isCollapsed, let isFocused, let hasUnseen, let isCopied) = snapshot.rows[rowIndex]
        else { return }
        headerView.onToggleCollapse = onToggleCollapse
        headerView.onEditInFilesTab = onEditInFilesTab
        headerView.onOpenInEditor = onOpenInEditor
        headerView.onCopyPath = onCopyPath
        headerView.configure(
            diff: diff,
            isCollapsed: isCollapsed,
            isFocused: isFocused,
            hasUnseenUpdate: hasUnseen,
            isCopied: isCopied,
            theme: theme
        )
    }

    // MARK: - Keyboard Shortcuts ([ / ] / ⌥Z / ⌘L / ⌘O / Esc)

    /// ⌥Z, as in most editors: wrap long lines. Only while the diff has focus, so it never
    /// takes `Ω` from the composer.
    nonisolated static let wrapShortcutLabel = "⌥Z"

    nonisolated static func isWrapToggle(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .option, .control, .shift]) == .option
            && characters?.lowercased() == "z"
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if Self.isWrapToggle(characters: event.charactersIgnoringModifiers, modifiers: flags), let onToggleWrap {
            onToggleWrap()
            return
        }
        if flags.isEmpty {
            if event.keyCode == 53 { // Escape
                if onEscape?() == true { return }
            } else if event.charactersIgnoringModifiers == "[" {
                onPrevFile?()
                return
            } else if event.charactersIgnoringModifiers == "]" {
                onNextFile?()
                return
            }
        } else if flags == .command {
            let lower = event.charactersIgnoringModifiers?.lowercased()
            if lower == "l", onReferenceSelection?() == true { return }
            if lower == "o", onOpenFocusedInEditor?() == true { return }
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            let lower = event.charactersIgnoringModifiers?.lowercased()
            if lower == "l", onReferenceSelection?() == true { return true }
            if lower == "o", onOpenFocusedInEditor?() == true { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Native NSScrollView with Sticky File Header & Axis-Latched Horizontal Scroll

/// Native `NSScrollView` hosting `PCodeDiffDocumentView`, with:
/// - Pure native vertical momentum physics (no nested horizontal scroll views trapping vertical flicks)
/// - Axis-latched horizontal trackpad scrolling (matching `PCodeHorizontalBlockScrollView`)
/// - O(log F) floating sticky file header with smooth push-up transitions
@MainActor
final class PCodeDiffScrollView: PCodeVirtualizedScrollView {
    let diffDocumentView: PCodeDiffDocumentView
    let stickyHeaderView = PCodeDiffFileHeaderRowView(frame: .zero)

    private enum GestureAxis {
        case undecided
        case horizontal
        case vertical
    }

    private var gestureAxis: GestureAxis = .undecided
    private var lastStickyRowIndex: Int?
    private var observers: [NSObjectProtocol] = []

    init(theme: PCodeDiffTheme, syntaxStore: PCodeDiffSyntaxStore) {
        self.diffDocumentView = PCodeDiffDocumentView(theme: theme, syntaxStore: syntaxStore)
        super.init(frame: .zero)

        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        drawsBackground = true
        backgroundColor = theme.background
        borderType = .noBorder
        clipsToBounds = true

        contentView.postsBoundsChangedNotifications = true
        documentView = diffDocumentView

        stickyHeaderView.isHidden = true
        addSubview(stickyHeaderView)

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.diffDocumentView.handleClipBoundsDidChange()
            }
        })
        observers.append(nc.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.diffDocumentView.handleLiveScrollBegan()
            }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func layoutVirtualizedContent() {
        diffDocumentView.handleViewportSizeChanged(newSize: contentSize)
    }

    func updateStickyHeader(forceReconfigure: Bool = false) {
        let scrollY = contentView.bounds.origin.y
        guard scrollY > 0.5,
              let state = diffDocumentView.snapshot.stickyHeaderState(for: scrollY)
        else {
            if !stickyHeaderView.isHidden {
                stickyHeaderView.isHidden = true
                stickyHeaderView.prepareForReuse()
                lastStickyRowIndex = nil
            }
            return
        }

        stickyHeaderView.isHidden = false
        let width = contentSize.width
        let h = PCodeDiffLayoutSnapshot.fileHeaderHeight
        // NSScrollView is flipped on macOS (top-left origin), clipped via `clipsToBounds = true`.
        let topY = isFlipped ? state.yOffset : (bounds.height - h - state.yOffset)
        stickyHeaderView.frame = CGRect(x: 0, y: topY, width: width, height: h)

        if forceReconfigure || lastStickyRowIndex != state.rowIndex {
            lastStickyRowIndex = state.rowIndex
            diffDocumentView.configureStickyHeader(stickyHeaderView, rowIndex: state.rowIndex)
        }
    }

    override func smartMagnify(with event: NSEvent) {
        // The pinned header is a sibling of the clip view, not a document row.
        let point = convert(event.locationInWindow, from: nil)
        if !stickyHeaderView.isHidden, stickyHeaderView.frame.contains(point), let lastStickyRowIndex {
            diffDocumentView.showMagnifiedDiff(headerIndex: lastStickyRowIndex)
            return
        }
        let y = diffDocumentView.convert(event.locationInWindow, from: nil).y
        let snapshot = diffDocumentView.snapshot
        guard y < snapshot.totalHeight, let state = snapshot.stickyHeaderState(for: y)
        else { return super.smartMagnify(with: event) }
        diffDocumentView.showMagnifiedDiff(headerIndex: state.rowIndex)
    }

    // MARK: - Axis-Latched Horizontal / Vertical Scroll Routing

    override func scrollWheel(with event: NSEvent) {
        let phase = event.phase
        let momentum = event.momentumPhase

        if !diffDocumentView.canScrollHorizontally {
            gestureAxis = .undecided
            super.scrollWheel(with: event)
            return
        }

        // Wait for real deltas on `.mayBegin` instead of leaking an unterminated gesture to NSScrollView.
        if phase == .mayBegin {
            gestureAxis = .undecided
            return
        }

        if phase == .began || (phase == [] && momentum == []) {
            gestureAxis = classifyAxis(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY)
        } else if gestureAxis == .undecided {
            gestureAxis = classifyAxis(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY)
        }

        let currentAxis = gestureAxis
        if momentum == .ended || momentum == .cancelled || phase == .cancelled {
            gestureAxis = .undecided
        }

        if currentAxis == .horizontal {
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            let pt = diffDocumentView.convert(event.locationInWindow, from: nil)
            diffDocumentView.adjustHorizontalScroll(deltaX: event.scrollingDeltaX * scale, locationInView: pt)
        } else if currentAxis == .vertical {
            super.scrollWheel(with: event)
        }
    }

    private func classifyAxis(dx: CGFloat, dy: CGFloat) -> GestureAxis {
        let adx = abs(dx)
        let ady = abs(dy)
        if adx > ady * 1.15 && adx > 0.1 {
            return .horizontal
        }
        if ady > 0.1 {
            return .vertical
        }
        return .undecided
    }
}

// MARK: - SwiftUI Bridge

/// `NSViewRepresentable` bridging `PCodeDiffScrollView` into `PCodeChangesInspectorView`.
struct PCodeNativeDiffScrollView: NSViewRepresentable {
    let diffs: [PCodeFileDiff]
    let layout: PCodeDiffLayout
    let wrapLines: Bool
    let viewportWidth: CGFloat
    let collapsedFiles: Set<String>
    let expandedGaps: [PCodeDiffExpandedGapKey: [PCodeDiffLine]]
    let focusedFilePath: String?
    let updatedUnseenFiles: Set<String>
    let copiedPath: String?
    let selection: PCodeDiffSelection?
    let followBottom: Bool
    let scrollToBottomToken: Int
    let scrollToFileRequest: (id: String, token: Int, animated: Bool)?
    let theme: PCodeDiffTheme
    let syntaxStore: PCodeDiffSyntaxStore

    let onToggleCollapse: (String, String) -> Void
    let onEditInFilesTab: (PCodeFileDiff) -> Void
    let onOpenInEditor: (PCodeFileDiff) -> Void
    let onCopyPath: (String) -> Void
    let onExpandGap: (PCodeDiffExpandGapPayload) -> Void
    let onLineClick: (PCodeDiffLine, String, NSEvent.ModifierFlags) -> Void
    let onPrevFile: () -> Void
    let onNextFile: () -> Void
    let onEscape: () -> Bool
    let onReferenceSelection: () -> Bool
    let onOpenFocusedInEditor: () -> Bool
    let onUserScrolledAwayFromBottom: () -> Void
    var onToggleWrap: (() -> Void)? = nil
    var showsFileHeaders = true

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PCodeDiffScrollView {
        let scrollView = PCodeDiffScrollView(theme: theme, syntaxStore: syntaxStore)
        scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        context.coordinator.bind(scrollView: scrollView, syntaxStore: syntaxStore)
        return scrollView
    }

    func updateNSView(_ scrollView: PCodeDiffScrollView, context: Context) {
        let doc = scrollView.diffDocumentView
        let coord = context.coordinator

        let nsAppearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        if scrollView.appearance != nsAppearance {
            scrollView.appearance = nsAppearance
        }
        scrollView.backgroundColor = theme.background

        doc.onToggleCollapse = onToggleCollapse
        doc.onEditInFilesTab = onEditInFilesTab
        doc.onOpenInEditor = onOpenInEditor
        doc.onCopyPath = onCopyPath
        doc.onExpandGap = onExpandGap
        doc.onLineClick = onLineClick
        doc.onPrevFile = onPrevFile
        doc.onNextFile = onNextFile
        doc.onEscape = onEscape
        doc.onReferenceSelection = onReferenceSelection
        doc.onOpenFocusedInEditor = onOpenFocusedInEditor
        doc.onUserScrolledAwayFromBottom = onUserScrolledAwayFromBottom
        doc.onToggleWrap = onToggleWrap

        let bottomPadding: CGFloat = selection != nil ? 56 : 16
        let effectiveViewportWidth = viewportWidth > 1 ? viewportWidth : scrollView.contentSize.width
        let wrapCodeWidth: CGFloat? = {
            guard wrapLines else { return nil }
            switch layout {
            case .unified:
                return PCodeDiffLayoutSnapshot.unifiedWrapCodeWidth(viewportWidth: effectiveViewportWidth, theme: theme)
            case .sideBySide:
                return PCodeDiffLayoutSnapshot.sideBySideWrapCodeWidth(viewportWidth: effectiveViewportWidth, theme: theme)
            }
        }()
        let wrapWidthPoints = wrapCodeWidth.map { Int($0) } ?? 0
        let inputKey = Coordinator.SnapshotKey(
            diffs: diffs,
            layout: layout,
            wrapLines: wrapLines,
            wrapWidthPoints: wrapWidthPoints,
            showsFileHeaders: showsFileHeaders,
            collapsedFiles: collapsedFiles,
            expandedGapCounts: expandedGaps.mapValues(\.count),
            focusedFilePath: focusedFilePath,
            updatedUnseenFiles: updatedUnseenFiles,
            copiedPath: copiedPath,
            lineRowHeight: theme.lineRowHeight,
            charAdvance: theme.charAdvance,
            fontName: theme.codeFont.fontName,
            fontSizeTenths: Int((theme.codeFont.pointSize * 10).rounded()),
            bottomPadding: bottomPadding
        )

        let isFirstApply = !coord.hasAppliedOnce
        let needsApply = isFirstApply
            || coord.lastSnapshotKey != inputKey
            || coord.lastSelection != selection
            || coord.lastTheme != theme
            || coord.lastFollowBottom != followBottom

        if needsApply {
            let snapshot: PCodeDiffLayoutSnapshot
            if coord.lastSnapshotKey == inputKey, let cached = coord.cachedSnapshot {
                snapshot = cached
            } else {
                snapshot = PCodeDiffLayoutSnapshot.build(
                    diffs: diffs,
                    layout: layout,
                    collapsedFiles: collapsedFiles,
                    expandedGaps: expandedGaps,
                    focusedFilePath: focusedFilePath,
                    updatedUnseenFiles: updatedUnseenFiles,
                    copiedPath: copiedPath,
                    lineRowHeight: theme.lineRowHeight,
                    charAdvance: theme.charAdvance,
                    bottomPadding: bottomPadding,
                    wrapCodeWidth: wrapCodeWidth,
                    codeFont: theme.codeFont,
                    showsFileHeaders: showsFileHeaders
                )
                coord.lastSnapshotKey = inputKey
                coord.cachedSnapshot = snapshot
            }

            coord.hasAppliedOnce = true
            coord.lastSelection = selection
            coord.lastTheme = theme
            coord.lastFollowBottom = followBottom

            doc.apply(
                snapshot: snapshot,
                layout: layout,
                selection: selection,
                theme: theme,
                followBottom: followBottom,
                allowSmoothGlide: !isFirstApply
            )
        }

        if scrollToBottomToken != coord.lastScrollToBottomToken {
            coord.lastScrollToBottomToken = scrollToBottomToken
            doc.scrollToBottom(animated: !isFirstApply)
        }

        if let req = scrollToFileRequest, req.token != coord.lastScrollToFileToken {
            coord.lastScrollToFileToken = req.token
            _ = doc.scrollToFile(idOrPath: req.id, animated: req.animated)
        }
    }

    static func dismantleNSView(_ scrollView: PCodeDiffScrollView, coordinator: Coordinator) {
        coordinator.unbind()
    }

    @MainActor
    final class Coordinator {
        struct SnapshotKey: Equatable {
            let diffs: [PCodeFileDiff]
            let layout: PCodeDiffLayout
            let wrapLines: Bool
            let wrapWidthPoints: Int
            let showsFileHeaders: Bool
            let collapsedFiles: Set<String>
            let expandedGapCounts: [PCodeDiffExpandedGapKey: Int]
            let focusedFilePath: String?
            let updatedUnseenFiles: Set<String>
            let copiedPath: String?
            let lineRowHeight: CGFloat
            let charAdvance: CGFloat
            let fontName: String
            let fontSizeTenths: Int
            let bottomPadding: CGFloat
        }

        var hasAppliedOnce = false
        var lastScrollToBottomToken = 0
        var lastScrollToFileToken = 0
        var lastSnapshotKey: SnapshotKey?
        var cachedSnapshot: PCodeDiffLayoutSnapshot?
        var lastSelection: PCodeDiffSelection?
        var lastTheme: PCodeDiffTheme?
        var lastFollowBottom: Bool?
        private var tokenObserverID: UUID?
        private weak var syntaxStore: PCodeDiffSyntaxStore?

        deinit {
            if let id = tokenObserverID, let store = syntaxStore {
                Task { @MainActor in
                    store.removeTokensReadyObserver(id)
                }
            }
        }

        func bind(scrollView: PCodeDiffScrollView, syntaxStore: PCodeDiffSyntaxStore) {
            self.syntaxStore = syntaxStore
            tokenObserverID = syntaxStore.addTokensReadyObserver { [weak scrollView] hunkKey in
                scrollView?.diffDocumentView.handleTokensReady(forHunkKey: hunkKey)
            }
        }

        func unbind() {
            if let id = tokenObserverID {
                syntaxStore?.removeTokensReadyObserver(id)
                tokenObserverID = nil
            }
        }
    }
}
